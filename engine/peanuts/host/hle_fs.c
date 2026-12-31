// nn::fs: on the real device it goes through the fsp-srv service; the host connects directly to the Mac file system. Mount name → host directory:
//   rom   → $DM_ROMFS (default $DM_ROOT/romfs, read-only; the game parses the storage blocks in it itself)
//   save  → $DM_SAVE (must be set, pointing to this run's copy of the standard save save_ref; if unset, save mounts fail with a red line, r145)
//   temp  → $DM_TEMP (default $DM_ROOT/run/platform/temp)
// Paths look like "rom:/data/x". FileHandle / DirectoryHandle are 8 bytes passed by value, here they store the host fd (FH_OUT) / DIR*.
// Struct layout follows the public Horizon ABI: DirectoryEntry = {char name[0x301], pad[3], s8 type, pad[3], s64 size} (0x310 bytes).
#include "hle.h"
size_t strnlen(const char *, size_t);   /* r201 (04-5) */
#include "front.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <stdatomic.h>
#include "romfs_image.h"
#include "nup_image.h"
#include "../peanuts/peanuts_nsp.h"   // DM_ROMFS=nsp:<dump>[|<dump>]: the RomFS read straight from the player's dumps (an image whose file entries have IMG_ENT_NSP)
#include "save_sync.h"
#include "../../apple/host/programs_tsv.h"   /* DM_PROGRAMS: el RomFS de cada programa de una aplicación multiprograma */
#include "bounded_row.h"   /* r267 (04-1) */

// Every take-over in this file runs on the big host stack (hle_bigstack.c): path buffers are sized by PATH_MAX and one file open takes 6-7 KB of stack, while a game's save thread can have as little as 8 KB (Super Mario 3D World + Bowser's Fury)
#undef HLE_FORCE
#define HLE_FORCE HLE_FORCE_BIG

#define FS_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r162 (04-4): aviso/log por llamada guest acotado a 8 por sitio */
#define RES_PATH_NOT_FOUND 0x202u      // fs module 2, description 1
#define RES_PATH_EXISTS    0x402u      // fs module 2, description 2
#define RES_DIR_NOT_EMPTY  0x1002u     // fs module 2, description 8 (ResultDirectoryNotEmpty)
#define RES_MOUNT_NAME_EXISTS 0x7802u  // fs module 2, description 60 (ResultMountNameAlreadyExists)
#define RES_TARGET_NOT_FOUND 0x7D402u   // fs module 2, description 1002
#define RES_INVALID_MOUNT_NAME 0x2F6202u   // fs module 2, description 6065 (ResultInvalidMountName)
enum { MODE_READ = 1, MODE_WRITE = 2, MODE_APPEND = 4 };
/* r125 (04-4): los outs de tamano/lista guest se escribian en sitio
 * con RES_OK aunque fueran nulos o cruzaran una pagina. Copia
 * acotada; exito solo si aterriza entero. */
static int fs_put(void *guest, const void *host, size_t n) {
    return guest && !plat_mem_write((uint64_t)(uintptr_t)guest, host, n);
}
static Result fs_put_i64(int64_t *out, int64_t v) { return fs_put(out, &v, sizeof v) ? RES_OK : RES_FAIL; }
static Result fs_put_pair(int64_t *a, int64_t *b, int64_t v) {
    return (fs_put(a, &v, sizeof v) & fs_put(b, &v, sizeof v)) ? RES_OK : RES_FAIL;   /* r165 (04-5): && cortocircuitaba b si a no aterrizaba */
}
/* r130 (04-1..04-7): el resto de outs guest de fs se escribian en
 * sitio con RES_OK (cache sizes, path lengths, handles, bytes
 * leidos, tamaños, entradas de directorio): un out corto/solo-
 * lectura/al borde de pagina tumbaba el host. Entrega acotada con
 * fs_put y exito solo si aterriza; un handle no entregable se
 * cierra/desregistra en vez de fugarse. */
static Result fs_put_u64(uint64_t *out, uint64_t v) { return fs_put(out, &v, sizeof v) ? RES_OK : RES_FAIL; }
static Result fs_put_size(size_t *out, size_t v) { return fs_put(out, &v, sizeof v) ? RES_OK : RES_FAIL; }
static Result fs_put_i32(int32_t *out, int32_t v) { return fs_put(out, &v, sizeof v) ? RES_OK : RES_FAIL; }
/* r131 (04-1): las cadenas guest name/path se leian en sitio en todo
 * fs (strcmp/strlen/strchr en host_path/is_save_path/mount y en las
 * entradas): una cadena corta, sin NUL o al borde de pagina tumbaba
 * el host, y mutarla a mitad cambiaba la ruta resuelta. Copia
 * acotada a host en cada entrada (nombre < 64, ruta < 1024: el
 * limite Horizon es 0x300 y el buffer de mount 32); sin NUL dentro
 * de la cota o ilegible = fallo, nunca truncada en silencio. Los
 * helpers internos ya solo ven la foto host. */
static int fs_snap_str(const char *guest, char *out, size_t cap) {
    if (!guest || !cap) return 0;
    size_t done = 0;
    while (done < cap) {
        size_t want = cap - done; if (want > 64) want = 64;
        if (plat_mem_read((uint64_t)(uintptr_t)guest + done, out + done, want)) {
            /* el ultimo trozo puede cruzar a una pagina sin mapear tras el NUL: byte a byte */
            for (size_t i = 0; i < want; i++) {
                if (plat_mem_read((uint64_t)(uintptr_t)guest + done + i, out + done + i, 1)) return 0;
                if (!out[done + i]) return 1;
            }
            done += want; continue;
        }
        for (size_t i = 0; i < want; i++) if (!out[done + i]) return 1;
        done += want;
    }
    return 0;   // sin NUL dentro de la cota
}
#define FS_SNAP_NAME(var, fail) char var##_snap[64]; if (!fs_snap_str(var, var##_snap, sizeof var##_snap)) return fail; var = var##_snap
#define FS_SNAP_PATH(var, fail) char var##_snap[1024]; if (!fs_snap_str(var, var##_snap, sizeof var##_snap)) return fail; var = var##_snap
/* r132 (04-1/04-2, residual r131 04-10): ReadFile/WriteFile pasaban
 * el buffer guest directo a pread/pwrite/write y a pn_nsp_read: el
 * kernel leia/escribia en sitio (EFAULT manejado, pero un rango que
 * cruza a memoria host mapeada se leia/escribia como guest y un
 * desmapeo a mitad dejaba la syscall sobre memoria ajena). Staging
 * host por trozos de 64 KiB (pila grande de fs) y entrega/lectura
 * acotada con plat_mem_*; repreparar paginas dirty como antes.
 * plat_mem_* no es sandbox (guest nativo comparte proceso): esto
 * acota fallos, no aisla de memoria host mapeada. */
#define FS_STAGE (64u << 10)
static int fs_deliver(void *buf, size_t done, const uint8_t *stage, size_t n) {
    int reprep = 0;
    for (;;) {
        dm_guest_write_prepare((uint8_t *)buf + done, n);
        if (!plat_mem_write((uint64_t)(uintptr_t)((uint8_t *)buf + done), stage, n)) return 1;
        if (reprep++ >= 8) return 0;
    }
}
enum { ENT_DIR = 0, ENT_FILE = 1 };
enum { DIRMODE_DIR = 1, DIRMODE_FILE = 2 };

typedef struct { char name[0x301]; uint8_t pad0[3]; int8_t type; uint8_t pad1[3]; int64_t size; } DirectoryEntry;
_Static_assert(sizeof(DirectoryEntry) == 0x310, "DirectoryEntry layout");

#define MAX_MOUNT 512   // Monster Hunter Rise mounts every add-on content it owns (aoc0 … : 252 licences in the folder) right after the first-boot settings: 16 ended in "mount table full"
// Save transactions (HLE audit items 1–3): on the real device a save can be rolled back as a whole before commit, and after a crash / kill a remount sees only the version from the last Commit.
// Host: at mount, the committed directory commit (= $DM_SAVE) is clonefile'd as a whole tree into the working directory <commit>.work (APFS copy-on-write, nearly zero cost), and the mount points at the working directory,
// all game reads and writes happen in the working directory; Commit = clonefile(work → <commit>.new), then renamex_np(RENAME_SWAP) swaps it atomically with commit, then the swapped-out old version is deleted.
// Killed at any moment, commit is either the old version or the new version, never half-written / a mix of old and new; the next mount discards leftover .work / .new.
// RomFS image (packer/romfs_image.py): DM_ROMFS may name one image file instead of a folder. Its index is read at mount; a file handle is then an entry of the image
// (IMG_HANDLE, bit 58 set, never a valid fd), read with pread at its offset in the one descriptor kept open, and a directory lists its consecutive child entries.
// One file instead of a few hundred thousand copies to an iPhone at full speed: a folder copy of Tears of the Kingdom's 304,000 files ran the phone's file service out of open files
// image handles encode (image slot, 16-bit generation, entry index) so handles stay valid across Unmount and stale/double-closed handles cannot touch a reused slot
#define IMG_HANDLE(si, gen, k) ((1ull << 58) | (((uint64_t)(gen) & 0xffffull) << 42) | (((uint64_t)(si) & 0x3ffull) << 32) | (uint64_t)(k))
#define IMG_H(h) (((h) >> 58) == 1)
#define IMG_M(h) ((int)(((h) >> 32) & 0x3ff))
#define IMG_G(h) ((uint16_t)(((h) >> 42) & 0xffff))
#define IMG_K(h) ((uint32_t)(h))

// On Horizon a FileHandle is a pointer to the SDK's FileAccessor, a heap object, so its low bits are clear, and a game may use them: Metroid Prime 4's file device masks
// them off (handle & ~7) before ReadFile, which read image entry 7 as entry 0 (another file, then a null pointer at boot). The guest sees the host's handle shifted
// left by 4, 16-byte aligned as AArch64 heap blocks are (the image flag then lands on bit 62, as before): FH_OUT where a handle goes to the guest, FH_IN in each call that takes one
#define FH_OUT(h) ((uint64_t)(h) << 4)   // image handles; fd handles go through fh_out_fd/fh_in below (r220 04-5)
typedef struct {
    char name[32]; char dir[1024]; char overlay[4096]; char commit[1024];
    romfs_img *img;                  // non-NULL: dir is a RomFS image file
    // detached image slot index and non-save mount refcount
    int img_slot;                    // index in g_imgs[], or -1
    int mount_refs;                  // duplicate mount count for non-save mounts

    int ro;
    int scratch;                     // owns an empty host directory for a RAM-disk mount
    int txn_root;                    // canonical mount entry for this backing transaction, or -1
    int save;                        // mounted as save data (a transaction, or its read-only fallback): Unmount frees its name (h_fs_Unmount)
    int held;                        // a save the game has mounted and not unmounted since: another mount of its name fails (mount_rom_ex)
    int journal_reported;            // one warning per blocked save transaction, under its write lock
    _Atomic int poison;              // failure state belongs to this backing, not to the process
    _Atomic uint64_t first_write_ns;
} mount_t;
static mount_t g_mnt[MAX_MOUNT];   // commit non-empty = transactional save mount
static int g_nmnt;
// detached image slots with per-slot lock, atomic refcount, generation, and closing state so ReadFile/GetFileSize/CloseFile never block on g_path_lock during save copies
#define MAX_IMG_SLOTS 1024
typedef struct { char name[32];
    romfs_img *img;
    _Atomic int refs;
    uint16_t gen;
    uint8_t in_use;
    uint8_t closing;                 // unmounted: close img when refs reaches 0
} img_slot_t;
static img_slot_t g_imgs[MAX_IMG_SLOTS];
static pthread_mutex_t g_img_lock[MAX_IMG_SLOTS];
static pthread_once_t g_img_lock_once = PTHREAD_ONCE_INIT;
static void img_locks_init(void) { for (int i = 0; i < MAX_IMG_SLOTS; i++) pthread_mutex_init(&g_img_lock[i], NULL); }
static void img_locks_ensure(void) { pthread_once(&g_img_lock_once, img_locks_init); }

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_path_lock = PTHREAD_MUTEX_INITIALIZER;
static void path_unlock(pthread_mutex_t **m) { pthread_mutex_unlock(*m); }
#define PATH_LOCK() pthread_mutex_t *path_guard __attribute__((cleanup(path_unlock))) = &g_path_lock; pthread_mutex_lock(path_guard)
static uint8_t g_fmode[65536];              // fd → open mode
/* r220 (04-5): el handle de archivo normal era solo el fd: cerrado
 * y reabierto otro archivo con el mismo fd, el handle viejo
 * aliasaba el nuevo (lectura/escritura/truncado/cierre ajenos),
 * contra la intencion de fs_fd_ok y de los handles de imagen
 * (slot+generacion+entry). Generacion de 16 bits por fd en los
 * bits altos del handle interno: ((gen << 16) | fd) << 4. El
 * guest enmascara los bits bajos (handle & ~7, arriba), no estos. */
/* r222 (04-2): la gen de 16 bits envolvia a las 65535 aperturas
 * del mismo fd (un juego que abre archivos en bucle las alcanza) y
 * el handle viejo aliasaba el archivo nuevo, el ABA que r220 cerro
 * solo hasta envolver. El campo aguanta 28 bits sin salir de un
 * handle tipo puntero (< 2^48 con el << 4) y los valores no cambian
 * hasta pasar 65535; pasada la gen maxima fh_in rechaza en vez de
 * repetir generacion. */
static _Atomic uint32_t g_fgen[65536];
static uint64_t fh_out_fd(int fd) {
    uint32_t g = atomic_fetch_add_explicit(&g_fgen[fd], 1, memory_order_relaxed) + 1;
    return (((uint64_t)g << 16) | (uint64_t)(uint32_t)fd) << 4;
}
static uint64_t fh_in(uint64_t h) {
    uint64_t raw = h >> 4;
    if (IMG_H(raw)) return raw;
    uint64_t fd = raw & 0xffff, gen = raw >> 16;
    if (!gen || gen > 0xfffffffu || gen != atomic_load_explicit(&g_fgen[fd], memory_order_relaxed)) return 0;
    return fd;
}
#define FH_IN(h) fh_in(h)
static _Atomic uint16_t g_ftxn[65536];       // fd → 1-based canonical transaction index, or 0
// A guest file handle that is not an image entry is only the fd OpenFile gave it: a forged or stale value must not read, write, truncate or close a host descriptor
// the game never opened (the log, an image, another service). g_fmode is set at OpenFile and cleared at CloseFile, so it is the record of which fds are the game's.
static int fs_fd_ok(uint64_t h) { return h > 0 && h < sizeof g_fmode && g_fmode[h] != 0; }
static uint8_t fs_mode_stored(int mode) { int m = mode & (MODE_READ | MODE_WRITE | MODE_APPEND); return (uint8_t)(m ? m : MODE_READ); }   // mode 0 opens O_RDONLY below
static _Atomic int g_save_writes;           // number of writes on the save mount (shared by the injection point and the commit log)
static pthread_once_t g_save_test_once = PTHREAD_ONCE_INIT;
static int g_save_kill_n, g_save_fail_n, g_save_fail_e;
/* r121 (04-5): los switches de inyeccion/diagnostico con atoi/atol
 * (enorme UB, prefijos basura validos, negativos sin decir) y el
 * estado plano de failat/labels entre hilos. Entero decimal exacto
 * con cota; basura = apagado, dicho en rojo donde importa. */
static int fs_env_num(const char *e, long max, long *out) {
    if (!e) return 0;
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r153 (04-8): " 1\r\n" no era numero */
    size_t en = strlen(e); while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en) return 0; long v = 0;
    for (size_t i = 0; i < en; i++) { if (e[i] < '0' || e[i] > '9') return 0; v = v * 10 + (e[i] - '0'); if (v > max) return 0; }
    *out = v; return 1;
}
static void save_test_init(void) {
    const char *k = getenv("DM_TEST_KILL_AT"), *f = getenv("DM_TEST_FS_FAIL");
    long v;
    if (k && *k) { if (!strncmp(k, "write:", 6) && fs_env_num(k + 6, 1000000, &v) && v >= 1) g_save_kill_n = (int)v;
                   else LOG("[RED] DM_TEST_KILL_AT=%s: expected write:<n>; injection off", k); }
    if (f && *f) {
        const char *c = !strncmp(f, "write:", 6) ? strchr(f + 6, ':') : NULL;
        char num[32]; long ev = ENOSPC; int ok = !strncmp(f, "write:", 6);
        if (ok) { size_t ln = c ? (size_t)(c - (f + 6)) : strlen(f + 6); if (!ln || ln >= sizeof num) ok = 0;
                  else { memcpy(num, f + 6, ln); num[ln] = 0; ok = fs_env_num(num, 1000000, &v) && v >= 1; } }
        if (ok && c) ok = fs_env_num(c + 1, 4095, &ev) && ev >= 1;
        if (ok) { g_save_fail_n = (int)v; g_save_fail_e = (int)ev; }
        else LOG("[RED] DM_TEST_FS_FAIL=%s: expected write:<n>[:errno]; injection off", f);
    }
}
static pthread_rwlock_t g_txn_lock[MAX_MOUNT];
static pthread_once_t g_txn_lock_once = PTHREAD_ONCE_INIT;
static void txn_locks_init(void) { for (int i = 0; i < MAX_MOUNT; i++) pthread_rwlock_init(&g_txn_lock[i], NULL); }
static void txn_unlock(pthread_rwlock_t **m) { if (*m) pthread_rwlock_unlock(*m); }
// Write failures are refused per transaction: on the real device save space is reserved when the save is created, overwrites cannot fail, and the game does not check the return values of WriteFile / SetFileSize either, it Commits as usual after a failure
// (after injecting a failure on the 1st write, the committed save file was 0 bytes). When a host write fails (disk full etc., really possible on iOS):
// if any save write / set-size failed between the last Commit and this Commit, this Commit is refused -- the committed version is unchanged, the working directory is discarded and re-cloned from the committed version,
// and the front end is notified (front_save_failed); the next transaction (the game's next full save rewrite) is attempted as usual and committed if it succeeds. Each backing save records its own first error.
// The same host directory can have several guest mount names, but independent
// save directories must never consume each other's failure state.
static void save_poison_txn(int txn, int e) {
    // Callers use a published, permanent mount slot. Failed fd I/O does not
    // hold the path lock, so it must not read the mutable mount count.
    if (txn < 0 || txn >= MAX_MOUNT) return;
    int z = 0;
    atomic_compare_exchange_strong(&g_mnt[txn].poison, &z, e ? e : EIO);
}
static void save_poison(int e) { // Test helper: poison the first mounted transaction.
    for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].txn_root == i) { save_poison_txn(i, e); return; }
}
static int save_txn_from_path(const char *hp) {
    int best = -1;
    size_t best_n = 0, hp_n = strlen(hp);
    for (int i = 0; i < g_nmnt; i++) {
        if (g_mnt[i].txn_root != i) continue;
        size_t n = strlen(g_mnt[i].dir);
        if (n > best_n && n <= hp_n && !strncmp(hp, g_mnt[i].dir, n) && (hp[n] == '/' || !hp[n])) { best = i; best_n = n; }
    }
    return best;
}
// The default weak implementation only logs; a front end that shows the player a notice defines a strong one of the same name (front.h). Called on the game thread, the front end switches to the main thread itself
__attribute__((weak)) void front_save_failed(int err) { LOG("front_save_failed(errno=%d): no front end attached (default weak implementation)", err); }
// DM_FSLOG=<file>: each ReadFile logs one TSV line "seconds since boot\tguest path\toffset\tlength\tguest buffer address" (which bytes boot read, for offline reverse lookup against the manifest)
static FILE *g_fslog; static char *g_fdpath[4096]; static pthread_mutex_t g_fslog_lock = PTHREAD_MUTEX_INITIALIZER;
/* r243 (04-5): el fprintf por lectura no se comprobaba: con el
 * disco lleno el diagnostico quedaba truncado en silencio y cada
 * ReadFile seguia pagando una escritura line-buffered fallida bajo
 * el lock, en el hilo guest. Al primer fallo se cierra y se apaga
 * (los sitios rechequean g_fslog bajo el lock). Llamante con
 * g_fslog_lock tomado; rc es el retorno del fprintf. */
static void fslog_check(int rc) {
    if (rc >= 0 || !g_fslog) return;
    static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] DM_FSLOG: write failed (errno %d); the fs log stops here", errno);
    fclose(g_fslog); g_fslog = NULL;
}
// DM_FSLOG names files of an image mount (a .nup package, a RomFS image) too: their handles carry (image slot, gen, entry), not an fd, so the path
// each entry was opened by is kept per image slot while the log is on (it printed "?" for every read of a .nup game: a replay could not tell the files apart)
static char **g_imgpath[MAX_IMG_SLOTS];
/* r256 (04-4): la cache de rutas del diagnostico no tenia cuota
 * agregada: el array de punteros por slot es img->n entradas
 * (una imagen con millones de entradas = decenas de MiB de
 * punteros al primer open) y cada ruta abierta un strdup, entre
 * hasta MAX_IMG_SLOTS slots, retenido hasta desmontar. Es solo
 * diagnostico: pasado el presupuesto agregado no se cachea mas
 * y el log imprime "?", como antes de existir la cache. */
enum { FSLOG_IMG_BYTES_MAX = 16 << 20 };
static size_t g_imgpath_bytes, g_imgpath_slot_bytes[MAX_IMG_SLOTS];
static void fslog_img_open(int si, int64_t k, const char *path) {
    if (!g_fslog || si < 0 || si >= MAX_IMG_SLOTS || k < 0 || !g_imgs[si].img || (uint64_t)k >= g_imgs[si].img->n) return;
    pthread_mutex_lock(&g_fslog_lock);
    if (!g_imgpath[si]) {
        size_t arr = (size_t)g_imgs[si].img->n * sizeof(char *);
        if (g_imgs[si].img->n <= FSLOG_IMG_BYTES_MAX / sizeof(char *) && arr <= FSLOG_IMG_BYTES_MAX - g_imgpath_bytes) {
            g_imgpath[si] = calloc(g_imgs[si].img->n, sizeof(char *));
            if (g_imgpath[si]) { g_imgpath_bytes += arr; g_imgpath_slot_bytes[si] += arr; }
        }
    }
    if (g_imgpath[si] && !g_imgpath[si][k]) {
        size_t len = strlen(path) + 1;
        if (len <= FSLOG_IMG_BYTES_MAX - g_imgpath_bytes) {
            g_imgpath[si][k] = strdup(path);
            if (g_imgpath[si][k]) { g_imgpath_bytes += len; g_imgpath_slot_bytes[si] += len; }
        }
    }
    pthread_mutex_unlock(&g_fslog_lock);
}
/* r150 (04-7): la ruta se imprimia cruda en el TSV: un tab/CR/LF
 * en el nombre forjaba columnas o lineas del diagnostico. */
static const char *fslog_clean(const char *path) {   // under g_fslog_lock
    static __thread char clean[1024];
    size_t i = 0; for (const char *q = path ? path : "?"; *q && i + 1 < sizeof clean; q++)
        clean[i++] = (unsigned char)*q < 0x20 || (unsigned char)*q == 0x7f ? '?' : *q;
    clean[i] = 0; return clean;
}
static const char *fslog_img_path(uint64_t h) {   // under g_fslog_lock
    int si = IMG_M(h); uint64_t k = IMG_K(h);
    return si >= 0 && si < MAX_IMG_SLOTS && g_imgpath[si] && g_imgs[si].img && k < g_imgs[si].img->n && g_imgpath[si][k] ? g_imgpath[si][k] : "?";
}
static char **fslog_img_detach(int si) {
    if (si < 0 || si >= MAX_IMG_SLOTS) return NULL;
    pthread_mutex_lock(&g_fslog_lock);
    char **p = g_imgpath[si];
    g_imgpath[si] = NULL;
    g_imgpath_bytes -= g_imgpath_slot_bytes[si]; g_imgpath_slot_bytes[si] = 0;   /* r256 (04-4) */
    pthread_mutex_unlock(&g_fslog_lock);
    return p;
}
static void fslog_img_free_detached(char **p, uint64_t n) {
    if (!p) return;
    for (uint64_t j = 0; j < n; j++) free(p[j]);
    free(p);
}
static int img_slot_alloc(romfs_img *m) {
    img_locks_ensure();
    for (int si = 0; si < MAX_IMG_SLOTS; si++) {
        pthread_mutex_lock(&g_img_lock[si]);
        /* r222 (04-3): la gen de 16 bits del handle de imagen
         * envolvia tras 65535 mounts en el mismo slot y un handle
         * viejo volvia a nombrar la imagen nueva (lectura/cierre
         * ajenos). Slot retirado al llegar a la gen maxima, como la
         * camara r116; quedan los demas slots. */
        if (!g_imgs[si].in_use && g_imgs[si].gen < 0xffff) {
            g_imgs[si].in_use = 1;
            g_imgs[si].closing = 0;
            g_imgs[si].img = m;
            atomic_store(&g_imgs[si].refs, 0);
            g_imgs[si].gen++;
            pthread_mutex_unlock(&g_img_lock[si]);
            return si;
        }
        pthread_mutex_unlock(&g_img_lock[si]);
    }
    return -1;
}
static void img_slot_detach(int si) {   // called on Unmount: closes img immediately if refs == 0, else marks closing for the last img_put_ref
    if (si < 0 || si >= MAX_IMG_SLOTS) return;
    img_locks_ensure();
    pthread_mutex_lock(&g_img_lock[si]);
    romfs_img *to_close = NULL; char **imgpath = NULL;
    if (atomic_load(&g_imgs[si].refs) == 0 && g_imgs[si].img) {
        to_close = g_imgs[si].img;
        g_imgs[si].img = NULL;
        g_imgs[si].closing = 0;
        g_imgs[si].in_use = 0;
        imgpath = fslog_img_detach(si);
    } else if (g_imgs[si].img) {
        g_imgs[si].closing = 1;
    }
    pthread_mutex_unlock(&g_img_lock[si]);
    if (to_close) { fslog_img_free_detached(imgpath, to_close->n); romfs_image_close(to_close); }
}
static void img_put_ref(int si) {
    if (si < 0 || si >= MAX_IMG_SLOTS) return;
    img_locks_ensure();
    pthread_mutex_lock(&g_img_lock[si]);
    romfs_img *to_close = NULL; char **imgpath = NULL;
    int r = atomic_load(&g_imgs[si].refs);
    if (r > 0) { r--; atomic_store(&g_imgs[si].refs, r); }
    if (r == 0 && g_imgs[si].closing && g_imgs[si].img) {
        to_close = g_imgs[si].img;
        g_imgs[si].img = NULL;
        g_imgs[si].closing = 0;
        g_imgs[si].in_use = 0;
        imgpath = fslog_img_detach(si);
    }
    pthread_mutex_unlock(&g_img_lock[si]);
    if (to_close) { fslog_img_free_detached(imgpath, to_close->n); romfs_image_close(to_close); }
}
/* r111: el handle de imagen codifica (slot, generacion, entrada) y
 * nada invalidaba ese handle concreto al cerrarlo: un segundo
 * CloseFile del mismo handle, con el slot vivo y la misma
 * generacion (otra apertura del mismo mount, o el mount abierto),
 * volvia a pasar img_get_handle_ref y descontaba otra ref de
 * apertura que ya no existia (y otro nup_z_put en ZSTD): refs a
 * cero antes de tiempo y, con el slot closing, la imagen cerrada
 * con handles vivos. Un handle forjado con la generacion vigente
 * robaba igual una ref. Registro de aperturas por handle completo
 * (varias aperturas del mismo archivo cuentan), como el de
 * directorios de r98; CloseFile solo descuenta si reclama una.
 * Leer tras cerrar sigue tolerado como hasta ahora. */
/* r148 (04-5): registro lineal sin tope: abrir k archivos de
 * imagen distintos y cerrarlos era O(k^2) bajo g_img_open_mu.
 * Hash abierto por handle completo (n: 0 hueco, -1 tumba, >0
 * aperturas); OOM al crecer = 0, como el realloc de antes. */
static struct { uint64_t h; int n; } *g_img_open;
static size_t g_img_open_n, g_img_open_cap, g_img_open_tomb;
static pthread_mutex_t g_img_open_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t img_open_hash(uint64_t h) {   // splitmix64
    h += 0x9e3779b97f4a7c15ull; h = (h ^ (h >> 30)) * 0xbf58476d1ce4e5b9ull;
    h = (h ^ (h >> 27)) * 0x94d049bb133111ebull; return h ^ (h >> 31);
}
static int img_open_grow(void) {   // caller holds g_img_open_mu
    size_t ncap = !g_img_open_cap ? 64 : (g_img_open_n + 1) * 20 < g_img_open_cap * 7 ? g_img_open_cap : g_img_open_cap * 2;   /* r266 (04-1): tumbas sin vivos no duplican la capacidad */
    void *nd = calloc(ncap, sizeof *g_img_open);
    if (!nd) return 0;
    __typeof__(g_img_open) old = g_img_open; size_t ocap = g_img_open_cap;
    g_img_open = nd; g_img_open_cap = ncap; g_img_open_tomb = 0;
    for (size_t i = 0; i < ocap; i++) if (old[i].n > 0) {
        size_t at = img_open_hash(old[i].h) & (ncap - 1);
        while (g_img_open[at].n) at = (at + 1) & (ncap - 1);
        g_img_open[at] = old[i];
    }
    free(old);
    return 1;
}
static int img_open_register(uint64_t h) {
    pthread_mutex_lock(&g_img_open_mu);
    if ((g_img_open_n + g_img_open_tomb + 1) * 10 >= g_img_open_cap * 7 && !img_open_grow()) {
        pthread_mutex_unlock(&g_img_open_mu); return 0;
    }
    size_t mask = g_img_open_cap - 1, at = img_open_hash(h) & mask, tomb = (size_t)-1;
    while (g_img_open[at].n) {
        if (g_img_open[at].n > 0 && g_img_open[at].h == h) { g_img_open[at].n++; pthread_mutex_unlock(&g_img_open_mu); return 1; }
        if (g_img_open[at].n < 0 && tomb == (size_t)-1) tomb = at;
        at = (at + 1) & mask;
    }
    if (tomb != (size_t)-1) { at = tomb; g_img_open_tomb--; }
    g_img_open[at] = (__typeof__(*g_img_open)){h, 1}; g_img_open_n++;
    pthread_mutex_unlock(&g_img_open_mu);
    return 1;
}
static int img_open_claim(uint64_t h) {
    pthread_mutex_lock(&g_img_open_mu);
    if (g_img_open_cap) {
        size_t mask = g_img_open_cap - 1, at = img_open_hash(h) & mask;
        while (g_img_open[at].n) {
            if (g_img_open[at].n > 0 && g_img_open[at].h == h) {
                if (--g_img_open[at].n == 0) { g_img_open[at].n = -1; g_img_open_n--; g_img_open_tomb++; }
                pthread_mutex_unlock(&g_img_open_mu);
                return 1;
            }
            at = (at + 1) & mask;
        }
    }
    pthread_mutex_unlock(&g_img_open_mu);
    return 0;
}
static int img_get_handle_ref(uint64_t h, int *si_out, uint32_t *k_out) {
    int si = IMG_M(h); uint16_t gen = IMG_G(h); uint32_t k = IMG_K(h);
    if (si < 0 || si >= MAX_IMG_SLOTS) return 0;
    img_locks_ensure();
    pthread_mutex_lock(&g_img_lock[si]);
    romfs_img *m = g_imgs[si].img;
    if (!m || !g_imgs[si].in_use || g_imgs[si].gen != gen || k >= m->n) {
        pthread_mutex_unlock(&g_img_lock[si]);
        return 0;
    }
    atomic_fetch_add(&g_imgs[si].refs, 1);
    pthread_mutex_unlock(&g_img_lock[si]);
    *si_out = si; *k_out = k;
    return 1;
}

/* r145 (04-5): DM_FSLOG de env.txt sin recorte abria otra ruta (o
 * ninguna) y el fallo era die() ecoando la ruta cruda; un symlink
 * plantado se truncaba al abrir con fopen("w"). Diagnostico: sin
 * poder abrirlo se sigue sin log, con recorte y O_NOFOLLOW. */
static void fslog_init(void) {
    static _Atomic int done;
    if (atomic_exchange_explicit(&done, 1, memory_order_acq_rel)) return;
    const char *e = getenv("DM_FSLOG");
    if (e && strnlen(e, 1281) > 1280) { LOG("[RED] DM_FSLOG: path too long; no fs log"); return; }   /* r201 (04-5): recorte/strlen escaneaban un env enorme entero por una ruta <1024 */
    if (!e) return;
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    if (!n) return;   // solo-espacios = no puesto
    char path[1024];
    if (n >= sizeof path) { LOG("[RED] DM_FSLOG: path too long; no fs log"); return; }
    memcpy(path, e, n); path[n] = 0;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r174 (04-3): un FIFO como DM_FSLOG colgaba la primera llamada fs sin lector */
    if (fd < 0 || !(g_fslog = fdopen(fd, "w"))) {
        if (fd >= 0) close(fd);
        LOG("[RED] DM_FSLOG: cannot open it for writing (errno %d); no fs log", errno);
        return;
    }
    setvbuf(g_fslog, NULL, _IOLBF, 0);   // line-buffered: runs end at the time-limit alarm or a crash, which never flush stdio
}

static const char *envdir(const char *var, const char *rel, char *buf, size_t n) {
    const char *v = getenv(var);
    if (v && strnlen(v, 4353) > 4352) v = NULL;   /* r201 (04-5): idem en envdir, llamado por montaje; pasado eso, el defecto como no puesto */
    /* r172 (04-6): el valor se devolvia crudo: espacios/CRLF de
     * env.txt montaban otra carpeta y solo-espacios no caia al
     * defecto (como DM_FSLOG en r145). Recortado a buf si cabe;
     * si no cabe se devuelve el inicio recortado, sin truncar una
     * ruta larga que antes funcionaba. */
    if (v) {
        while (*v == ' ' || *v == '\t' || *v == '\r' || *v == '\n') v++;
        size_t vn = strlen(v);
        while (vn && (v[vn - 1] == ' ' || v[vn - 1] == '\t' || v[vn - 1] == '\r' || v[vn - 1] == '\n')) vn--;
        if (vn) {
            if (vn < n) { memcpy(buf, v, vn); buf[vn] = 0; return buf; }
            return v;
        }
    }
    const char *root = getenv("DM_ROOT") ?: getenv("HOME") ?: ".";   /* r121 (04-5): sin DM_ROOT ni HOME salia "(null)/dm-work/..." */
    if (snprintf(buf, n, "%s%s/%s", root, getenv("DM_ROOT") ? "" : "/dm-work", rel) >= (int)n) {
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] %s: the default directory does not fit; the truncated path is used", var);   /* r172 (04-6) */
    }
    return buf;
}

// Steps that end in a failed write: test injection DM_TEST_FS_FAILAT=<point>[:<count>][,...] -- in a save transaction, mountclone (clone the work directory at mount),
// reclone (reclone after a refused commit), guestname (write the guest name after a rename), renameback (rename rollback) fail with ENOSPC for the first <count> times (default 1),
// to check "no exit, committed version unchanged, next commit works" (tests/t_fs.c 6). Without the variable it costs one getenv
static int dm_fs_test_fail(const char *pt) {
    /* r121 (04-5): spec/cnt planos entre hilos que fallan a la vez,
     * spec de 256+ truncada en silencio y count con atoi. */
    static char spec[256]; static int cnt[8]; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    const char *e = getenv("DM_TEST_FS_FAILAT"); if (!e || !e[0]) return 0;
    if (strlen(e) >= sizeof spec) { static _Atomic int red; if (!atomic_exchange(&red, 1)) LOG("[RED] DM_TEST_FS_FAILAT: %zu bytes do not fit; injection off", strlen(e)); return 0; }
    pthread_mutex_lock(&mu);
    if (strcmp(spec, e)) { strlcpy(spec, e, sizeof spec); memset(cnt, 0, sizeof cnt); }   // a new set of injections starts counting from zero
    size_t L = strlen(pt); int k = 0, hit = 0;
    for (const char *q = spec; *q && k < 8 && !hit; k++) { const char *end = strchr(q, ','); size_t n = end ? (size_t)(end - q) : strlen(q);
        if (n >= L && !strncmp(q, pt, L) && (n == L || q[L] == ':')) {
            long lim = 1; int ok = 1;
            if (n > L) { char num[32]; size_t ln = n - L - 1; if (!ln || ln >= sizeof num) ok = 0;
                         else { memcpy(num, q + L + 1, ln); num[ln] = 0; ok = fs_env_num(num, 1000000, &lim) && lim >= 1; } }
            if (ok && cnt[k] < lim) { cnt[k]++; hit = cnt[k]; }
            break;
        }
        q = end ? end + 1 : q + n; }
    pthread_mutex_unlock(&mu);
    if (hit) { errno = ENOSPC; LOG("DM_TEST_FS_FAILAT: %s fails with ENOSPC (#%d)", pt, hit); return 1; }
    return 0;
}
static int in_txn_dir(const char *hp) { return save_txn_from_path(hp); }
static int rm_tree(const char *p), rm_guest_tree(const char *hp);
// Reads and checks a RomFS image's header and index; NULL (and a red line) when it is not a complete image. A NUP container package
// ("<file>.nup[:<selector>]", nup_image.h, peanuts-docs/development/android/NUP.md) opens as an image too
static romfs_img *img_open(const char *path) {
    // a dump spec (peanuts_nsp.h) opens as an image too. The dumps must be the running game's: its application ID and its main module's build ID
    // are checked there. Whatever cannot be read this way is one red line here and no mount (the callers fail as for a .nup that does not open)
    if (pn_nsp_is_spec(path)) {
        uint64_t pid = dm_program_id();   /* r152 (04-5): el mismo id exacto que SVC */
        char why[400] = ""; romfs_img *m = pn_nsp_open(path, pid, dm_main_build(), why, sizeof why);
        if (m) LOG("fs dumps %s: %llu entries, read where they are (%s)", path, (unsigned long long)m->n, pn_nsp_describe(m));
        else LOG("[RED] fs dumps %s: %s (errno=%d)", path, why, errno);
        return m;
    }

    if (nup_is_spec(path)) {
        char why[256] = ""; romfs_img *m = nup_image_open(path, why, sizeof why);
#ifdef DM_NSP_DIRECT
        // DM_AOC_DIR's <index>.nsp (aoc_dir) is upstream's plaintext NSP first (nsp_toc.h); one that is not is the add-on's own dump (NSP or XCI), read
        // where it is through the dumps' reader (peanuts_nsp.h "nsp:<file>|aoc/<index>"; <file> may be fd:<n>/<name>, the launcher's descriptor)
        if (!m) { const char *c = strstr(path, ".nsp:aoc/"); char alt[1100];
            if (c && !strstr(c + 1, ".nsp:") && snprintf(alt, sizeof alt, "nsp:%.*s|%s", (int)(c + 4 - path), path, c + 5) < (int)sizeof alt) {
                LOG("fs NUP %s: upstream's reader of plaintext NSPs did not take it (%s); read as the add-on's own dump instead", path, why);
                return img_open(alt); } }

#endif
        if (m) LOG("fs NUP %s: %llu entries, %llu compressed files (decompressed when opened, cache %llu MiB)", path, (unsigned long long)m->n,
                   (unsigned long long)((nup_aux *)m->aux)->nz, (unsigned long long)(((nup_aux *)m->aux)->budget >> 20));
        else LOG("[RED] fs NUP %s: %s (errno=%d)", path, why, errno);
        return m;
    }
    romfs_img *m = romfs_image_open(path);
    if (m) LOG("fs RomFS image %s: %llu entries", path, (unsigned long long)m->n);
    else LOG("[RED] fs RomFS image %s is not a complete image (copied in part? errno=%d)", path, errno);
    if (m && m->damaged) LOG("[RED] fs RomFS image %s: damaged files %llu: the image marks them as failing a hash check when it was made; a crash or a wrong picture may come from their bytes", path, (unsigned long long)m->damaged);
    return m;
}
// The entry a path names in an image: each component is a binary search of its directory's children, which the packer sorted by name (bytes, a shorter prefix first)
static int64_t img_find(const romfs_img *m, const char *rest) {
    uint64_t k = 0;
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t len = end - rest;
        if (!(len == 1 && rest[0] == '.')) {
            if (m->e[k].type) { errno = ENOTDIR; return -1; }
            uint64_t lo = m->e[k].a, hi = lo + m->e[k].b; int found = 0;
            while (lo < hi) {
                uint64_t mid = lo + (hi - lo) / 2; const img_ent *x = &m->e[mid];
                int c = memcmp(m->names + x->name, rest, x->nlen < len ? x->nlen : len);
                if (!c) c = (x->nlen > len) - (x->nlen < len);
                if (!c) { k = mid; found = 1; break; }
                if (c < 0) lo = mid + 1; else hi = mid;
            }
            if (!found) { errno = ENOENT; return -1; }
        }
        rest = end;
    }
    return (int64_t)k;
}
// Horizon's file system accessor turns each backslash in a path into a slash before it normalizes the path (FileSystemAccessor::SetUpPath, InitializeWithReplaceBackslash),
// on every mount but the PC host's: Metroid Prime 4 (SDK 19) names its RomFS files rom:\StartupUI.pak. Each guest path resolver takes p through here first: p itself, or
// its copy in buf with slashes (a path too long for buf is left as it is, and is not found)
static const char *fwd_slashes(const char *p, char *buf, size_t n) {
    if (!p || !strchr(p, '\\') || strlen(p) >= n) return p;
    size_t i = 0; for (; p[i]; i++) buf[i] = p[i] == '\\' ? '/' : p[i];
    buf[i] = 0; return buf;
}
static int norm_rest(const char *rest, char *out, size_t n);
static int rom_overlay_path(const mount_t *m, const char *rest, char *out, size_t n);
// A path on an image mount: returns 1 with the mount in *mi and the entry in *k (-1 with errno set when there is none); 0 for a path on any other mount, or one an overlay folder (DM_ROMFS_OVERLAY) has, which then opens as a host file
// img_path_ref acquires an image slot reference and returns (si, gen) so callers can use g_imgs[si].img safely after releasing PATH_LOCK()
static int img_path_ex(const char *p, int *mi, int64_t *k, int hold_ref, int *si_out, uint16_t *gen_out) {
    PATH_LOCK(); char fwd[1024]; p = fwd_slashes(p, fwd, sizeof fwd); const char *c = p ? strchr(p, ':') : NULL; if (!c || c == p) return 0;   // no mount name: an entry an Unmount freed has the empty name
    size_t ln = c - p;
    for (int i = 0; i < g_nmnt; i++) {
        if (strlen(g_mnt[i].name) != ln || strncmp(g_mnt[i].name, p, ln)) continue;
        if (!g_mnt[i].img) return 0;
        char normed[1024]; const char *rest = c + 1; *mi = i;
        if (strstr(rest, "/.")) { if (!norm_rest(rest, normed, sizeof normed)) { *k = -1; return 1; } rest = normed; }
        char ov[1024]; if (g_mnt[i].overlay[0] && rom_overlay_path(&g_mnt[i], rest, ov, sizeof ov)) return 0;
        *k = img_find(g_mnt[i].img, rest);
        if (hold_ref && *k >= 0) {
            int si = g_mnt[i].img_slot;
            img_locks_ensure();
            pthread_mutex_lock(&g_img_lock[si]);
            atomic_fetch_add(&g_imgs[si].refs, 1);
            if (si_out) *si_out = si;
            if (gen_out) *gen_out = g_imgs[si].gen;
            pthread_mutex_unlock(&g_img_lock[si]);
        }
        return 1;
    }
    return 0;
}
static int img_path(const char *p, int *mi, int64_t *k) { return img_path_ex(p, mi, k, 0, NULL, NULL); }
static int img_path_ref(const char *p, int *mi, int64_t *k, int *si, uint16_t *gen) { return img_path_ex(p, mi, k, 1, si, gen); }

// the commit folder is mid-update while a failed commit's journal (.pend1 / .pend2) is pending: recover it, then say whether a marker remains (a clone of it would be a mix)
static int save_journal_pending(const char *dir) {
    plat_swap_recover(dir);
    char pm[1200]; snprintf(pm, sizeof pm, "%s.pend1", dir); if (!access(pm, F_OK) || (errno != ENOENT && errno != ENOTDIR)) return 1;
    snprintf(pm, sizeof pm, "%s.pend2", dir); return !access(pm, F_OK) || (errno != ENOENT && errno != ENOTDIR);
}
// soft: game files that cannot be opened answer "target not found" with a [RED] line instead of stopping the host (add-on content: the game runs without that DLC)
// the RomFS overlay is attached inside the RomFS mount
// rom: the game's own RomFS (nn::fs::MountRom, under whatever name the game gives it: "rom", Trinity's "data", ...): the mods' folders (DM_ROMFS_OVERLAY) attach to it
// rom 2 is the SD card (h_fs_MountSdCard): the mods' SD card folders (DM_SDCARD_OVERLAY) attach to it the same way
static Result mount_rom_ex(const char *name, const char *dir, int ro, int txn, int soft, int rom, int scratch) {
    if (!name || !*name) return RES_INVALID_MOUNT_NAME;   // an empty name would match an entry an Unmount freed
    pthread_once(&g_txn_lock_once, txn_locks_init);
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    for (int i = 0; i < g_nmnt; i++)
        if (!strcmp(g_mnt[i].name, name)) {
            if (scratch) { pthread_mutex_unlock(&g_lock); return RES_MOUNT_NAME_EXISTS; }
            // duplicate non-save mounts of the same dir increment mount_refs so a single Unmount keeps them mounted; a different dir returns 0x7802 (MountNameAlreadyExists)
            if (!g_mnt[i].save) {
                /* r218 (04-8): el duplicado del mismo dir se aceptaba
                 * aunque el ro difiriera: montar escribible sobre un
                 * nombre ro devolvia exito y las escrituras seguian
                 * fallando (y al reves, un mount ro dejaba el nombre
                 * escribible). Solo el mismo mount repetido suma
                 * refs; con otro ro es nombre existente, como otro dir. */
                if (!txn && !strcmp(g_mnt[i].dir, dir) && !!g_mnt[i].ro == !!ro) { if (g_mnt[i].mount_refs < 0x3fffffff) g_mnt[i].mount_refs++; else FS_LOG("[RED] fs mount %s: mount_refs saturated, not counting further duplicate mounts", name); pthread_mutex_unlock(&g_lock); return RES_OK; }   /* r183 (04-9): int sin cota, desbordamiento con signo (UB) tras 2^31 mounts duplicados */
                LOG("[RED] fs mount %s: already mounted at %s%s, not %s%s (returning 0x7802)", name, g_mnt[i].dir, g_mnt[i].ro ? " read-only" : "", dir, ro ? " read-only" : "");   /* r218 (04-8) */
                pthread_mutex_unlock(&g_lock); return RES_MOUNT_NAME_EXISTS;
            }

            // A save whose name the game holds (mounted, no Unmount since): on Horizon a second mount of the name fails with 0x7802 until the Unmount. DOOM Eternal's save jobs
            // rely on it: each mounts "savedir", retries every 100 ms while the mount fails, and serializes into one buffer they share; answered with success, an autosave
            // and a profile save ran at once and one file was written with the other's bytes
            if (txn && g_mnt[i].held) { pthread_mutex_unlock(&g_lock); return RES_MOUNT_NAME_EXISTS; }
            // A save mounted under a name that keeps another user's save (one user: Unmount leaves the entry): the name keeps the save it has, which the game then reads
            // as the other user's
            if (txn && g_mnt[i].save && g_mnt[i].commit[0] && strcmp(g_mnt[i].commit, dir)) LOG("[RED] fs mount %s: the name still holds the save %s, not %s (no Unmount before it)", name, g_mnt[i].commit, dir);
            if (txn) g_mnt[i].held = 1;
            pthread_mutex_unlock(&g_lock); return RES_OK;
        }
    // take an entry an Unmount freed, unless a mounted entry still shares its transaction (txn_root) or save fds are still open on it:
    // a game that mounts and unmounts its save or add-on content again and again then reuses entries instead of filling the table
    int s = g_nmnt;
    /* r147 (04-4): por cada entrada libre se escaneaban los 65536
     * tokens de fd: montar con la tabla llena de entradas liberadas
     * era 512 x 65536 cargas atomicas bajo g_lock, repetible por el
     * guest montando/desmontando. Los tokens en uso se recogen una
     * sola vez por llamada. */
    uint8_t tok_used[MAX_MOUNT] = {0};
    for (int f = 0; f < g_nmnt; f++)
        if (!g_mnt[f].name[0] && g_mnt[f].txn_root == f) {
            for (int fk = 0; fk < 65536; fk++) { uint16_t tok = atomic_load(&g_ftxn[fk]); if (tok && tok <= MAX_MOUNT) tok_used[tok - 1] = 1; }
            break;
        }
    for (int f = 0; f < g_nmnt && s == g_nmnt; f++) {
        if (g_mnt[f].name[0]) continue;
        int used = tok_used[f];
        for (int j = 0; j < g_nmnt && !used; j++) used = g_mnt[j].name[0] && g_mnt[j].txn_root == f;
        if (!used) s = f;
    }

    /* r54: saturación cara al guest = error, no die (r20): montar
     * 512 nombres distintos mataba el host en el siguiente. */
    if (s == g_nmnt && g_nmnt >= MAX_MOUNT) { pthread_mutex_unlock(&g_lock); LOG("[RED] fs mount %s: mount table full (%d)", name, MAX_MOUNT); return RES_FAIL; }
    strlcpy(g_mnt[s].name, name, sizeof g_mnt[0].name);
    g_mnt[s].ro = ro; g_mnt[s].overlay[0] = 0; g_mnt[s].commit[0] = 0;
    g_mnt[s].txn_root = -1; g_mnt[s].save = txn; g_mnt[s].scratch = scratch; g_mnt[s].held = txn;
    g_mnt[s].img_slot = -1; g_mnt[s].mount_refs = txn ? 0 : 1;   // non-save mount refcount and detached image slot
    atomic_store(&g_mnt[s].poison, 0);
    atomic_store(&g_mnt[s].first_write_ns, 0);
    const char *ovl = getenv(rom == 2 ? "DM_SDCARD_OVERLAY" : "DM_ROMFS_OVERLAY");   // rom 2, the SD card, takes the mods' SD card folders
    /* r153 (04-8): la ruta overlay no se recortaba: espacios/CRLF de
     * env.txt montaban otra carpeta (mods invisibles en silencio). */
    if (ovl) { while (*ovl == ' ' || *ovl == '\t' || *ovl == '\r' || *ovl == '\n') ovl++; }
    size_t ovn = ovl ? strlen(ovl) : 0;
    while (ovn && (ovl[ovn - 1] == ' ' || ovl[ovn - 1] == '\t' || ovl[ovn - 1] == '\r' || ovl[ovn - 1] == '\n')) ovn--;
    if ((rom || !strcmp(name, "rom")) && ovn && ovn < sizeof g_mnt[0].overlay)
        snprintf(g_mnt[s].overlay, sizeof g_mnt[0].overlay, "%.*s", (int)ovn, ovl);
    /* r172 (04-7): un overlay que no cabia se descartaba en
     * silencio y los mods quedaban invisibles sin linea roja. */
    else if ((rom || !strcmp(name, "rom")) && ovn >= sizeof g_mnt[0].overlay) {
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] fs mount %s: the overlay path is too long; mods are not mounted", name);
    }
    // The transaction directory cannot be set up (leftovers cannot be cleared / clone failed, which really happens on a full disk): do not exit; mount the committed directory read-only -- saves still read, every write fails, commits are no-ops, the committed version is untouched, and the front end is told
    // (each of these three failures used to call die: with the phone's storage full the game exited as soon as it mounted its saves)
    int txn_err = 0, k = 0;
    while (txn && k < g_nmnt && (strcmp(g_mnt[k].commit, dir) || !g_mnt[k].name[0])) k++;   // (an unmounted entry's transaction is not taken up again: a new mount starts from the committed save)
    if (txn && k < g_nmnt) {   // a second name for a save already mounted (account and device save data are one host save): it shares that transaction, whose pending writes a new clone would drop
        strlcpy(g_mnt[s].commit, g_mnt[k].commit, sizeof g_mnt[0].commit); strlcpy(g_mnt[s].dir, g_mnt[k].dir, sizeof g_mnt[0].dir);
        g_mnt[s].txn_root = g_mnt[k].txn_root;
    } else if (txn) {
        char work[1100], neu[1100]; snprintf(work, sizeof work, "%s.work", dir); snprintf(neu, sizeof neu, "%s.new", dir);
        // a commit killed inside the file-level swap (plat_rename_swap on Android: the save folder is updated in place) is finished. A journal that recovery could not finish
        // (a full disk, an I/O error) still needs its .new: keep it, and the save, for the next mount
        int pend = save_journal_pending(dir);
        {   // a stopped reclone's journal on the work directory goes with it: the work directory is made again below
            char wj[1200]; snprintf(wj, sizeof wj, "%s.pend1", work); unlink(wj); snprintf(wj, sizeof wj, "%s.pend2", work); unlink(wj);
            snprintf(wj, sizeof wj, "%s.re", work); if (!access(wj, F_OK)) rm_tree(wj);
        }
        mkdir(dir, 0755);
        const char *why = NULL;
        int fresh = !pend && !access(work, F_OK) && !plat_update_tree(dir, work);   // !pend
        if (pend) { errno = EIO; why = "an earlier commit's journal (.pend1 / .pend2) could not be finished; it and its .new are kept and the next mount finishes it"; }
        else if (fresh) { if (!access(neu, F_OK) && rm_tree(neu)) why = "cannot clear the .new left over from last time"; }
        else if (!access(work, F_OK) && rm_tree(work)) why = "cannot clear the work directory left over from last time";
        else if (!access(neu, F_OK) && rm_tree(neu)) why = "cannot clear the .new left over from last time";
        else if (dm_fs_test_fail("mountclone") || plat_clone_tree(dir, work))   // ENOTSUP: HFS+ and exFAT can neither clone nor swap directories (RENAME_SWAP), so no transaction can work on them
            why = errno == ENOTSUP ? "the save folder's filesystem cannot clone directories (save transactions need APFS: set DM_SAVE to a folder on an APFS volume)" : "cloning the work directory failed";
        if (why) { txn_err = errno ? errno : EIO; g_mnt[s].ro = 1; strlcpy(g_mnt[s].dir, dir, sizeof g_mnt[0].dir);
            LOG("[RED] save transaction: %s (%s, errno=%d) -- mounting the committed directory %s read-only instead: saves cannot be written this session, the committed version is unchanged", why, work, txn_err, dir); }
        else {
            strlcpy(g_mnt[s].commit, dir, sizeof g_mnt[0].commit);
            g_mnt[s].txn_root = s;
            g_mnt[s].journal_reported = 0;   // a mount slot can be reused
            atomic_store(&g_mnt[s].poison, 0);
            atomic_store(&g_mnt[s].first_write_ns, 0);
            strlcpy(g_mnt[s].dir, work, sizeof g_mnt[0].dir); }
    } else strlcpy(g_mnt[s].dir, dir, sizeof g_mnt[0].dir);
    g_mnt[s].img = NULL;
    struct stat ist;
    if (ro && !txn) {   // game files: a RomFS folder, or a RomFS image file in its place
        // A path that is neither is a stale or mistyped one (an old run command still naming the RomFS folder a rebuild replaced with RomFS.img): stop here, not at the game's
        // first failed read (Echoes of Wisdom crashed 0.3 s after nnMain, GitHub issue #615). Add-on content and system data check their own paths before they mount
        const char *bad = NULL;
        if (nup_is_spec(dir) || pn_nsp_is_spec(dir)) { if (!(g_mnt[s].img = img_open(dir))) bad = "cannot be used as a NUP package or as dumps (the log line above says why)"; }   // or a dump spec (peanuts_nsp.h)
        else if (stat(dir, &ist) || !(S_ISDIR(ist.st_mode) || S_ISREG(ist.st_mode))) bad = "are missing: neither a folder nor a RomFS image";
        else if (S_ISREG(ist.st_mode) && !(g_mnt[s].img = img_open(dir))) bad = "are not a complete RomFS image";
        if (bad && soft) {
            // clear tentative slot fields so a failed soft mount does not leak the slot
            g_mnt[s].name[0] = 0; g_mnt[s].mount_refs = 0; g_mnt[s].overlay[0] = 0;

            pthread_mutex_unlock(&g_lock);
            LOG("[RED] fs mount %s: the files %s %s: answered \"target not found\"", name, dir, bad);
            return RES_TARGET_NOT_FOUND;
        }
        if (bad) die("the game files %s (%s:) %s%s", dir, name, bad, strstr(bad, "missing") ? " (the rom mount is DM_ROMFS, or $DM_ROOT/romfs when DM_ROMFS is unset)" : "");
        // attach opened image to a detached image slot (g_imgs[])
        if (g_mnt[s].img) {
            int si = img_slot_alloc(g_mnt[s].img);
            if (si < 0) {
                romfs_image_close(g_mnt[s].img); g_mnt[s].img = NULL;
                g_mnt[s].name[0] = 0; g_mnt[s].mount_refs = 0; g_mnt[s].overlay[0] = 0;
                pthread_mutex_unlock(&g_lock);
                if (soft) return RES_TARGET_NOT_FOUND;
                /* r147 (04-3): los slots de imagen quedan detached
                 * con archivos abiertos tras Unmount; ciclos
                 * mount/open/unmount guest llenaban los 1024 y el
                 * siguiente mount no-soft mataba el host. Como la
                 * tabla de mounts llena (r54): error al guest. */
                LOG("[RED] fs mount %s: image table full (%d)", name, MAX_IMG_SLOTS);
                return RES_FAIL;
            }
            g_mnt[s].img_slot = si;
        }

    }
    int reused = s < g_nmnt; if (!reused) g_nmnt++;
    char shown[sizeof g_mnt[0].dir]; strlcpy(shown, txn ? g_mnt[s].dir : dir, sizeof shown); int ov = g_mnt[s].overlay[0] != 0;   // read under the lock: an Unmount and a later mount may take the entry again
    pthread_mutex_unlock(&g_lock);
    if (txn_err) front_save_failed(txn_err);
    if (!ro && !txn) mkdir(dir, 0755);
    LOG("fs mount %s: → %s%s%s%s", name, shown, ro || txn_err ? " (read-only)" : txn ? " (transactional save: work directory, swapped in atomically on Commit)" : "", ov ? " (overlay first)" : "", reused ? " (an unmounted entry taken again)" : "");
    return RES_OK;
}
// the RomFS overlay is attached inside the RomFS mount
static Result mount_ex(const char *name, const char *dir, int ro, int txn, int soft) { return mount_rom_ex(name, dir, ro, txn, soft, 0, 0); }
static Result mount(const char *name, const char *dir, int ro) { return mount_ex(name, dir, ro, 0, 0); }

// APFS is case-insensitive by default, Horizon paths are case-sensitive: every component is looked up exactly by guest name.
// Ordinary host names are unchanged; only when a name collides on the host is a separate physical name chosen, with the guest name stored in an xattr.
// clonefile preserves xattr, so save Commit/remount needs no separate mapping table; enumeration must not leak physical aliases.
#define FS_GUEST_NAME "org.d2rmobile.guest-name"   // the name this host has always used: existing saves carry it, so it is kept
static int guest_name(const char *parent, const char *physical, char *out, size_t n) {
    // Only the physical names chosen on a case collision (.dm-case-N) carry the xattr (set_guest_name writes it only when the physical name differs from the guest name); any other physical name is the guest name,
    // so no per-entry getxattr is needed -- that was one system call per entry when listing, seconds for the 216,000 entries Engage walks in RomFS at boot
    if (strncmp(physical, ".dm-case-", 9)) { strlcpy(out, physical, n); return 1; }
    char p[1280]; snprintf(p, sizeof p, "%s/%s", parent, physical);
    ssize_t k = plat_getxattr(p, FS_GUEST_NAME, out, n - 1);
    if (k >= 0) { out[k] = 0; return 1; }
    if (errno != PLAT_ENOATTR) return 0;
    strlcpy(out, physical, n); return 1;
}
// Name index of the directories of read-only mounts (RomFS, a save that fell back to read-only): guest name → physical name, sorted by guest name. The mount table is resident and a read-only mount does not change for the whole process,
// so each directory's index is built once at its first lookup and stays valid. The entry-by-entry comparison below calls getxattr on every entry of the parent directory for each path component:
// Engage's voice bank directories have 38,000 entries, and walking the whole RomFS at boot (9,680 directories) took about 17 s of black screen on the Mac and longer on the phone;
// in play every audio file Wwise opened also took tens of milliseconds, all while holding the global path lock. Callers all hold PATH_LOCK (like host_path_ex), so the index takes no lock of its own.
typedef struct { const char *guest, *phys; } name_ent;
typedef struct dir_index { struct dir_index *next; uint64_t hash; char *path; size_t n, bytes; name_ent *e; char *pool; ino_t ino; time_t mt_sec; long mt_nsec; off_t dsize; } dir_index;   /* r147 (04-2): stamp para directorios escribibles; r248 (04-1): bytes = pool + entradas, para la cota agregada */
#define DIR_INDEX_SLOTS 8192
static dir_index *g_dir_index[DIR_INDEX_SLOTS];
/* r149 (04-8): FNV determinista de la ruta: rutas artesanales
 * precalculadas clusterizaban una cadena bajo PATH_LOCK, y la cache
 * nunca evictaba (directorios distintos sin fin retenian path/
 * entries/pool). Semilla por proceso con mezcla final y topes de
 * directorios/entradas indexados: al llegar se limpia entera antes
 * de insertar (un guest que alterne mas directorios que el tope
 * reconstruye: parcial declarado; Engage indexa 9.680 directorios,
 * el tope queda muy por encima). Callers hold PATH_LOCK. */
static uint64_t g_dir_seed; static size_t g_dir_n, g_dir_entries, g_dir_bytes;   /* r248 (04-1) */
/* r248 (04-1): las cotas contaban directorios y entradas, no
 * bytes: 4,19 M entradas con nombres largos (guest+fisico de
 * hasta 0x301 cada uno) retenian varios GB de pool sin tocar
 * ninguna cota. Cota agregada de bytes (pool + array de
 * entradas) con la misma limpieza entera; un solo directorio
 * siempre cabe (su pool ya se corta a 256 MiB al construir y
 * sus entradas a 4,19 M). */
enum { DIR_INDEX_MAX = 32768, DIR_INDEX_ENTRIES_MAX = 4194304, DIR_INDEX_BYTES_MAX = 512 << 20 };
static uint64_t fnv1a(const char *s) {
    if (!g_dir_seed) arc4random_buf(&g_dir_seed, sizeof g_dir_seed);
    uint64_t h = 1469598103934665603ull ^ g_dir_seed; while (*s) { h ^= (uint8_t)*s++; h *= 1099511628211ull; }
    h ^= h >> 30; h *= 0xbf58476d1ce4e5b9ull; h ^= h >> 27; h *= 0x94d049bb133111ebull; h ^= h >> 31;
    return h;
}
static void dir_index_clear(void) {   // PATH_LOCK held; ningun indice en uso fuera de la llamada que lo pidio
    for (int i = 0; i < DIR_INDEX_SLOTS; i++) {
        dir_index *x = g_dir_index[i]; g_dir_index[i] = NULL;
        while (x) { dir_index *nx = x->next; free(x->path); free(x->e); free(x->pool); free(x); x = nx; }
    }
    g_dir_n = 0; g_dir_entries = 0; g_dir_bytes = 0;   /* r248 (04-1) */
}
static int name_ent_cmp(const void *a, const void *b) { return strcmp(((const name_ent *)a)->guest, ((const name_ent *)b)->guest); }
// Returns NULL when it cannot be built (the directory cannot be opened, reading an entry's xattr fails); the caller then takes the original path
static const dir_index *dir_index_get(const char *dir) {
    uint64_t h = fnv1a(dir); dir_index **slot = &g_dir_index[h % DIR_INDEX_SLOTS];
    /* r147 (04-2): el indice era solo para mounts read-only; en un
     * directorio escribible (save/SD) cada componente escaneaba
     * readdir entero bajo PATH_LOCK: k archivos y k busquedas era
     * O(k^2). El indice se valida con el stamp del directorio
     * (ino+mtime+tamano, capturado antes de leerlo): las mutaciones
     * guest comparten PATH_LOCK con la resolucion, y un cambio
     * externo mueve el mtime y fuerza reconstruir. */
    struct stat dst;
    if (stat(dir, &dst) || !S_ISDIR(dst.st_mode)) return NULL;
#if defined(__APPLE__)
    time_t mt_sec = dst.st_mtimespec.tv_sec; long mt_nsec = dst.st_mtimespec.tv_nsec;
#else
    time_t mt_sec = dst.st_mtim.tv_sec; long mt_nsec = dst.st_mtim.tv_nsec;
#endif
    for (dir_index **pp = slot; *pp; pp = &(*pp)->next) {
        dir_index *x = *pp;
        if (x->hash != h || strcmp(x->path, dir)) continue;
        if (x->ino == dst.st_ino && x->mt_sec == mt_sec && x->mt_nsec == mt_nsec && x->dsize == dst.st_size) return x;
        *pp = x->next; g_dir_n--; g_dir_entries -= x->n; g_dir_bytes -= x->bytes; free(x->path); free(x->e); free(x->pool); free(x);   /* r248 (04-1) */
        break;
    }
    DIR *d = opendir(dir); if (!d) return NULL;
    // First gather the names into one pool (a physical name is stored separately only when it differs from the guest name), with offsets in off[]; they become pointers once the pool stops growing
    size_t n = 0, cap = 64, plen = 0, pcap = 4096; size_t (*off)[2] = malloc(cap * sizeof *off); char *pool = malloc(pcap);
    /* r146 (04-3): directorio guest enorme sin memoria era die();
     * NULL ya es "sin indice, camino original" para el llamante. */
    if (!off || !pool) { free(off); free(pool); closedir(d); return NULL; }
    struct dirent *e; char guest[0x301]; int ok = 1;
    for (;;) {   /* r167 (04-1): un error de readdir se leia como fin y el indice truncado se cacheaba con su stamp: nombres existentes parecian ausentes. Error = sin indice, camino original (como r95 en save_sync) */
        errno = 0; e = readdir(d);
        if (!e) { if (errno) ok = 0; break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (!guest_name(dir, e->d_name, guest, sizeof guest)) { ok = 0; break; }
        /* r190 (04-2): el tope de entradas solo se miraba al insertar,
         * con el indice entero ya construido (pool+off+qsort) y, tras
         * limpiar la cache, retenido igual por encima del tope. Un
         * directorio artesanal pagaba GB antes de que el tope actuara.
         * Pasado el tope no hay indice: camino original, como un
         * fallo de construccion. */
        if (n >= DIR_INDEX_ENTRIES_MAX || plen > (256u << 20)) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] directory name index: a directory over %d entries is not indexed; lookups scan it", DIR_INDEX_ENTRIES_MAX); ok = 0; break; }
        size_t gl = strlen(guest) + 1, same = !strcmp(guest, e->d_name), pl = same ? 0 : strlen(e->d_name) + 1;
        if (n == cap) { size_t (*noff)[2] = realloc(off, cap * 2 * sizeof *noff); if (!noff) { ok = 0; break; } off = noff; cap *= 2; }   /* r146 (04-3): el realloc fallido ademas perdia la tabla */
        while (plen + gl + pl > pcap) { char *npool = realloc(pool, pcap * 2); if (!npool) { ok = 0; break; } pool = npool; pcap *= 2; }
        if (!ok) break;
        off[n][0] = plen; memcpy(pool + plen, guest, gl); plen += gl;
        off[n][1] = same ? off[n][0] : plen; if (!same) { memcpy(pool + plen, e->d_name, pl); plen += pl; }
        n++;
    }
    closedir(d);
    if (!ok) { free(off); free(pool); return NULL; }
    /* r250 (04-2): bytes contaba plen, pero el pool retenido es
     * pcap (el doble por duplicacion, hasta 512 MiB en un solo
     * directorio): la cota agregada de r248 retenia en real
     * hasta ~el doble de lo contado. Encoger el pool a plen
     * antes de fijar los punteros de las entradas. */
    if (plen && plen < pcap) { char *np = realloc(pool, plen); if (np) { pool = np; pcap = plen; } }
    dir_index *x = calloc(1, sizeof *x); if (!x || !(x->path = strdup(dir)) || !(x->e = malloc((n ? n : 1) * sizeof *x->e))) { if (x) { free(x->path); free(x->e); free(x); } free(off); free(pool); return NULL; }   /* r146 (04-3) */
    for (size_t i = 0; i < n; i++) { x->e[i].guest = pool + off[i][0]; x->e[i].phys = pool + off[i][1]; }
    free(off); qsort(x->e, n, sizeof *x->e, name_ent_cmp);
    /* r203 (04-1): dos fisicos con el mismo guest (directorio
     * artesanal: el exacto y un .dm-case-N con ese xattr) dejaban
     * el bsearch en un duplicado arbitrario, no el primero del
     * escaneo original. Con duplicados no hay indice. */
    for (size_t i = 1; i < n; i++) if (!strcmp(x->e[i - 1].guest, x->e[i].guest)) { free(x->path); free(x->e); free(x); free(pool); return NULL; }
    x->hash = h; x->n = n; x->bytes = pcap + n * sizeof *x->e + strlen(dir) + 1 + sizeof *x;   /* r250 (04-2): capacidad retenida, ruta y struct, no solo plen */ x->pool = pool; x->ino = dst.st_ino; x->mt_sec = mt_sec; x->mt_nsec = mt_nsec; x->dsize = dst.st_size;   /* r248 (04-1) */
    /* r256 (04-5): un solo directorio puede pasar la cuota
     * entera (pool sin encoger de 512 MiB si el realloc de r250
     * falla, o plen ~256 MiB + 4M entradas): se limpiaba toda la
     * cache y se insertaba igual, retenido por encima del tope
     * agregado. Si solo ya pasa, no hay indice y las busquedas
     * escanean, como un directorio sobre el tope de entradas. */
    if (x->bytes > DIR_INDEX_BYTES_MAX) {
        static _Atomic int said_big; if (!atomic_exchange(&said_big, 1)) LOG("[RED] directory name index: one directory over the %d MiB cap is not indexed; lookups scan it", DIR_INDEX_BYTES_MAX >> 20);
        free(x->path); free(x->e); free(x); free(pool); return NULL;
    }
    if (g_dir_n >= DIR_INDEX_MAX || g_dir_entries + n > DIR_INDEX_ENTRIES_MAX || g_dir_bytes + x->bytes > DIR_INDEX_BYTES_MAX) {   /* r248 (04-1) */
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] directory name index: cap reached (%zu directories); cache cleared", g_dir_n);
        dir_index_clear();
        slot = &g_dir_index[h % DIR_INDEX_SLOTS];   /* la limpieza vacio la cadena */
    }
    x->next = *slot; *slot = x; g_dir_n++; g_dir_entries += n; g_dir_bytes += x->bytes;   /* r248 (04-1) */
    return x;
}
static int path_component(char *parent, size_t n, const char *name, int create, int ro) {
    (void)ro;   /* r147 (04-2): indice tambien escribible, validado por stamp */
    {
        const dir_index *x = dir_index_get(parent);
        if (x) {
            name_ent key = {name, NULL}; const name_ent *hit = bsearch(&key, x->e, x->n, sizeof *x->e, name_ent_cmp);
            if (hit) {
                size_t len = strlen(parent), k = strlen(hit->phys);
                if (len + k + 2 > n) { errno = ENAMETOOLONG; return 0; }
                parent[len] = '/'; memcpy(parent + len + 1, hit->phys, k + 1); return 1;
            }
            if (!create) { errno = ENOENT; return 0; }
            // create sin hit: el nombre fisico exacto y la colision
            // .dm-case-N se resuelven abajo sin reescanear (physical
            // queda vacio y el bloque de creacion hace el lstat)
            char physical[0x301]; strlcpy(physical, name, sizeof physical);
            char p[1280]; struct stat st;
            snprintf(p, sizeof p, "%s/%s", parent, physical);
            if (!lstat(p, &st)) {
                unsigned i = 0;
                do { snprintf(physical, sizeof physical, ".dm-case-%u", ++i);
                     snprintf(p, sizeof p, "%s/%s", parent, physical); } while (!lstat(p, &st));
            }
            if (errno != ENOENT) return 0;
            size_t len = strlen(parent), k = strlen(physical);
            if (len + k + 2 > n) { errno = ENAMETOOLONG; return 0; }
            parent[len] = '/'; memcpy(parent + len + 1, physical, k + 1); return 1;
        }
    }
    DIR *d = opendir(parent); if (!d) return 0;
    struct dirent *e; char physical[0x301] = "", guest[0x301]; int rerr = 0;
    for (;;) {   /* r167 (04-2): un error de readdir se leia como "no esta": ENOENT falso, o con create el nombre exacto pese a existir una variante no vista. Propagar el error, no crear a ciegas */
        errno = 0; e = readdir(d);
        if (!e) { rerr = errno; break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (!guest_name(parent, e->d_name, guest, sizeof guest)) { closedir(d); return 0; }
        if (!strcmp(guest, name)) { strlcpy(physical, e->d_name, sizeof physical); break; }
    }
    closedir(d);
    if (!physical[0] && rerr) { errno = rerr; return 0; }   /* r167 (04-2) */
    if (!physical[0]) {
        if (!create) { errno = ENOENT; return 0; }
        strlcpy(physical, name, sizeof physical);
        char p[1280]; struct stat st;
        snprintf(p, sizeof p, "%s/%s", parent, physical);
        if (!lstat(p, &st)) { // the exact guest name does not exist, but APFS matched the physical name to another entry
            unsigned i = 0;
            do { snprintf(physical, sizeof physical, ".dm-case-%u", ++i);
                 snprintf(p, sizeof p, "%s/%s", parent, physical); } while (!lstat(p, &st));
        }
        if (errno != ENOENT) return 0;
    }
    size_t len = strlen(parent), k = strlen(physical);
    if (len + k + 2 > n) { errno = ENAMETOOLONG; return 0; }
    parent[len] = '/'; memcpy(parent + len + 1, physical, k + 1); return 1;
}
static int root_path(const char *root, const char *rest, char *out, size_t n, int ro) {   // ro: the folder never changes, so its name index may be used
    strlcpy(out, root, n);
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t k = end - rest; char part[0x301];
        if (k >= sizeof part) { errno = ENAMETOOLONG; return 0; }
        memcpy(part, rest, k); part[k] = 0;
        if (!strcmp(part, "..")) { errno = ENOENT; return 0; }
        if (strcmp(part, ".") && !path_component(out, n, part, 0, ro)) return 0;
        rest = end;
    }
    return 1;
}
static int rom_overlay_path(const mount_t *m, const char *rest, char *out, size_t n) {
    if (!m->ro && !m->img && root_path(m->dir, rest, out, n, 0) && !access(out, F_OK)) return 1;   // the SD card: what the game wrote itself comes before the mods' copies
    char *roots = strdup(m->overlay);
    if (!roots) { errno = ENOMEM; return 0; }   /* r146 (04-3): sin memoria era die() en una ruta guest */
    char *save = NULL;
    const char *alt = dm_mod_rom_redirect(rest);   // a mod library's other file (hle_mod.c), served only when an overlay folder has it, else the path as asked
    if (alt) {
        char *alt_roots = strdup(m->overlay), *alt_save = NULL;
        if (!alt_roots) { free(roots); errno = ENOMEM; return 0; }   /* r146 (04-3) */
        for (char *root = strtok_r(alt_roots, ":", &alt_save); root; root = strtok_r(NULL, ":", &alt_save)) {
            char candidate[1024];
            if (root_path(root, alt, candidate, sizeof candidate, 1) && !access(candidate, F_OK)) { strlcpy(out, candidate, n); free(alt_roots); free(roots); return 1; }
        }
        free(alt_roots);
    }
    for (char *root = strtok_r(roots, ":", &save); root; root = strtok_r(NULL, ":", &save)) {
        char candidate[1024];
        if (root_path(root, rest, candidate, sizeof candidate, 1) && !access(candidate, F_OK)) {
            strlcpy(out, candidate, n); free(roots); return 1;
        }
    }
    int found = !m->img && root_path(m->dir, rest, out, n, m->ro) && !access(out, F_OK);   // an image base is looked up by img_path
    free(roots);
    if (found) return 1;
    errno = ENOENT; return 0;
}
// The path after the mount name is normalized lexically as Horizon's PathNormalizer does: "." is dropped, ".." goes up one level, and going above the root is an error (ResultDirectoryUnobtainable on hardware, reported here as not found).
// Metroid Dread's stream sound paths are "rom:/system/snd/../../sounds/streams/...": ".." used to be reported as not found, and Atk's stream load task got an unexpected error code and aborted (main+0x1225a8c)
static int norm_rest(const char *rest, char *out, size_t n) {
    size_t len = 0; out[0] = 0;
    while (*rest) {
        while (*rest == '/') rest++;
        if (!*rest) break;
        const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
        size_t k = end - rest;
        if (k == 2 && rest[0] == '.' && rest[1] == '.') {
            if (!len) { errno = ENOENT; return 0; }
            while (len && out[len - 1] != '/') len--;
            if (len) len--;
            out[len] = 0;
        } else if (!(k == 1 && rest[0] == '.')) {
            if (len + 1 + k + 1 > n) { errno = ENAMETOOLONG; return 0; }
            out[len++] = '/'; memcpy(out + len, rest, k); len += k; out[len] = 0;
        }
        rest = end;
    }
    return 1;
}
// create 1 only allows the last component to not exist yet; intermediate directories still need an exact match.
// create 2, a write to an entry that exists: on a writable mount with an overlay (the SD card) only the game's own folder, so a mod's copy is never changed
static int host_path_ex(const char *p, char *out, size_t n, int *ro, int create) {
    char fwd[1024]; p = fwd_slashes(p, fwd, sizeof fwd); const char *c = strchr(p, ':');
    if (!c || c == p) { errno = ENOENT; return 0; }   // no mount name: an entry an Unmount freed has the empty name
    size_t ln = c - p;
    for (int i = 0; i < g_nmnt; i++) {
        if (strlen(g_mnt[i].name) != ln || strncmp(g_mnt[i].name, p, ln)) continue;
        if (ro) *ro = g_mnt[i].ro;
        char normed[1024]; const char *rest = c + 1;
        if (strstr(rest, "/.")) { if (!norm_rest(rest, normed, sizeof normed)) return 0; rest = normed; }   // only paths with "." components are normalized; the rest walk component by component as before
        if (g_mnt[i].overlay[0] && (!create || (create == 2 && g_mnt[i].ro))) return rom_overlay_path(&g_mnt[i], rest, out, n);
        strlcpy(out, g_mnt[i].dir, n);
        while (*rest) {
            while (*rest == '/') rest++;
            if (!*rest) break;
            const char *end = strchr(rest, '/'); if (!end) end = rest + strlen(rest);
            size_t k = end - rest; char part[0x301];
            if (k >= sizeof part) { errno = ENAMETOOLONG; return 0; }
            memcpy(part, rest, k); part[k] = 0;
            if (!strcmp(part, "..")) { errno = ENOENT; return 0; }
            const char *next = end; while (*next == '/') next++;
            if (strcmp(part, ".") && !path_component(out, n, part, create == 1 && !*next, g_mnt[i].ro)) return 0;
            rest = end;
        }
        return 1;
    }
    errno = ENOENT; return 0;
}
static int host_path(const char *p, char *out, size_t n, int *ro) { return host_path_ex(p, out, n, ro, 0); }
// check whether a guest path or mount name addresses a save mount without keeping g_path_lock across dm_thread_save_request (#299)
static int is_save_mount_n(const char *p, size_t ln) {
    if (!p || !ln) return 0;
    PATH_LOCK();
    for (int i = 0; i < g_nmnt; i++) {
        if (g_mnt[i].save && strlen(g_mnt[i].name) == ln && !strncmp(g_mnt[i].name, p, ln)) return 1;
    }
    return 0;
}
static int is_save_path(const char *p) {
    if (!p) return 0;
    const char *c = strchr(p, ':');
    return c ? is_save_mount_n(p, (size_t)(c - p)) : 0;
}

static int set_guest_name(const char *hp, const char *path) {
    char fwd[1024]; path = fwd_slashes(path, fwd, sizeof fwd);
    const char *end = path + strlen(path); while (end > path && end[-1] == '/') end--;
    const char *start = end; while (start > path && start[-1] != '/' && start[-1] != ':') start--;
    char guest[0x301]; size_t k = end - start;
    if (k >= sizeof guest) { errno = ENAMETOOLONG; return -1; }
    memcpy(guest, start, k); guest[k] = 0;
    const char *physical = strrchr(hp, '/') + 1;
    if (strcmp(physical, guest)) return plat_setxattr(hp, FS_GUEST_NAME, guest, strlen(guest));
    if (!plat_removexattr(hp, FS_GUEST_NAME) || errno == PLAT_ENOATTR) return 0;
    return -1;
}
// A write-open of an SD card file only a mod has: the game gets its own copy in its folder, as it reads now, and the mod's file stays as installed
static int sd_copy_up(const char *path, char *out, size_t n) {
    char src[1024]; struct stat st;
    if (!host_path(path, src, sizeof src, NULL) || stat(src, &st)) return 0;
    if (!S_ISREG(st.st_mode)) { errno = EISDIR; return 0; }
    if (!host_path_ex(path, out, n, NULL, 1)) return 0;   // its folders are there: the mods' folders are made in the card's own folder at mount (mount_sd)
    // copied under a temporary name and renamed: a process killed mid-copy never leaves a cut-off copy that hides the mod's file
    char tmp[1100]; if (snprintf(tmp, sizeof tmp, "%s.dm-copy", out) >= (int)sizeof tmp) { errno = ENAMETOOLONG; return 0; }
    unlink(tmp);
    /* r173 (04-4): entre el stat y el open el origen podia pasar a
     * FIFO y el open colgaba el write-open del juego; sin bloquear y
     * regular comprobado sobre el fd ya abierto. */
    int in = open(src, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (in >= 0) { struct stat ist; if (fstat(in, &ist) || !S_ISREG(ist.st_mode)) { close(in); in = -1; errno = EISDIR; } }
    int o = in < 0 ? -1 : open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644), rc = o < 0 ? -1 : 0;
    char b[65536]; ssize_t k = 0;
    /* r167 (04-10): EINTR en read/write abortaba la copia (y el write-open del juego) como un error de E/S; reintentar la senal, como r166 en oe/sdk16 */
    while (!rc && ((k = read(in, b, sizeof b)) > 0 || (k < 0 && errno == EINTR))) { if (k < 0) continue; for (ssize_t w = 0, d; w < k && !rc; w += d) { d = write(o, b + w, (size_t)(k - w)); if (d < 0 && errno == EINTR) { d = 0; continue; } if (d <= 0) rc = -1; } }
    if (k < 0) rc = -1;
    int e = errno; if (in >= 0) close(in); if (o >= 0 && close(o) && !rc) { rc = -1; e = errno; }
    /* r217 (04-3): el nombre guest va sobre el temporal antes de
     * publicar (el xattr viaja con el inode al renombrar). Antes,
     * un rename fallido borraba out (que podia ser de otro) y un
     * set_guest_name fallido borraba la copia ya publicada; ahora
     * todo fallo borra solo el temporal, abajo. */
    if (!rc && (set_guest_name(tmp, path) || rename(tmp, out))) { rc = -1; e = errno; }
    if (rc && o >= 0) unlink(tmp);
    errno = e; if (!rc) LOG("fs %s: the game's own copy of the mod's file %s", path, src);
    return !rc;
}
// An entry the game sees on the SD card, a mod's too: creating it answers "already exists", as on a console
static int sd_view_has(const char *path) {
    const char *c = strchr(path, ':'); char v[1024];
    if (!c) return 0;
    for (int i = 0; i < g_nmnt; i++)
        if (g_mnt[i].overlay[0] && !g_mnt[i].ro && strlen(g_mnt[i].name) == (size_t)(c - path) && !strncmp(g_mnt[i].name, path, (size_t)(c - path)))
            return host_path(path, v, sizeof v, NULL) && !access(v, F_OK);
    return 0;
}
static Result err_res(const char *op, const char *path) {
    if (errno == ENOENT || errno == ENOTDIR) { if (g_flag.fs) LOG("fs %s not found: %s", op, path); return RES_PATH_NOT_FOUND; }   // Logged under DM_FS=1 (the game often probes with "not found", not logged by default)
    if (errno == EEXIST) return RES_PATH_EXISTS;
    LOG("fs %s %s failed errno=%d", op, path, errno); return RES_FAIL;
}
// Name resolution shares one lock with create/rename/enumerate, aliases and xattr are published to the guest together.
#define HP_EX(path, create) PATH_LOCK(); char hp[1024]; int ro = 0; if (!host_path_ex(path, hp, sizeof hp, &ro, create)) return err_res("path", path)
#define HP(path) HP_EX(path, 0)
#define RW() if (ro) { LOG("fs write to a read-only mount: %s", hp); return RES_FAIL; }
// Create directory / create file: if the target exists, answer "already exists" as a writable mount would -- that is the only failure the game understands (the original save storage never fails to write); with a generic failure it carries on with a null handle
#define RW_CREATE() if (ro) { if (!access(hp, F_OK)) return RES_PATH_EXISTS; LOG("fs write to a read-only mount: %s", hp); return RES_FAIL; }

// ---------- Mount ----------
HLE_FORCE("_ZN2nn2fs22QueryMountRomCacheSizeEPm", "fsp-srv; rom reads the host directory directly, the cache gets only the minimum size", Result, h_fs_QueryRomCache, size_t *out) { return fs_put_size(out, 0x1000); }   /* r130 (04-1) */
HLE_FORCE("_ZN2nn2fs8MountRomEPKcPvm", "fsp-srv; rom → host RomFS directory", Result, h_fs_MountRom, const char *name, void *cache, size_t sz) { FS_SNAP_NAME(name, RES_FAIL); dm_thread_service_request();
    (void)cache; (void)sz; char b[1024];
    // DM_NSP_ROMFS=<base dump>[|<update dump>], a diagnostic, mounts rom from the dumps (peanuts_nsp.h, "nsp:" before the value) in place of what DM_ROMFS
    // names: the one way to run a game from its dumps, as the launcher sets no DM_ROMFS=nsp:... (and its env files do not take DM_ROMFS, a path only it sets)
    // A value too long for the spec is refused, not cut (a cut path could name another file)
    char nb[1100]; const char *nd = getenv("DM_NSP_ROMFS");
    if (nd && *nd && snprintf(nb, sizeof nb, "nsp:%s", nd) >= (int)sizeof nb) {
        LOG("[RED] fs mount %s: DM_NSP_ROMFS is %zu characters, more than the %zu a dump spec holds: nothing is mounted", name, strlen(nd), sizeof nb - 5);
        return RES_TARGET_NOT_FOUND;
    }
    // the RomFS overlay is attached inside the RomFS mount
    return mount_rom_ex(name, nd && *nd ? nb : envdir("DM_ROMFS", "romfs", b, sizeof b), 1, 0, 0, 1, 0);   // the overlay attaches inside the mount, whatever the name
}
// SDK 19+ overloads with a program index after the name (Metroid Prime 4: Beyond; a Switch 2 Edition's program 1, which reads program 0's RomFS too: Super Mario Bros. Wonder
// mounts its own as "content" and the original's as "conorig"). Index n mounts DM_ROMFS_PROGRAM_<n> (a directory or a RomFS / .nup spec, as DM_ROMFS); without one, index 0
// is DM_ROMFS (one program, as before), and another index fails as a missing target, rather than mounting this program's files under the other's name (PR #1639 upstream)
HLE_FORCE("_ZN2nn2fs8MountRomEPKciPvm", "fsp-srv; rom of program index n → DM_ROMFS_PROGRAM_<n> (DM_ROMFS for 0)", Result, h_fs_MountRomIdx, const char *name, int idx, void *cache, size_t sz) { FS_SNAP_NAME(name, RES_FAIL);
    if (idx < 0) { LOG("[RED] fs::MountRom(%s, program index %d): no such program", name, idx); return RES_TARGET_NOT_FOUND; }
    char key[64]; snprintf(key, sizeof key, "DM_ROMFS_PROGRAM_%d", idx);
    const char *dir = getenv(key);
    char prog[1024];
    if ((!dir || !*dir) && dm_programs_lookup(idx, "DM_ROMFS", prog, sizeof prog)) dir = prog;   // DM_PROGRAMS (programs.tsv), as programs_tsv.h promises this file reads it
    if (dir && *dir) {
        // This program's own RomFS mounted by its index is still the game's RomFS: the mods' overlay attaches and DM_NSP_ROMFS applies, as in the plain MountRom. mount() alone attached the overlay only under the name "rom", so a game mounting its own index as "content" lost its mods (r22)
        const char *own = getenv("DM_ROMFS");
        /* r153 (04-8): comparar crudo: DM_ROMFS con CRLF no casaba
         * con su propia ruta y el overlay de mods se perdia. */
        if (own) { while (*own == ' ' || *own == '\t' || *own == '\r' || *own == '\n') own++; }
        size_t own_n = own ? strlen(own) : 0;
        while (own_n && (own[own_n - 1] == ' ' || own[own_n - 1] == '\t' || own[own_n - 1] == '\r' || own[own_n - 1] == '\n')) own_n--;
        if (own_n && strlen(dir) == own_n && !memcmp(dir, own, own_n)) return h_fs_MountRom(name, cache, sz);
        dm_thread_service_request(); return mount(name, dir, 1);
    }
    if (!idx) return h_fs_MountRom(name, cache, sz);
    LOG("[RED] fs::MountRom(%s, program index %d): %s is unset", name, idx, key);
    return RES_TARGET_NOT_FOUND;
}
HLE_FORCE("_ZN2nn2fs22QueryMountRomCacheSizeEPmi", "fsp-srv; the cache gets only the minimum size (overload with a program index)", Result, h_fs_QueryRomCacheIdx, size_t *out, int idx) { if (idx) FS_LOG("[RED] fs::QueryMountRomCacheSize program index %d: the index is ignored on the host, answering the base cache size", idx); return h_fs_QueryRomCache(out); } /* r187 (04-7) */
// Add-on content (DLC) RomFS: DM_AOC_DIR/<index>/, extracted from the player's DLC NSPs by the packing script; mounted read-only, using the directory index like rom.
// The owned index list is reported by the aoc calls in hle_misc.c from the same directory; the game only mounts indices it was given, and a missing directory answers "target not found" (fs 2-1002, as on hardware without that DLC)
// The cache a Query…CacheSize asks for is, on Horizon, the RomFS's file table as RomFsFileSystem::GetRequiredWorkingMemorySize sizes it: the directory and file hash tables (4 bytes a bucket)
// and entries (0x18 / 0x20 bytes plus the name, padded to 4). The host reads the files directly and needs no cache, but games take it from heaps sized for the real answer:
// Mario Kart 8 Deluxe mounts its add-on content (two files) with a cache from its 0x3130-byte AocHeap, and with a 4 KB answer the decryption buffer that follows came back null (main+0x87376c).
static size_t romfs_buckets(size_t n) {   // the hash table size of the RomFS builder: 3 below 3 entries, odd below 19, else the next number with no prime factor up to 17
    if (n < 3) return 3;
    if (n < 19) return n | 1;
    while (!(n % 2 && n % 3 && n % 5 && n % 7 && n % 11 && n % 13 && n % 17)) n++;
    return n;
}
static void romfs_tables(const char *dir, size_t *ndir, size_t *dbytes, size_t *nfile, size_t *fbytes, int depth) {
    DIR *d = opendir(dir); struct dirent *e; char hp[1280], g[256];
    if (!d) return;
    for (;;) {   /* r167 (04-9): un error de readdir se leia como fin y el tamano de trabajo RomFS salia corto en silencio; no hay tamano correcto que inventar, se dice en rojo (acotado) */
        errno = 0; e = readdir(d);
        if (!e) { if (errno) FS_LOG("[RED] fs: reading %s for the RomFS work size failed (errno %d): the size may be short", dir, errno); break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || !guest_name(dir, e->d_name, g, sizeof g)) continue;
        size_t name = (strlen(g) + 3) & ~(size_t)3;
        if (e->d_type == DT_DIR) {
            ++*ndir; *dbytes += 0x18 + name;
            if (depth < 64 && snprintf(hp, sizeof hp, "%s/%s", dir, e->d_name) < (int)sizeof hp) romfs_tables(hp, ndir, dbytes, nfile, fbytes, depth + 1);
        } else { ++*nfile; *fbytes += 0x20 + name; }
    }
    closedir(d);
}
static size_t romfs_work_size(const char *dir) {
    size_t ndir = 1, dbytes = 0x18, nfile = 0, fbytes = 0;   // the root directory has an entry with an empty name
    struct stat st;
    if (nup_is_spec(dir) || pn_nsp_is_spec(dir) || (!stat(dir, &st) && S_ISREG(st.st_mode))) {   // or a dump spec (peanuts_nsp.h)
        romfs_img *m = img_open(dir);
        if (!m) return 0x1000;
        for (uint64_t k = 1; k < m->n; k++) {
            const img_ent *e = &m->e[k]; size_t name = (e->nlen + 3) & ~(size_t)3;
            if (e->type) { nfile++; fbytes += 0x20 + name; }
            else { ndir++; dbytes += 0x18 + name; }
        }
        romfs_image_close(m);
    } else romfs_tables(dir, &ndir, &dbytes, &nfile, &fbytes, 0);
    return 4 * romfs_buckets(ndir) + dbytes + 4 * romfs_buckets(nfile) + fbytes;
}
static int aoc_dir(char *dir, size_t n, int index) {
    /* r144 (04-7): la misma ruta recortada que escanea hle_misc.c; sin
     * recorte el indice se reportaba pero no montaba. */
    char baseb[1024]; const char *base = NULL; struct stat st;
    { const char *x = getenv("DM_AOC_DIR");
      if (x) { while (*x == ' ' || *x == '\t' || *x == '\r' || *x == '\n') x++;
          size_t m = strlen(x); while (m && (x[m-1] == ' ' || x[m-1] == '\t' || x[m-1] == '\r' || x[m-1] == '\n')) m--;
          if (m && m < sizeof baseb) { memcpy(baseb, x, m); baseb[m] = 0; base = baseb; } } }
    // <index>.nup: a NUP container (or a link to one) holding the add-on as an addon package; the mount picks it by index (nup_image.h "aoc/<index>").
    // A link whose target is fd:<n>/<name> names the launcher's descriptor of a .nup used where it is (nup_image.h nup_fd_spec): nothing is at that target
    for (int x = 0; x < 2; x++) {   // .nup, or .nsp: a plaintext NSP is read as a NUP file (nsp_toc.h)
        const char *ext = x ? "nsp" : "nup";
        if (!(base && *base && snprintf(dir, n, "%s/%d.%s", base, index, ext) < (int)n)) break;
        if (!stat(dir, &st) && S_ISREG(st.st_mode)) return snprintf(dir, n, "%s/%d.%s:aoc/%d", base, index, ext, index) < (int)n;
        char t[512]; ssize_t L = readlink(dir, t, sizeof t - 1); int fd;
        if (L > 0 && (t[L] = 0, nup_fd_spec(t, &fd) > 0)) {
            int ok = snprintf(dir, n, "%s:aoc/%d", t, index) < (int)n;
#ifdef DM_NSP_DIRECT
            // <index>.nsp linked to the launcher's descriptor of a dump whose name does not end in ".nsp" (an XCI, "DLC.NSP"): no spec of upstream's reader
            // (nup_is_spec), so img_open's second try never came; the dumps' reader takes the descriptor itself (peanuts_nsp.h "nsp:<file>|aoc/<index>")
            if (ok && x && !nup_is_spec(dir)) ok = snprintf(dir, n, "nsp:%s|aoc/%d", t, index) < (int)n;
#endif
            return ok;
        }
    }
    // an <index>.nsp that is the add-on's own dump (encrypted, not upstream's plaintext NSP) is found by the loop above too and read through the dumps'
    // reader where the plaintext reader refuses it (img_open)
    if (base && *base && snprintf(dir, n, "%s/%d.img", base, index) < (int)n && !stat(dir, &st) && S_ISREG(st.st_mode)) return 1;
    return base && *base && snprintf(dir, n, "%s/%d", base, index) < (int)n && !stat(dir, &st) && S_ISDIR(st.st_mode);
}
// Whether add-on content <index> can be mounted: its DM_AOC_DIR entry is there and, for a .nup or a RomFS image, opens as an image (a .nup: an addon package of that
// index with a RomFS, nup_image.h "aoc/<index>"; an image: complete). hle_misc.c aoc_load reports only these as owned, so a DLC that cannot be read is one [RED] line and
// the game runs as on hardware without it: a launcher link to a .nup without that add-on stopped the game with a FATAL at its mount (Forgejo #30, peanuts-docs/reference/packing.md)
int dm_aoc_usable(int index) {
    char dir[1024]; struct stat st;
    if (!aoc_dir(dir, sizeof dir, index)) {
        LOG("[RED] aoc: add-on content %d in DM_AOC_DIR is neither a folder, a RomFS image nor a .nup that is there: the game runs without it", index);   /* r144 (04-7): sin eco crudo de la ruta */
        return 0;
    }
    if (nup_is_spec(dir) || pn_nsp_is_spec(dir) || (!stat(dir, &st) && S_ISREG(st.st_mode))) {   // or a dump spec (peanuts_nsp.h)
        romfs_img *m = img_open(dir);   // a red line says why when it does not open
        if (!m) { LOG("[RED] aoc: add-on content %d cannot be read (the line above says why): the game runs without it", index); return 0; }   /* r144 (04-7) */
        romfs_image_close(m);
    } else if (stat(dir, &st)) {   // what aoc_dir named is neither a spec nor a path that is there (a link to a descriptor no reader takes): not owned, where it counted as owned and then did not mount
        LOG("[RED] aoc: add-on content %d is neither a package, a dump nor a folder that is there: the game runs without it", index); return 0;   /* r144 (04-7) */
    }
    return 1;
}
HLE_FORCE("_ZN2nn2fs31QueryMountAddOnContentCacheSizeEPmi", "fsp-srv; add-on content reads the host directory directly, the cache is the size of its RomFS file table", Result, h_fs_QueryAocCache, size_t *out, int index) {
    char dir[1024];
    return fs_put_size(out, aoc_dir(dir, sizeof dir, index) ? romfs_work_size(dir) : 0x1000);   /* r130 (04-1) */
}
HLE_FORCE("_ZN2nn2fs17MountAddOnContentEPKciPvm", "fsp-srv; add-on content → DM_AOC_DIR/<index> (read-only)", Result, h_fs_MountAoc, const char *name, int index, void *cache, size_t sz) { FS_SNAP_NAME(name, RES_FAIL);
    (void)cache; (void)sz; char dir[1024];
    if (!aoc_dir(dir, sizeof dir, index)) {
        LOG("fs mount add-on content %s: index %d does not exist (DM_AOC_DIR)", name, index);   /* r144 (04-7): sin eco crudo */
        return RES_TARGET_NOT_FOUND;
    }
    Result r = mount_ex(name, dir, 1, 0, 1);   // mount_ex logs it; files that no longer open answer "target not found" (soft), never a FATAL
    // a mod's files for this add-on (DM_AOC_OVERLAY_<index>, dev.peanuts.mods.ModRuntime) are read first, as DM_ROMFS_OVERLAY's are for rom (#633).
    // The cache size above leaves files a mod adds out: the host never uses the cache, and a size too large is what broke Mario Kart 8 Deluxe's add-on heap
    char key[40]; snprintf(key, sizeof key, "DM_AOC_OVERLAY_%d", index); const char *ov = getenv(key);
    if (r == RES_OK && ov && *ov) {
        { PATH_LOCK(); for (int i = 0; i < g_nmnt; i++) if (!strcmp(g_mnt[i].name, name)) { strlcpy(g_mnt[i].overlay, ov, sizeof g_mnt[i].overlay); break; } }
        LOG("fs mount %s: add-on content %d reads %s first", name, index, ov);
    }

    return r;
}
// System data archives are firmware content, which the host does not have. The one a game has needed so far is 0100000000000802, MiiModel (Mario Kart 8 Deluxe mounts it as MiiResource: and
// builds Mii heads from it at boot, for the title screen's demo race): the host writes a stand-in with every part empty (hle_mii.c dm_mii_standin) into <DM_TEMP>_sysdata/<id> and mounts it
// read-only. Any other archive answers "target not found", as for a title that is not installed
#define SYSDATA_MIIMODEL 0x0100000000000802ull
int dm_mii_standin(const char *dir);
// DM_MII_MODEL=<folder> (the Android app: MiiModel extracted from the player's firmware beside its shared fonts, nximport.c font_try_mii): the real
// MiiModel, mounted as it is, so Mario Kart 8 Deluxe draws Mii heads. The stand-in only when the folder lacks one of the six files the SDK reads whole
static int sysdata_real_mii(char *dir, size_t n) {
    static const char *need[] = {"NXTextureLowLinear.dat", "NXTextureLowSRGB.dat", "NXTextureMidLinear.dat", "NXTextureMidSRGB.dat", "ShapeMid.dat", "ShapeHigh.dat"};
    const char *e = getenv("DM_MII_MODEL"); struct stat st;
    /* r153 (04-8): ruta sin recorte (otra carpeta, Mii de pega en
     * silencio) y eco crudo en el log. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en || snprintf(dir, n, "%.*s", (int)en, e) >= (int)n) return 0;
    for (int i = 0; i < 6; i++) { char p[1200]; snprintf(p, sizeof p, "%s/%s", dir, need[i]); if (stat(p, &st) || !S_ISREG(st.st_mode) || !st.st_size) return 0; }
    static _Atomic int logged; if (!atomic_exchange(&logged, 1)) LOG("mii: MiiModel system data from the firmware (DM_MII_MODEL)");   /* r175 (04-5): logged plano entre MountSystemData concurrentes */
    return 1;
}

static int sysdata_dir(char *dir, size_t n, uint64_t id) {
    char t[1024];
    if (id == SYSDATA_MIIMODEL && sysdata_real_mii(dir, n)) return 1;   // the firmware's MiiModel first
    if (id != SYSDATA_MIIMODEL || snprintf(dir, n, "%s_sysdata/%016llx", envdir("DM_TEMP", "run/platform/temp", t, sizeof t), (unsigned long long)id) >= (int)n) return 0;
    return dm_mii_standin(dir);
}
HLE_FORCE("_ZN2nn2fs29QueryMountSystemDataCacheSizeEPmNS_3ncm12SystemDataIdE", "fsp-srv; system data reads the host directory directly, the cache is the size of its RomFS file table", Result, h_fs_QuerySysDataCache, size_t *out, uint64_t id) {
    char dir[1024];
    return fs_put_size(out, sysdata_dir(dir, sizeof dir, id) ? romfs_work_size(dir) : 0x1000);   /* r130 (04-1) */
}
HLE_FORCE("_ZN2nn2fs15MountSystemDataEPKcNS_3ncm12SystemDataIdEPvm", "fsp-srv; system data: the host's MiiModel stand-in, nothing else", Result, h_fs_MountSysData, const char *name, uint64_t id, void *cache, size_t sz) { FS_SNAP_NAME(name, RES_FAIL);
    (void)cache; (void)sz; char dir[1024];
    if (!sysdata_dir(dir, sizeof dir, id)) { LOG("[RED] fs mount system data %s: the host has no %016llx", name, (unsigned long long)id); return RES_TARGET_NOT_FOUND; }
    return mount(name, dir, 1);
}
// IsMounted: the original SDK checks its own mount table, which stays empty because the host takes over mounting. Engage (IL2CPP) uses it to check whether "rom:" is mounted before opening a file; a "no" fails with an invalid-parameter error (0x57) and global-metadata.dat cannot be opened
HLE_FORCE("_ZN2nn2fs9IsMountedEPKc", "fsp-srv; looks up the host mount table", int, h_fs_IsMounted, const char *name) { FS_SNAP_NAME(name, 0);   // bool in w0: 1 / 0
    PATH_LOCK();
    for (int i = 0; name && *name && i < g_nmnt; i++) if (!strcmp(g_mnt[i].name, name)) return 1;
    return 0;
}
// IsPathMounted / GetPathLengthMax: the SDK's C library (nnmusl) checks every path with them before it calls nn::fs (sdk+0x8ef50, under open / stat / opendir), and the original SDK answers from
// its own empty mount table. Ace Attorney Investigations Collection (Unity 2022 IL2CPP): File.Exists → SystemNative_Stat → stat → open failed with no nn::fs call at all, so Addressables
// never found StreamingAssets/aa/settings.json and the game crashed on a null asset (main+0x31100ec; found by armyja, GitHub issue #18). The mount name is the part before ':', as in FindFileSystem
HLE_FORCE("_ZN2nn2fs13IsPathMountedEPKc", "fsp-srv; looks up the host mount table", int, h_fs_IsPathMounted, const char *path) { FS_SNAP_PATH(path, 0);   // bool in w0: 1 / 0
    const char *c = path ? strchr(path, ':') : NULL;
    PATH_LOCK();
    for (int i = 0; c && c != path && i < g_nmnt; i++) if (strlen(g_mnt[i].name) == (size_t)(c - path) && !strncmp(g_mnt[i].name, path, c - path)) return 1;
    if (g_flag.fs) LOG("fs path not mounted: %s", path ? path : "(null)");
    return 0;
}
// The length limits nnmusl checks next (sdk+0x8f17c..0x8f254): Horizon's 0x300 bytes for paths and entry names, and no separate UTF-16 limit (false skips that check)
HLE_FORCE("_ZN2nn2fs16GetPathLengthMaxEPmPKc", "fsp-srv; every host mount takes Horizon's 0x300-byte paths", Result, h_fs_GetPathLengthMax, uint64_t *out, const char *path) {
    (void)path; return fs_put_u64(out, 0x300);   /* r130 (04-1) */
}
HLE_FORCE("_ZN2nn2fs21GetEntryNameLengthMaxEPmPKc", "fsp-srv; every host mount takes Horizon's 0x300-byte entry names", Result, h_fs_GetEntryNameLengthMax, uint64_t *out, const char *path) {
    (void)path; return fs_put_u64(out, 0x300);   /* r130 (04-1) */
}
HLE_FORCE("_ZN2nn2fs21GetUtf16PathLengthMaxEPbPmPKc", "fsp-srv; host mounts have no UTF-16 path limit", Result, h_fs_GetUtf16PathLengthMax, uint8_t *limited, uint64_t *out, const char *path) {
    (void)path; { uint8_t z = 0; return fs_put(limited, &z, 1) ? fs_put_u64(out, 0x300) : RES_FAIL; }   /* r130 (04-1) */
}
HLE_FORCE("_ZN2nn2fs26GetUtf16EntryNameLengthMaxEPbPmPKc", "fsp-srv; host mounts have no UTF-16 entry name limit", Result, h_fs_GetUtf16EntryNameLengthMax, uint8_t *limited, uint64_t *out, const char *path) {
    (void)path; { uint8_t z = 0; return fs_put(limited, &z, 1) ? fs_put_u64(out, 0x300) : RES_FAIL; }   /* r130 (04-1) */
}
// the SD card. Mods with code use it: Cobalt (Fire Emblem Engage, an exlaunch module) reads its mods from sd:/engage/mods and writes sd:/engage/config,
// Skyline mounts it for its log. DM_SDCARD is the game's own folder for it and takes the writes; the enabled mods' SD card files are read first (DM_SDCARD_OVERLAY,
// ':'-separated, first folder with the file wins, as the RomFS overlay). Writes go to the game's own folder only: a write-open of a file only a mod has copies it there
// first (sd_copy_up) and the game reads its copy from then on, so an installed mod never changes. Creating an entry the game sees, a mod's too, answers "already exists"
// (sd_view_has); deleting or renaming a file only a mod has answers "not found"
// The mods' folders are made in the card's own folder too (folders only): a path the game creates is looked up there, and its parent folder may be a mod's
// (Cobalt writes sd:/engage/config/..., where sd:/engage comes from Cobalt's own SD card files)
static void sd_mirror_dirs(const char *from, const char *to) {
    DIR *d = opendir(from); if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char a[1024], b[1024]; struct stat st;
        if (snprintf(a, sizeof a, "%s/%s", from, e->d_name) >= (int)sizeof a || snprintf(b, sizeof b, "%s/%s", to, e->d_name) >= (int)sizeof b) continue;
        if (stat(a, &st) || !S_ISDIR(st.st_mode)) continue;
        mkdir(b, 0755); sd_mirror_dirs(a, b);
    }
    closedir(d);
}
static Result mount_sd(const char *name) {
    char b[1024]; const char *d = envdir("DM_SDCARD", "run/platform/sdcard", b, sizeof b), *ov = getenv("DM_SDCARD_OVERLAY");
    mkdir(d, 0755);
    char *roots = ov ? strdup(ov) : NULL, *save = NULL;
    /* r172 (04-7): los tokens del overlay SD no se recortaban:
     * espacios/CRLF de env.txt espejaban otra carpeta (o ninguna). */
    for (char *r = roots ? strtok_r(roots, ":", &save) : NULL; r; r = strtok_r(NULL, ":", &save)) {
        while (*r == ' ' || *r == '\t' || *r == '\r' || *r == '\n') r++;
        size_t rn = strlen(r);
        while (rn && (r[rn - 1] == ' ' || r[rn - 1] == '\t' || r[rn - 1] == '\r' || r[rn - 1] == '\n')) r[--rn] = 0;
        if (rn) sd_mirror_dirs(r, d);
    }
    free(roots);
    return mount_rom_ex(name, d, 0, 0, 0, 2, 0);
}
HLE_FORCE("_ZN2nn2fs19MountSdCardForDebugEPKc", "fsp-srv; the SD card → host directory DM_SDCARD, the mods' SD card files first", Result, h_fs_MountSdDebug, const char *name) { FS_SNAP_NAME(name, RES_FAIL);
    dm_thread_service_request(); return mount_sd(name);
}
HLE_FORCE("_ZN2nn2fs11MountSdCardEPKc", "fsp-srv; the SD card → host directory DM_SDCARD, the mods' SD card files first", Result, h_fs_MountSd, const char *name) { FS_SNAP_NAME(name, RES_FAIL);
    dm_thread_service_request(); return mount_sd(name);
}

HLE_FORCE("_ZN2nn2fs21MountTemporaryStorageEPKc", "fsp-srv; temporary storage → host directory", Result, h_fs_MountTemp, const char *name) { FS_SNAP_NAME(name, RES_FAIL);
    char b[1024]; return mount(name, envdir("DM_TEMP", "run/platform/temp", b, sizeof b), 0);
}
// Keep this scratch mount in the same table as Unmount and the file hooks. The SDK's private
// mount table otherwise retains the name after our Unmount (Paper Mario: The Thousand-Year Door).
// Each mount is a fresh folder under <temporary storage>_ramdisk, beside the game's temporary storage (not inside it, where the game's temp: mount
// would list it); a RAM disk does not outlive the process, so the first mount of a run removes the folders a killed run left there
static const char *ramdisk_root(char *b, size_t n) { char t[1024]; return snprintf(b, n, "%s_ramdisk", envdir("DM_TEMP", "run/platform/temp", t, sizeof t)) < (int)n ? b : NULL; }
static pthread_once_t g_ramdisk_once = PTHREAD_ONCE_INIT;
static void ramdisk_clear_stale(void) { char b[1100]; const char *r = ramdisk_root(b, sizeof b); struct stat st; if (r && !lstat(r, &st) && rm_tree(r)) err_res("remove stale scratch disks", r); }
HLE_FORCE("_ZN2nn2fs12MountRamDiskEPKcPvm", "RAM disk: a fresh writable host scratch directory, removed at unmount", Result, h_fs_MountRamDisk, const char *name, void *buffer, size_t size) { FS_SNAP_NAME(name, RES_FAIL);
    (void)buffer; (void)size;
    if (!name || !*name || strlen(name) >= sizeof g_mnt[0].name) return RES_FAIL;
    pthread_once(&g_ramdisk_once, ramdisk_clear_stale);
    char rootb[1100], path[sizeof g_mnt[0].dir];   // the mount keeps at most this much of it
    const char *root = ramdisk_root(rootb, sizeof rootb);
    if (!root) return RES_FAIL;
    if (mkdir(root, 0755) && errno != EEXIST) return err_res("mkdir scratch root", root);
    // NOLINTNEXTLINE(clang-analyzer-security.insecureAPI.DeprecatedOrUnsafeBufferHandling): checked length before using the path
    if (snprintf(path, sizeof path, "%s/ramdisk.XXXXXX", root) >= (int)sizeof path) return RES_FAIL;
    if (!mkdtemp(path)) return err_res("mkdir scratch disk", path);
    Result r = mount_rom_ex(name, path, 0, 0, 0, 0, 1);
    if (r != RES_OK) rmdir(path);
    return r;
}
// Cache storage (Tears of the Kingdom; its first list call opened fsp-srv and aborted in sm::Initialize): storage <index> is the host folder <temporary storage>_cache<index>,
// created when it is created or mounted. The list reports none (a fresh console), so the game creates its storage at every boot; creating an existing one succeeds
/* r172 (04-8): sin comprobar el truncado (ramdisk_root si lo
 * hace): una ruta temporal larga creaba/montaba/borraba la
 * carpeta truncada, que podia ser la de otro storage. NULL si
 * no cabe y los llamantes fallan limpio. */
static const char *cache_dir(int index, char *b, size_t n) { char t[1024]; return snprintf(b, n, "%s_cache%d", envdir("DM_TEMP", "run/platform/temp", t, sizeof t), index) < (int)n ? b : NULL; }
// r103: ciclo de vida real: marcador .pn-cache (size journal) dentro del storage; sin él no existe
static int cache_exists(int index, int64_t *size, int64_t *journal) {
    if (index < 0 || index > 1024) return 0;
    char b[1100], m[1200]; if (!cache_dir(index, b, sizeof b)) return 0; snprintf(m, sizeof m, "%s/.pn-cache", b);   /* r172 (04-8) */
    /* r152 (04-9): fopen sobre un FIFO plantado colgaba
     * ReadCacheStorageList (1025 indices). Solo regular/no bloqueante. */
    int fd = open(m, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    struct stat mst; FILE *f = fd >= 0 && !fstat(fd, &mst) && S_ISREG(mst.st_mode) ? fdopen(fd, "r") : NULL;
    if (!f) { if (fd >= 0) close(fd); struct stat st; return !stat(b, &st) && S_ISDIR(st.st_mode) ? 2 : 0; }   // 2: legado sin marcador
    /* r199 (04-5): el fscanf %lld de un marcador enorme era UB, un
     * size/journal negativo se servia al guest (CreateCacheStorage
     * los rechaza) y la basura tras los numeros se aceptaba; con
     * ok=0 los valores parciales se entregaban igual. Dos enteros
     * no negativos exactos o legado sin marcador (2), sin entregar
     * valores. */
    char ln[64]; long long s = 0, j = 0; int ok = 0;
    int row_bad = 0;   /* r267 (04-1): un NUL tras los numeros escondia la basura de su fila y el marcador se fiaba igual */
    if (pn_bounded_row(f, ln, sizeof ln, NULL, &row_bad) == 1 && !row_bad) {
        /* r299 (04-1): con ERANGE en el primer numero e2
         * quedaba sin inicializar y la guarda lo comparaba
         * antes de mirar errno: lectura indeterminada ante
         * un marcador artesanal enorme. */
        char *e1, *e2 = ln; errno = 0;
        s = strtoll(ln, &e1, 10);
        j = e1 > ln && !errno ? strtoll(e1, &e2, 10) : 0;
        if (e1 > ln && !errno && e2 > e1 && s >= 0 && j >= 0) {
            while (*e2 == ' ' || *e2 == '\t' || *e2 == '\r' || *e2 == '\n') e2++;
            ok = !*e2 && fgetc(f) == EOF && !ferror(f);
        }
    }
    fclose(f);
    if (size) *size = ok ? s : 0; if (journal) *journal = ok ? j : 0; return ok ? 1 : 2;
}
HLE_FORCE("_ZN2nn2fs20OpenCacheStorageListEPNS0_22CacheStorageListHandleE", "fsp-srv; cache storage list", Result, h_fs_OpenCacheList, void *h) { uint64_t z = 0; return fs_put(h, &z, sizeof z) ? RES_OK : RES_FAIL; }   /* r131 (04-8): exito sin entregar el handle out: el guest leia basura */
HLE_FORCE("_ZN2nn2fs20ReadCacheStorageListEPiPNS0_16CacheStorageInfoENS0_22CacheStorageListHandleEi", "fsp-srv; cache storage list: the created storages", Result, h_fs_ReadCacheList,
          int *n, void *info, uint64_t h, int max) {
    (void)h; if (!n || max < 0 || (max > 0 && !info)) return RES_FAIL;   /* r125 (04-4) */
    int total = 0, written = 0;
    for (int i = 0; i <= 1024; i++) { int64_t s = 0, j = 0; if (!cache_exists(i, &s, &j)) continue;
        if (total < max) {
            uint8_t e[24] = {0}; memcpy(e, &i, 4); memcpy(e + 8, &s, 8); memcpy(e + 16, &j, 8);
            if (!fs_put((uint8_t *)info + (size_t)total * 24, e, sizeof e)) break;
            written++;
        }
        total++; }
    int count = written < max ? written : max;
    return fs_put(n, &count, sizeof count) && written == (total < max ? total : max) ? RES_OK : RES_FAIL;
}
HLE_FORCE("_ZN2nn2fs21CloseCacheStorageListENS0_22CacheStorageListHandleE", "fsp-srv; cache storage list", void, h_fs_CloseCacheList, uint64_t h) { FS_LOG("[RED] fs::CloseCacheStorageList handle %#llx: no cache storage list is kept on the host, nothing closed", (unsigned long long)h); } /* r187 (04-7) */
HLE_FORCE("_ZN2nn2fs18CreateCacheStorageEill", "fsp-srv; cache storage → host directory", Result, h_fs_CreateCache, int index, int64_t size, int64_t journal) {
    if (index < 0 || index > 1024 || size < 0 || journal < 0) return RES_FAIL;
    if (cache_exists(index, NULL, NULL) == 1) return RES_PATH_EXISTS;
    char b[1100], m[1200]; if (!cache_dir(index, b, sizeof b)) return RES_FAIL;   /* r172 (04-8) */
    if (mkdir(b, 0755) && errno != EEXIST) return err_res("mkdir cache storage", b);
    snprintf(m, sizeof m, "%s/.pn-cache", b);
    /* r152 (04-9): fopen seguia un symlink plantado y truncaba su
     * destino; fprintf sin comprobar. */
    int mfd = open(m, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r174 (04-7): un FIFO plantado como .pn-cache colgaba CreateCacheStorage sin lector */
    FILE *f = mfd >= 0 ? fdopen(mfd, "w") : NULL;
    if (!f) { if (mfd >= 0) close(mfd); return err_res("cache storage marker", m); }
    { int bad = fprintf(f, "%lld %lld\n", (long long)size, (long long)journal) < 0; if (fclose(f)) bad = 1; if (bad) return err_res("cache storage marker", m); }   /* r174 (04-7): el cortocircuito de || no cerraba f si fprintf fallaba */
    LOG("fs create cache storage %d (%lld bytes, journal %lld)", index, (long long)size, (long long)journal); return RES_OK;
}
HLE_FORCE("_ZN2nn2fs17MountCacheStorageEPKci", "fsp-srv; cache storage → host directory", Result, h_fs_MountCache, const char *name, int index) { FS_SNAP_NAME(name, RES_FAIL);
    if (!cache_exists(index, NULL, NULL)) return RES_PATH_NOT_FOUND;   // montar lo nunca creado ya no «funciona»
    char b[1100]; if (!cache_dir(index, b, sizeof b)) return RES_FAIL; return mount(name, b, 0);   /* r172 (04-8) */
}
HLE_FORCE("_ZN2nn2fs18DeleteCacheStorageEi", "fsp-srv; cache storage → deletes the host directory", Result, h_fs_DeleteCache, int index) {
    PATH_LOCK();
    char b[1100]; if (!cache_dir(index, b, sizeof b)) return RES_FAIL;   /* r172 (04-8) */
    for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].name[0] && !strcmp(g_mnt[i].dir, b)) return RES_FAIL;   // montado: no borrar bajo el mount
    if (!cache_exists(index, NULL, NULL)) return RES_PATH_NOT_FOUND;
    return rm_guest_tree(b) ? err_res("delete cache storage", b) : RES_OK;
}
HLE_FORCE("_ZN2nn2fs17MountCacheStorageEPKc", "fsp-srv; cache storage 0 → host directory (SDK 11 one-argument form, Monster Hunter Rise)", Result, h_fs_MountCache0, const char *name) { return h_fs_MountCache(name, 0); }
// Save data size (Monster Hunter Rise, SDK 11): the save directory has no size of its own, so it reports 256 MB of data and journal, more than a game asks for; extending succeeds without doing anything
HLE_FORCE("_ZN2nn2fs15GetSaveDataSizeEPlS1_RKNS_7account3UidE", "fsp-srv; save data size: 256 MB data + 256 MB journal", Result, h_fs_SaveSize, int64_t *size, int64_t *journal, const void *uid) {
    (void)uid; return fs_put_pair(size, journal, 256 << 20);   /* r125 (04-4) */
}
// The largest save data the game may extend to (Octopath Traveler 0, SDK 19: Unreal's save system asks before its first save, about 13 minutes in; the SDK's version read the fsp-srv
// object the host never made, SIGSEGV at GetSaveDataSizeMax+0xbc), the size of a cache storage and the free space of a mount: the same 256 MB the save data size reports, more than a game asks for
HLE_FORCE("_ZN2nn2fs18GetSaveDataSizeMaxEPlS1_", "fsp-srv; largest save data size: 256 MB data + 256 MB journal", Result, h_fs_SaveSizeMax, int64_t *size, int64_t *journal) {
    return fs_put_pair(size, journal, 256 << 20);   /* r125 (04-4) */
}
// nn::fs::GetCacheStorageMax(int *index_max, int64_t *size_max): the highest cache storage index and the most data and journal one may take, which the SDK reads from the
// application's control data (NACP CacheStorageIndexMax +0x3188, CacheStorageDataAndJournalSizeMax +0x3180). The host reads them from the control data the .nup carries (the
// package's meta record 2, nup_image.h nup_meta_record); without it (a folder dump, an NSP read in place) 0 and 0, a game that declared no cache storage. Without the take-over
// the SDK's own reached a service object the host never made (Professor Layton and the New World of Steam: a null read at sdk+0x3bd07c, called at main+0x20e99c)
HLE_FORCE("_ZN2nn2fs18GetCacheStorageMaxEPiPl", "fsp-srv; cache storage limits from the game's control data (NACP)", Result, h_fs_CacheMax, int *index_max, int64_t *size_max) {
    static uint8_t nacp[0x4000]; static int64_t n = -2; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (n == -2) { const char *r = getenv("DM_ROMFS"); n = r && nup_is_spec(r) ? nup_meta_record(r, 2, nacp, sizeof nacp) : -1; }
    int imax = 0; int64_t smax = 0;
    if (n >= 0x318a) { uint16_t i16; memcpy(&i16, nacp + 0x3188, 2); memcpy(&smax, nacp + 0x3180, 8); imax = i16; }
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("fs GetCacheStorageMax: index max %d, data and journal max %#llx (%s)", imax, (unsigned long long)smax, n >= 0x318a ? "the game's control data" : "no control data: none");
    pthread_mutex_unlock(&mu);
    return (fs_put(index_max, &imax, sizeof imax) & fs_put(size_max, &smax, sizeof smax)) ? RES_OK : RES_FAIL;   /* r165 (04-6): idem 04-5 */   /* r125 (04-4) */
}
HLE_FORCE("_ZN2nn2fs19GetCacheStorageSizeEPlS1_i", "fsp-srv; cache storage size: 256 MB data + 256 MB journal", Result, h_fs_CacheSize, int64_t *size, int64_t *journal, int index) {
    (void)index; return fs_put_pair(size, journal, 256 << 20);   /* r125 (04-4) */
}
HLE_FORCE("_ZN2nn2fs16GetFreeSpaceSizeEPlPKc", "fsp-srv; free space of a mount: 256 MB (the host directory has no size limit of its own)", Result, h_fs_FreeSpace, int64_t *out, const char *path) {
    (void)path; return fs_put_i64(out, 256 << 20);   /* r125 (04-4) */
}
HLE_FORCE("_ZN2nn2fs14ExtendSaveDataERKNS_7account3UidEll", "fsp-srv; extend save data: the host directory has no size limit", Result, h_fs_ExtendSave, const void *uid, int64_t size, int64_t journal) {
    (void)uid; LOG("fs extend save data to %lld bytes (journal %lld): nothing to do", (long long)size, (long long)journal); return RES_OK;
}
// Each user's save directory (hle_account.c dm_account_save_dir): the first user's (the fixed Uid every earlier run had) is DM_SAVE, so its save stays where it was; another
// user's is DM_SAVE_user_<uid>, made by EnsureSaveData. 1 when it is DM_SAVE. The weak forms are the single user's, for programs that link this file without hle_account.c
// (the fs unit tests); the host's strong ones replace them
__attribute__((weak)) int dm_account_save_dir(const void *uid, const char *base, char *out, size_t cap) {
    (void)uid;
    /* r125 (04-7): gemelo debil de hle_account.c, misma cota. */
    if (!out || !cap || snprintf(out, cap, "%s", base ? base : "") >= (int)cap) { if (out && cap) out[0] = 0; return -1; }
    return 1;
}
__attribute__((weak)) int dm_account_users(void) { return 1; }
__attribute__((weak)) void crash_dump_now(const char *why) { LOG("state dump asked (%s): no dump in this build (crash.c not linked)", why); }   // save watch; crash.c has the real one
/* r145 (04-4): DM_SAVE ausente/vacio/con CRLF era die() en la
 * llamada guest de mount (o montaba otra ruta truncada en silencio
 * por strlcpy). -1 es el «no cabe/no hay» que los llamantes ya
 * responden con RES_FAIL / no-existe; recorte exterior como el
 * resto de env de ruta. */
static int save_env_dir(char *b, size_t cap) {   // 1 = ruta en b, -1 = no hay ruta usable
    const char *d = getenv("DM_SAVE");
    if (d) while (*d == ' ' || *d == '\t' || *d == '\r' || *d == '\n') d++;
    size_t L = d ? strlen(d) : 0;
    while (L && (d[L - 1] == ' ' || d[L - 1] == '\t' || d[L - 1] == '\r' || d[L - 1] == '\n')) L--;
    if (!L || L >= cap) {
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
            LOG("[RED] DM_SAVE is not set (or too long): point it at a writable copy of a save directory; save mounts fail");
        if (cap) b[0] = 0;
        return -1;
    }
    memcpy(b, d, L); b[L] = 0;
    while (L > 1 && b[L - 1] == '/') b[--L] = 0;   // strip trailing slashes (.work / .new are appended at the same level)
    return 1;
}
static int user_save_dir(const void *uid, char *dd, size_t cap) {
    char b[1024];
    if (save_env_dir(b, sizeof b) < 0) { if (cap) dd[0] = 0; return -1; }
    return dm_account_save_dir(uid, b, dd, cap);
}
static int user_save_exists(const void *uid) {   // the first user's save exists from the game's point of view (made at mount, as before); another user's once EnsureSaveData made it
    char dd[1024]; int r = user_save_dir(uid, dd, sizeof dd);
    if (r > 0) return 1;
    if (r < 0) return 0;   /* r125 (04-7): ruta truncada, no existe como tal */
    struct stat st; return stat(dd, &st) == 0 && S_ISDIR(st.st_mode);
}
HLE_FORCE("_ZN2nn2fs14EnsureSaveDataERKNS_7account3UidE", "fsp-srv; the user's save directory (the first user's is made at mount time)", Result, h_fs_EnsureSave, const void *uid) {
    char dd[1024];
    if (user_save_dir(uid, dd, sizeof dd) == 0 && mkdir(dd, 0755) == 0)   /* r125 (04-7) */ LOG("fs save data of another user made: %s", dd);
    return RES_OK;
}
// Another application's save data (Tears of the Kingdom asks by application ID and would mount it read-only): the host keeps only this game's own saves, one per user
HLE_FORCE("_ZN2nn2fs18IsSaveDataExistingENS_13ApplicationIdERKNS_7account3UidE", "fsp-srv; only this game's own save data exists, a user's once made", int, h_fs_SaveExisting, uint64_t app, const void *uid) {
    if (!app) app = DM_GAME_PROGRAM_ID;
    int r = app == DM_GAME_PROGRAM_ID && user_save_exists(uid);
    LOG("fs asks whether save data exists: program %016llx → %s", (unsigned long long)app, app != DM_GAME_PROGRAM_ID ? "another program, no" : r ? "this game, yes" : "this game, not for this user yet");
    return r;
}
HLE_FORCE("_ZN2nn2fs21MountSaveDataReadOnlyEPKcNS_13ApplicationIdERKNS_7account3UidE", "fsp-srv; mount this program's committed save read-only; another program's: none", Result, h_fs_MountSaveRO, const char *name, uint64_t app, const void *uid) { FS_SNAP_NAME(name, RES_FAIL);
    if (!app) app = DM_GAME_PROGRAM_ID;
    dm_thread_service_request();
    if (app != DM_GAME_PROGRAM_ID) {
        LOG("[RED] fs read-only mount of another program's save data %s: program %016llx, the host has none", name, (unsigned long long)app);
        return RES_TARGET_NOT_FOUND;
    }
    char dd[1024]; struct stat st;
    if (user_save_dir(uid, dd, sizeof dd) < 0) return RES_TARGET_NOT_FOUND;   /* r125 (04-7) */
    if (stat(dd, &st) || !S_ISDIR(st.st_mode)) return RES_TARGET_NOT_FOUND;
    return mount_ex(name, dd, 1, 0, 1);
}
HLE_FORCE("_ZN2nn2fs13MountSaveDataEPKcRKNS_7account3UidE", "fsp-srv; save data → the user's host directory (DM_SAVE for the first user)", Result, h_fs_MountSave, const char *name, const void *uid) { FS_SNAP_NAME(name, RES_FAIL); dm_thread_service_request();
    dm_thread_save_request();   // #299
    // No default directory: silently landing on a directory with no characters distorts the "character select" measurement (this once caused a misjudgment). Runs always use a fresh copy of save_ref
    char dd[1024];
    int usr = user_save_dir(uid, dd, sizeof dd);
    if (usr < 0) { LOG("[RED] fs MountSaveData: the save path does not fit, not mounted"); return RES_FAIL; }   /* r125 (04-7) */
    if (usr)
        save_sync_mount(dd, DM_GAME_ID);   // DM_SAVE_SYNC: the cloud's save comes in before the work directory is cloned from the committed one (save_sync.h)
    else { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("fs save data of another user: %s (save sync, DM_SAVE_SYNC, covers the first user's save only)", dd); }   /* r175 (04-4): once plano entre MountSaveData concurrentes */
    return mount_ex(name, dd, 0, 1, 0);
}
// Device save data: one save for the console instead of one per user. Animal Crossing: New Horizons keeps its island there (3.0.3's main mounts no account save data at all); the host
// has one player, so it is the host save directory with its transaction, as the account save. Its size and extension follow the account save's.
// A game that mounts both is given two saves, as on Horizon: the device save is <DM_SAVE>_device, a transaction of its own. Mario Kart 8 Deluxe mounts CommonSave (device) and then
// UserSave (account, main+0x8b0c84), and at boot its save manager deletes CommonSave:/userdata.dat (main+0x8b1910, through its file device's DeleteFile); in one shared directory that
// was UserSave's own userdata.dat, so every boot started a new save. Decided by main's imports: of the games on hand only this one imports both, and ACNH's islands stay where they are
HLE_FORCE("_ZN2nn2fs19MountDeviceSaveDataEPKc", "fsp-srv; device save data → the host save directory (one player, as the account save), or a save of its own when main mounts account save data too", Result, h_fs_MountDeviceSave, const char *name) { FS_SNAP_NAME(name, RES_FAIL); dm_thread_service_request();
    dm_thread_save_request();   // #299
    if (!dm_game_imports("_ZN2nn2fs13MountSaveData")) return h_fs_MountSave(name, NULL);
    char dd[1024];
    if (save_env_dir(dd, sizeof dd) < 0) return RES_FAIL;   /* r145 (04-4) */
    save_sync_mount(dd, DM_GAME_ID);   // the cloud's save holds both, so it comes in at whichever of the two mounts first
    /* r201 (04-1): strlcat sin comprobar: con DM_SAVE cerca de 1024,
     * "_device" se truncaba y el device save montaba el mismo
     * directorio que el de cuenta (lo que este sufijo separa). */
    if (strlcat(dd, "_device", sizeof dd) >= sizeof dd) { LOG("[RED] fs: DM_SAVE too long for the device save directory; not mounted"); return RES_FAIL; }
    return mount_ex(name, dd, 0, 1, 0);
}
HLE_FORCE("_ZN2nn2fs21GetDeviceSaveDataSizeEPlS1_", "fsp-srv; device save data size: 256 MB data + 256 MB journal", Result, h_fs_DeviceSaveSize, int64_t *size, int64_t *journal) { return h_fs_SaveSize(size, journal, NULL); }
HLE_FORCE("_ZN2nn2fs20ExtendDeviceSaveDataEll", "fsp-srv; extend device save data: the host directory has no size limit", Result, h_fs_ExtendDeviceSave, int64_t size, int64_t journal) { return h_fs_ExtendSave(NULL, size, journal); }
// The restore flag marks save data the system restored from a backup (cloud save data backup), which a game may check once and then clear with the commit option below; the host never restores
HLE_FORCE("_ZN2nn2fs22GetSaveDataRestoreFlagEPbPKc", "fsp-srv; save data restored from a backup: never", Result, h_fs_RestoreFlag, uint8_t *out, const char *name) { if (!name) FS_LOG("[RED] fs::GetSaveDataRestoreFlag with no mount name: answering never-restored anyway"); uint8_t z = 0; return fs_put(out, &z, 1) ? RES_OK : RES_FAIL; } /* r187 (04-7) */   /* r130 (04-1) */
static _Atomic uint64_t g_save_commits;   // number of successful commits (used by the front end when going to background to wait for "the game's current save has been committed")
// save watch (DM_SAVE_WATCH, DM_SAVE_DUMP_AFTER)
static _Atomic uint64_t g_last_commit_ns;   // when the last commit ended (save_watch)
// A save that never ends: the game's save manager writes its files, then waits for something before (or after) it Commits, and its saving icon stays on. The host log shows nothing then: every
// request the game made was answered. This thread watches the save transactions and dumps what every guest thread is waiting on (the same dump as DM_CTL dump, crash.c), once, when
//   - a transaction has had writes for DM_SAVE_WATCH seconds (default 0 = off; 10 for a diagnostic run) and no Commit, and again at five times that; or
//   - DM_SAVE_DUMP_AFTER=<s> (default 0, off): s seconds after each commit, to see a save manager that waits after its Commit.
// It only reads and logs. The dump suspends each thread for a moment, so the second switch is for a run made to find the cause.
static void *save_watch_main(void *arg) {
    (void)arg;
    const char *e = getenv("DM_SAVE_WATCH"), *a = getenv("DM_SAVE_DUMP_AFTER"); long lim = 0, aft = 0;   /* r121 (04-5): atol laxo */
    if (e && *e && !fs_env_num(e, 2592000, &lim)) { LOG("[RED] DM_SAVE_WATCH: not seconds; watch off"); lim = 0; }   /* r201 (04-5): el valor crudo se ecoaba entero (controles forjaban lineas) */
    if (a && *a && !fs_env_num(a, 2592000, &aft)) { LOG("[RED] DM_SAVE_DUMP_AFTER: not seconds; off"); aft = 0; }   /* r201 (04-5) */
    if (lim <= 0 && aft <= 0) return NULL;
    uint64_t seen_w[MAX_MOUNT] = {0}, seen_w2[MAX_MOUNT] = {0}, seen_c = 0; int after_done = 1;
    for (;;) {
        sleep(1);
        uint64_t now = plat_clock_ns(CLOCK_MONOTONIC);
        for (int i = 0; lim > 0 && i < g_nmnt && i < MAX_MOUNT; i++) {
            if (g_mnt[i].txn_root != i || !g_mnt[i].commit[0]) continue;
            uint64_t fw = atomic_load(&g_mnt[i].first_write_ns);
            if (!fw || now < fw) continue;
            uint64_t age = (now - fw) / 1000000000ull;
            if ((long)age >= lim && seen_w[i] != fw) { seen_w[i] = fw;
                LOG("[RED] save: %s has had save writes for %llu s and no Commit (%d save writes, %llu commits so far): thread state follows", g_mnt[i].name, (unsigned long long)age, atomic_load(&g_save_writes), (unsigned long long)atomic_load(&g_save_commits));
                crash_dump_now("save writes without Commit"); }
            else if ((long)age >= lim * 5 && seen_w2[i] != fw) { seen_w2[i] = fw;
                LOG("[RED] save: %s still has no Commit after %llu s: thread state follows", g_mnt[i].name, (unsigned long long)age);
                crash_dump_now("save writes without Commit, again"); }
        }
        uint64_t c = atomic_load(&g_save_commits);
        if (aft > 0 && c != seen_c) { seen_c = c; after_done = 0; }
        if (aft > 0 && !after_done) { uint64_t lc = atomic_load(&g_last_commit_ns);
            if (lc && now >= lc && (long)((now - lc) / 1000000000ull) >= aft) { after_done = 1;
                LOG("save: %ld s since commit #%llu: thread state follows (DM_SAVE_DUMP_AFTER)", aft, (unsigned long long)c);
                crash_dump_now("after a save commit"); } }
    }
    return NULL;
}
/* r242 (04-1): r200 logueo el fallo de crear el hilo, pero el
 * pthread_once lo dejaba sin watch para todo el proceso: un
 * EAGAIN transitorio en la primera escritura de save apagaba
 * DM_SAVE_WATCH/DM_SAVE_DUMP_AFTER pedidos. Sin once: se
 * reintenta en la siguiente escritura hasta arrancar (log una
 * vez); ya arrancado, una carga atomica por escritura. */
static _Atomic int g_save_watch_started;
static void save_watch_start(void) {
    if (atomic_load_explicit(&g_save_watch_started, memory_order_acquire)) return;
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static int said;
    pthread_mutex_lock(&mu);
    if (!atomic_load_explicit(&g_save_watch_started, memory_order_relaxed)) {
        pthread_t t; pthread_attr_t at;
        int bad = pthread_attr_init(&at);
        if (!bad) { pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED); bad = pthread_create(&t, &at, save_watch_main, NULL); pthread_attr_destroy(&at); }
        if (bad) { if (!said) { said = 1; LOG("[RED] save watch: cannot start the watch thread yet; retrying on the next save write"); } }
        else atomic_store_explicit(&g_save_watch_started, 1, memory_order_release);
    }
    pthread_mutex_unlock(&mu);
}
uint64_t dm_fs_commit_count(void) { return atomic_load(&g_save_commits); }
// The cloud sender's copy of a committed save (save_sync.c): a Commit holds both locks for its clone and swap, so the clone taken under them is one whole committed version
int dm_fs_clone_committed(const char *dir, const char *to) {
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int r, e;
    if (save_journal_pending(dir)) { r = -1; e = EIO; } else { r = plat_clone_tree(dir, to); e = errno; }   // never upload the half state of a commit that failed after its marker
    pthread_mutex_unlock(&g_lock);
    errno = e; return r;
}
// Both Commit overloads share this transaction engine. Caller holds the path
// and mount locks; front-end failure notification is delivered after unlocking.
static Result commit_mount_locked(int i, int *notify_error) {
    int txn = g_mnt[i].txn_root;
    if (txn < 0 || txn >= g_nmnt) return RES_FAIL;
    pthread_once(&g_txn_lock_once, txn_locks_init);
    // save watch (DM_SAVE_WATCH, DM_SAVE_DUMP_AFTER)
    uint64_t tl0 = plat_clock_ns(CLOCK_MONOTONIC);
    pthread_rwlock_wrlock(&g_txn_lock[txn]);
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = &g_txn_lock[txn];
    { uint64_t w = (plat_clock_ns(CLOCK_MONOTONIC) - tl0) / 1000000; if (w >= 500) LOG("save commit: waited %llu ms for a save write in progress", (unsigned long long)w); }
    uint64_t tc1 = plat_clock_ns(CLOCK_MONOTONIC), tw0 = atomic_exchange(&g_mnt[txn].first_write_ns, 0);
    int perr = atomic_exchange(&g_mnt[txn].poison, 0);
    if (perr) {                                                         // a write failed in this transaction: refuse the commit, discard the working directory
        char torn[512] = ""; size_t tl = 0; DIR *d0 = opendir(g_mnt[i].dir); struct dirent *e0;   // record files truncated to 0 bytes (the damage that would enter the save if committed as usual)
        while (d0 && (e0 = readdir(d0))) {
            if (e0->d_name[0] == '.') continue;
            char sub[1300]; snprintf(sub, sizeof sub, "%s/%s", g_mnt[i].dir, e0->d_name); DIR *d1 = opendir(sub); struct dirent *e1;
            while (d1 && (e1 = readdir(d1))) { char f[1600]; struct stat st; snprintf(f, sizeof f, "%s/%s", sub, e1->d_name);
                if (e1->d_name[0] != '.' && !stat(f, &st) && S_ISREG(st.st_mode) && !st.st_size && tl + strlen(e0->d_name) + strlen(e1->d_name) + 3 < sizeof torn)
                    tl += snprintf(torn + tl, sizeof torn - tl, " %s/%s", e0->d_name, e1->d_name); }
            if (d1) closedir(d1);
        }
        if (d0) closedir(d0);
        int nopen = 0; uint16_t token = (uint16_t)(txn + 1);
        for (int k = 0; k < 65536; k++) nopen += atomic_load(&g_ftxn[k]) == token;   // these handles point into the deleted old working directory after re-cloning
        // First clone the committed version into a sibling temporary directory; once that succeeds, atomically swap it with the tainted work directory and delete the swapped-out one. If any step fails, do not exit: the work directory stays and the "tainted" mark is put back
        // (the next commit is refused again and recloning is retried); the committed version is unchanged (before, the work directory was deleted first and then recloned, and a failed clone called die, so with a full disk the process exited and the work directory was gone)
        char re[1100]; snprintf(re, sizeof re, "%s.re", g_mnt[i].dir); int rerr = 0, sr;
        if (!access(re, F_OK) && rm_tree(re)) rerr = errno ? errno : EIO;
        else if (save_journal_pending(g_mnt[i].commit)) rerr = EIO;   // an unfinished journal: the commit folder is a mix until it is finished, so no reclone from it (the work directory stays tainted)
        else if (dm_fs_test_fail("reclone") || plat_clone_tree(g_mnt[i].commit, re)) { rerr = errno ? errno : EIO; rm_tree(re); }
        else if ((sr = plat_rename_swap(re, g_mnt[i].dir))) { rerr = errno ? errno : EIO; if (sr != -2) rm_tree(re); }   // -2 keeps re for its journal
        else rm_tree(re);                                               // the swapped-out tainted work directory
        if (rerr) { save_poison_txn(txn, perr); LOG("[RED] save transaction: recloning the work directory failed errno=%d -- the work directory is left as it is and stays tainted (the next commit is refused again and retries), the committed version is unchanged", rerr); }
        LOG("[RED] save commit refused: a save write failed in this transaction errno=%d (0-byte files in the work directory: %s); the committed version is unchanged, the work directory %s%s", perr, tl ? torn + 1 : "none", rerr ? "could not be recloned (see the previous line)" : "was recloned from the committed version", nopen ? "; [RED] save files are still open" : "");
        *notify_error = perr;
        return RES_FAIL;
    }
    char neu[1100]; snprintf(neu, sizeof neu, "%s.new", g_mnt[i].commit);
    Result r = RES_OK; int sr;
    // a game can retry thousands of times. Keep trying recovery, but don't bury the original error in identical warnings.
    int pending = save_journal_pending(g_mnt[i].commit);
    if (pending && !g_mnt[txn].journal_reported)
        LOG("[RED] save commit: an earlier commit's journal (%s.pend1 / .pend2) could not be finished; commits are refused until recovery succeeds", g_mnt[i].commit);
    g_mnt[txn].journal_reported = pending;
    if (pending) r = RES_FAIL;
    else if (!access(neu, F_OK) && rm_tree(neu)) { LOG("[RED] save commit: cannot clear the %s left over errno=%d (committed version unchanged)", neu, errno); r = RES_FAIL; }
    else if (plat_clone_changed(g_mnt[i].dir, g_mnt[i].commit, neu)) {   // a copy of what changed (#571)
        LOG("[RED] save commit: clonefile %s failed errno=%d (committed version unchanged)", neu, errno); r = RES_FAIL; }
    else if ((sr = plat_rename_swap(neu, g_mnt[i].commit))) {   // -2: failed after the journal marker, so neu stays for the roll-forward
        LOG("[RED] save commit: %s errno=%d", sr == -2 ? "the in-place update failed after its journal marker (it is finished at the next commit or mount)" : "atomic swap failed (committed version unchanged)", errno);
        if (sr != -2) rm_tree(neu);
        r = RES_FAIL; }
    else rm_tree(neu);                                                  // what the swap left in .new (empty on Android, the old version on the Mac)
    // Timing readouts (integer microseconds, no floating point): how long the clone + atomic swap took; how long in total from this transaction's first save write to the end of the commit (the game writing files + the commit; 0 = no save write in this transaction)
    static int n; if (r == RES_OK) { uint64_t tc2 = plat_clock_ns(CLOCK_MONOTONIC);
        LOG("save commit #%d: %s swapped atomically into %s (%d save writes so far) (clone + swap %llu us, since this transaction's first write %llu us)", ++n, g_mnt[i].dir, g_mnt[i].commit, atomic_load(&g_save_writes),
            // save watch (DM_SAVE_WATCH, DM_SAVE_DUMP_AFTER)
            (unsigned long long)((tc2 - tc1) / 1000), (unsigned long long)(tw0 ? (tc2 - tw0) / 1000 : 0)); atomic_fetch_add(&g_save_commits, 1); atomic_store(&g_last_commit_ns, tc2);
        save_sync_committed();   // wakes the cloud sender, which clones the committed save through dm_fs_clone_committed above (save_sync.h)
    }
    return r;
}
HLE_FORCE("_ZN2nn2fs6CommitEPKc", "fsp-srv; transactional save: the whole work directory tree is cloned, then swapped atomically with the committed directory (renamex_np RENAME_SWAP)", Result, h_fs_Commit, const char *name) { FS_SNAP_NAME(name, RES_INVALID_MOUNT_NAME); dm_thread_service_request();
    if (!name || !*name) return RES_INVALID_MOUNT_NAME;   // an empty name would match an entry an Unmount freed
    dm_thread_save_request();   // #299
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int i = 0; while (i < g_nmnt && strcmp(g_mnt[i].name, name)) i++;
    /* r246 (04-1): un nombre no montado devolvia RES_OK en silencio,
     * como un mount no transaccional: el guest creia guardada la
     * partida y el commit no habia ido a ninguna parte, mientras la
     * forma de lista ya fallaba con el mismo nombre. Solo el mount
     * existente sin transaccion sigue en OK. */
    if (i == g_nmnt) { pthread_mutex_unlock(&g_lock); FS_LOG("[RED] fs::Commit %s: not a mounted name, nothing committed", name); return RES_FAIL; }
    if (!g_mnt[i].commit[0]) { pthread_mutex_unlock(&g_lock); return RES_OK; }   // non-transactional mount: nothing to commit
    dm_mod_save_commit_extra(name, g_mnt[i].dir);   // a mod library's own file joins this commit (hle_mod.c)
    int notify_error = 0; Result r = commit_mount_locked(i, &notify_error);
    pthread_mutex_unlock(&g_lock);
    if (notify_error) front_save_failed(notify_error);
    return r;
}
// A mount list is atomic only when every name addresses the same host backing
// transaction. Validate the whole list first. Independent save trees cannot be
// swapped atomically together, so refuse them without publishing either tree.
// Writable mounts without a transaction (cache / temporary storage, journaled on
// Horizon) are already on disk: skipped, as the single-name Commit returns OK.
HLE_FORCE("_ZN2nn2fs6CommitEPKPKci", "fsp-srv; commit a validated mount list sharing one host save transaction; independent multi-save commits are unsupported", Result, h_fs_CommitList, const char *const *names, int count) { dm_thread_service_request();
    dm_thread_save_request();   // #299
    if (count < 0 || count > MAX_MOUNT || (count && !names)) return RES_FAIL;
    if (!count) return RES_OK;
    /* r131 (04-2): el array names[] y cada cadena guest se leian en
     * sitio (names[k], *names[k], strnlen, strcmp): foto acotada del
     * array y de cada nombre antes de tocar estado. */
    const char *names_g[MAX_MOUNT]; char names_h[MAX_MOUNT][32]; const char *names_snap[MAX_MOUNT];
    if (plat_mem_read((uint64_t)(uintptr_t)names, names_g, (size_t)count * sizeof *names_g)) return RES_FAIL;
    for (int k = 0; k < count; k++) {
        if (!fs_snap_str(names_g[k], names_h[k], sizeof names_h[k])) return RES_FAIL;
        names_snap[k] = names_h[k];
    }
    names = names_snap;
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int target = -1, notify_error = 0; Result r = RES_FAIL;
    for (int k = 0; k < count; k++) {
        if (!names[k] || !*names[k] || strnlen(names[k], sizeof g_mnt[0].name) == sizeof g_mnt[0].name) goto out;
        int i = 0; while (i < g_nmnt && strcmp(g_mnt[i].name, names[k])) i++;
        if (i == g_nmnt || g_mnt[i].ro) goto out;
        if (!g_mnt[i].commit[0]) continue;
        if (target >= 0 && (strcmp(g_mnt[target].commit, g_mnt[i].commit) || strcmp(g_mnt[target].dir, g_mnt[i].dir))) {
            LOG("[RED] Commit mount list spans independent host saves; refused without a partial commit");
            goto out;
        }
        if (target < 0) target = i;
    }
    /* r260 (05-1): el Commit de un nombre llama al hook de
     * mods antes de comprometer (dm_mod_save_commit_extra:
     * el records de cups extra entra en la partida), pero
     * el de lista no: un juego que compromete por lista
     * guardaba su partida con el records anterior y los
     * de esta sesion se perdian en silencio con RES_OK.
     * Mismo hook, una vez por nombre transaccional de la
     * lista ya validada (sin repetir un nombre duplicado),
     * antes del commit como en el de un nombre. */
    if (target >= 0) {
        for (int k = 0; k < count; k++) {
            int dup = 0;
            for (int j = 0; j < k; j++) if (!strcmp(names[j], names[k])) dup = 1;
            if (dup) continue;
            int i = 0; while (i < g_nmnt && strcmp(g_mnt[i].name, names[k])) i++;
            /* Tambien un nombre sin transaccion de la lista: la
             * transaccion compartida compromete su partida igual
             * (p. ej. UserSave) y el hook juzga por nombre. */
            if (i < g_nmnt) dm_mod_save_commit_extra(names[k], g_mnt[i].dir);
        }
    }
    r = target < 0 ? RES_OK : commit_mount_locked(target, &notify_error);
out:
    pthread_mutex_unlock(&g_lock);
    if (notify_error) front_save_failed(notify_error);
    return r;
}
// The overload with a CommitOption (Animal Crossing: New Horizons 3.0.3): its only flag clears the restore flag, which the host never sets
HLE_FORCE("_ZN2nn2fs6CommitEPKcRKNS0_12CommitOptionE", "fsp-srv; same as Commit (the option only clears the restore flag)", Result, h_fs_CommitOpt, const char *name, const void *opt) { if (!opt) FS_LOG("[RED] fs::Commit with no CommitOption: committing without the option anyway"); return h_fs_Commit(name); } /* r187 (04-7) */
// SDK 11's old name: CommitSaveData(mount name) is the later Commit (Metroid Dread)
HLE_FORCE("_ZN2nn2fs14CommitSaveDataEPKc", "fsp-srv; same as Commit (SDK 11's old name)", Result, h_fs_CommitSaveData, const char *name) { return h_fs_Commit(name); }
// Unmount frees a non-save mount when its mount_refs reaches 0 (detaching any image to g_imgs[] so the mount slot is immediately reusable while open handles stay valid);
// with more than one user (dm_account_users >= 2), Unmount also frees a save's name (dropping uncommitted writes), while with one user it keeps the save's entry and
// only lets its name be mounted again
HLE_FORCE("_ZN2nn2fs7UnmountEPKc", "fsp-srv; frees a non-save mount (closing its image once open files close); with more than one user, frees a save's name (dropping uncommitted writes)", void, h_fs_Unmount, const char *name) { FS_SNAP_NAME(name, );
    if (!*name) return;
    if (is_save_mount_n(name, strlen(name))) dm_thread_save_request();   // save mount only (#299)
    PATH_LOCK(); pthread_mutex_lock(&g_lock);
    int multi = dm_account_users() >= 2;
    int detach_si = -1, r246_found = 0;   /* r246 (04-1): desmontar un nombre no montado callaba */
    char scratch_dir[sizeof g_mnt[0].dir] = "";   // copied under the lock: a later mount may take the entry
    for (int i = 0; i < g_nmnt; i++) {
        if (strcmp(g_mnt[i].name, name)) continue;
        r246_found = 1;
        if (g_mnt[i].save) {
            g_mnt[i].held = 0;   // the name can be mounted again
            if (!multi) continue;
            LOG("fs unmount %s (save %s)", name, g_mnt[i].commit[0] ? g_mnt[i].commit : g_mnt[i].dir);
            g_mnt[i].name[0] = 0;
        } else {
            if (--g_mnt[i].mount_refs > 0) continue;
            LOG("fs unmount %s (%s)", name, g_mnt[i].dir);
            g_mnt[i].name[0] = 0;
            g_mnt[i].overlay[0] = 0;
            g_mnt[i].img = NULL;
            if (g_mnt[i].scratch) strlcpy(scratch_dir, g_mnt[i].dir, sizeof scratch_dir);
            detach_si = g_mnt[i].img_slot;
            g_mnt[i].img_slot = -1;
        }
    }
    pthread_mutex_unlock(&g_lock);
    if (!r246_found) FS_LOG("[RED] fs::Unmount %s: not a mounted name, nothing unmounted", name);   /* r246 (04-1) */
    if (detach_si >= 0) img_slot_detach(detach_si);
    if (scratch_dir[0] && rm_tree(scratch_dir)) err_res("remove scratch disk", scratch_dir);
}


// ---------- Files ----------
// With DM_FS: the host's time in open(2) and pread(2) for the game, one line every 2 s while it reads (how much of a load the files take; on Android's shared storage each
// open goes through FUSE)
static _Atomic uint64_t g_fst_open_n, g_fst_open_ns, g_fst_read_n, g_fst_read_ns, g_fst_read_b, g_fst_last;
static void fs_stat_note(int read, uint64_t t0, uint64_t bytes) {
    uint64_t t = now_ns(), dt = t - t0;
    if (read) { atomic_fetch_add(&g_fst_read_n, 1); atomic_fetch_add(&g_fst_read_ns, dt); atomic_fetch_add(&g_fst_read_b, bytes); }
    else { atomic_fetch_add(&g_fst_open_n, 1); atomic_fetch_add(&g_fst_open_ns, dt); }
    uint64_t last = atomic_load(&g_fst_last);
    if (g_flag.fs && t - last > 2000000000ull && atomic_compare_exchange_strong(&g_fst_last, &last, t))
        LOG("[fs] up to %.1f s: %llu opens %.0f ms, %llu reads %.1f MB %.0f ms (host time in open / pread, all threads)", (t - g_t0_ns) / 1e9,
            (unsigned long long)atomic_load(&g_fst_open_n), atomic_load(&g_fst_open_ns) / 1e6, (unsigned long long)atomic_load(&g_fst_read_n),
            atomic_load(&g_fst_read_b) / 1048576.0, atomic_load(&g_fst_read_ns) / 1e6);
}
// Cumulative, for the [longframe] line's attribution (nvn_present.c): the host's time in open(2) and pread(2) for the game, all threads
void dm_fs_time(uint64_t *open_ns, uint64_t *read_ns, uint64_t *read_bytes) {
    if (open_ns) *open_ns = atomic_load(&g_fst_open_ns); if (read_ns) *read_ns = atomic_load(&g_fst_read_ns); if (read_bytes) *read_bytes = atomic_load(&g_fst_read_b);
}

// A RomFS image file named *.zs that does not begin with a zstd frame (or a skippable frame) cannot be decompressed. Such a file is served as the substitute the profile key
// romfs_substitute names for it (<damaged path>=<substitute path> pairs, image paths without the mount; DM_ROMFS_SUBST replaces the profile's list), else answered "path not found", as a file
// the dump lacks; one [RED] line names it. Ocarina of Time (Switch 2), the NUP at hand: Tex/CmnTex_Map_Soil_FairyFountain_Floor_D_Nrm.bntx.zs, Tex/Rock_WaterTemple_Gate_M_01_Nrm.bntx.zs and
// Tex/RBake_Scene_GanonStage_G_2_1_d0_t0.bntx.zs begin with 12 KB of zeros (the container's SHA-256 of them matches: they were so when it was packed; whether a retail copy has them is not known). Served as stored, the fairy fountain model that uses
// the first (Model/Land_FairyFountain_Base_A.Land_FairyFountain_Base_A_01.bfres) failed to load, and the OptimizeChangeBanc thread (main+0xf7a0) asked for it again about 22 times a second for
// the whole session: its pass over the 852 entries of the area never ended "all done", so it never went back to its 16 ms sleep (one core, ~980 ms/s, on the Mac and the iPad), and a
// ParallelDecompThread decompressed the 2.4 MB model each time (~750 ms/s). "Not found" fails the model the same way (the game then asks for the .bntx, also missing); the game's own 1x1 flat
// normal map (Tex/Dummy_Flat_Normal_CmnTex_Chara_DetailMap_Nrm.bntx.zs) in its place loads the model once, and both threads go idle: Mac CPU 412% -> 180% (medians of 5-minute runs).
// Checked once per entry, at its first open or entry type (4 bytes); DM_ROMFS_ZSTD_CHECK=0 serves such files as stored
#define IMG_ENT_ZCHECKED 0x10   // in memory only: the zstd head check has run for this entry
#define IMG_ENT_BADZSTD  0x20   // in memory only: ... and found no zstd frame at the start
#ifndef DM_GAME_ROMFS_SUBST
#define DM_GAME_ROMFS_SUBST ""
#endif
// img_subst / img_serve take romfs_img * directly so callers holding a detached image slot ref never touch g_mnt[] after releasing PATH_LOCK()
static int64_t img_subst(romfs_img *img, const char *path, const char **donor, int *dlen) {   // the substitute entry for a damaged path (-1: none named, or not in the image)
    const char *c = strchr(path, ':'), *rest = c ? c + 1 : path, *s = getenv("DM_ROMFS_SUBST");
    while (*rest == '/') rest++;
    if (!s) s = DM_GAME_ROMFS_SUBST;
    size_t rl = strlen(rest);
    while (*s) {
        /* r172 (04-5): los tokens solo se separaban por espacio/
         * tab: el CRLF de env.txt quedaba pegado a la clave o al
         * donor y la sustitucion no casaba. Y el donor truncado a
         * 1023 buscaba otra ruta sin decirlo. */
        while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
        const char *end = s + strcspn(s, " \t\r\n"), *eq = memchr(s, '=', (size_t)(end - s));
        if (eq && (size_t)(eq - s) == rl && !memcmp(s, rest, rl)) {
            char d[1024]; if (end - eq - 1 >= (ptrdiff_t)sizeof d - 1) return -1; snprintf(d, sizeof d, "/%.*s", (int)(end - eq - 1), eq + 1);
            if (donor) { *donor = eq + 1; *dlen = (int)(end - eq - 1); }
            int64_t k = img_find(img, d);
            return k > 0 && img->e[k].type ? k : -1;
        }
        s = end;
    }
    return -1;
}
// The entry to serve for entry k: k itself, a damaged file's substitute, or -1 (answered "not found")
static int64_t img_serve(romfs_img *img, int64_t k, const char *path) {
    img_ent *ent = &img->e[k];
    const char *nm = img->names + ent->name;
    if (!ent->type || ent->nlen <= 3 || memcmp(nm + ent->nlen - 3, ".zs", 3)) return k;   // other files keep their flags as they are
    uint8_t f = __atomic_load_n(&ent->flags, __ATOMIC_ACQUIRE);
    if (f & IMG_ENT_ZCHECKED) return f & IMG_ENT_BADZSTD ? img_subst(img, path, NULL, NULL) : k;
    const char *d = NULL; int dl = 0;
    int64_t sub = img_subst(img, path, &d, &dl);
    if (sub >= 0) {
        LOG("[RED] fs %s is a known damaged file: served as %.*s (romfs_substitute)", path, dl, d);
        __atomic_fetch_or(&ent->flags, (uint8_t)(IMG_ENT_ZCHECKED | IMG_ENT_BADZSTD), __ATOMIC_RELEASE);
        return sub;
    }
    /* r151 (04-3): static pelado con carrera y "false"/" 0" no
     * apagaban (solo el primer byte '0'). Atomico y bool exacto
     * con recorte; basura = defecto (encendido) con linea roja. */
    static _Atomic int on = -1; if (atomic_load_explicit(&on, memory_order_acquire) < 0) { const char *e = getenv("DM_ROMFS_ZSTD_CHECK");
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
        int v = 1;
        if ((en == 1 && e[0] == '0') || (en == 5 && !strncmp(e, "false", 5)) || (en == 3 && !strncmp(e, "off", 3))) v = 0;
        else if (en && !(en == 1 && e[0] == '1') && !(en == 4 && !strncmp(e, "true", 4)) && !(en == 2 && !strncmp(e, "on", 2)))
            LOG("[RED] DM_ROMFS_ZSTD_CHECK: not a boolean (want 1/true/on or 0/false/off); on");
        int exp = -1; atomic_compare_exchange_strong_explicit(&on, &exp, v, memory_order_acq_rel, memory_order_acquire); }
    int on_v = atomic_load_explicit(&on, memory_order_acquire);
    int bad = 0; int64_t r = k;
    if (on_v && ent->b >= 4) {   /* r151 (04-3) */
        uint8_t h[4];
        int got_header = 0;
        if (img->aux && (ent->flags & IMG_ENT_ZSTD)) {
            char why[200] = "";
            const uint8_t *zbytes = nup_z_get(img, ent->a, why, sizeof why);
            if (zbytes) {
                memcpy(h, zbytes, 4);
                nup_z_put(img, ent->a);
                got_header = 1;
            }
        } else if (ent->flags & IMG_ENT_NSP) {   // a file of a dump image has no bytes at the image's descriptor (peanuts_nsp.h)
            got_header = pn_nsp_read(img, ent, 0, h, 4);
        } else {
            got_header = romfs_image_read(img->fd, h, 4, (off_t)ent->a);
        }
        if (got_header) {
            uint32_t mg = (uint32_t)h[0] | (uint32_t)h[1] << 8 | (uint32_t)h[2] << 16 | (uint32_t)h[3] << 24;
            bad = mg != 0xFD2FB528u && (mg & 0xFFFFFFF0u) != 0x184D2A50u;
            if (bad) {
                d = NULL; dl = 0; r = img_subst(img, path, &d, &dl);
                if (r >= 0) LOG("[RED] fs %s is not a zstd stream (begins %02x %02x %02x %02x; damaged): served as %.*s (romfs_substitute)", path, h[0], h[1], h[2], h[3], dl, d);
                else LOG("[RED] fs %s is not a zstd stream (begins %02x %02x %02x %02x; damaged): answered \"not found\"%s (DM_ROMFS_ZSTD_CHECK=0 serves it as stored)", path, h[0], h[1], h[2], h[3], d ? ", its substitute is not in the image" : "");
            }
        }
    }
    __atomic_fetch_or(&ent->flags, (uint8_t)(IMG_ENT_ZCHECKED | (bad ? IMG_ENT_BADZSTD : 0)), __ATOMIC_RELEASE);
    return r;
}

// Xbox button labels (DM_XBOX_LABELS=1, below h_fs_GetFileOpenMode): a font archive the game opens is served patched from memory; -1 when it is not one or the patch did not apply
static int labels_open(const char *path, int mode);
// use detached image slot (si, gen) and img_get_handle_ref without g_path_lock
static void img_ref_cleanup(int *si) { if (*si >= 0) img_put_ref(*si); }
HLE_FORCE("_ZN2nn2fs8OpenFileEPNS0_10FileHandleEPKci", "fsp-srv → open(2)", Result, h_fs_OpenFile, uint64_t *out, const char *path, int mode) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (!mode || (mode & ~(MODE_READ | MODE_WRITE | MODE_APPEND))) FS_LOG("[RED] fs OpenFile mode %#x: bits outside read/write/append (or none) are dropped, GetFileOpenMode answers the kept mode", (unsigned)mode);   /* r206 (04-8): modo 0/desconocido abria READ mudo */
    if (!path || fs_put_u64(out, 0) != RES_OK) return RES_FAIL;   /* r130 (04-2): out probado antes de abrir nada */
    int mi, si = -1; uint16_t gen = 0; int64_t k; uint64_t fst0 = now_ns();
    { int lf = labels_open(path, mode); if (lf >= 0) { g_fmode[lf] = fs_mode_stored(mode); if (fs_put_u64(out, fh_out_fd(lf)) != RES_OK) { g_fmode[lf] = 0; close(lf); return RES_FAIL; }
        /* r260 (04-3): esta apertura salia antes del registro
         * fslog del fd: si el fd reusaba uno anterior, ReadFile
         * nombraba en el log la ruta vieja de otro archivo. */
        fslog_init(); if (g_fslog && lf < 4096) { pthread_mutex_lock(&g_fslog_lock); free(g_fdpath[lf]); g_fdpath[lf] = strdup(path); pthread_mutex_unlock(&g_fslog_lock); }
        return RES_OK; } }   /* r220 (04-5) */
    if (img_path_ref(path, &mi, &k, &si, &gen)) {
        if (k < 0) return err_res("open", path);
        romfs_img *m = g_imgs[si].img;
        if (!m->e[k].type) { img_put_ref(si); return RES_PATH_NOT_FOUND; }
        if (mode & (MODE_WRITE | MODE_APPEND)) { LOG("fs write to a read-only mount: %s", path); img_put_ref(si); return RES_FAIL; }
        img_ent *ent = &m->e[k];   // a damaged file is named once, at its first open
        if ((ent->flags & IMG_ENT_DAMAGED) && !(__atomic_fetch_or(&ent->flags, IMG_ENT_REPORTED, __ATOMIC_RELAXED) & IMG_ENT_REPORTED))
            LOG("[RED] fs %s is marked damaged in its image (it failed a hash check when the image was made); its bytes may be wrong", path);
        if ((k = img_serve(m, k, path)) < 0) { img_put_ref(si); return RES_PATH_NOT_FOUND; }
        ent = &m->e[k];
        if (ent->flags & IMG_ENT_ZSTD) {   // a compressed file of a NUP package: decompressed now, held until CloseFile
            char why[200] = "";
            if (!nup_z_get(m, ent->a, why, sizeof why)) { LOG("[RED] fs %s: cannot decompress it from %s: %s", path, ((nup_aux *)m->aux)->what, why); img_put_ref(si); return RES_FAIL; }
        }
        if (!img_open_register(IMG_HANDLE(si, gen, k))) {   /* r111 */
            if (ent->flags & IMG_ENT_ZSTD) nup_z_put(m, ent->a);
            img_put_ref(si); return RES_FAIL;
        }
        if (fs_put_u64(out, FH_OUT(IMG_HANDLE(si, gen, k))) != RES_OK) {   /* r130 (04-2): handle no entregable, se deshace la apertura */
            if (img_open_claim(IMG_HANDLE(si, gen, k)) && (ent->flags & IMG_ENT_ZSTD)) nup_z_put(m, ent->a);
            img_put_ref(si); return RES_FAIL; }
        fslog_img_open(si, k, path);   // DM_FSLOG names image files (fslog_img_open above)
        if (g_flag.fs) LOG("fs open [%.2fs] %s mode=%d → image entry %lld", (now_ns() - g_t0_ns) / 1e9, path, mode, (long long)k);
        return RES_OK;
    }

    if (is_save_path(path)) dm_thread_save_request();   // save mounts only, after RomFS/image fast path (#299)
    int w = mode & (MODE_WRITE | MODE_APPEND);
    PATH_LOCK(); char hp[1024]; int ro = 0;
    if (!host_path_ex(path, hp, sizeof hp, &ro, w ? 2 : 0) && !(w && !ro && errno == ENOENT && sd_copy_up(path, hp, sizeof hp))) return err_res("path", path);
    if (w) RW();
    /* r105: MODE_APPEND abria sin O_APPEND y WriteFile hacia pwrite al
     * offset: un guest que abre en append y escribe con offset 0 (el
     * contrato de nn::fs: append escribe al final) sobrescribia el
     * principio del archivo. */
    int fd = open(hp, ((mode & (MODE_WRITE | MODE_APPEND)) ? ((mode & MODE_READ) ? O_RDWR : O_WRONLY) | (mode & MODE_APPEND ? O_APPEND : 0) : O_RDONLY) | O_NONBLOCK);   /* r175 (04-3): un FIFO plantado en el mount colgaba OpenFile bajo el path lock sin lector/escritor */
    if (fd < 0) return err_res("open", hp);
    struct stat st; fstat(fd, &st);
    if (!S_ISREG(st.st_mode)) { close(fd); return RES_PATH_NOT_FOUND; }   /* r175 (04-3): como el directorio, un no-regular no es un archivo nn::fs */
    if (fd >= (int)sizeof g_fmode) { close(fd); errno = EMFILE; return err_res("open", hp); }   /* r81: fd>=65536 mataba el host; EMFILE al guest, como labels_open */
    g_fmode[fd] = fs_mode_stored(mode);
    if (fs_put_u64(out, fh_out_fd(fd)) != RES_OK) { g_fmode[fd] = 0; close(fd); return RES_FAIL; }   /* r130 (04-2); r220 (04-5) */
    { const char *c = strchr(path, ':'); size_t ln = c ? (size_t)(c - path) : 0; uint16_t token = 0;
      for (int i = 0; c && i < g_nmnt; i++) if (strlen(g_mnt[i].name) == ln && !strncmp(g_mnt[i].name, path, ln) && g_mnt[i].txn_root >= 0) { token = (uint16_t)(g_mnt[i].txn_root + 1); break; }
      atomic_store(&g_ftxn[fd], token); }
    fslog_init();
    if (g_fslog && fd < 4096) { pthread_mutex_lock(&g_fslog_lock); free(g_fdpath[fd]); g_fdpath[fd] = strdup(path); pthread_mutex_unlock(&g_fslog_lock); }
    fs_stat_note(0, fst0, 0);
    if (g_flag.fs) LOG("fs open [%.2fs] %s mode=%d → fd %d", (now_ns() - g_t0_ns) / 1e9, path, mode, fd);
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs8ReadFileEPmNS0_10FileHandleElPvm", "fsp-srv → pread(2)", Result, h_fs_ReadFile, size_t *out, uint64_t h, int64_t off, void *buf, size_t sz) { dm_thread_service_request(); h = FH_IN(h);
    if (!out) return RES_FAIL;   /* r111 */
    /* r111: offset negativo: en imagen era exito con 0 bytes y en
     * host fd pread fallaba; el mismo API, dos semanticas. Falla
     * en los dos, como pread. Y un offset+sz que desborda int64
     * se acota antes del bucle (base+off+got era UB). */
    if (off < 0) { if (fs_put_size(out, 0) != RES_OK) FS_LOG("[RED] fs ReadFile: the zero bytes-read out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r130 (04-3); r162 (04-4): out de fallo mudo (este y los tres siguientes) */
    /* r253 (04-5): con sz > INT64_MAX el cast (int64_t)(sz-1)
     * salia negativo y INT64_MAX menos ese negativo desbordaba
     * con signo (UB) en la propia guarda. Comparacion en
     * uint64, mismo umbral y mismo recorte que antes. */
    if (!IMG_H(h) && sz && (uint64_t)(sz - 1) > (uint64_t)(INT64_MAX - off)) sz = (size_t)(INT64_MAX - off);
    if (!h) { if (fs_put_size(out, 0) != RES_OK) FS_LOG("[RED] fs ReadFile: the zero bytes-read out is not writable: the guest keeps its previous count"); return RES_FAIL; }   // a file handle is an fd; 0 is stdin and never a file the game opened: the null handle the game keeps using after a failed open
    if (!IMG_H(h) && !fs_fd_ok(h)) { if (fs_put_size(out, 0) != RES_OK) FS_LOG("[RED] fs ReadFile: the zero bytes-read out is not writable: the guest keeps its previous count"); return RES_FAIL; }   // a forged/stale handle names no file the game opened
    size_t got = 0; int reprep = 0, fd = (int)h; int64_t base = 0;
    int img_si __attribute__((cleanup(img_ref_cleanup))) = -1;   // detached image slot ref
    if (IMG_H(h)) {   // an image entry: read the image's descriptor at the entry's offset, never past its end
        // use detached image slot g_imgs[img_si] without g_path_lock
        uint32_t img_k = 0;
        if (!img_get_handle_ref(h, &img_si, &img_k)) { if (fs_put_size(out, 0) != RES_OK) FS_LOG("[RED] fs ReadFile: the zero bytes-read out is not writable: the guest keeps its previous count"); return RES_FAIL; }
        romfs_img *m = g_imgs[img_si].img;
        const img_ent *x = &m->e[img_k];
        fd = m->fd; base = (int64_t)x->a;
        sz = off < 0 || (uint64_t)off >= x->b ? 0 : (size_t)(x->b - off) < sz ? (size_t)(x->b - off) : sz;
        if (x->flags & IMG_ENT_ZSTD) {   // a compressed NUP file: its decompressed bytes, held by the open (one more reference for this read, in case the game reads a closed handle)
            char why[200] = ""; uint64_t f0 = now_ns();
            const uint8_t *src = nup_z_get(m, x->a, why, sizeof why);
            if (!src) { LOG("[RED] fs ReadFile: cannot decompress a file of %s: %s", ((nup_aux *)m->aux)->what, why); return RES_FAIL; }
            dm_guest_write_prepare(buf, sz);
            /* r130 (04-3): memcpy sobre el buf guest en sitio: un
             * destino corto/solo-lectura tumbaba el host. Copia
             * acotada por trozos; si no cabe, fallo. */
            int wok = 1;
            for (size_t done = 0; done < sz;) { size_t chunk = sz - done > (64u << 10) ? (64u << 10) : sz - done;
                if (plat_mem_write((uint64_t)(uintptr_t)((uint8_t *)buf + done), src + off + done, chunk)) { wok = 0; break; } done += chunk; }
            nup_z_put(m, x->a);
            if (!wok) return RES_FAIL;
            fs_stat_note(1, f0, sz);
            return fs_put_size(out, sz);
        }
        // a file of a dump image (peanuts_nsp.h): its bytes come from the NCA section reader (decrypted, patched and decompressed as read), by any
        // number of threads at once. A read that fails (the dump gone, a damaged block) is a red line, the first eight times, and a failed read to the game.
        // A destination the graphics layer write-protected again during the read (EFAULT, as in the pread loop below) is prepared and read again
        if (x->flags & IMG_ENT_NSP) {
            uint64_t f0 = now_ns();
            uint8_t stage[FS_STAGE];   /* r132 (04-1): staging host, nunca el buf guest al lector NSP */
            for (size_t done = 0; done < sz;) {
                size_t chunk = sz - done > FS_STAGE ? FS_STAGE : sz - done;
                if (!pn_nsp_read(m, x, (uint64_t)off + done, stage, chunk)) {
                    static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] fs ReadFile: cannot read %zu bytes at %lld of a file of the dumps (%s): %s", sz, (long long)off, pn_nsp_describe(m), pn_nsp_last_error());   /* r168 (04-6) */
                    return RES_FAIL;
                }
                if (!fs_deliver(buf, done, stage, chunk)) { errno = EFAULT; return err_res("pread", "fd"); }
                done += chunk;
            }
            fs_stat_note(1, f0, sz);
            if (fs_put_size(out, sz) != RES_OK) return RES_FAIL;   /* r130 (04-3) */
            if (g_fslog) { pthread_mutex_lock(&g_fslog_lock); if (g_fslog) fslog_check(fprintf(g_fslog, "%.4f\t%s\t%lld\t%zu\t%p\n", (now_ns() - g_t0_ns) / 1e9, fslog_clean(fslog_img_path(h)), (long long)off, sz, buf)); pthread_mutex_unlock(&g_fslog_lock); }   /* r243 (04-5) */
            return RES_OK;
        }

    }
    if (!IMG_H(h) && atomic_load(&g_ftxn[(int)h])) dm_thread_save_request();   // save fd only (#299)
    uint64_t fst0 = now_ns();
    /* r132 (04-1): pread a staging host y entrega acotada por trozo
     * (fs_deliver reprepara paginas dirty como el EFAULT de antes);
     * lecturas parciales/EOF/EINTR y el out final, como antes. */
    uint8_t stage[FS_STAGE];
    while (got < sz) {
        size_t want = sz - got > FS_STAGE ? FS_STAGE : sz - got;
        ssize_t r = pread(fd, stage, want, base + off + got);
        if (r < 0) { if (errno == EINTR) continue; return err_res("pread", "fd"); }
        if (r == 0) break;
        if (!fs_deliver(buf, got, stage, (size_t)r)) {
            uint64_t ra = (uint64_t)(uintptr_t)((uint8_t *)buf + got), rs = 0; int prot = -1;
            int kr = plat_mem_region(ra, &ra, &rs, &prot);
            LOG("[RED] fs ReadFile into %p+%#zx failed at +%#zx (EFAULT): VM region %#lx+%#lx protection %d%s", buf, sz, got, (unsigned long)ra, (unsigned long)rs, !kr ? prot : -1, !kr ? "" : " (none)");
            errno = EFAULT; return err_res("pread", "fd"); }
        got += r;
        reprep = 0;   // cap consecutive zero-progress EFAULTs per offset, not total retries across a large read during unplace bursts (#1444)
    }
    (void)reprep;
    fs_stat_note(1, fst0, got);   /* r130 (04-3): el out se entrega al final, acotado */
    if (g_fslog) { pthread_mutex_lock(&g_fslog_lock);
        static int hash_on = -1; if (hash_on < 0) { const char *e = getenv("DM_FSLOG_HASH");
            /* r150 (04-7): "false"/"0\r\n"/basura encendian el hash. Bool exacto con recorte. */
            if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
            size_t en = e ? strlen(e) : 0;
            while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
            hash_on = (en == 1 && e[0] == '1') || (en == 4 && !strncmp(e, "true", 4)) || (en == 2 && !strncmp(e, "on", 2)); }   // DM_FSLOG_HASH=1: append a column with the FNV-1a 64 of the content read (to compare whether the bytes read from two resource packs match)
        uint64_t fh = 0xcbf29ce484222325ull;   /* r131 (04-7): el hash DM_FSLOG_HASH leia buf guest en sitio tras pread; por trozos acotados, ilegible corta el hash */
        if (hash_on) { uint8_t hb[4096]; for (size_t i = 0; i < got;) { size_t c = got - i > sizeof hb ? sizeof hb : got - i; if (plat_mem_read((uint64_t)(uintptr_t)buf + i, hb, c)) break; for (size_t j = 0; j < c; j++) fh = (fh ^ hb[j]) * 0x100000001b3ull; i += c; } }
        if (g_fslog && hash_on) fslog_check(fprintf(g_fslog, "%.4f\t%s\t%lld\t%zu\t%p\t%016llx\n", (now_ns() - g_t0_ns) / 1e9, fslog_clean(IMG_H(h) ? fslog_img_path(h) : (int)h < 4096 && g_fdpath[(int)h] ? g_fdpath[(int)h] : "?"), (long long)off, got, buf, (unsigned long long)fh));   // image paths (fslog_img_path); r243 (04-5)
        else if (g_fslog) fslog_check(fprintf(g_fslog, "%.4f\t%s\t%lld\t%zu\t%p\n", (now_ns() - g_t0_ns) / 1e9, fslog_clean(IMG_H(h) ? fslog_img_path(h) : (int)h < 4096 && g_fdpath[(int)h] ? g_fdpath[(int)h] : "?"), (long long)off, got, buf));   // image paths (fslog_img_path)
        pthread_mutex_unlock(&g_fslog_lock); }
    if (g_flag.fs) {   // Read metering: print a line every 64 MiB accumulated or every 1000 reads
        static uint64_t n, bytes, next_b = 64 << 20; static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
        pthread_mutex_lock(&m); n++; bytes += got;
        if (bytes >= next_b || n % 1000 == 0) { LOG("fs read total: %llu reads %.1f MiB (this one: fd %d offset %#llx length %#zx)", n, bytes / 1048576.0, (int)h, off, got); if (bytes >= next_b) next_b += 64 << 20; }
        pthread_mutex_unlock(&m);
    }
    return fs_put_size(out, got);
}
HLE_FORCE("_ZN2nn2fs9WriteFileENS0_10FileHandleElPKvmRKNS0_11WriteOptionE", "fsp-srv → pwrite(2)", Result, h_fs_WriteFile, uint64_t h, int64_t off, const void *buf, size_t sz, const void *opt) { dm_thread_service_request(); h = FH_IN(h);
    if (!h || IMG_H(h) || !fs_fd_ok(h)) return RES_FAIL;
    int fd = (int)h; uint16_t token = atomic_load(&g_ftxn[fd]); int txn = token ? token - 1 : -1;
    int append = (g_fmode[fd] & MODE_APPEND) != 0;   // r105: append escribe al final, el offset no manda
    /* r111: offset negativo (no append) u offset+sz desbordando
     * int64: pwrite fallaba o el off+put del bucle era UB tras una
     * escritura parcial enorme. Se rechaza antes de escribir. */
    /* r253 (04-5): idem ReadFile, la guarda en uint64. */
    if (!append && (off < 0 || (sz && (uint64_t)(sz - 1) > (uint64_t)(INT64_MAX - off)))) return RES_FAIL;
    if (txn >= 0) dm_thread_save_request();   // save fd only, before txn_guard lock (#299)
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = NULL;
    if (txn >= 0) { txn_guard = &g_txn_lock[txn]; pthread_rwlock_rdlock(txn_guard); }
    (void)opt; size_t put = 0;
    if (txn >= 0) {                                                     // Save write injection point (for deterministic regression; only writes on the save mount are counted)
        pthread_once(&g_save_test_once, save_test_init);
        // save watch (DM_SAVE_WATCH, DM_SAVE_DUMP_AFTER)
        save_watch_start();   /* r242 (04-1) */
        int n; { int cur = atomic_load_explicit(&g_save_writes, memory_order_relaxed);   /* r183 (04-9): fetch_add int eterno, UB al envolver; satura */
        for (;;) { if (cur >= 0x3fffffff) { n = cur; break; } if (atomic_compare_exchange_weak_explicit(&g_save_writes, &cur, cur + 1, memory_order_relaxed, memory_order_relaxed)) { n = cur + 1; break; } } }
        { uint64_t z = 0; atomic_compare_exchange_strong(&g_mnt[txn].first_write_ns, &z, plat_clock_ns(CLOCK_MONOTONIC)); }
        if (g_save_kill_n && n == g_save_kill_n) { LOG("DM_TEST_KILL_AT: save write #%d, calling _exit (simulates being killed mid-write)", n); _exit(9); }
        if (g_save_fail_n && n == g_save_fail_n) { LOG("DM_TEST_FS_FAIL: save write #%d returns failure errno=%d", n, g_save_fail_e); errno = g_save_fail_e; save_poison_txn(txn, g_save_fail_e); return err_res("pwrite (injected)", "fd"); }
    }
    /* r132 (04-2): foto acotada de cada trozo guest antes de
     * write/pwrite; trozo ilegible no se escribe (EFAULT, txn
     * envenenada como un fallo de pwrite). Parciales previos quedan. */
    uint8_t stage[FS_STAGE];
    while (put < sz) {
        size_t chunk = sz - put > FS_STAGE ? FS_STAGE : sz - put;
        if (plat_mem_read((uint64_t)(uintptr_t)((const uint8_t *)buf + put), stage, chunk)) {
            errno = EFAULT; if (txn >= 0) save_poison_txn(txn, EFAULT); return err_res("pwrite", "fd"); }
        size_t done = 0;
        while (done < chunk) {
            ssize_t r = append ? write(fd, stage + done, chunk - done)
                               : pwrite(fd, stage + done, chunk - done, off + put + done);
            if (r < 0) { if (errno == EINTR) continue; if (txn >= 0) save_poison_txn(txn, errno); return err_res("pwrite", "fd"); }
            if (r == 0) { errno = ENOSPC; if (txn >= 0) save_poison_txn(txn, ENOSPC); return err_res("pwrite (wrote 0 bytes)", "fd"); }   // This used to loop forever here
            done += (size_t)r;
        }
        put += chunk;
    }
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs11GetFileSizeEPlNS0_10FileHandleE", "fsp-srv → fstat(2)", Result, h_fs_GetFileSize, int64_t *out, uint64_t h) { dm_thread_service_request(); h = FH_IN(h);
    if (!out || !h) return RES_FAIL;   /* r111 */
    // use detached image slot g_imgs[si] without g_path_lock
    if (IMG_H(h)) {
        int si __attribute__((cleanup(img_ref_cleanup))) = -1; uint32_t k = 0;
        if (!img_get_handle_ref(h, &si, &k)) return RES_FAIL;
        return fs_put_i64(out, (int64_t)g_imgs[si].img->e[k].b);   /* r130 (04-4) */
    }

    if (!fs_fd_ok(h)) return RES_FAIL;
    if (atomic_load(&g_ftxn[(int)h])) dm_thread_save_request();   // save fd only (#299)
    struct stat st; if (fstat((int)h, &st)) return err_res("fstat", "fd");
    return fs_put_i64(out, st.st_size);   /* r130 (04-4) */
}
HLE_FORCE("_ZN2nn2fs11SetFileSizeENS0_10FileHandleEl", "fsp-srv → ftruncate(2)", Result, h_fs_SetFileSize, uint64_t h, int64_t sz) { dm_thread_service_request(); h = FH_IN(h);
    if (!h || IMG_H(h) || !fs_fd_ok(h)) return RES_FAIL;
    int fd = (int)h; uint16_t token = atomic_load(&g_ftxn[fd]); int txn = token ? token - 1 : -1;
    if (txn >= 0) dm_thread_save_request();   // save fd only, before txn_guard lock (#299)
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = NULL;
    if (txn >= 0) { txn_guard = &g_txn_lock[txn]; pthread_rwlock_rdlock(txn_guard); }
    if (!ftruncate(fd, sz)) return RES_OK;
    if (txn >= 0) save_poison_txn(txn, errno);
    return err_res("ftruncate", "fd");
}
HLE_FORCE("_ZN2nn2fs9FlushFileENS0_10FileHandleE", "fsp-srv -> fsync(2) on a writable file", Result, h_fs_FlushFile, uint64_t h) { dm_thread_service_request();
    uint64_t fh = FH_IN(h); if (!IMG_H(fh) && !fs_fd_ok(fh)) return RES_FAIL;
    if (IMG_H(fh)) return RES_OK;   // an image entry holds no writable descriptor
    uint16_t token = atomic_load(&g_ftxn[(int)fh]); int txn = token ? token - 1 : -1;
    if (txn >= 0) dm_thread_save_request();   // save fd only (#299)
    /* r270 (04-5): sin el guard de transaccion de WriteFile/
     * SetFileSize, un Commit concurrente podia intercambiar work/
     * committed entre el fsync y el envenenado, y el fallo caia
     * sobre la transaccion nueva ya aprobada. */
    pthread_rwlock_t *txn_guard __attribute__((cleanup(txn_unlock))) = NULL;
    if (txn >= 0) { txn_guard = &g_txn_lock[txn]; pthread_rwlock_rdlock(txn_guard); }
    /* r269 (04-1): era un no-op con RES_OK: un error de writeback
     * diferido (disco lleno al vaciar la page cache) no salia en
     * ningun sitio y en un mount sin transaccion (sd) no habia
     * Commit que lo descubriera despues. fsync de verdad en un
     * fd escribible; el fallo envenena la transaccion como un
     * pwrite fallido y se devuelve al guest. */
    if (!(g_fmode[(int)fh] & (MODE_WRITE | MODE_APPEND))) return RES_OK;
    while (fsync((int)fh)) { if (errno == EINTR) continue; if (txn >= 0) save_poison_txn(txn, errno); return err_res("fsync", "fd"); }
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs9CloseFileENS0_10FileHandleE", "fsp-srv → close(2)", void, h_fs_CloseFile, uint64_t h) { dm_thread_service_request(); h = FH_IN(h);
    // use detached image slot g_imgs[si] without g_path_lock
    if (h && IMG_H(h)) {   // an image entry holds no descriptor; a compressed NUP file gives back the bytes its open held
        int si = -1; uint32_t k = 0;
        if (img_open_claim(h) && img_get_handle_ref(h, &si, &k)) {   /* r111: segundo cierre / forjado = no-op */
            romfs_img *m = g_imgs[si].img;
            const img_ent *x = &m->e[k];
            if (x->flags & IMG_ENT_ZSTD) nup_z_put(m, x->a);
            img_put_ref(si);   // temporary ref from img_get_handle_ref
            img_put_ref(si);   // open-file ref from OpenFile
        }
        return; }

    if (!h || !fs_fd_ok(h)) return;   // the null handle after a failed open, a forged one, or a second close: do not touch a descriptor that is not this handle's
    if (atomic_load(&g_ftxn[(int)h])) dm_thread_save_request();   // save fd only (#299)
    g_fmode[(int)h] = 0; atomic_store(&g_ftxn[(int)h], 0);
    close((int)h); }
HLE_FORCE("_ZN2nn2fs15GetFileOpenModeENS0_10FileHandleE", "fsp-srv; the open mode is recorded by the host", int, h_fs_GetFileOpenMode, uint64_t h) { h = FH_IN(h); return IMG_H(h) ? MODE_READ : fs_fd_ok(h) ? g_fmode[(int)h] : 0; }

// ---------- Xbox button labels (DM_XBOX_LABELS=1; off by default) ----------
// The button prompts are drawn with Nintendo's NinDev-HardKey font: U+E0E0..E0E3 are A, B, X, Y. With an Xbox-style pad the labels on the buttons are the other way
// round (A bottom, B right, X left, Y top), so these prompts name the wrong button. This swaps the drawings of A with B and X with Y, nothing else: what the buttons
// do stays the same. The font is not shipped: it is patched from the game's own files when the game opens a font archive (<mount>:/Font/*.bfarc.zs; Donkey Kong Bananza's content:/Font/Font.Nin_Ounce_NVN2.bfarc.zs), in memory.
// The archive (zstd, a SARC inside) holds its fonts as BFTTF: an 8-byte header and an OpenType font, all XOR'ed with a 4-byte key. Each font is found by its masked
// "OTTO" signature, unmasked, checked for the four characters (cmap), patched in place (CFF CharStrings and hmtx swapped, the same sizes; checksums again) and masked
// again; the archive's size does not change, so its own tables stay valid. The result is served as a zstd frame of raw blocks from a memfd
#ifdef DM_NUP_ZSTD
#include <sys/mman.h>
unsigned long long ZSTD_getFrameContentSize(const void *src, size_t src_size);
static const uint8_t LB_KEY[4] = {0xa6, 0x01, 0x85, 0x02};
static uint32_t lb_be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static uint16_t lb_be16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static void lb_put32(uint8_t *p, uint32_t v) { p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v; }
static uint32_t lb_sum(const uint8_t *p, size_t n) {   // an OpenType checksum: big-endian words, the tail padded with zeros
    uint32_t s = 0; for (size_t i = 0; i < n; i += 4) { uint8_t w[4] = {0}; memcpy(w, p + i, n - i < 4 ? n - i : 4); s += lb_be32(w); } return s;
}
static int lb_table(const uint8_t *f, size_t n, const char *tag, uint32_t *off, uint32_t *len, size_t *rec) {
    uint16_t nt = lb_be16(f + 4);
    for (uint16_t i = 0; i < nt && 12 + 16u * (i + 1u) <= n; i++) {
        const uint8_t *r = f + 12 + 16 * i;
        if (!memcmp(r, tag, 4)) { *off = lb_be32(r + 8); *len = lb_be32(r + 12); if (rec) *rec = (size_t)(r - f); return *off <= n && *len <= n - *off; }
    }
    return 0;
}
static int lb_gid(const uint8_t *f, size_t n, uint32_t cp) {   // the glyph of a character (cmap format 4 or 12), 0 when none
    uint32_t co, cl; if (!lb_table(f, n, "cmap", &co, &cl, NULL) || cl < 4) return 0;
    const uint8_t *c = f + co; uint16_t ns = lb_be16(c + 2);
    for (uint16_t i = 0; i < ns && 4 + 8u * (i + 1u) <= cl; i++) {
        uint32_t so = lb_be32(c + 4 + 8 * i + 4); if ((uint64_t)so + 8 > cl) continue;
        const uint8_t *t = c + so; uint16_t fmt = lb_be16(t);
        if (fmt == 12 && (uint64_t)so + 16 <= cl) {
            uint32_t ng = lb_be32(t + 12);
            for (uint32_t g = 0; g < ng && (uint64_t)so + 16 + 12ull * (g + 1ull) <= cl; g++) {
                const uint8_t *e = t + 16 + 12 * g; uint32_t a = lb_be32(e), b = lb_be32(e + 4);
                if (cp >= a && cp <= b) return (int)(lb_be32(e + 8) + cp - a);
            }
        } else if (fmt == 4) {
            uint16_t sx = lb_be16(t + 6) / 2; const uint8_t *ends = t + 14, *starts = ends + 2 * sx + 2, *deltas = starts + 2 * sx, *ranges = deltas + 2 * sx;
            if ((uint64_t)so + 16 + 8ull * sx > cl) continue;
            for (uint16_t k = 0; k < sx; k++) {
                uint16_t e = lb_be16(ends + 2 * k), st = lb_be16(starts + 2 * k); if (cp < st || cp > e) continue;
                uint16_t d = lb_be16(deltas + 2 * k), ro = lb_be16(ranges + 2 * k);
                if (!ro) return (uint16_t)(cp + d);
                const uint8_t *gp = ranges + 2 * k + ro + 2 * (cp - st); if (gp + 2 > c + cl) return 0;
                uint16_t g = lb_be16(gp); return g ? (uint16_t)(g + d) : 0;
            }
        }
    }
    return 0;
}
static uint32_t lb_off(const uint8_t *offs, uint8_t osz, uint32_t k) { uint32_t v = 0; for (int b = 0; b < osz; b++) v = v << 8 | offs[k * osz + b]; return v; }
static int lb_index(const uint8_t *p, const uint8_t *end, uint16_t *count, uint8_t *osz, const uint8_t **offs, const uint8_t **data, const uint8_t **after) {   // a CFF INDEX
    if (p + 2 > end) return 0;
    *count = lb_be16(p);
    if (!*count) { *after = p + 2; return 1; }
    if (p + 3 > end) return 0;
    *osz = p[2];
    if (*osz < 1 || *osz > 4) return 0;
    *offs = p + 3; *data = *offs + (*count + 1) * *osz - 1; if (*data + 1 > end) return 0;
    // The offsets are 1-based and non-decreasing, the first exactly 1 (CFF INDEX): a damaged font whose offsets run backwards or past the last one would make the
    // swap copy a wrapped length out of the new CharStrings buffer, so the whole INDEX is checked before any of it is used
    if (lb_off(*offs, *osz, 0) != 1) return 0;
    for (uint32_t k = 1; k <= *count; k++) if (lb_off(*offs, *osz, k) < lb_off(*offs, *osz, k - 1)) return 0;
    uint32_t last = lb_off(*offs, *osz, *count);
    if ((uint64_t)(*data - p) + last > (uint64_t)(end - p)) return 0;
    *after = *data + last; return 1;
}
static int lb_charstrings(const uint8_t *cff, size_t n, uint32_t *at) {   // the Top DICT's CharStrings offset (operator 17)
    const uint8_t *end = cff + n, *offs, *data, *after; uint16_t cnt; uint8_t osz;
    if (n < 3 || cff[2] > n) return 0;   // the header size byte names where the Name INDEX starts; a truncated CFF table has neither
    const uint8_t *p = cff + cff[2];
    if (!lb_index(p, end, &cnt, &osz, &offs, &data, &after)) return 0;   // Name INDEX
    if (!lb_index(after, end, &cnt, &osz, &offs, &data, &after) || !cnt) return 0;   // Top DICT INDEX
    const uint8_t *d = data + lb_off(offs, osz, 0), *de = data + lb_off(offs, osz, 1); long ops[48]; int no = 0;
    while (d < de) {
        uint8_t b = *d++;
        if (b >= 32 && b <= 246) { if (no < 48) ops[no++] = b - 139; }
        else if (b >= 247 && b <= 250) { if (d >= de) return 0; if (no < 48) ops[no++] = (b - 247) * 256 + *d + 108; d++; }
        else if (b >= 251 && b <= 254) { if (d >= de) return 0; if (no < 48) ops[no++] = -(b - 251) * 256 - *d - 108; d++; }
        else if (b == 28) { if (de - d < 2) return 0; if (no < 48) ops[no++] = (int16_t)lb_be16(d); d += 2; }
        else if (b == 29) { if (de - d < 4) return 0; if (no < 48) ops[no++] = (int32_t)lb_be32(d); d += 4; }
        else if (b == 30) { while (d < de && (*d & 0x0f) != 0x0f && (*d & 0xf0) != 0xf0) d++; if (d >= de) return 0; d++; if (no < 48) ops[no++] = 0; }
        else { if (b == 12) { if (d >= de) return 0; d++; } else if (b == 17 && no) { *at = (uint32_t)ops[no - 1]; return *at < n; } no = 0; }
    }
    return 0;
}
static int lb_swap_font(uint8_t *f, size_t n, int pairs) {   // 1 when this is the button font and its pairs were swapped (pairs: 1 A/B, 2 X/Y)
    if (n < 12 || memcmp(f, "OTTO", 4)) return 0;
    int g[4]; for (int i = 0; i < 4; i++) if (!(g[i] = lb_gid(f, n, 0xE0E0 + (uint32_t)i))) return 0;
    uint32_t co, cl, ho, hl, eo, el, ao, al; size_t crec, hrec, arec;
    if (!lb_table(f, n, "CFF ", &co, &cl, &crec) || !lb_table(f, n, "hmtx", &ho, &hl, &hrec) || !lb_table(f, n, "hhea", &eo, &el, NULL) || el < 36
        || !lb_table(f, n, "head", &ao, &al, &arec) || al < 12) return 0;
    uint16_t nhm = lb_be16(f + eo + 34); for (int i = 0; i < 4; i++) if ((uint32_t)g[i] >= nhm || 4u * (uint32_t)g[i] + 4 > hl) return 0;
    uint8_t *cff = f + co; uint32_t csat; if (!lb_charstrings(cff, cl, &csat)) return 0;
    const uint8_t *offs, *data, *after; uint16_t cnt; uint8_t osz;
    if (!lb_index(cff + csat, cff + cl, &cnt, &osz, &offs, &data, &after)) return 0;
    for (int i = 0; i < 4; i++) if (g[i] >= cnt) return 0;
    uint32_t total = lb_off(offs, osz, cnt) - 1; uint8_t *nd = malloc(total ? total : 1); uint32_t *no = malloc(sizeof *no * (cnt + 1u)); if (!nd || !no) { free(nd); free(no); return 0; }
    uint32_t pos = 0;
    for (uint32_t k = 0; k < cnt; k++) {
        uint32_t src = k;
        if (pairs & 1) src = k == (uint32_t)g[0] ? (uint32_t)g[1] : k == (uint32_t)g[1] ? (uint32_t)g[0] : src;
        if (pairs & 2) src = k == (uint32_t)g[2] ? (uint32_t)g[3] : k == (uint32_t)g[3] ? (uint32_t)g[2] : src;
        uint32_t a = lb_off(offs, osz, src) - 1, b = lb_off(offs, osz, src + 1) - 1; no[k] = pos; memcpy(nd + pos, data + 1 + a, b - a); pos += b - a;
    }
    no[cnt] = pos;
    uint8_t *wo = (uint8_t *)(uintptr_t)offs;
    for (uint32_t k = 0; k <= cnt; k++) { uint32_t v = no[k] + 1; for (int b = osz - 1; b >= 0; b--) { wo[k * osz + b] = (uint8_t)v; v >>= 8; } }
    memcpy((uint8_t *)(uintptr_t)data + 1, nd, total); free(nd); free(no);
    uint8_t *hm = f + ho, t[4];
    for (int i = 0; i < 4; i += 2) if (pairs >> (i / 2) & 1) { memcpy(t, hm + 4 * g[i], 4); memcpy(hm + 4 * g[i], hm + 4 * g[i + 1], 4); memcpy(hm + 4 * g[i + 1], t, 4); }
    lb_put32(f + ao + 8, 0);
    lb_put32(f + crec + 4, lb_sum(f + co, cl)); lb_put32(f + hrec + 4, lb_sum(f + ho, hl)); lb_put32(f + arec + 4, lb_sum(f + ao, al));
    lb_put32(f + ao + 8, 0xB1B0AFBAu - lb_sum(f, n));
    return 1;
}
static int lb_patch_archive(uint8_t *a, size_t n, int pairs) {   // the button fonts patched in place: their number
    uint8_t sig[4]; for (int i = 0; i < 4; i++) sig[i] = (uint8_t)("OTTO"[i] ^ LB_KEY[i]);
    int done = 0;
    for (size_t p = 8; p + 4 <= n; p++) {
        if (memcmp(a + p, sig, 4)) continue;
        size_t s = p - 8; uint8_t h[8]; for (int i = 0; i < 8; i++) h[i] = a[s + i] ^ LB_KEY[i & 3];
        uint32_t len = lb_be32(h + 4); if (len < 12 || len > n - p) continue;
        uint8_t *f = malloc(len); if (!f) continue;
        for (uint32_t i = 0; i < len; i++) f[i] = a[p + i] ^ LB_KEY[i & 3];
        if (lb_swap_font(f, len, pairs)) { for (uint32_t i = 0; i < len; i++) a[p + i] = f[i] ^ LB_KEY[i & 3]; done++; p += len - 1; }
        free(f);
    }
    return done;
}
// The pairs to swap: A/B and X/Y with the face buttons by position; X/Y alone when A and B already go by label (DM_PAD_LABELLED=2: the confirm / cancel swap);
// none with all four by label (DM_PAD_LABELLED=1), where the game's own letters already match
static int labels_on(void) {
    static _Atomic int on = -1;   /* r121 (04-5): plano entre hilos que abren fuentes; atoi enorme UB */
    if (atomic_load(&on) < 0) {
        const char *e = getenv("DM_XBOX_LABELS"), *pl = getenv("DM_PAD_LABELLED"); long lab = 0, ev = 0;
        if (pl && *pl && !fs_env_num(pl, 2, &lab)) { LOG("[RED] DM_PAD_LABELLED: expected 0, 1 or 2; both pairs swapped")   /* r153 (04-8): sin eco crudo */; lab = 0; }
        int v = e && fs_env_num(e, 1000000, &ev) && ev > 0 ? (lab == 1 ? 0 : lab == 2 ? 2 : 3) : 0;
        if (e && *e && !fs_env_num(e, 1000000, &ev)) LOG("[RED] DM_XBOX_LABELS: not a number; labels off")   /* r153 (04-8) */;
        atomic_store(&on, v);
        if (v) LOG("Xbox button labels on (DM_XBOX_LABELS): font archives are patched as the game opens them (%s)", v == 2 ? "X / Y; A and B go by label" : "A / B and X / Y");
    }
    return atomic_load(&on);
}
static __thread int g_labels_busy;
static int labels_open(const char *path, int mode) {
    if (g_labels_busy || !labels_on() || (mode & (MODE_WRITE | MODE_APPEND))) return -1;
    size_t pl = strlen(path); if (pl < 9 || strcmp(path + pl - 9, ".bfarc.zs") || !strstr(path, "/Font/")) return -1;   // content:/Font/Font.Nin_Ounce_NVN2.bfarc.zs
    g_labels_busy = 1; int fd = -1; uint8_t *z = NULL, *a = NULL, *o = NULL; uint64_t h = 0; int64_t zn = 0;
    if (h_fs_OpenFile(&h, path, MODE_READ) != RES_OK) goto out;
    if (h_fs_GetFileSize(&zn, h) != RES_OK || zn <= 0 || zn >= (1ll << 31) || !(z = malloc((size_t)zn))) { h_fs_CloseFile(h); goto out; }   /* r175 (04-9): el comprimido se cargaba entero sin cota (el descomprimido ya topaba en 2 GiB): una .bfarc.zs artesanal enorme era malloc de GiB/jetsam en vez de servirse tal cual */
    size_t got = 0; Result r = h_fs_ReadFile(&got, h, 0, z, (size_t)zn); h_fs_CloseFile(h);
    if (r != RES_OK || got != (size_t)zn) goto out;
    unsigned long long an = ZSTD_getFrameContentSize(z, (size_t)zn);
    if (an == 0 || an >= (1ull << 31) || !(a = malloc((size_t)an))) { LOG("[RED] Xbox button labels: %s has no usable size in its zstd frame: served as it is", path); goto out; }
    size_t dn = ZSTD_decompress(a, (size_t)an, z, (size_t)zn);
    if (ZSTD_isError(dn) || dn != an) { LOG("[RED] Xbox button labels: %s does not decompress (%s): served as it is", path, ZSTD_isError(dn) ? ZSTD_getErrorName(dn) : "short"); goto out; }
    int nf = lb_patch_archive(a, dn, labels_on());
    if (!nf) { LOG("Xbox button labels: no button font in %s", path); goto out; }
    size_t nb = (dn + 131071) / 131072, on = 4 + 1 + 8 + nb * 3 + dn, w = 0; if (!(o = malloc(on))) goto out;   // a zstd frame of raw blocks
    o[0] = 0x28; o[1] = 0xb5; o[2] = 0x2f; o[3] = 0xfd; o[4] = 0xe0; w = 5;   // magic; single segment, an 8-byte content size
    for (int i = 0; i < 8; i++) o[w++] = (uint8_t)((unsigned long long)dn >> (8 * i));
    for (size_t b = 0; b < nb; b++) {
        size_t len = dn - b * 131072 < 131072 ? dn - b * 131072 : 131072; uint32_t hd = (uint32_t)(len << 3) | (b + 1 == nb ? 1u : 0u);
        o[w++] = (uint8_t)hd; o[w++] = (uint8_t)(hd >> 8); o[w++] = (uint8_t)(hd >> 16); memcpy(o + w, a + b * 131072, len); w += len;
    }
#if defined(__APPLE__)
    { char tmpl[] = "/tmp/peanuts-labels-XXXXXX"; fd = mkstemp(tmpl); if (fd >= 0) unlink(tmpl); }
#else
    fd = memfd_create("xbox-labels", MFD_CLOEXEC);   // an anonymous file for the patched archive
#endif
    if (fd < 0 || fd >= (int)sizeof g_fmode) { if (fd >= 0) close(fd); fd = -1; goto out; }
    for (size_t put = 0; put < w;) { ssize_t k = write(fd, o + put, w - put); if (k < 0 && errno == EINTR) continue; if (k <= 0) { close(fd); fd = -1; goto out; } put += (size_t)k; }   /* r167 (04-10): EINTR tiraba el archivo de labels parcheado y se servia el original sin decir por que */
    LOG("Xbox button labels: %s served with %s swapped in %d font(s)", path, labels_on() == 2 ? "X/Y" : "A/B and X/Y", nf);
out:
    free(z); free(a); free(o); g_labels_busy = 0;
    return fd;
}
#else
static int labels_open(const char *path, int mode) { (void)path; (void)mode; return -1; }
#endif

// ---------- Path operations ----------
HLE_FORCE("_ZN2nn2fs10CreateFileEPKcl", "fsp-srv → open(O_CREAT|O_EXCL)+ftruncate", Result, h_fs_CreateFile, const char *path, int64_t sz) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    int mi; int64_t k; if (img_path(path, &mi, &k)) return k >= 0 ? RES_PATH_EXISTS : RES_FAIL;   // as RW_CREATE answers on a read-only folder
    if (is_save_path(path)) dm_thread_save_request();   // #299
    HP_EX(path, 1); RW_CREATE();
    if (sd_view_has(path)) return RES_PATH_EXISTS;
    int fd = open(hp, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return err_res("create", hp);
    int rc = ftruncate(fd, sz); int e = errno; close(fd);
    if (!rc && set_guest_name(hp, path)) { rc = -1; e = errno; }
    if (rc) unlink(hp);
    errno = e; return rc ? err_res("create", hp) : RES_OK;
}
HLE_FORCE("_ZN2nn2fs10DeleteFileEPKc", "fsp-srv → unlink(2)", Result, h_fs_DeleteFile, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request(); if (is_save_path(path)) dm_thread_save_request(); HP_EX(path, 2); RW(); return unlink(hp) ? err_res("unlink", hp) : RES_OK; }   // #299
HLE_FORCE("_ZN2nn2fs15CreateDirectoryEPKc", "fsp-srv → mkdir(2)", Result, h_fs_CreateDirectory, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    int mi; int64_t k; if (img_path(path, &mi, &k)) return k >= 0 ? RES_PATH_EXISTS : RES_FAIL;
    if (is_save_path(path)) dm_thread_save_request();   // #299
    HP_EX(path, 1); RW_CREATE();
    if (sd_view_has(path)) return RES_PATH_EXISTS;
    if (mkdir(hp, 0755)) return err_res("mkdir", hp);
    if (set_guest_name(hp, path)) { int e = errno; rmdir(hp); errno = e; return err_res("mkdir name", hp); }
    return RES_OK; }
// Delete one directory entry: a directory with its tree, anything else (a symlink too, never followed) with unlink. lstat, not d_type: a filesystem may report DT_UNKNOWN
static int rm_entry(const char *c) {
    struct stat st; if (lstat(c, &st)) return -1;
    return S_ISDIR(st.st_mode) ? rm_tree(c) : unlink(c);
}
static int empty_dir(const char *p) {   // the folder itself stays; what cannot be deleted is left, the rest goes all the same, and errno is the first failure's
    DIR *d = opendir(p); if (!d) return -1;
    /* r81: c en heap, no en pila: la recursión a/a/a... (ruta <1024) son ~500 niveles
       y 1 KiB/nivel desborda la pila bigstack de 512 KiB del handler */
    struct dirent *e; char *c = malloc(1024); int err = 0;
    if (!c) { int e0 = errno; closedir(d); errno = e0; return -1; }
    for (;;) {   /* r167 (04-3): un error de readdir se leia como fin y empty_dir devolvia exito con entradas sin ver (CleanDirectoryRecursively RES_OK sin limpiar); el error entra como primer fallo */
        errno = 0; e = readdir(d);
        if (!e) { if (errno && !err) err = errno; break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        /* r53: sin guarda, con p de 1023 (o 1022) c truncado es p (o p/): rm_entry
           volvía a rm_tree(p) y la recursión no terminaba nunca (pila). */
        if (snprintf(c, 1024, "%s/%s", p, e->d_name) >= 1024) { if (!err) err = ENAMETOOLONG; continue; }
        if (rm_entry(c) && !err) err = errno;
    }
    free(c); closedir(d);
    if (err) errno = err;
    return err ? -1 : 0;
}
static int rm_tree(const char *p) {
    struct stat st; if (lstat(p, &st)) return -1;
    if (!S_ISDIR(st.st_mode)) { errno = ENOTDIR; return -1; }   // a symlink to a directory is not entered: opendir would follow it and empty its target
    return empty_dir(p) ? -1 : rmdir(p);
}
// The folder a mount stands on stays, whatever the game deletes ("save:/" and all in it): with a save's gone, nothing could be made in it and no Commit went through until the
// game was started again, and the player lost what was played since. The SD card, cache and temporary storage were lost until the game mounted them again
static int mount_root(const char *hp) {
    for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].name[0] && !strcmp(g_mnt[i].dir, hp)) return 1;
    return 0;
}
static int rm_guest_tree(const char *hp) {
    if (!mount_root(hp)) return rm_tree(hp);
    if (!empty_dir(hp)) return 0;
    int e = errno;
    LOG("[RED] fs: the root %s of a mount could not be emptied errno=%d: what is left in it stays", hp, e);
    errno = e; return -1;
}
HLE_FORCE("_ZN2nn2fs26DeleteDirectoryRecursivelyEPKc", "fsp-srv → recursive delete (only inside writable mounts)", Result, h_fs_DeleteDirRec, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (is_save_path(path)) dm_thread_save_request();   // #299
    HP_EX(path, 2); RW(); return rm_guest_tree(hp) ? err_res("rmtree", hp) : RES_OK;
}
// empty a directory and keep the directory itself (13 Sentinels)
HLE_FORCE("_ZN2nn2fs25CleanDirectoryRecursivelyEPKc", "fsp-srv → recursively deletes the directory's contents and keeps the directory (only inside writable mounts)", Result, h_fs_CleanDirRec, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (is_save_path(path)) dm_thread_save_request();   // #299
    HP_EX(path, 2); RW(); return empty_dir(hp) ? err_res("cleandir", hp) : RES_OK;
}
// file data cache (a global read cache in the fs process): the host reads through the page cache and leaves the buffer unused
HLE_FORCE("_ZN2nn2fs25EnableGlobalFileDataCacheEPvm", "fsp-srv global read cache; unused by the host", void, h_fs_EnableGlobalCache, void *buf, size_t sz) {
    /* r184 (04-6): la familia de cache de datos era muda (y la de un
     * archivo respondia exito): el guest creia tener cache con su
     * buffer, tambien con buffer nulo/tamano cero. */
    FS_LOG("[RED] fs::EnableGlobalFileDataCache: the host reads through its page cache, the buffer is unused%s", buf && sz ? "" : " (no buffer)"); }
// the same cache for one file (SDK 11, Big Brain Academy: Brain vs. Brain; the game does not read the result)
HLE_FORCE("_ZN2nn2fs29EnableIndividualFileDataCacheEPKcPvm", "fsp-srv read cache for one file; unused by the host", Result, h_fs_EnableFileCache, const char *path, void *buf, size_t sz) {
    FS_LOG("[RED] fs::EnableIndividualFileDataCache: the host reads through its page cache, the buffer is unused%s", path && buf && sz ? "" : " (no path/buffer)"); return RES_OK;   /* r184 (04-6) */
}
HLE_FORCE("_ZN2nn2fs30DisableIndividualFileDataCacheEPKc", "fsp-srv read cache for one file; unused by the host", void, h_fs_DisableFileCache, const char *path) { (void)path; FS_LOG("fs::DisableIndividualFileDataCache: no file data cache on the host, nothing to disable"); }   /* r184 (04-6) */
HLE_FORCE("_ZN2nn2fs26DisableGlobalFileDataCacheEv", "fsp-srv global read cache; unused by the host (DRAGON QUEST XI S's nninitStartup turns it off again after its start-up thread)", void, h_fs_DisableGlobalCache, void) { FS_LOG("fs::DisableGlobalFileDataCache: no file data cache on the host, nothing to disable"); }   /* r184 (04-6) */
// SDK 11 (Metroid Dread): delete an empty directory
HLE_FORCE("_ZN2nn2fs15DeleteDirectoryEPKc", "fsp-srv → rmdir(2) (the directory must be empty)", Result, h_fs_DeleteDir, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (is_save_path(path)) dm_thread_save_request();   // #299
    HP_EX(path, 2); RW();
    if (mount_root(hp)) {   // stays (above): an empty one is as good as deleted
        DIR *d = opendir(hp); if (!d) return err_res("rmdir", hp);
        int n = 0, rerr = 0; while (n < 3) { errno = 0; if (!readdir(d)) { rerr = errno; break; } n++; }   // "." and ".."
        closedir(d);
        if (n < 3 && rerr) { errno = rerr; return err_res("rmdir", hp); }   /* r167 (04-4): un error de readdir se leia como carpeta vacia y DeleteDirectory de la raiz de un montaje devolvia RES_OK sin poder verificarlo */
        return n < 3 ? RES_OK : RES_DIR_NOT_EMPTY;
    }
    if (!rmdir(hp)) return RES_OK;
    return errno == ENOTEMPTY || errno == EEXIST ? RES_DIR_NOT_EMPTY : err_res("rmdir", hp);   // POSIX allows either for a directory with entries
}
static Result rename_entry(const char *from, const char *to) {
    HP_EX(from, 2); RW(); char hp2[1024];
    if (!host_path_ex(to, hp2, sizeof hp2, NULL, 1)) return err_res("rename path", to);
    if (!access(hp2, F_OK) || sd_view_has(to)) return RES_PATH_EXISTS;
    if (mount_root(hp)) { errno = EBUSY; return err_res("rename a mount's root", hp); }
    if (rename(hp, hp2)) return err_res("rename", hp);
    if (dm_fs_test_fail("guestname") || set_guest_name(hp2, to)) { int e = errno ? errno : EIO;
        if (dm_fs_test_fail("renameback") || rename(hp2, hp)) {   // the rollback fails too: the file stays at the new path with wrong guest-name metadata; do not exit -- inside a transactional save, this transaction's commit is refused (committed version unchanged; recloning restores it)
            int from_txn = in_txn_dir(hp), to_txn = in_txn_dir(hp2);
            LOG("[RED] fs rename: writing the name metadata failed and so did the rollback errno=%d: %s stays at the new path%s", errno, hp2, from_txn >= 0 || to_txn >= 0 ? ", the affected save commit(s) will be refused" : "");
            if (from_txn >= 0) save_poison_txn(from_txn, e);
            if (to_txn >= 0 && to_txn != from_txn) save_poison_txn(to_txn, e);
        }
        errno = e; return err_res("rename name", hp2); }
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs10RenameFileEPKcS2_", "fsp-srv → rename(2)", Result, h_fs_RenameFile, const char *from, const char *to) { FS_SNAP_PATH(from, RES_FAIL); FS_SNAP_PATH(to, RES_FAIL); dm_thread_service_request(); if (is_save_path(from) || is_save_path(to)) dm_thread_save_request(); return rename_entry(from, to); }   // #299
// The Great Ace Attorney Chronicles (SDK 10) imports it; a directory carries its guest name the same way as a file
HLE_FORCE("_ZN2nn2fs15RenameDirectoryEPKcS2_", "fsp-srv → rename(2) of a directory", Result, h_fs_RenameDir, const char *from, const char *to) { FS_SNAP_PATH(from, RES_FAIL); FS_SNAP_PATH(to, RES_FAIL); dm_thread_service_request(); if (is_save_path(from) || is_save_path(to)) dm_thread_save_request(); return rename_entry(from, to); }   // #299
HLE_FORCE("_ZN2nn2fs12GetEntryTypeEPNS0_18DirectoryEntryTypeEPKc", "fsp-srv → stat(2)", Result, h_fs_GetEntryType, int32_t *out, const char *path) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (!out || !path) return RES_FAIL;   /* r111 */
    // hold image slot ref across img_serve / entry stat
    int mi, si = -1; int64_t k;
    if (img_path_ref(path, &mi, &k, &si, NULL)) {
        if (k < 0) return err_res("stat", path);
        int img_si __attribute__((cleanup(img_ref_cleanup))) = si;
        romfs_img *m = g_imgs[img_si].img;
        if (img_serve(m, k, path) < 0) return RES_PATH_NOT_FOUND;
        return fs_put_i32(out, m->e[k].type ? ENT_FILE : ENT_DIR);   /* r130 (04-4) */
    }   // a damaged .zs without a substitute is "not found" here too (img_serve)

    if (is_save_path(path)) dm_thread_save_request();   // save mounts only, after RomFS/image fast path (#299)
    HP(path); struct stat st;
    if (stat(hp, &st)) return err_res("stat", hp);
    return fs_put_i32(out, S_ISDIR(st.st_mode) ? ENT_DIR : ENT_FILE);   /* r130 (04-4) */
}

// ---------- Directories ----------
typedef struct { DIR *d; char path[1024]; DIR *od; char opath[1024]; DirectoryEntry *snap; int64_t nsnap, psnap; int mode; } dirh_t;
/* r98: el DirectoryHandle devuelto al guest era el puntero host tal cual
 * y Read/Close/DirCount lo desreferenciaban sin validar (DirCount ni el
 * nulo): handle forjado = desreferencia host arbitraria, doble Close =
 * doble free, uso tras cerrar = UAF. FileHandle ya se valida así en este
 * archivo. Registro de directorios abiertos bajo g_path_lock (el mismo
 * que ya toman Read/DirCount); el valor devuelto no cambia. */
/* r148 (04-5): registro lineal sin tope bajo PATH_LOCK: abrir k
 * directorios sin cerrar y leer/cerrar cada uno era O(k^2). Hash
 * abierto por handle (hh: 0 hueco, 1 tumba); OOM al crecer = 0,
 * como el realloc de antes (OpenDirectory responde fallo). */
static struct { uint64_t hh; dirh_t *h; } *g_dirs;
static size_t g_ndirs, g_capdirs, g_tombdirs;
static uint64_t dir_hash(uint64_t hh) {   // splitmix64
    hh += 0x9e3779b97f4a7c15ull; hh = (hh ^ (hh >> 30)) * 0xbf58476d1ce4e5b9ull;
    hh = (hh ^ (hh >> 27)) * 0x94d049bb133111ebull; return hh ^ (hh >> 31);
}
static uint64_t g_dir_seq;   /* r221 (04-5): token secuencial, no el puntero host */
static uint64_t dir_register(dirh_t *h) {   // caller holds PATH_LOCK; 0 = sin registro
    /* r221 (04-5): el handle era (uint64_t)h: cerrado y liberado,
     * un dirh nuevo en la misma direccion heredaba el handle viejo
     * (ABA) y de paso se filtraba una direccion host. Token que no
     * se repite (0/1 reservados: hueco/tumba). */
    uint64_t hh = ++g_dir_seq; if (hh <= 1) hh = g_dir_seq = 2;
    if ((g_ndirs + g_tombdirs + 1) * 10 >= g_capdirs * 7) {
        size_t ncap = !g_capdirs ? 64 : (g_ndirs + 1) * 20 < g_capdirs * 7 ? g_capdirs : g_capdirs * 2;   /* r266 (04-1): idem aperturas de imagen */
        void *nd = calloc(ncap, sizeof *g_dirs);
        if (!nd) return 0;
        __typeof__(g_dirs) old = g_dirs; size_t ocap = g_capdirs;
        g_dirs = nd; g_capdirs = ncap; g_tombdirs = 0;
        for (size_t i = 0; i < ocap; i++) if (old[i].hh > 1) {
            size_t at = dir_hash(old[i].hh) & (ncap - 1);
            while (g_dirs[at].hh) at = (at + 1) & (ncap - 1);
            g_dirs[at] = old[i];
        }
        free(old);
    }
    size_t mask = g_capdirs - 1, at = dir_hash(hh) & mask, tomb = (size_t)-1;
    while (g_dirs[at].hh) {
        if (g_dirs[at].hh == 1 && tomb == (size_t)-1) tomb = at;
        at = (at + 1) & mask;
    }
    if (tomb != (size_t)-1) { at = tomb; g_tombdirs--; }
    g_dirs[at].hh = hh; g_dirs[at].h = h; g_ndirs++;
    return hh;
}
static dirh_t *dir_lookup(uint64_t hh) {   // caller holds PATH_LOCK; hh never dereferenced
    if (!g_capdirs || hh <= 1) return NULL;
    size_t mask = g_capdirs - 1, at = dir_hash(hh) & mask;
    while (g_dirs[at].hh) {
        if (g_dirs[at].hh == hh) return g_dirs[at].h;
        at = (at + 1) & mask;
    }
    return NULL;
}
static dirh_t *dir_unregister(uint64_t hh) {   // caller holds PATH_LOCK
    if (!g_capdirs || hh <= 1) return NULL;
    size_t mask = g_capdirs - 1, at = dir_hash(hh) & mask;
    while (g_dirs[at].hh) {
        if (g_dirs[at].hh == hh) {
            dirh_t *h = g_dirs[at].h;
            g_dirs[at].hh = 1; g_dirs[at].h = NULL; g_ndirs--; g_tombdirs++;
            return h;
        }
        at = (at + 1) & mask;
    }
    return NULL;
}
/* r54: el dup-check de dir_snapshot era lineal por entrada: un
 * directorio de 38.000 entradas (los bancos de voz de Engage)
 * con overlay costaba ~1,4·10^9 strcmp bajo PATH_LOCK. Conjunto
 * hash abierto sobre índices de names[] (el realloc de names no
 * invalida índices); 1 = ya visto, 0 = insertado en el índice nn
 * que el llamador va a ocupar. */
static int snap_seen(uint32_t **slots, size_t *scap, char (*names)[0x301], size_t nn, const char *guest, int insert) {
    if (!insert && !*slots) return 0;
    if (insert && (nn + 1) * 2 > *scap) {
        size_t ncap = *scap ? *scap * 2 : 4096;
        uint32_t *ns = calloc(ncap, sizeof *ns);
        if (!ns) return -1;   /* r146 (04-3): sin memoria era die() abriendo un directorio guest */
        for (size_t j = 0; j < nn; j++) {
            size_t i = (size_t)fnv1a(names[j]) & (ncap - 1);
            while (ns[i]) i = (i + 1) & (ncap - 1);
            ns[i] = (uint32_t)(j + 1);
        }
        free(*slots); *slots = ns; *scap = ncap;
    }
    size_t i = (size_t)fnv1a(guest) & (*scap - 1);
    while ((*slots)[i]) {
        if (!strcmp(names[(*slots)[i] - 1], guest)) return 1;
        i = (i + 1) & (*scap - 1);
    }
    if (insert) (*slots)[i] = (uint32_t)(nn + 1);
    return 0;
}
/* r238 (04-3): el snapshot con overlay listaba en orden readdir de
 * cada raiz (la imagen ya venia ordenada): el mismo contenido copiado
 * a otro dispositivo podia listar en otro orden. Nombres unicos tras
 * el dedup por prioridad, asi que ordenar por bytes al final da un
 * orden total sin cambiar el conjunto ni que raiz gana cada nombre. */
static int snap_name_cmp(const void *a, const void *b) { return strcmp(a, b); }
static int dir_snapshot(dirh_t *h, const mount_t *m, const char *rest) {   /* r146 (04-3): 0 = sin snapshot (OOM); h->snap queda NULL y ReadDirectory sigue por readdir */
    char fwd[1024]; rest = fwd_slashes(rest, fwd, sizeof fwd);
    char *roots = strdup(m->overlay);
    size_t cap = 2048; char (*names)[0x301] = malloc(cap * sizeof *names);
    const char **all = calloc(65, sizeof *all);
    char *parent = malloc(1024), *guest = malloc(0x301), *rel = malloc(2048), *resolved = malloc(1024);
    if (!roots || !names || !all || !parent || !guest || !rel || !resolved) { free(resolved); free(rel); free(guest); free(parent); free(all); free(names); free(roots); return 0; }
    size_t nn = 0; int nr = 0;
    uint32_t *seen = NULL; size_t seen_cap = 0;   /* r54 */
    all[nr++] = m->dir;
    char *save = NULL;
    for (char *root = strtok_r(roots, ":", &save); root && nr < 65; root = strtok_r(NULL, ":", &save)) all[nr++] = root;
    for (int ri = nr - 1; ri >= 0; ri--) {
        if (!root_path(all[ri], rest, parent, 1024, ri ? 1 : m->ro)) continue;
        DIR *x = opendir(parent); if (!x) continue;   // an image base is no folder: its names are added below
        struct dirent *e;
        for (;;) {   /* r167 (04-5): un error de readdir se leia como fin y el snapshot guest quedaba parcial como si fuera el listado entero; sin snapshot, ReadDirectory sigue por readdir (camino r146) */
            errno = 0; e = readdir(x);
            if (!e) { if (errno) { closedir(x); goto oom; } break; }
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            if (!guest_name(parent, e->d_name, guest, 0x301)) continue;
            int seen_r = snap_seen(&seen, &seen_cap, names, nn, guest, 1);   /* r54 */
            if (seen_r < 0) { closedir(x); goto oom; }   /* r146 (04-3) */
            if (seen_r) continue;
            if (nn == cap) { char (*nnames)[0x301] = realloc(names, cap * 2 * sizeof *nnames); if (!nnames) { closedir(x); goto oom; } names = nnames; cap *= 2; }
            strlcpy(names[nn++], guest, sizeof names[0]);
        }
        closedir(x);
    }
    size_t nov = nn; int64_t dk = m->img ? img_find(m->img, rest) : -1;
    if (dk >= 0 && !m->img->e[dk].type)   // the image's own entries of this directory, after the overlay folders' (only those can repeat a name)
        for (uint64_t j = 0; j < m->img->e[dk].b; j++) {
            const img_ent *c = &m->img->e[m->img->e[dk].a + j]; size_t l = c->nlen < 0x300 ? c->nlen : 0x300;
            memcpy(guest, m->img->names + c->name, l); guest[l] = 0;
            if (snap_seen(&seen, &seen_cap, names, nov, guest, 0)) continue;   /* r54: solo contra el overlay, como antes */
            if (nn == cap) { char (*nnames)[0x301] = realloc(names, cap * 2 * sizeof *nnames); if (!nnames) goto oom; names = nnames; cap *= 2; }   /* r146 (04-3) */
            strlcpy(names[nn++], guest, sizeof names[0]);
        }
    qsort(names, nn, sizeof *names, snap_name_cmp);   /* r238 (04-3) */
    h->snap = calloc(nn ? nn : 1, sizeof *h->snap); h->nsnap = (int64_t)nn;
    if (!h->snap) { h->nsnap = 0; goto oom; }   /* r146 (04-3) */
    for (size_t j = 0; j < nn; j++) {
        strlcpy(h->snap[j].name, names[j], sizeof h->snap[j].name);
        snprintf(rel, 2048, "%s/%s", rest, names[j]);
        struct stat st; int64_t k;
        /* r241 (04-6): un nombre que ya no resuelve (symlink roto o
         * borrado entre el readdir y el stat) quedaba type=0 =
         * ENT_DIR tamano 0, y tapaba la entrada de imagen del mismo
         * nombre; sin overlay, ReadDirectory salta lo que fstatat no
         * resuelve. Caer a la imagen y, si tampoco esta, fuera del
         * snapshot (compactando abajo, el orden r238 se conserva). */
        h->snap[j].type = -1;
        if (rom_overlay_path(m, rel, resolved, 1024) && !stat(resolved, &st)) { h->snap[j].type = S_ISDIR(st.st_mode) ? ENT_DIR : ENT_FILE; h->snap[j].size = S_ISDIR(st.st_mode) ? 0 : st.st_size; }
        else if (m->img && (k = img_find(m->img, rel)) >= 0) { h->snap[j].type = m->img->e[k].type ? ENT_FILE : ENT_DIR; h->snap[j].size = m->img->e[k].type ? (int64_t)m->img->e[k].b : 0; }
    }
    { size_t w = 0; for (size_t j = 0; j < nn; j++) if (h->snap[j].type >= 0) h->snap[w++] = h->snap[j]; h->nsnap = (int64_t)w; }   /* r241 (04-6) */
    free(resolved); free(rel); free(guest); free(parent); free(all); free(names); free(roots); free(seen);
    return 1;
oom:   /* r146 (04-3) */
    free(resolved); free(rel); free(guest); free(parent); free(all); free(names); free(roots); free(seen);
    return 0;
}
HLE_FORCE("_ZN2nn2fs13OpenDirectoryEPNS0_15DirectoryHandleEPKci", "fsp-srv → opendir(3)", Result, h_fs_OpenDirectory, uint64_t *out, const char *path, int mode) { FS_SNAP_PATH(path, RES_FAIL); dm_thread_service_request();
    if (!(mode & (DIRMODE_DIR | DIRMODE_FILE)) || (mode & ~(DIRMODE_DIR | DIRMODE_FILE))) FS_LOG("[RED] fs OpenDirectory mode %#x: outside directories/files, the listing keeps only those bits (none lists nothing)", (unsigned)mode);   /* r206 (04-8) */
    if (!path || fs_put_u64(out, 0) != RES_OK) return RES_FAIL;   /* r130 (04-5): out probado antes de abrir */
    // hold image slot ref while snapshotting directory entries
    int mi, si = -1; int64_t k;
    if (img_path_ref(path, &mi, &k, &si, NULL)) {   // an image directory: its children are one run of entries, listed from a snapshot like the overlay's
        if (k < 0) return err_res("opendir", path);
        int img_si __attribute__((cleanup(img_ref_cleanup))) = si;
        const romfs_img *m = g_imgs[img_si].img;
        if (m->e[k].type) { errno = ENOTDIR; return err_res("opendir", path); }
        const img_ent *x = &m->e[k];

        dirh_t *h = calloc(1, sizeof *h); if (!h || !(h->snap = calloc(x->b ? x->b : 1, sizeof *h->snap))) { if (h) { free(h->snap); free(h); } errno = ENOMEM; return err_res("opendir", path); }   /* r146 (04-3): directorio de imagen enorme sin memoria era die() */
        h->nsnap = (int64_t)x->b; h->mode = mode; strlcpy(h->path, path, sizeof h->path);
        for (uint64_t j = 0; j < x->b; j++) {
            const img_ent *c = &m->e[x->a + j]; DirectoryEntry *o = &h->snap[j];
            memcpy(o->name, m->names + c->name, c->nlen < sizeof o->name ? c->nlen : sizeof o->name - 1);
            o->type = c->type ? ENT_FILE : ENT_DIR; o->size = c->type ? (int64_t)c->b : 0;
        }
        uint64_t dhh; { PATH_LOCK(); dhh = dir_register(h); if (!dhh) { free(h->snap); free(h); return RES_FAIL; } }
        if (fs_put_u64(out, dhh) != RES_OK) { PATH_LOCK(); dir_unregister(dhh); free(h->snap); free(h); return RES_FAIL; }   /* r130 (04-5); r221 (04-5): token */
        return RES_OK;
    }
    if (is_save_path(path)) dm_thread_save_request();   // save mounts only, after RomFS/image fast path (#299)
    HP(path); DIR *d = opendir(hp);
    if (!d) return err_res("opendir", hp);
    dirh_t *h = calloc(1, sizeof *h);
    if (!h) { int e = errno; closedir(d); errno = e; return err_res("directory allocation", hp); }
    h->d = d; strlcpy(h->path, hp, sizeof h->path); h->mode = mode;
    const char *c = strchr(path, ':');
    if (c) for (int i = 0; i < g_nmnt; i++) if (g_mnt[i].overlay[0] && strlen(g_mnt[i].name) == (size_t)(c - path) && !strncmp(g_mnt[i].name, path, (size_t)(c - path))) {
        dir_snapshot(h, &g_mnt[i], c + 1); break;
    }
    uint64_t dhh = dir_register(h);
    if (!dhh) { closedir(d); free(h->snap); free(h); errno = ENOMEM; return err_res("directory allocation", hp); }
    if (fs_put_u64(out, dhh) != RES_OK) { dir_unregister(dhh); closedir(d); if (h->od) closedir(h->od); free(h->snap); free(h); return RES_FAIL; }   /* r130 (04-5); r221 (04-5): token */
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs13ReadDirectoryEPlPNS0_14DirectoryEntryENS0_15DirectoryHandleEl", "fsp-srv → readdir(3)", Result, h_fs_ReadDirectory, int64_t *count, DirectoryEntry *ents, uint64_t hh, int64_t max) { dm_thread_service_request();
    /* r130 (04-6): ents/count guest se escribian en sitio (entradas de
     * 0x310 bytes): un array corto/al borde de pagina tumbaba el host
     * o pisaba memoria ajena. Cada entrada se compone en host y se
     * entrega acotada; solo cuentan las entregadas y el snapshot solo
     * avanza tras entregar. */
    if (!count || fs_put_i64(count, 0) != RES_OK) return RES_FAIL;
    if (!hh || (max > 0 && !ents)) return RES_FAIL; if (max < 0) max = 0;
    PATH_LOCK(); dirh_t *h = dir_lookup(hh); int64_t n = 0; struct dirent *e;
    if (!h) return RES_FAIL;
    if (h->snap) {
        while (n < max && h->psnap < h->nsnap) { DirectoryEntry *src = &h->snap[h->psnap];
            if (!(h->mode & (src->type == ENT_DIR ? DIRMODE_DIR : DIRMODE_FILE))) { h->psnap++; continue; }
            if (!fs_put(&ents[n], src, sizeof *src)) { (void)fs_put_i64(count, n); return RES_FAIL; }
            h->psnap++; n++; }
        return fs_put_i64(count, n);
    }
    int dfd = dirfd(h->d);
    while (n < max) {   /* r167 (04-6): un error de readdir se leia como fin del listado y el guest recibia RES_OK con un conteo parcial; error = RES_FAIL con lo ya entregado contado */
        errno = 0; e = readdir(h->d);
        if (!e) { if (errno) { int rerr = errno; (void)fs_put_i64(count, n); errno = rerr; return err_res("readdir", h->path); } break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || dm_mod_save_hidden(e->d_name)) continue;
        struct stat st; int isdir;
        if (e->d_type == DT_DIR) isdir = 1;
        else { if (fstatat(dfd, e->d_name, &st, 0)) continue; isdir = S_ISDIR(st.st_mode); }
        if (!(h->mode & (isdir ? DIRMODE_DIR : DIRMODE_FILE))) continue;
        DirectoryEntry o = {0};
        if (!guest_name(h->path, e->d_name, o.name, sizeof o.name)) { char c[1280]; snprintf(c, sizeof c, "%s/%s", h->path, e->d_name); (void)fs_put_i64(count, n); return err_res("directory name", c); }
        o.type = isdir ? ENT_DIR : ENT_FILE; o.size = isdir ? 0 : st.st_size;
        if (!fs_put(&ents[n], &o, sizeof o)) { (void)fs_put_i64(count, n); return RES_FAIL; }
        n++;
    }
    return fs_put_i64(count, n);
}
HLE_FORCE("_ZN2nn2fs14CloseDirectoryENS0_15DirectoryHandleE", "fsp-srv → closedir(3)", void, h_fs_CloseDirectory, uint64_t hh) { dm_thread_service_request();
    if (!hh) return;   // the game also closes after a failed open (handle 0): nothing to do in the original either
    PATH_LOCK(); dirh_t *h = dir_unregister(hh);   /* r98: segundo Close = no-op */
    if (!h) return;
    if (h->d) closedir(h->d); if (h->od) closedir(h->od); free(h->snap); free(h);
}

// ---------- Overloads from newer SDKs (SDK 16: MountRom without a cache, ReadFile without the bytes-read output / with read options, directory entry count) ----------
HLE_FORCE("_ZN2nn2fs8MountRomEPKc", "fsp-srv; rom → host RomFS directory (overload without the cache arguments)", Result, h_fs_MountRom1, const char *name) { return h_fs_MountRom(name, NULL, 0); }
// ReadFile without the bytes-read output: the read must be complete; a short read (past the end of file) is returned as a failure
HLE_FORCE("_ZN2nn2fs8ReadFileENS0_10FileHandleElPvm", "fsp-srv → pread(2), must read in full", Result, h_fs_ReadFileExact, uint64_t h, int64_t off, void *buf, size_t sz) {
    size_t got = 0; Result r = h_fs_ReadFile(&got, h, off, buf, sz);
    if (r != RES_OK) return r;
    if (got != sz) { LOG("fs ReadFile short read: fd %d offset %lld wanted %zu got %zu", (int)FH_IN(h), (long long)off, sz, got); return RES_FAIL; }
    return RES_OK;
}
HLE_FORCE("_ZN2nn2fs8ReadFileEPmNS0_10FileHandleElPvmRKNS0_10ReadOptionE", "fsp-srv → pread(2) (overload with read options, which the host ignores)", Result, h_fs_ReadFileOpt,
          size_t *out, uint64_t h, int64_t off, void *buf, size_t sz, const void *opt) { (void)opt; return h_fs_ReadFile(out, h, off, buf, sz); }

// exact ReadFile overload with ReadOption (SDK 6.4.0).
HLE_FORCE("_ZN2nn2fs8ReadFileENS0_10FileHandleElPvmRKNS0_10ReadOptionE",
          "fsp-srv: exact read with read options",
          Result, h_fs_ReadFileExactOpt,
          uint64_t h, int64_t off, void *buf,
          size_t sz, const void *opt) {
    (void)opt;
    return h_fs_ReadFileExact(h, off, buf, sz);
}
HLE_FORCE("_ZN2nn2fs22GetDirectoryEntryCountEPlNS0_15DirectoryHandleE", "fsp-srv; directory entry count (filtered by the mode given at open, read position untouched)", Result, h_fs_DirCount, int64_t *out, uint64_t hh) { dm_thread_service_request();
    if (!out) return RES_FAIL;
    PATH_LOCK(); dirh_t *h = dir_lookup(hh); int64_t n = 0;
    if (!h) return RES_FAIL;   /* r98: ni el nulo se rechazaba */
    if (h->snap) { for (int64_t i = 0; i < h->nsnap; i++) if (h->mode & (h->snap[i].type == ENT_DIR ? DIRMODE_DIR : DIRMODE_FILE)) n++; return fs_put_i64(out, n); }   /* r130 (04-7) */
    DIR *d = opendir(h->path); if (!d) return err_res("opendir", h->path);
    struct dirent *e;
    for (;;) {   /* r167 (04-6): un error de readdir se leia como fin y el conteo salia corto como si fuera exacto */
        errno = 0; e = readdir(d);
        if (!e) { if (errno) { int rerr = errno; closedir(d); errno = rerr; return err_res("readdir", h->path); } break; }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..") || dm_mod_save_hidden(e->d_name)) continue;   // a mod library's own file (hle_mod.c)
        char c[1280]; snprintf(c, sizeof c, "%s/%s", h->path, e->d_name);
        struct stat st; if (stat(c, &st)) continue;
        if (h->mode & (S_ISDIR(st.st_mode) ? DIRMODE_DIR : DIRMODE_FILE)) n++;
    }
    closedir(d); return fs_put_i64(out, n);   /* r130 (04-7) */
}
// Whether the user's save data exists: the first user's directory is created at mount time, so from the game's point of view it always exists; another user's once
// EnsureSaveData made it. A game asks before it offers to make one (Super Mario Bros. Wonder keeps a save file per user)
// log per-user IsSaveDataExisting like the ApplicationId overload
HLE_FORCE("_ZN2nn2fs18IsSaveDataExistingERKNS_7account3UidE", "fsp-srv; save data exists: the first user's always, another user's once made (returns bool)", unsigned, h_fs_SaveExists, const void *uid) {
    unsigned r = (unsigned)user_save_exists(uid);
    LOG("fs asks whether save data exists (user): %s", r ? "yes" : "no");
    return r;
}

// File system access log and thread priority: on the real device both ask fsp-srv (the access log switch lives in the service); the host has no access log and priority does not affect pread
HLE_FORCE("_ZN2nn2fs26SetPriorityOnCurrentThreadENS0_8PriorityE", "fsp-srv; file read priority, ignored by the host", void, h_fs_SetPrio, int prio) { FS_LOG("[RED] fs::SetPriorityOnCurrentThread %d: ignored by the host (read priority does not change)", prio); }   /* r184 (04-7): setter mudo; el getter de access log si responde honesto (off) */
HLE_FORCE("_ZN2nn2fs6detail18IsEnabledAccessLogEj", "fsp-srv; access log always off (returns bool)", unsigned, h_fs_AccessLogMask, unsigned mask) { if (mask) FS_LOG("[RED] fs::detail::IsEnabledAccessLog mask %#x: the host has no access log, answering off anyway", mask); return 0; } /* r187 (04-7) */
HLE_FORCE("_ZN2nn2fs6detail18IsEnabledAccessLogEv", "fsp-srv; access log always off (returns bool)", unsigned, h_fs_AccessLog, void) { FS_LOG("[RED] fs::detail::IsEnabledAccessLog: the host has no access log, answering off anyway"); return 0; } /* r187 (04-7) */
