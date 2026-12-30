// Saves through a cloud folder (iCloud Drive): see save_sync.h. Plain C on system calls and the platform layer's inline calls only (plat/plat.h), so the Mac launcher links it as the host does (dm/mac/pack_app.py).
// A packed save (<folder>/<title ID>/save.dmsync), little-endian:
//   header  "DMSYNC1\n", u32 version (1), u32 entries, 32 hex digits of the hash, i64 saved, char title[24], char device[64]
//   entry   u8 type (1 folder, 2 file), u8 0, u16 path length, u16 guest-name length, u16 0, u64 size, i64 mtime; the path (save/... or save_device/...), the guest name, the contents
//   end     "DMSYNCE\n", then the end of the file (a file cut off anywhere is refused)
// The hash runs over each entry's first 16 header bytes (not the date), its path, its guest name and its contents, in the order walk() visits them.
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE  // r126 (06-10): mkstemps/O_NOFOLLOW/futimens on Darwin; _DEFAULT_SOURCE (r114) is glibc-only and declared nothing here
#endif
#include "save_sync.h"
#include "plat/plat.h"
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h> // r126 (06-7): size_t below
#include <stdint.h>
#include <sys/types.h> // r126 (06-7): ssize_t below
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>

#define SLOG(...) do { fprintf(stderr, "[dm] save sync: " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define SRED(...) do { fprintf(stderr, "[dm] [RED] save sync: " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define GUEST_NAME "org.d2rmobile.guest-name"   // hle_fs.c FS_GUEST_NAME: a file's guest name when its host name had to differ (a case collision); part of the save
void front_save_backup_exclude(const char *dir);   /* r208 (06-2): save_sync_apple.m; debil abajo sin front Apple */
#define QUIET_MS 3000    // a game often commits several times in a row: the sender waits until it has been quiet this long
#define FETCH_MS 10000   // the longest the game waits at its first save mount for the cloud's copy (a download); then it plays on with this device's save
#define KEEP_BACKUPS 10  // backups kept of each side (local, cloud); older ones are removed when a new one is made
#define SS_MAX_ENTRIES 100000        // r103 (06-6): the same caps as a save backup in the launcher; a damaged or foreign bundle must not fill the disk before its hash is judged
#define SS_MAX_BYTES (4ull << 30)    // total contents bytes, judged from the entry headers before anything is written
enum { HDR = 8 + 4 + 4 + SS_HASH + 8 + 24 + 64, ENT = 24, CHUNK = 1 << 16 };   // header bytes, entry header bytes, the copy buffer
// The most a bundle ss_read can accept can weigh (r108, 06-2): header, end mark, and per entry its
// header, a path under PATH_MAX, a guest name up to 1024 and the contents cap between them. The
// fetch copies no more than this before ss_read judges it: a huge planted save.dmsync filled the
// disk first (the fetch timeout abandons the wait, not the copying thread).
#define SS_MAX_BUNDLE ((uint64_t)HDR + 8 + (uint64_t)SS_MAX_ENTRIES * (ENT + (PATH_MAX - 1) + 1024) + SS_MAX_BYTES)
/* r128 (06-9): __attribute__((nonstring)) is a GCC/clang extension, not gnu11; it is
   required here only to silence the unterminated-string warning on these 8-byte marks
   (never NUL-terminated, only memcmp/fwrite with sizeof). Other compilers get the
   equivalent byte initializer, which needs no attribute. */
#if defined(__clang__) || defined(__GNUC__)
static const char MAGIC[8] __attribute__((nonstring)) = "DMSYNC1\n", END[8] __attribute__((nonstring)) = "DMSYNCE\n";
#else
static const char MAGIC[8] = {'D', 'M', 'S', 'Y', 'N', 'C', '1', '\n'},
                  END[8] = {'D', 'M', 'S', 'Y', 'N', 'C', 'E', '\n'};
#endif
static const char *const FOLDERS[2] = {"save", "save_device"};   // their names in a packed save; on disk DM_SAVE and DM_SAVE_device (hle_fs.c h_fs_MountDeviceSave)
static int ss_open_regular(const char *path);   // below, with the weak defaults

// ---------- files ----------
static int folder_path(const char *save, int i, char *out, size_t n) { return snprintf(out, n, i ? "%s_device" : "%s", save) >= (int)n ? -1 : 0; }   // r107 (06-6): a truncated folder path is another folder

static void free_names(char **v, size_t n) { for (size_t i = 0; i < n; i++) free(v[i]); free(v); }
static int by_name(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
// A folder's names in byte order, without . and ..; -1 when it cannot be read
/* r160 (06-2/06-3): names_of ordenaba siempre; rm_tree
 * no necesita orden para borrar y prune reordena por
 * backup_cmp, así que ambos pagaban un qsort de hasta
 * 1.000.000 de nombres en vano. walk sí lo necesita
 * (orden del hash). Mismo conjunto y mismo veredicto. */
static int names_of(const char *dir, char ***out, size_t *count, int sorted) {
    DIR *d = opendir(dir); if (!d) return -1;
    char **v = NULL; size_t n = 0, cap = 0; struct dirent *e; int r = 0;
    for (;;) {   /* r95: un error de readdir se leía como fin: lista parcial como completa (un pack incompleto podía subir a la nube) */
        errno = 0; e = readdir(d); if (!e) break;
        /* r158 (06-1): dos strcmp enteros por nombre
         * (hasta 1.000.000) para juzgar «.»/«..»; por
         * bytes, mismo veredicto. */
        if (e->d_name[0] == '.' &&
            (!e->d_name[1] || (e->d_name[1] == '.' && !e->d_name[2]))) continue;
        /* r129 (06-10): every name in the folder was duplicated and
         * sorted before any cap judged the folder -- a save (or a
         * planted folder) with millions of entries in one directory
         * allocated without bound on the sender thread, past the
         * SS_MAX_ENTRIES a packed save may hold in total. Past a
         * generous bound the folder is unreadable, as a readdir
         * error already was. */
        if (n >= (size_t)1 << 20) { r = -1; break; }
        if (n == cap) { char **w = realloc(v, (cap = cap ? cap * 2 : 16) * sizeof *v); if (!w) { r = -1; break; } v = w; }
        if (!(v[n] = strdup(e->d_name))) { r = -1; break; }
        n++;
    }
    if (errno) r = -1;
    closedir(d);
    if (r) { free_names(v, n); return -1; }
    if (n && sorted) qsort(v, n, sizeof *v, by_name); /* r160 (06-2/06-3) */
    *out = v; *count = n; return 0;
}

static int mkdirs(const char *path) {   // mkdir -p
    /* r161 (06-9): snprintf reescaneaba la ruta con
     * formato para copiarla; largo y memcpy, mismo
     * juicio de PATH_MAX. */
    char p[PATH_MAX]; size_t path_len = strlen(path);
    if (path_len >= sizeof p) return -1;
    memcpy(p, path, path_len + 1);
    for (char *s = p + 1; *s; s++) if (*s == '/') { *s = 0; mkdir(p, 0755); *s = '/'; }
    if (mkdir(p, 0755) && errno != EEXIST) return -1;
    // r113 (06-5): EEXIST was success whatever stood there: a file
    // (or a link to one) at the folder's name read as the folder
    // made, and the write under it failed later with a generic
    // error -- or, for a link to a folder, went through it.
    struct stat st;
    return lstat(p, &st) || !S_ISDIR(st.st_mode) ? -1 : 0;
}

// mkdir -p under a judged base, every component below it a real
// directory (r110, 06-7): ss_read unpacks into a fresh folder, but
// a symlink planted where a bundle folder goes (or above it) made
// mkdirs take EEXIST as success and the entries under it were
// written through the link, outside the unpack folder.
/* r157 (06-1): por entrada del bundle (100.000) snprintf
 * reescaneaba la ruta, strlen la base y strncmp la
 * comparaba entera; longitudes pasadas y memcpy/memcmp,
 * mismo juicio de PATH_MAX y de prefijo. */
static int mkdirs_under(const char *base, size_t bl, const char *path, size_t path_len) {
    char p[PATH_MAX]; if (path_len >= sizeof p) return -1;
    memcpy(p, path, path_len + 1);
    if (path_len <= bl || memcmp(p, base, bl) || p[bl] != '/') return -1;
    for (char *s = p + bl + 1;; s++) {
        if (*s != '/' && *s) continue;
        int last = !*s; *s = 0;
        if (mkdir(p, 0755) && errno != EEXIST) return -1;
        struct stat st;
        if (lstat(p, &st) || !S_ISDIR(st.st_mode)) return -1;
        if (last) return 0;
        *s = '/';
    }
}

// fsync a folder itself, so a rename/creation inside it
// survives a power cut (r119, 06-2/06-7: the fetch rename
// and the damaged-bundle backup's folder never got it, as
// ss_pack/store/write_base already did for theirs).
static int fsync_dir(const char *dir) {
    int dfd = open(dir, O_RDONLY);
    if (dfd < 0) return -1;
    int r = fsync(dfd) ? -1 : 0;
    // r124 (06-4): first errno kept, as fsync_parent in
    // save_sync_apple.m (r123, 06-3) -- a failing close
    // replaced fsync's errno in the caller's log.
    int error = r ? errno : 0;
    if (close(dfd) && !r) { r = -1; error = errno; }
    if (r && error) errno = error;
    return r;
}
static int fsync_parent(const char *path) {
    /* r161 (06-9): snprintf copiaba la ruta entera y
     * strrchr la re-recorría; la última barra sale
     * de la ruta original y solo se copia el padre,
     * mismo juicio de PATH_MAX y mismo padre. */
    size_t path_len = strlen(path);
    if (path_len >= PATH_MAX) return -1;
    const char *slash = strrchr(path, '/');
    char dir[PATH_MAX];
    if (!slash) { dir[0] = '.'; dir[1] = 0; }
    else if (slash == path) { dir[0] = '/'; dir[1] = 0; }
    else { memcpy(dir, path, (size_t)(slash - path)); dir[slash - path] = 0; }
    return fsync_dir(dir);
}
// r120 (06-4): save/cloud/backup paths went to the log whole --
// a folder name with a newline (the picked cloud folder, the
// visible saves folder) spoofed log lines, as DM_SAVE_SYNC did
// (r118 06-6) and CloudSaves' paths did (r119 06-8). Bounded,
// controls out, into a caller buffer, as there.
static const char *log_safe(const char *text, char *buf, size_t n) {
    if (!text) text = "?";
    size_t i = 0;
    for (; text[i] && i + 1 < n && i < 160; i++)
        buf[i] = ((unsigned char)text[i] < 0x20 || text[i] == 0x7f) ? '?' : text[i];
    /* r225 (06-2): gemelo de CloudSaves r194 -- el corte a
     * 160 partia una secuencia UTF-8 valida y el log quedaba
     * no UTF-8. Retroceder las continuaciones huerfanas. */
    { size_t j = i;
      while (j && ((unsigned char)buf[j - 1] & 0xC0) == 0x80) j--;
      if (j < i && j) {
          unsigned char lead = (unsigned char)buf[j - 1];
          size_t want = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC2 ? 2 : 0;
          if (want && i - (j - 1) < want) i = j - 1;
      } else if (i && (unsigned char)buf[i - 1] >= 0xC2) i--; }
    buf[i] = 0;
    return buf;
}

/* r246 (06-4): morir a mitad de un mkstemp (store a la
 * nube, write_base, marcador de pull) dejaba su temporal
 * para siempre: el .nosync parcial en la carpeta de la
 * nube (hasta el tope del bundle, sin subir pero ocupando
 * en el dispositivo) y los .tmp junto a la viva. Nadie
 * barría el patrón. Se barre antes de crear el siguiente
 * (store) o al montar (los de junto a la viva): patrón
 * exacto prefijo + 6 alfanuméricos + sufijo, archivo
 * regular, sin seguir enlaces. El envío va de uno en uno
 * (g_send_mu) y el .nosync de otro dispositivo no se
 * sube, así que no se pisa un temporal en curso. */
static void sweep_stale_temps(const char *dir, const char *prefix,
                              const char *suffix) {
    DIR *d = opendir(dir);
    if (!d) return;
    size_t plen = strlen(prefix), slen = strlen(suffix);
    /* Recoger antes de borrar: unlink dentro de readdir
     * puede saltar hijos. */
    char **stale = NULL;
    size_t count = 0, cap = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        const char *name = e->d_name;
        if (strlen(name) != plen + 6 + slen
            || memcmp(name, prefix, plen)
            || memcmp(name + plen + 6, suffix, slen)) continue;
        int pattern = 1;
        for (size_t i = 0; i < 6; i++) {
            unsigned char c = (unsigned char)name[plen + i];
            if (!isalnum(c)) { pattern = 0; break; }
        }
        if (!pattern) continue;
        if (count == cap) {
            size_t next = cap ? cap * 2 : 16;
            char **grown = realloc(stale, next * sizeof *grown);
            if (!grown) break;
            stale = grown;
            cap = next;
        }
        stale[count] = strdup(name);
        if (!stale[count]) break;
        count++;
    }
    closedir(d);
    for (size_t i = 0; i < count; i++) {
        char path[PATH_MAX];
        struct stat st;
        if (snprintf(path, sizeof path, "%s/%s", dir, stale[i])
                < (int)sizeof path
            && !lstat(path, &st) && S_ISREG(st.st_mode)
            && unlink(path)) {
            char b[176];
            SRED("cannot remove the stale sync temp %s (errno=%d)",
                 log_safe(path, b, sizeof b), errno);
        }
        free(stale[i]);
    }
    free(stale);
}

// There at all, a broken symlink included (r110, 06-3): access()
// follows the link, so pull read a broken link at the live folder,
// at .new or at a journal as nothing there -- the journal ignored,
// the .new left blocking the rename, the live link failing the
// rename with a generic error instead of being swapped away.
static int exists_any(const char *path) { struct stat st; return !lstat(path, &st); }

/* r156 (06-8): snprintf reescaneaba p entero por hijo
 * (cuadrático con la profundidad, gemelo de walk r155);
 * longitud pasada y memcpy, mismo juicio de PATH_MAX. */
static int rm_tree_depth(const char *p, size_t p_len, int depth) {   // rm -rf: 0 when nothing is left
    // r119 (06-5): recursion was unbounded -- a save nested
    // ~2000 deep (1-char names fit PATH_MAX) recursed with a
    // PATH_MAX buffer a frame and overflowed a sender
    // thread's stack. Past a depth no save reaches, refuse.
    if (depth > 64) return -1;
    struct stat st; if (lstat(p, &st)) return errno == ENOENT ? 0 : -1;
    if (!S_ISDIR(st.st_mode)) return unlink(p);
    char **v; size_t n; if (names_of(p, &v, &n, 0)) return -1; /* r160 (06-2) */
    int r = 0;
    /* r53: gemelo de hle_fs empty_dir: con p de PATH_MAX-1 c truncado es p y rm_tree se llamaba a sí mismo sin fin */
    for (size_t i = 0; i < n; i++) { char c[PATH_MAX]; size_t name_len = strlen(v[i]); if (p_len + 1 + name_len >= sizeof c) { r = -1; continue; } memcpy(c, p, p_len); c[p_len] = '/'; memcpy(c + p_len + 1, v[i], name_len + 1); if (rm_tree_depth(c, p_len + 1 + name_len, depth + 1)) r = -1; }
    free_names(v, n);
    return rmdir(p) ? -1 : r;
}
static int rm_tree(const char *p) { return rm_tree_depth(p, strlen(p), 0); }

// Anything in it but Finder's .DS_Store: an empty folder is no save (the host makes DM_SAVE at every mount, DM_SAVE_device at the device save's)
// Tri-state (r107, 06-1): 1 entries, 0 empty or not there yet, -1 there but unreadable (no read permission, an I/O
// error, a file where the folder goes). Unreadable used to read as empty: the mount decided pull, pull skipped
// the backup (had=0) yet still swapped and rm_tree'd the unreadable live folder whole, with no copy kept, and
// send_save skipped the clone and packed empty. Callers abort on -1 without touching the live save, as walk does.
static int has_entries(const char *dir) {
    struct stat st;
    // r115 (06-6): lstat, not stat -- the live folder itself as
    // a link to elsewhere was followed and counted (and packed)
    // as the save; the children were already refused (r109).
    // A link root is unreadable (-1), not a save.
    if (lstat(dir, &st)) return errno == ENOENT ? 0 : -1;
    if (!S_ISDIR(st.st_mode)) return -1;
    // First valid name decides (r108, 06-7): names_of duplicated and sorted the whole
    // folder just to answer empty-or-not, on every mount, send and pull.
    DIR *d = opendir(dir); if (!d) return -1;
    int r = 0;
    for (;;) {
        errno = 0; struct dirent *e = readdir(d);
        if (!e) { if (errno) r = -1; break; }
        /* r159 (06-1): dos strcmp enteros por nombre y
         * otro para .DS_Store; juicio por bytes. */
        if (e->d_name[0] == '.' &&
            (!e->d_name[1] || (e->d_name[1] == '.' && !e->d_name[2]))) continue;
        // r114 (06-7): only a regular .DS_Store is Finder's;
        // a folder (or link/special) of that name was skipped
        // whole, so a save holding only it read as empty and
        // its contents never synced, with nothing said.
        /* r161 (06-8): strcmp reescaneaba la cola de
         * «.DS_Store» y snprintf la ruta hija; bytes
         * exactos y memcpy con el largo del dir. */
        if (!memcmp(e->d_name, ".DS_Store", 10)) {
            char child[PATH_MAX]; struct stat cst;
            // r116 (06-9): if the child's path does not fit, the
            // regular-file judgement cannot be made and this
            // counted as a save present (1) while walk over the
            // same folder fails on the long path (-1): the mount
            // decided there was a save and the pack aborted.
            // Unreadable, coherently with walk.
            size_t dir_len = strlen(dir);
            if (dir_len + 1 + 9 >= sizeof child) { r = -1; break; }
            memcpy(child, dir, dir_len); child[dir_len] = '/';
            memcpy(child + dir_len + 1, ".DS_Store", 10);
            if (!lstat(child, &cst) && S_ISREG(cst.st_mode)) continue;
        }
        r = 1; break;
    }
    closedir(d); return r;
}

typedef int (*visit_fn)(void *ctx, const char *abs, const char *rel, const struct stat *st);
// Every entry under abs, depth first, a folder before what it holds, names in byte order: the order that gives the same save the same hash on every device.
// Finder's .DS_Store is left out (a save folder someone opened in Finder is still the same save); a link or special file fails the walk (r109, 06-3)
/* r155 (06-6): snprintf reescaneaba abs y rel enteros por
 * hijo (la profundidad los alarga: cuadrático en la ruta,
 * 100.000 entradas) solo para concatenar el nombre.
 * Longitudes pasadas y memcpy; el mismo juicio de que
 * quepa en PATH_MAX y las mismas rutas. */
static int walk_depth(const char *abs, size_t abs_len, const char *rel, size_t rel_len,
                      visit_fn fn, void *ctx, int depth) {
    if (depth > 64) return -1;   // r119 (06-5): as rm_tree
    // r115 (06-6): the root judged too, not only its children --
    // opendir followed a linked live folder out of the save.
    { struct stat rst; if (lstat(abs, &rst) || !S_ISDIR(rst.st_mode)) return -1; }
    char **v; size_t n; if (names_of(abs, &v, &n, 1)) return -1;
    int r = 0;
    for (size_t i = 0; i < n && !r; i++) {
        char a[PATH_MAX], p[PATH_MAX]; struct stat st;
        size_t name_len = strlen(v[i]);
        /* r160 (06-1): strcmp reescaneaba el nombre por
         * hijo (100.000) con name_len ya sabido; largo y
         * memcmp, mismo juicio. */
        int ds_store = name_len == 9 && !memcmp(v[i], ".DS_Store", 9);
        if (abs_len + 1 + name_len >= sizeof a || rel_len + 1 + name_len >= sizeof p) r = -1;
        else {
            memcpy(a, abs, abs_len); a[abs_len] = '/'; memcpy(a + abs_len + 1, v[i], name_len + 1);
            memcpy(p, rel, rel_len); p[rel_len] = '/'; memcpy(p + rel_len + 1, v[i], name_len + 1);
            if (lstat(a, &st)) r = -1;
        }
        if (r) ;
        // r114 (06-7): as has_entries -- a .DS_Store folder is
        // not Finder's file; refusing it says so instead of
        // packing a save without everything under it (the
        // reader refuses that path too, so it cannot sync).
        else if (ds_store && !S_ISREG(st.st_mode)) r = -1;
        else if (ds_store) continue;
        else if (S_ISDIR(st.st_mode)) { if (!(r = fn(ctx, a, p, &st))) r = walk_depth(a, abs_len + 1 + name_len, p, rel_len + 1 + name_len, fn, ctx, depth + 1); }
        else if (S_ISREG(st.st_mode)) r = fn(ctx, a, p, &st);
        else r = -1;   /* r109 (06-3): a link or special file was silently left out of the pack and the hash, so it never synced and nothing said so */
    }
    free_names(v, n); return r;
}
static int walk(const char *abs, const char *rel, visit_fn fn, void *ctx) { return walk_depth(abs, strlen(abs), rel, strlen(rel), fn, ctx, 0); }

static int write_all(int fd, const void *b, size_t n) {
    for (const char *p = b; n; ) { ssize_t k = write(fd, p, n); if (k < 0 && errno == EINTR) continue; if (k <= 0) return -1; p += k; n -= (size_t)k; }
    return 0;
}

static int copy_fd_limit(int in, int out, uint64_t limit) {
    char *b = malloc(CHUNK); if (!b) return -1;
    ssize_t k; int r = 0; uint64_t total = 0;
    while ((k = read(in, b, CHUNK)) != 0) {
        if (k < 0) { if (errno == EINTR) continue; r = -1; break; }
        if ((uint64_t)k > limit - total) { errno = EFBIG; r = -1; break; }   // r108 (06-2): past the cap, stop writing
        total += (uint64_t)k;
        if (write_all(out, b, (size_t)k)) { r = -1; break; }
    }
    free(b); return r;
}

/* r159 (06-2): snprintf por byte (32 por huella, en
 * cada pack/lectura); tabla de dígitos, mismos bytes. */
static void hex(const uint8_t *d, char *out) {
    static const char digits[] = "0123456789abcdef";
    for (int i = 0; i < SS_HASH / 2; i++) {
        out[2 * i] = digits[d[i] >> 4];
        out[2 * i + 1] = digits[d[i] & 15];
    }
    out[SS_HASH] = 0;
}

static void when(int64_t t, char *out, size_t n) {   // a save's time in the log
    time_t tt = (time_t)t; struct tm tm;
    if (!t || !localtime_r(&tt, &tm) || !strftime(out, n, "%Y-%m-%d %H:%M:%S", &tm)) snprintf(out, n, "unknown");
}

static void device_name(char *out, size_t n) {   // the model ("Mac16,1", "iPhone17,1"): which device a save came from, for the log
    char model[64] = ""; plat_device_model(model, sizeof model);
    // r114 (06-6): a control in the model went into the
    // bundle header, which ss_read refuses (r112, 06-2), so
    // the pack uploaded a bundle this code read as damaged;
    // and it spoofed log lines on the way. Printable only.
    for (char *c = model; *c; c++) if ((unsigned char)*c < 0x20 || *c == 0x7f) *c = '?';
    snprintf(out, n, "%s", model[0] ? model : "unknown");
}

static void upper_title(const char *title, char *out, size_t n) {   // one spelling of the title ID in the cloud, whoever packed the app
    size_t i = 0; for (; title[i] && i + 1 < n; i++) out[i] = (char)toupper((unsigned char)title[i]);
    out[i] = 0;
}

// ---------- packing ----------
// over: the save is past the reader's own caps (SS_MAX_ENTRIES /
// SS_MAX_BYTES). Only judged when packing to a file (r104, 06-6): a scan
// still hashes an oversize save so the mount can compare and pull, but
// ss_pack refuses to write a bundle this same code would read back as
// damaged, and says so instead of uploading it.
typedef struct { plat_sha256_t sha; FILE *out; ss_meta *m; uint32_t entries; uint64_t bytes; int over; uint8_t buf[CHUNK]; } packer;

static int pack_entry(void *c, const char *abs, const char *rel, const struct stat *st) {
    packer *k = c;
    char guest[1024]; ssize_t gl = plat_getxattr(abs, GUEST_NAME, guest, sizeof guest);
    // Only ENOATTR means no guest name (r105, 06-4): any
    // other error (too long, unreadable) used to pack the
    // file without its guest name, and the restore left
    // it under its host (.dm-case-N) name.
    if (gl < 0 && errno != PLAT_ENOATTR) return -1;
    if (gl < 0) gl = 0;
    // The reader refuses a guest name with controls, '/' or
    // "\\" (r106, 06-4): packing one anyway uploaded a bundle
    // this same code then read as damaged and replaced.
    // A guest name is one path component (r111, 06-6): over 255
    // bytes it packed and uploaded, and the reader set it back as
    // an xattr the guest filesystem can never name a file by.
    if (gl > 255) return -1;
    for (ssize_t gi = 0; gi < gl; gi++)
        if ((unsigned char)guest[gi] < 0x20 || guest[gi] == 0x7f || guest[gi] == '/' || guest[gi] == '\\') return -1;
    if ((gl == 1 && guest[0] == '.') || (gl == 2 && guest[0] == '.' && guest[1] == '.')) return -1; // r126 (06-2): -Wlogical-op-parentheses
    /* r156 (06-10): strlen y el escaneo de controles
     * recorrían rel dos veces por entrada (100.000); una
     * pasada cuenta y juzga, mismo veredicto. */
    size_t pl = 0; int file = S_ISREG(st->st_mode);
    for (; rel[pl]; pl++)   // r112 (06-3): as path_ok
        if ((unsigned char)rel[pl] < 0x20 || rel[pl] == 0x7f || rel[pl] == '\\') return -1;
    if (pl > UINT16_MAX) return -1;
    uint8_t h[ENT] = {(uint8_t)(file ? 2 : 1)}; uint16_t pl16 = (uint16_t)pl, gl16 = (uint16_t)gl;
    uint64_t size = file ? (uint64_t)st->st_size : 0; int64_t mt = st->st_mtime;
    if (k->out) {
        if (k->entries >= SS_MAX_ENTRIES || size > SS_MAX_BYTES - k->bytes) { k->over = 1; return -1; }
        k->bytes += size;
    }
    memcpy(h + 2, &pl16, 2); memcpy(h + 4, &gl16, 2); memcpy(h + 8, &size, 8); memcpy(h + 16, &mt, 8);
    plat_sha256_update(&k->sha, h, 16); plat_sha256_update(&k->sha, rel, pl); plat_sha256_update(&k->sha, guest, (size_t)gl);
    if (k->out && (fwrite(h, 1, ENT, k->out) != ENT || fwrite(rel, 1, pl, k->out) != pl || fwrite(guest, 1, (size_t)gl, k->out) != (size_t)gl)) return -1;
    k->entries++;
    if (!file) return 0;
    // r110 (06-9): walk judged this path a regular file, but the
    // open followed whatever replaced it since; a symlink swapped
    // in between packed its target under the save's name. No-follow
    // and the same inode walk saw, or nothing is packed.
    int fd = open(abs, O_RDONLY | O_NOFOLLOW); if (fd < 0) return -1;
    { struct stat fst; if (fstat(fd, &fst) || fst.st_dev != st->st_dev || fst.st_ino != st->st_ino) { close(fd); return -1; } }
    uint64_t left = size; ssize_t got = 0;
    while (left && (got = read(fd, k->buf, left < CHUNK ? (size_t)left : CHUNK)) != 0) {
        if (got < 0) { if (errno == EINTR) continue; break; }
        plat_sha256_update(&k->sha, k->buf, (size_t)got);
        if (k->out && fwrite(k->buf, 1, (size_t)got, k->out) != (size_t)got) break;
        left -= (uint64_t)got;
    }
    if (!left) { char extra; ssize_t more; do { more = read(fd, &extra, 1); } while (more < 0 && errno == EINTR); if (more != 0) left = 1; }   /* r109 (06-4): grown since the stat was packed truncated to the old size, hash and all */
    close(fd);
    if (left) return -1;   // a failed read, or a file shorter/longer than its size (the save is a clone no Commit touches, so not one being written)
    k->m->files++;
    if (mt > k->m->saved) k->m->saved = mt;
    return 0;
}

static int pack_save(const char *save, packer *k) {
    plat_sha256_init(&k->sha);
    k->m->saved = INT64_MIN;   // r105, 06-3: a save whose newest file predates 1970
    for (int i = 0; i < 2; i++) {
        char dir[PATH_MAX]; if (folder_path(save, i, dir, sizeof dir)) return -1;
        int he = has_entries(dir);
        if (he < 0 || (he && walk(dir, FOLDERS[i], pack_entry, k))) return -1;
    }
    uint8_t d[32]; plat_sha256_final(d, &k->sha); hex(d, k->m->hash);
    if (!k->m->files) k->m->hash[0] = 0, k->m->saved = 0;   // no save: no hash, so that "nothing here" compares as nothing
    return 0;
}

int ss_scan(const char *save, ss_meta *m) {
    if (!m) return -1;
    memset(m, 0, sizeof *m);
    if (!save || !*save) return -1;
    /* r133 (06-5): malloc + campos; calloc ponía a cero el buf
       de 64 KiB que read sobrescribe y la sha que se inicializa. */
    packer *k = malloc(sizeof *k); if (!k) return -1;
    k->out = NULL; k->entries = 0; k->bytes = 0; k->over = 0;
    k->m = m; int r = pack_save(save, k);
    free(k); return r;
}

int ss_pack(const char *save, const char *title, const char *out, ss_meta *m) {
    if (!m) return -1;
    memset(m, 0, sizeof *m);
    // The header holds 24 bytes of title (r106, 06-5): a longer
    // one was truncated into a bundle no mount would claim.
    if (!save || !*save || !title || !*title || strnlen(title, 24) >= 24 || !out || !*out) return -1;   /* r162 (06-8): strlen recorría un title de megas entero para juzgar >= 24 */
    // r114 (06-6): as the device name -- a title with a
    // control, '/' or '\\' packed into a header ss_read
    // refuses, or a cloud folder path of its own.
    for (const char *c = title; *c; c++)
        if ((unsigned char)*c < 0x20 || *c == 0x7f || *c == '/' || *c == '\\') return -1;
    upper_title(title, m->title, sizeof m->title); device_name(m->device, sizeof m->device);
    packer *k = malloc(sizeof *k); if (!k) return -1; /* r133 (06-5): como ss_scan */
    k->out = NULL; k->entries = 0; k->bytes = 0; k->over = 0;
    k->m = m; int r = -1;
    uint8_t hdr[HDR] = {0}; uint32_t version = 1;
    // Beside the output and renamed over it (r112, 06-4): the
    // output was truncated first, so a pack that then failed
    // (unreadable save, over the caps) destroyed the bundle
    // already there and unlinked the remains. A symlink at
    // the output name still refuses, as r111 (06-8).
    char tmp[PATH_MAX + 16];
    struct stat ost;
    if (snprintf(tmp, sizeof tmp, "%s.tmp.XXXXXX", out) >= (int)sizeof tmp
        || (!lstat(out, &ost) && S_ISLNK(ost.st_mode))) { free(k); return -1; }
    int tmp_made = 0;   /* r232 (06-1): solo se borra el temporal que esta llamada creo */
    { int fd = mkstemp(tmp);
      if (fd >= 0) tmp_made = 1;
      if (fd >= 0 && fchmod(fd, 0644)) { close(fd); unlink(tmp); tmp_made = 0; fd = -1; }
      if (fd >= 0) { k->out = fdopen(fd, "wb"); if (!k->out) { close(fd); unlink(tmp); tmp_made = 0; } } }
    if (!k->out || fwrite(hdr, 1, HDR, k->out) != HDR || pack_save(save, k) || fwrite(END, 1, sizeof END, k->out) != sizeof END) goto done;
    memcpy(hdr, MAGIC, 8); memcpy(hdr + 8, &version, 4); memcpy(hdr + 12, &k->entries, 4); memcpy(hdr + 16, m->hash, strlen(m->hash));
    memcpy(hdr + 48, &m->saved, 8); memcpy(hdr + 56, m->title, strlen(m->title)); memcpy(hdr + 80, m->device, strlen(m->device));
    if (fseeko(k->out, 0, SEEK_SET) || fwrite(hdr, 1, HDR, k->out) != HDR || fflush(k->out) || fsync(fileno(k->out))) goto done;
    r = 0;
done:
    if (k->out && fclose(k->out)) r = -1;
    int renamed = 0;
    if (!r && rename(tmp, out)) r = -1; else if (!r) renamed = 1;
    if (!r) {
        // r117 (06-3): the file was fsynced before the rename
        // but the folder never was, as write_base already does
        // (r108, 06-10): a power cut could lose the rename and
        // bring back the previous bundle (or none) after the
        // send was logged as done.
        char dir[PATH_MAX];
        /* r163 (06-10): snprintf copiaba la ruta entera y
         * strrchr la re-recorría para quedarse con la
         * carpeta; la barra se busca en el original y se
         * copia solo el prefijo, mismo juicio de PATH_MAX
         * y misma carpeta ("/" si la barra es la primera,
         * "." si no hay). */
        size_t out_len = strlen(out);
        if (out_len < sizeof dir) {
            const char *slash = strrchr(out, '/');
            if (slash == out) { dir[0] = '/'; dir[1] = 0; }
            else if (slash) { memcpy(dir, out, (size_t)(slash - out)); dir[slash - out] = 0; }
            else { dir[0] = '.'; dir[1] = 0; }
            // r124 (06-4): close failing after a good fsync
            // was dropped here and in write_base/the weak
            // store/Apple store; fsync_dir counts it and
            // keeps the first errno.
            if (fsync_dir(dir)) r = -1;
        } else r = -1;
    }
    if (k->over) r = -2;   // past the reader's caps: nothing is sent, and the caller logs why
    // r118 (06-4): after a successful rename the tmp name is
    // free -- unlinking it on the dir-fsync failure deleted
    // whatever had been planted there since, not our file.
    /* r232 (06-1): si mkstemp fallo, tmp aun es el patron
     * «<out>.tmp.XXXXXX» y el unlink de abajo borraba un
     * archivo del jugador con ese nombre literal (EMFILE
     * basta); y tras fchmod/fdopen fallidos ya se habia
     * borrado una vez. Como mod_persist/write_base: solo
     * lo creado aqui y aun no retirado. */
    if (r && !renamed && tmp_made) unlink(tmp);   // the previous bundle at `out` stays
    free(k); return r;
}

// A path in a packed save: under save/ or save_device/, with no empty, . or .. part (a damaged file must not write outside `into`)
/* r160 (06-6): memchr(path,0,pl) y path_ok recorrían la
 * ruta dos veces por entrada y pasada (100.000 x2); con
 * pl sabido, un NUL incrustado es el fin antes de pl y
 * la misma pasada lo rechaza. Mismo veredicto. */
/* r161 (06-1/06-2): path_ok y la pasada de
 * profundidad/componente/.DS_Store recorrían la
 * ruta dos veces por entrada y pasada (100.000 x2)
 * y strrchr la tercera para el basename; una
 * pasada juzga todo y deja el inicio del último
 * componente. Mismos veredictos. */
static int path_ok(const char *p, size_t pl, int is_file, size_t *last_start) {
    /* r159 (06-3): dos strncmp reescaneaban «save» por
     * entrada del bundle (100.000 x2 pasadas); bytes en
     * cortocircuito, mismo veredicto sin leer tras el NUL. */
    /* r229 (06-1): el prefijo se leia hasta p[11] sin
     * juzgar pl: con pl=5 («save_») o pl=11
     * («save_device») los bytes tras el NUL eran los de
     * la entrada anterior en el mismo buffer, y si esta
     * era «save_device/...» el prefijo casaba con bytes
     * rancios y la ruta de un solo componente se
     * aceptaba y se desempaquetaba en la raiz. El largo
     * manda antes de leer: algo tras la barra. */
    if (!((pl > 5 && p[0] == 's' && p[1] == 'a' && p[2] == 'v' && p[3] == 'e' &&
           p[4] == '/') ||
          (pl > 12 && p[0] == 's' && p[1] == 'a' && p[2] == 'v' && p[3] == 'e' &&
           p[4] == '_' && p[5] == 'd' && p[6] == 'e' && p[7] == 'v' &&
           p[8] == 'i' && p[9] == 'c' && p[10] == 'e' && p[11] == '/')))
        return 0;
    // r112 (06-3): controls/backslash in a path, as the guest
    // name already judges; pack_entry refuses to write one, so
    // a bundle carrying one is not this code's save.
    // r155 (06-7): dos pasadas enteras y un strchr+strlen por
    // componente, por entrada del bundle (100.000); una
    // pasada juzga controles y componentes. Mismo veredicto.
    size_t comp = 0, comp_start = 0; int puntos = 1, components = 1;
    for (size_t i = 0;; i++) {
        unsigned char c = i < pl ? (unsigned char)p[i] : 0;
        if (c < 0x20 && c) return 0;
        if (c == 0x7f || c == '\\') return 0;
        if (c == '/' || !c) {
            if (!comp || (comp <= 2 && puntos)) return 0;
            if (comp > 255) return 0; /* r161 (06-1) */
            if (comp_start && comp == 9 &&
                !memcmp(p + comp_start, ".DS_Store", 9)) return 0;
            if (!c) {
                if (i != pl) return 0; /* r160 (06-6): NUL incrustado */
                if (components > (is_file ? 66 : 65)) return 0;
                *last_start = comp_start; /* r161 (06-2) */
                return 1;
            }
            components++; comp = 0; comp_start = i + 1; puntos = 1;
        } else {
            if (c != '.') puntos = 0;
            comp++;
        }
    }
}

// Walk order (pack_save), component by component: save/a/b before save/a.txt. Entries must strictly rise (r77).
static int path_cmp(const char *a, const char *b) {
    /* r158 (06-2): strchr+strlen+strncmp recorrían cada
     * componente hasta tres veces por entrada y pasada
     * (100.000 x2); una pasada por bytes: dentro del
     * componente manda el byte, el componente corto
     * va primero y, a igualdad, el que sigue. Mismo
     * orden que el juicio por componentes. */
    for (;;) {
        unsigned char ca = (unsigned char)*a, cb = (unsigned char)*b;
        int ea = ca == '/' || !ca, eb = cb == '/' || !cb;
        if (ea && eb) {
            if (!ca || !cb) return ca ? 1 : cb ? -1 : 0;
            a++; b++; continue;
        }
        if (ea || eb) return ea ? -1 : 1;
        if (ca != cb) return ca < cb ? -1 : 1;
        a++; b++;
    }
}
// r107 (06-3): the judging pass also refuses what APFS cannot hold twice -- paths that differ only in ASCII
// case (save/A beside save/a) and a file that is another entry's ancestor (save/a beside save/a/b, in any
// case). Byte order alone let both through and they only failed in the writing pass: in pull the temp was
// cleaned and the live save untouched, but send_save's cloud backup was left partial in save-backups, counted
// as good by the pruner, and the send aborted without saying the bundle is impossible on this filesystem.
// Fingerprints (SHA-256 truncated to 64 bits of the case-folded path, as the launcher's huellasRutaClave):
// a collision only makes two distinct paths judge as one. Kinds: 1 ancestor of a seen entry, 2 folder, 3 file.
// r125 (06-5): APFS folds more than ASCII case -- "caſa" and
// "casa", "ﬀ" and "ff", "ß" and "ss" are one name there (the
// launcher's claveAPFS, r55), but the judging fold was ASCII
// only, so such a bundle passed judgement and only failed in
// the writing pass, leaving send_save's cloud backup partial
// and counted as good (the r107 (06-3) failure). Fold the
// expansions case folding makes; composition (composed vs
// decomposed) still fails safe at the write, as before.
static void ss_fold_update(plat_sha256_t *sha, const unsigned char *p, size_t n) {
    /* r174 (06-8): mayúsculas y bytes no ASCII sin
     * expansión iban de uno en uno a plat_sha256_update
     * -- una ruta en mayúsculas o acentuada de cada
     * entrada (100.000) eran millones de llamadas de un
     * byte. Se acumulan en un buffer y se vuelcan por
     * bloques; mismos bytes hasheados. */
    unsigned char buf[128]; size_t bn = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char b = p[i];
        if (b >= 'A' && b <= 'Z') {
            buf[bn++] = (unsigned char)(b + 32);
            if (bn == sizeof buf) { plat_sha256_update(sha, buf, bn); bn = 0; }
            continue;
        }
        if (b < 0x80) {
            /* r155 (06-5): un plat_sha256_update por byte
             * ASCII -- hasta 100.000 entradas de ruta larga
             * en el juicio de un bundle artesanal eran
             * decenas de millones de llamadas. La racha
             * ASCII sin mayúsculas va en una; mismos bytes. */
            size_t j = i + 1;
            while (j < n && p[j] < 0x80 && !(p[j] >= 'A' && p[j] <= 'Z')) j++;
            if (bn) { plat_sha256_update(sha, buf, bn); bn = 0; }
            plat_sha256_update(sha, p + i, j - i);
            i = j - 1;
            continue;
        }
        const unsigned char *r = p + i; size_t left = n - i;
        const char *fold = NULL;
        if (left >= 2 && r[0] == 0xC5 && r[1] == 0xBF) fold = "s";        // ſ
        else if (left >= 2 && r[0] == 0xC3 && r[1] == 0x9F) fold = "ss";  // ß
        else if (left >= 3 && r[0] == 0xEF && r[1] == 0xAC) {
            if (r[2] == 0x80) fold = "ff";       // ﬀ
            else if (r[2] == 0x81) fold = "fi";  // ﬁ
            else if (r[2] == 0x82) fold = "fl";  // ﬂ
            else if (r[2] == 0x83) fold = "ffi"; // ﬃ
            else if (r[2] == 0x84) fold = "ffl"; // ﬄ
            else if (r[2] == 0x85 || r[2] == 0x86) fold = "st"; // ﬅ ﬆ
        }
        else if (left >= 3 && r[0] == 0xE2 && r[1] == 0x84 && r[2] == 0xAA) fold = "k"; // K
        if (fold) {
            size_t fl = fold[1] ? (fold[2] ? 3 : 2) : 1; /* r155 (06-5): sin strlen por expansión */
            if (bn + fl > sizeof buf) { plat_sha256_update(sha, buf, bn); bn = 0; }
            memcpy(buf + bn, fold, fl); bn += fl;
            i += (r[0] == 0xEF || r[0] == 0xE2) ? 2 : 1;
            continue;
        }
        buf[bn++] = b;
        if (bn == sizeof buf) { plat_sha256_update(sha, buf, bn); bn = 0; }
    }
    if (bn) plat_sha256_update(sha, buf, bn);
}
typedef struct { uint64_t key; uint8_t kind; } ss_seen;
typedef struct { ss_seen *v; size_t cap, n; } ss_seen_set;
static int ss_seen_grow(ss_seen_set *set) {
    size_t cap = set->cap ? set->cap * 2 : 1024;
    /* r135 (06-10): malloc + kind a cero; calloc ponia a cero
     * tambien la clave de cada hueco, que se sobrescribe al
     * ocuparlo (kind es el centinela que se lee). */
    ss_seen *v = malloc(cap * sizeof *v); if (!v) return -1;
    for (size_t i = 0; i < cap; i++) v[i].kind = 0;
    for (size_t i = 0; i < set->cap; i++) if (set->v[i].kind) {
        size_t j = (size_t)(set->v[i].key ^ (set->v[i].key >> 33)) & (cap - 1);
        while (v[j].kind) j = (j + 1) & (cap - 1);
        v[j] = set->v[i];
    }
    free(set->v); set->v = v; set->cap = cap; return 0;
}
static uint8_t ss_seen_kind(ss_seen_set *set, uint64_t key) {
    if (!set->cap) return 0;
    size_t j = (size_t)(key ^ (key >> 33)) & (set->cap - 1);
    while (set->v[j].kind) { if (set->v[j].key == key) return set->v[j].kind; j = (j + 1) & (set->cap - 1); }
    return 0;
}
static int ss_seen_put(ss_seen_set *set, uint64_t key, uint8_t kind) {
    if ((set->n + 1) * 10 >= set->cap * 7 && ss_seen_grow(set)) return -1;
    size_t j = (size_t)(key ^ (key >> 33)) & (set->cap - 1);
    while (set->v[j].kind) {
        if (set->v[j].key == key) { if (kind > set->v[j].kind) set->v[j].kind = kind; return 0; }
        j = (j + 1) & (set->cap - 1);
    }
    set->v[j].key = key; set->v[j].kind = kind; set->n++; return 0;
}
/* r160 (06-4/06-5): ss_seen_kind + ss_seen_put sondaban
 * dos veces la misma clave (ancestros de cada entrada y
 * nombre guest, 100.000 x2); una sonda devuelve el kind
 * previo y deja el máximo, como kind+put. */
static int ss_seen_probe_put(ss_seen_set *set, uint64_t key, uint8_t kind,
                             uint8_t *existing) {
    if ((set->n + 1) * 10 >= set->cap * 7 && ss_seen_grow(set)) return -1;
    size_t j = (size_t)(key ^ (key >> 33)) & (set->cap - 1);
    while (set->v[j].kind) {
        if (set->v[j].key == key) {
            *existing = set->v[j].kind;
            if (kind > *existing) set->v[j].kind = kind;
            return 0;
        }
        j = (j + 1) & (set->cap - 1);
    }
    *existing = 0;
    set->v[j].key = key; set->v[j].kind = kind; set->n++;
    return 0;
}
// Judge one entry against the seen set; -1 when APFS would collide it with an earlier entry.
static int ss_judge_path(ss_seen_set *set, const char *path, int is_file) {
    uint64_t fps[PATH_MAX / 2]; size_t nf = 0;
    plat_sha256_t sha; plat_sha256_init(&sha);
    for (const char *p = path;;) {
        /* r158 (06-3): strchr y, en el último componente,
         * strlen lo recorrían otra vez por entrada
         * (100.000 x2); un escaneo da largo y barra. */
        size_t cl = 0; while (p[cl] && p[cl] != '/') cl++;
        const char *e = p[cl] ? p + cl : NULL;
        ss_fold_update(&sha, (const unsigned char *)p, cl);
        plat_sha256_t copy = sha; uint8_t d[32]; plat_sha256_final(d, &copy);
        uint64_t fp = 0; for (int i = 0; i < 8; i++) fp = fp << 8 | d[i];
        if (nf >= sizeof fps / sizeof *fps) return -1;
        fps[nf++] = fp;
        if (!e) break;
        plat_sha256_update(&sha, "/", 1);
        p = e + 1;
    }
    /* r158 (06-3): tres sondas del conjunto por ancestro
     * (juicio de archivo, de carpeta y alta); una sonda
     * por ancestro juzga los dos, mismo veredicto.
     * r160 (06-4): esa sonda y el alta de abajo eran dos
     * por ancestro; probe_put las funde. El kind propio
     * se lee antes (una colisión de huella con un
     * ancestro juzga como antes) y un fallo descarta el
     * conjunto entero en ss_read, como antes. */
    uint8_t own = ss_seen_kind(set, fps[nf - 1]);
    for (size_t i = 0; i + 1 < nf; i++) {
        uint8_t k;
        if (ss_seen_probe_put(set, fps[i], 1, &k)) return -1;
        if (k == 3) return -1;   // an ancestor is a file
        if (i && k != 2) return -1;
    }
    // Every folder below the root is an entry of its own (r111,
    // 06-7): ss_pack emits one per folder, and a bundle without
    // them unpacked into folders the next pack then hashed as
    // entries, so the save no longer matched the bundle's hash
    // or the base written from it. Walk order puts a folder
    // before its contents, so it has been judged by now.
    if (own >= 2 || (own == 1 && is_file)) return -1;   // folded duplicate, or a file where entries already live under it
    return ss_seen_put(set, fps[nf - 1], is_file ? 3 : 2); /* r160 (06-4) */
}
int ss_read(const char *bundle, const char *into, ss_meta *m) {
    if (!m) return -1;
    memset(m, 0, sizeof *m);
    if (!bundle || !*bundle || (into && !*into)) return -1;
    // r115 (06-10): mkdirs_under judges the components below
    // `into`, never `into` itself -- unpacking onto a linked
    // destination folder wrote the whole save through it.
    // Judged here and again when the writing pass starts.
    if (into) { struct stat ist; if (lstat(into, &ist) || !S_ISDIR(ist.st_mode)) { errno = ENOTDIR; return -1; } }
    // r116 (06-4): nor may `into` hold anything (bar Finder's
    // .DS_Store, which has_entries already leaves out):
    // unpacking over a folder with foreign files left them
    // inside -- same-path ones failed on O_EXCL, the rest
    // stayed -- and the verified hash was the bundle's, not the
    // resulting tree's, so whoever packed that folder next
    // uploaded the extras as the save. Callers prepare an empty
    // temp/backup; the API now requires it. Judged again when
    // the writing pass starts, below.
    if (into && has_entries(into) != 0) { errno = ENOTEMPTY; return -1; }
    // r113 (06-1): fopen of a FIFO at the bundle's name blocked for
    // ever (the fetch that normally writes it refuses one, but
    // ss_read is also handed paths directly), and a device file
    // read without end. Regular file only, opened without blocking.
    // r114 (06-1): and no-follow, as the fetch that normally
    // writes it: a link planted at the bundle's name in the
    // visible folder was read through to whatever it pointed
    // at and unpacked as the cloud's save.
    int bfd = open(bundle, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (bfd < 0) return -1;
    { struct stat bst; if (fstat(bfd, &bst) || !S_ISREG(bst.st_mode)) { close(bfd); errno = EINVAL; return -1; } }
    FILE *f = fdopen(bfd, "rb"); if (!f) { close(bfd); return -1; }
    uint8_t *buf = malloc(CHUNK), hdr[HDR], h[ENT], end[sizeof END], d[32];
    char want[SS_HASH + 1] = "", path[PATH_MAX], prev[PATH_MAX] = "", guest[1024], out[PATH_MAX];
    /* r156 (06-9): strlen(into) por entrada y pasada
     * (100.000 x2), snprintf reescaneando into y path al
     * escribir, strlen(path) contra pl y strlen(out) al
     * restaurar la barra; longitudes una vez y memcpy,
     * mismo juicio de PATH_MAX y mismas rutas. */
    size_t into_len = into ? strlen(into) : 0;
    int64_t newest = INT64_MIN;   // r105, 06-3, as pack_save
    uint32_t version, n; int r = -1, fd = -1;
    ss_seen_set seen = {0}, seen_guest = {0};   // r107 (06-3): the judging pass's folded paths; r109 (06-5): effective guest names among siblings
    /* r161 (06-3): la huella guest plegaba la ruta
     * padre entera por entrada y pasada (100.000 x2);
     * los hermanos llegan seguidos en orden de walk,
     * así que el estado sha del padre anterior se
     * reusa si el padre es byte a byte el mismo.
     * Misma huella. */
    char guest_parent[PATH_MAX]; size_t guest_parent_len = (size_t)-1;
    plat_sha256_t guest_parent_sha;
    struct { char *path; int64_t mt; } *dirs = NULL; size_t ndirs = 0, capdirs = 0;   // r110 (06-2): folder dates, applied after the children exist
    plat_sha256_t sha; plat_sha256_init(&sha);
    if (!buf || fread(hdr, 1, HDR, f) != HDR || memcmp(hdr, MAGIC, 8)) goto done;
    memcpy(&version, hdr + 8, 4); memcpy(&n, hdr + 12, 4);
    if (version != 1) goto done;
    memcpy(want, hdr + 16, SS_HASH); memcpy(&m->saved, hdr + 48, 8); memcpy(m->title, hdr + 56, 23); memcpy(m->device, hdr + 80, 63);
    // Nothing but zero padding after the first NUL (r106, 06-5):
    // "0100...\\0junk" compared as the plain title and a foreign
    // bundle could pass the title check on its prefix alone.
    // r116 (06-7): and a NUL must exist in each field -- a
    // crafted 24-byte title with no NUL read truncated to 23
    // and matched a 23-char expected title whatever byte 24
    // said (likewise the 64-byte device read to 63). ss_pack
    // writes at most 23/63 plus the NUL.
    { int nul = 0; for (int i = 56; i < 80; i++) if (!hdr[i]) { nul = 1; for (int j = i; j < 80; j++) if (hdr[j]) goto done; break; } if (!nul) goto done; }
    { int nul = 0; for (int i = 80; i < HDR; i++) if (!hdr[i]) { nul = 1; for (int j = i; j < HDR; j++) if (hdr[j]) goto done; break; } if (!nul) goto done; }
    // r122 (06-8): an empty title/device was accepted --
    // ss_pack never writes either (title is required, the
    // device falls back to "unknown"), so a bundle with
    // neither is not one this code made.
    if (!hdr[56] || !hdr[80]) goto done;
    // r112 (06-2): title/device are printed in the sync log; a
    // crafted bundle put newlines/escapes there and spoofed
    // log lines. What ss_pack writes is printable ASCII.
    for (int i = 56; i < HDR; i++) if (hdr[i] && (hdr[i] < 0x20 || hdr[i] == 0x7f)) goto done;
    // The hash field the same (r108, 06-8): all zero for no save, else 32 lower-case hex and
    // nothing else. "\0junk" read as the empty hash and an empty bundle with garbage in the
    // field was accepted as "no save in the cloud" instead of damaged.
    { int zero = 1, hex = 1;
      for (int i = 16; i < 16 + SS_HASH; i++) { if (hdr[i]) zero = 0; if (!isdigit(hdr[i]) && (hdr[i] < 'a' || hdr[i] > 'f')) hex = 0; }
      if (!zero && !hex) goto done; }
    if (n > SS_MAX_ENTRIES) goto done;
    // The bundle's own size, when it is a regular file: the judging pass
    // checks the headers account for exactly that many bytes (r104,
    // 06-9). fseeko past the end does not fail, so a bundle cut off in
    // its last entry used to pass the judging pass and the space
    // preflight, and the writing pass filled the disk before the short
    // read refused it; trailing bytes after the end mark did the same.
    struct stat bundle_st; int64_t bundle_bytes = -1;
    if (!fstat(fileno(f), &bundle_st) && S_ISREG(bundle_st.st_mode)) bundle_bytes = (int64_t)bundle_st.st_size;
    // r103 (06-6): with somewhere to unpack to, a first pass judges every
    // header (paths, order, entry count and total bytes) and the free
    // space before the second pass writes a single file; without `into`
    // the caps still cut the read at the header that breaks them.
    for (int pass = 0; pass < (into ? 2 : 1); pass++) {
    uint64_t total = 0, accounted = HDR;
    if (pass) {
        // r115 (06-10): `into` swapped for a link between the
        // judging and writing passes is refused before a byte
        // is written through it.
        { struct stat ist; if (lstat(into, &ist) || !S_ISDIR(ist.st_mode)) goto done; }
        if (has_entries(into) != 0) goto done;   // r116 (06-4): still empty before writing
        if (fseeko(f, HDR, SEEK_SET)) goto done;
        plat_sha256_init(&sha); prev[0] = 0; newest = INT64_MIN; m->files = 0;
        // r113 (06-2): the writing pass re-reads the bundle, but
        // only the judging pass ran ss_judge_path and the guest-name
        // collision check: a bundle modified in place between
        // passes (the fetched copy sits in a visible folder) wrote
        // entries no pass had judged, APFS collisions and file
        // ancestors among them, failing only at the write. Judge
        // each entry again in the writing pass, on fresh sets,
        // before it is written.
        free(seen.v); free(seen_guest.v);
        seen = (ss_seen_set){0}; seen_guest = (ss_seen_set){0};
    }
    for (uint32_t i = 0; i < n; i++) {
        uint16_t pl, gl; uint64_t size; int64_t mt;
        if (fread(h, 1, ENT, f) != ENT) goto done;
        memcpy(&pl, h + 2, 2); memcpy(&gl, h + 4, 2); memcpy(&size, h + 8, 8); memcpy(&mt, h + 16, 8);
        if ((h[0] != 1 && h[0] != 2) || h[1] || h[6] || h[7] || !pl || pl >= sizeof path || gl > 255 || (h[0] == 1 && size)) goto done;   // r111 (06-6): a guest name is one component
        if (fread(path, 1, pl, f) != pl || fread(guest, 1, gl, f) != gl) goto done;
        path[pl] = 0;
        size_t base_off = 0; /* r161 (06-2) */
        if (!path_ok(path, pl, h[0] == 2, &base_off) ||
            (i && path_cmp(prev, path) >= 0)) goto done; /* r160 (06-6) */
        /* r160 (06-7): el escaneo de componente .DS_Store
         * de r159 recorría la ruta otra vez por entrada y
         * pasada; va en la pasada de componentes de abajo
         * (componente tras barra, como allí). */
        // (unsigned char) as pack_entry (r107, 06-2): signed char made every UTF-8 byte >= 0x80 negative
        // and < 0x20, so a non-ASCII guest name packed and uploaded, then read back here as damaged.
        for (int gi = 0; gi < gl; gi++) if ((unsigned char)guest[gi] < 0x20 || guest[gi] == 0x7f || guest[gi] == '/' || guest[gi] == '\\') goto done;
        {   // judged in both passes (r113, 06-2), and without
            // `into` too (r117, 06-1): the mount and send_save
            // read the cloud bundle with into=NULL to decide,
            // and a bundle with APFS-colliding paths, a file
            // ancestor, a guest-name collision or a component
            // over 255 bytes passed that judgement, decided
            // pull/backup, and only failed when unpacked --
            // the pull aborted at every mount and the send
            // could not keep the cloud copy, so sync stuck
            // with the bundle called good. Only the into/path
            // length needs `into`.
            // r108 (06-3): a component over 255 bytes, or into/path past PATH_MAX, passed
            // judging and the space preflight and only failed in mkdirs/open halfway through
            // writing, leaving send_save's cloud backup partial in save-backups.
            if (into && into_len + 1 + pl >= PATH_MAX) goto done;
            // r120 (06-1): depth was never judged -- a bundle
            // nested past walk/rm_tree's cap (r119 06-5) unpacked
            // and pulled live, then could neither pack nor be
            // removed by this code. The deepest path pack_save
            // emits is 65 components for a folder, 66 for a file
            // inside it; deeper is not this code's save.
            /* r161 (06-1): profundidad, largo de
             * componente y .DS_Store ya juzgados en
             * path_ok, en su misma pasada. */
            if (ss_judge_path(&seen, path, h[0] == 2)) goto done;   // r107 (06-3)
            {   /* r109 (06-5): two siblings whose guest names differ only in ASCII case unpack to host names the game then sees as one guest name; judge the effective name (guest, else basename) folded, per parent */
                const char *base = path + base_off; /* r161 (06-2): sin strrchr */
                const char *eff = gl ? guest : base; size_t effn = gl ? (size_t)gl : (size_t)(pl - (base - path));   // r157 (06-3): strlen(base) con pl sabido
                if ((size_t)(base - path) != guest_parent_len ||
                    memcmp(guest_parent, path, guest_parent_len)) {
                    guest_parent_len = (size_t)(base - path);
                    memcpy(guest_parent, path, guest_parent_len);
                    plat_sha256_init(&guest_parent_sha);
                    ss_fold_update(&guest_parent_sha,
                                   (const unsigned char *)path,
                                   guest_parent_len);
                }
                plat_sha256_t gsha = guest_parent_sha; /* r161 (06-3) */
                plat_sha256_update(&gsha, "/", 1);
                ss_fold_update(&gsha, (const unsigned char *)eff, effn); // r125 (06-5)
                uint8_t gd[32]; plat_sha256_final(gd, &gsha); uint64_t gfp = 0;
                for (int q = 0; q < 8; q++) gfp = gfp << 8 | gd[q];
                uint8_t guest_seen; /* r160 (06-5): kind+put, dos sondas por entrada */
                if (ss_seen_probe_put(&seen_guest, gfp, 3, &guest_seen) ||
                    guest_seen) goto done;
            }
        }
        if ((gl == 1 && guest[0] == '.') || (gl == 2 && guest[0] == '.' && guest[1] == '.')) goto done; // r126 (06-2)
        memcpy(prev, path, pl + 1);   // r157 (06-3): strcpy reescaneaba path con pl sabido
        if (h[0] == 2 && mt > newest) newest = mt;
        // Judged before adding (r111, 06-1): total += size wrapped
        // past 2^64 -- a first entry at the cap and a second of
        // 2^64-cap read as a total of 0, the accounted size wrapped
        // to match the file, and the writing pass then filled the
        // unpack folder until the short read refused it.
        if (size > SS_MAX_BYTES - total) goto done;
        total += size;
        accounted += ENT + pl + gl + size;
        if (into && !pass) {   // the judging pass: over the contents, writing nothing
            if (size && fseeko(f, (off_t)size, SEEK_CUR)) goto done;
            continue;
        }
        plat_sha256_update(&sha, h, 16); plat_sha256_update(&sha, path, pl); plat_sha256_update(&sha, guest, gl);
        if (into) {
            if (into_len + 1 + pl >= sizeof out) goto done;
            memcpy(out, into, into_len); out[into_len] = '/'; memcpy(out + into_len + 1, path, pl + 1);
            if (h[0] == 1) {
                if (mkdirs_under(into, into_len, out, into_len + 1 + pl)) goto done;   // r110 (06-7), r157 (06-1)
                // The bundle carries the folder's date too
                // (pack_entry writes it) and it was dropped:
                // folders came back dated by the unpack.
                if (ndirs == capdirs) {
                    capdirs = capdirs ? capdirs * 2 : 64;
                    void *grown = realloc(dirs, capdirs * sizeof *dirs);
                    if (!grown) goto done;
                    dirs = grown;
                }
                /* r157 (06-3): strdup reescaneaba out; su
                 * largo es into_len+1+pl. */
                dirs[ndirs].path = malloc(into_len + 1 + pl + 1); dirs[ndirs].mt = mt;
                if (!dirs[ndirs].path) goto done;
                memcpy(dirs[ndirs].path, out, into_len + 1 + pl + 1);
                ndirs++;
            } else {
                char *slash = strrchr(out, '/'); *slash = 0; int made = mkdirs_under(into, into_len, out, (size_t)(slash - out)); *slash = '/';   // r110 (06-7), r157 (06-1)
                if (made || (fd = open(out, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644)) < 0) goto done;
            }
            if (gl && plat_setxattr(out, GUEST_NAME, guest, gl)) goto done;
        }
        for (uint64_t left = size; left; ) {
            size_t k = left < CHUNK ? (size_t)left : CHUNK;
            if (fread(buf, 1, k, f) != k) goto done;
            plat_sha256_update(&sha, buf, k);
            if (fd >= 0 && write_all(fd, buf, k)) goto done;
            left -= k;
        }
        if (fd >= 0) {   // the file's own date back: the newest one is the save's age when two changed saves are compared (ss_decide), not the time of the copy
            // r110 (06-2): unchecked, an out-of-range mt in a
            // crafted bundle failed in silence and the file
            // kept the unpack date while the bundle was
            // accepted on its header dates -- the age the
            // next decide compares was a false one.
            struct timespec t[2] = {{(time_t)mt, 0}, {(time_t)mt, 0}};
            // r120 (06-8): unpacked files were never fsynced --
            // a pull swapped them live and write_base (fsynced)
            // said synced, while a power cut could still lose
            // their contents, as ss_pack/store already prevent
            // for the bundle itself.
            // r121 (06-2): the date after the fsync -- a cut
            // could keep the contents and lose the bundle's
            // mtime, and ss_decide then aged the unpacking.
            // r124 (06-9): || short-circuited -- futimens or
            // fsync failing skipped close(fd), and fd = -1
            // then hid the leak from the done path.
            int bad = futimens(fd, t) != 0;
            if (fsync(fd)) bad = 1;
            if (close(fd)) bad = 1;
            fd = -1; if (bad) goto done;
        }
        if (h[0] == 2) m->files++;
    }
    if (into) {
        // Cut off or padded: the headers, contents and end mark must be
        // the whole file, judged before anything is written.
        if (bundle_bytes >= 0 && accounted + sizeof END != (uint64_t)bundle_bytes) goto done;
        // Space for the whole unpack (plus the launcher's margin) in the
        // destination volume, before writing: no answer from statvfs
        // does not block, as in the launcher's own preflight. Per entry
        // too (r104, 06-9): 100.000 near-empty entries cost APFS
        // metadata and a guest-name xattr each, none of it in `total`,
        // so a bundle at the entry cap passed the preflight and ran
        // out of space halfway through unpacking.
        char dir[PATH_MAX]; struct statvfs vfs; int have = 0;
        if (snprintf(dir, sizeof dir, "%s", into) < (int)sizeof dir)
            for (;;) {
                if (!statvfs(dir, &vfs)) { have = 1; break; }
                char *slash = strrchr(dir, '/');
                if (!slash || slash == dir) break;
                *slash = 0;
            }
        if (have && !pass) {   // preflight only before writing; after it the space is spent
            uint64_t free_bytes = vfs.f_frsize && vfs.f_bavail > UINT64_MAX / vfs.f_frsize
                ? UINT64_MAX : (uint64_t)vfs.f_bavail * vfs.f_frsize;
            if (free_bytes < total + (16ull << 20) + (uint64_t)n * 4096) goto done;
        }
        if (!pass) continue;
    }
    }
    if (!m->files) newest = 0;
    if (m->saved != newest) goto done;
    if (fread(end, 1, sizeof end, f) != sizeof end || memcmp(end, END, sizeof end) || fgetc(f) != EOF) goto done;
    plat_sha256_final(d, &sha); hex(d, m->hash);
    if (!m->files) m->hash[0] = 0;
    if (strcmp(m->hash, want)) goto done;
    // Folder dates last (r110, 06-2): creating the children
    // touched every parent, so they go on once the tree is
    // whole, deepest first. A date the filesystem refuses is
    // the same damaged bundle as a file's.
    for (size_t i = ndirs; i-- > 0;) {
        struct timespec t[2] = {{(time_t)dirs[i].mt, 0}, {(time_t)dirs[i].mt, 0}};
        // r117 (06-4, sospecha): without AT_SYMLINK_NOFOLLOW a
        // folder swapped for a link between the write and
        // here had its target's dates set instead.
        if (utimensat(AT_FDCWD, dirs[i].path, t, AT_SYMLINK_NOFOLLOW)) goto done;
        if (fsync_dir(dirs[i].path)) goto done;   // r120 (06-8): as the files
    }
    if (into && fsync_dir(into)) goto done;   // r120 (06-8)
    r = 0;
done:
    if (fd >= 0) close(fd);
    for (size_t i = 0; i < ndirs; i++) free(dirs[i].path);
    free(dirs);
    free(seen.v); free(seen_guest.v);
    free(buf); fclose(f);
    if (r) m->files = 0, m->hash[0] = 0;
    return r;
}

ss_way ss_decide(const char *local, const char *base, const char *remote, int64_t local_saved, int64_t remote_saved, int *both) {
    int dummy; if (!both) both = &dummy;
    if (!local) local = "";
    if (!base) base = "";
    if (!remote) remote = "";
    *both = 0;
    if (!*remote) return *local ? SS_PUSH : SS_KEEP;           // nothing in the cloud
    if (!strcmp(local, remote)) return SS_KEEP;                 // already the same
    if (!*local) return SS_PULL;                                // nothing here
    if (*base && !strcmp(local, base)) return SS_PULL;          // only the cloud's changed
    if (*base && !strcmp(remote, base)) return SS_PUSH;         // only this one changed
    *both = 1;                                                  // both changed, or this device's first sync with a save of its own
    return remote_saved > local_saved ? SS_PULL : SS_PUSH;
}

// ---------- the sync state, backups, the cloud's file ----------
static void read_base(const char *save, char *out) {   // <save>.sync: the hash of the save last known to be the same here and in the cloud ("" for none)
    char p[PATH_MAX], ln[128]; out[0] = 0;
    if (snprintf(p, sizeof p, "%s.sync", save) >= (int)sizeof p) return;   // r107 (06-6): a truncated path is another file
    // r114 (06-2): fopen followed whatever stood at the
    // .sync name in the visible folder -- a FIFO hung the
    // mount for ever and a link read another file's base.
    // Regular, no-follow, without blocking, as ss_read.
    int bfd = open(p, O_RDONLY | O_NONBLOCK | O_NOFOLLOW); if (bfd < 0) return;
    // r115 (06-3): no size cap stood here -- a .sync of
    // gigabytes in the visible folder (or one endless line,
    // walked character by character below) was read whole on
    // every mount/send. The real file is two lines; past the
    // cap it is no base, like a malformed one. Judged by fstat
    // before reading, and counted while reading in case it
    // grows under us.
    { struct stat bst; if (fstat(bfd, &bst) || !S_ISREG(bst.st_mode) || bst.st_size > 64 * 1024) { close(bfd); return; } }
    FILE *f = fdopen(bfd, "r"); if (!f) { close(bfd); return; }
    int seen = 0; long read_total = 0;
    while (fgets(ln, sizeof ln, f)) {
        size_t ll = strlen(ln); /* r159 (06-5): strlen dos veces por línea */
        read_total += (long)ll;
        if (read_total > 64 * 1024) { out[0] = 0; break; }
        // r113 (06-3): a line longer than the buffer came back in
        // chunks, and a chunk boundary could land right before a
        // planted "base\t<hash>" inside one long comment line,
        // reading it as the base. A chunk with no newline is not a
        // whole line: skip to its end.
        if (ll && ln[ll - 1] != '\n' && !feof(f)) {
            int c; while ((c = fgetc(f)) != EOF && c != '\n') {
                if (++read_total > 64 * 1024) break;   // r115 (06-3)
            }
            if (read_total > 64 * 1024) { out[0] = 0; break; }
            continue;
        }
        if (ll < 5 || memcmp(ln, "base\t", 5)) continue; /* r159 (06-5) */
        /* r109 (06-10): a base line at EOF without its newline read as no base; a line longer than the buffer is not one either */
        // r112 (06-1): a .sync edited on Windows ends the base
        // line CRLF; it read as no base, like the EOF case r109.
        // r119 (06-6): an upper-case hash (hand-edited .sync,
        // as the CRLF case r112) read as no base, and the
        // next decision fell to both-changed/dates. Accept
        // and normalise to the writer's lower case.
        /* r159 (06-5): strspn y cuatro strcmp reescaneaban
         * la línea; con ll sabido, hex y resto exactos. */
        int base_ok = !seen && ll >= 5 + SS_HASH;
        if (base_ok) {
            for (int hi = 0; hi < SS_HASH; hi++) {
                char hc = ln[5 + hi];
                if (!((hc >= '0' && hc <= '9') || (hc >= 'a' && hc <= 'f') ||
                      (hc >= 'A' && hc <= 'F'))) { base_ok = 0; break; }
                /* r161 (06-10): la huella se copiaba y se
                 * bajaba en otra pasada con tolower; se
                 * pliega ASCII al validar, mismos bytes. */
                out[hi] = hc >= 'A' && hc <= 'F' ? (char)(hc + 32) : hc;
            }
            size_t rest = ll - 5 - SS_HASH;
            const char *tail = ln + 5 + SS_HASH;
            if (rest == 1 && tail[0] != '\n' && tail[0] != '\r') base_ok = 0;
            if (rest == 2 && !(tail[0] == '\r' && tail[1] == '\n')) base_ok = 0;
            if (rest > 2) base_ok = 0;
        }
        if (!base_ok) { out[0] = 0; break; }
        seen = 1; out[SS_HASH] = 0; /* r161 (06-10): ya copiada y plegada */
    }
    if (ferror(f)) out[0] = 0;
    fclose(f);
}

static void write_base(const char *save, const char *hash) {   // written beside it and renamed over it: a cut-off write must not read as another base
    char p[PATH_MAX], t[PATH_MAX + 16];
    /* r167 (06-8): snprintf reescaneaba save y luego p
     * entero para el temporal, y strlen(p) otra vez
     * para la carpeta; largos una vez y memcpy, mismo
     * juicio de PATH_MAX y mismos bytes. */
    size_t save_len = strlen(save);
    if (save_len + 5 >= sizeof p) { SRED("the save path is too long to write its sync state beside it"); return; }
    memcpy(p, save, save_len); memcpy(p + save_len, ".sync", 6);
    size_t p_len = save_len + 5;
    memcpy(t, p, p_len); memcpy(t + p_len, ".tmp.XXXXXX", 12);
    // A name of its own (r111, 06-5): the predictable .tmp was
    // unlinked first, so a player's file of that name beside the
    // save was deleted by every sync. mkstemp also refuses the
    // planted symlink r83 worried about, by construction.
    int fd = mkstemp(t);
    // r113 (06-4): unchecked, a failed fchmod left the .sync 0600
    // (as r110 fixed for the Apple store) and the next reader under
    // another signature read no base. Fail the write instead.
    if (fd >= 0 && fchmod(fd, 0644)) { int e = errno; close(fd); unlink(t); { char b[176]; SRED("cannot write %s (errno=%d): the next start compares with the sync before", log_safe(p, b, sizeof b), e); } return; }   // mkstemp makes 0600; the .sync it replaces was not
    FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
    int err = f ? 0 : errno;
    if (fd >= 0 && !f) { close(fd); unlink(t); }
    if (f) {
        if (fprintf(f, "# save sync (engine/host/save_sync.h): the save last known to be the same here and in the cloud\nbase\t%s\n", hash) < 0) err = errno;
        // Durable before and after the rename (r108, 06-10), as ss_pack and the store already
        // fsync: without it a power cut here could leave the .sync empty, old or absent, and
        // the next decision fell to "both changed" and the dates.
        if (!err && fflush(f)) err = errno;
        if (!err && fsync(fileno(f))) err = errno;
        // Close even after a write error, and keep that error if close or cleanup fails too.
        if (fclose(f) && !err) err = errno;
        int renamed = 0;
        if (!err && rename(t, p)) err = errno; else if (!err) renamed = 1;
        if (!err) {
            char dir[PATH_MAX];
            /* r163 (06-10): gemelo de ss_pack. r167
             * (06-8): p_len ya sabido de arriba. */
            if (p_len < sizeof dir) {
                const char *slash = strrchr(p, '/');
                if (slash == p) { dir[0] = '/'; dir[1] = 0; }
                else if (slash) { memcpy(dir, p, (size_t)(slash - p)); dir[slash - p] = 0; }
                else { dir[0] = '.'; dir[1] = 0; }
                if (fsync_dir(dir)) err = errno; // r124 (06-4): as ss_pack
            }
        }
        if (err && !renamed) unlink(t);   // r118 (06-4): as ss_pack
    }
    if (err) { char b[176]; SRED("cannot write %s (errno=%d): the next start compares with the sync before", log_safe(p, b, sizeof b), err); }
}

// A backup this file made for `side`: "YYYY-MM-DD HH.MM.SS <side>", or with " <k>" after it (backup_dir); anything else in <save>-backups is the player's
static int is_backup(const char *name, const char *side, size_t sl) {   // r157 (06-5): strlen(side) por nombre
    static const char form[] = "0000-00-00 00.00.00 ";
    for (int i = 0; form[i]; i++) if (form[i] == '0' ? !isdigit((unsigned char)name[i]) : name[i] != form[i]) return 0;
    int yr = (name[0] - '0') * 1000 + (name[1] - '0') * 100 + (name[2] - '0') * 10 + name[3] - '0';
    int mo = (name[5] - '0') * 10 + name[6] - '0', dy = (name[8] - '0') * 10 + name[9] - '0';
    int hh = (name[11] - '0') * 10 + name[12] - '0', mi = (name[14] - '0') * 10 + name[15] - '0', se = (name[17] - '0') * 10 + name[18] - '0';
    // A real date backup_dir could have made (r107, 06-4): 2026-02-31, a non-leap 29 February or year 0000
    // counted as this code's own backup, and a player's folder so named entered the prune and was deleted.
    static const int days[12] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
    if (yr < 1970 || yr > 2100 || mo < 1 || mo > 12 || hh > 23 || mi > 59 || se > 59) return 0;
    int dim = days[mo - 1] + (mo == 2 && ((yr % 4 == 0 && yr % 100 != 0) || yr % 400 == 0));
    if (dy < 1 || dy > dim) return 0;
    const char *s = name + sizeof form - 1;
    if (strncmp(s, side, sl)) return 0;
    if (!s[sl]) return 1;
    if (s[sl] != ' ' || s[sl + 1] < '1' || s[sl + 1] > '9' || (s[sl + 1] == '1' && !s[sl + 2])) return 0;
    for (s += sl + 1; *s; s++) if (!isdigit((unsigned char)*s)) return 0;
    return 1;
}

// Date, then the numeric suffix (r108, 06-6): byte order put "… local 10" before "… local 2",
// so pruning inside one second deleted a newer backup as the oldest. No suffix is the first.
static const char *backup_suffix(const char *name, size_t *len) {
    /* r158 (06-4): strlen y la marcha atrás recorrían el
     * nombre entero en cada comparación del qsort de
     * prune (hasta 1.000.000 de copias: decenas de
     * millones de comparaciones). Solo llegan nombres
     * que is_backup aceptó («<sello> local|cloud[ k]»):
     * el sufijo, si lo hay, va tras el segundo espacio. */
    const char *s = name + 20;   // tras «YYYY-MM-DD HH.MM.SS »
    while (*s && *s != ' ') s++;
    if (!*s) { *len = 1; return "1"; }   // sin sufijo es el primero
    *len = strlen(s + 1);
    return s + 1;
}
static int backup_cmp(const void *a, const void *b) {
    const char *x = *(char *const *)a, *y = *(char *const *)b;
    int c = memcmp(x, y, 19);   // the "YYYY-MM-DD HH.MM.SS" stamp
    if (c) return c;
    /* r231 (06-1): el sufijo se acumulaba en un long y se
     * devolvía en cuanto pasaba de 1e9, perdiendo los
     * dígitos restantes: «… local 20000000001» (2e10)
     * ordenaba antes que «… local 3000000000» (3e9) y la
     * poda podía borrar el más nuevo como el más viejo.
     * is_backup no admite ceros a la izquierda, así que
     * el orden numérico es por número de dígitos y, a
     * igual largo, lexicográfico; sin saturar. */
    size_t lx, ly;
    const char *sx = backup_suffix(x, &lx), *sy = backup_suffix(y, &ly);
    if (lx != ly) return lx < ly ? -1 : 1;
    c = memcmp(sx, sy, lx);
    if (c) return c;
    /* r166 (06-8): strcmp re-recorría el sello de 19 bytes ya
     * igualado en cada comparación del qsort (hasta 1.000.000
     * de copias); desde tras el sello, mismo orden. */
    return strcmp(x + 19, y + 19);
}

// Only the newest KEEP_BACKUPS of a side stay: each switch between devices keeps a whole save, and on a phone they add up. `made` (just made) is one of them whatever its date says
static void prune_backups(const char *save, const char *side, const char *made) {
    char dir[PATH_MAX], **v; size_t n, k = 0, gone = 0; if (snprintf(dir, sizeof dir, "%s-backups", save) >= (int)sizeof dir) return;   /* r53: truncado listaba/borraba en otra carpeta */
    if (names_of(dir, &v, &n, 0)) return; /* r160 (06-3): backup_cmp reordena */
    const char *mine = strrchr(made, '/'); mine = mine ? mine + 1 : made;
    /* r157 (06-5): snprintf reescaneaba dir por candidato
     * (nombres hasta 1.000.000) y otra vez al borrar;
     * dir_len/side_len una vez y memcpy, mismo juicio. */
    size_t dir_len = strlen(dir), side_len = strlen(side);
    size_t mine_len = strlen(mine); /* r159 (06-6) */
    for (size_t i = 0; i < n; i++) {
        // r115 (06-2): is_backup judged the name only -- a
        // player's file or link named like a backup counted
        // for the ten and rm_tree deleted it in the prune.
        // Only a real folder (lstat, no link), as backup_dir
        // already requires when making one, counts or goes.
        char p[PATH_MAX]; struct stat pst; int keep = 0;
        /* r159 (06-6): strcmp contra mine y strlen del
         * nombre recorrían cada candidato (hasta
         * 1.000.000); longitudes y memcmp, mismo juicio. */
        if (is_backup(v[i], side, side_len)) {
            /* r166 (06-9): strlen recorría el nombre entero por
             * candidato; is_backup ya fijó la forma, como en el
             * borrado de abajo (r161), mismo largo. */
            size_t name_len = 20 + side_len;
            if (v[i][name_len]) name_len += 1 + strlen(v[i] + name_len + 1);
            if ((name_len != mine_len || memcmp(v[i], mine, name_len)) &&
                dir_len + 1 + name_len < sizeof p) {
                memcpy(p, dir, dir_len); p[dir_len] = '/'; memcpy(p + dir_len + 1, v[i], name_len + 1);
                keep = !lstat(p, &pst) && S_ISDIR(pst.st_mode);
            }
        }
        if (keep) v[k++] = v[i];
        else free(v[i]);
    }
    /* r174 (06-9): qsort ordenaba todas las copias
     * (hasta 1.000.000, con backup_suffix/strcmp por
     * comparación) para quedarse con las
     * KEEP_BACKUPS-1 más nuevas de v (la recién hecha
     * es la décima); un heap mínimo de ese tamaño las
     * selecciona en una pasada. Se borran las mismas;
     * solo cambia el orden de borrado. Sin memoria
     * para las marcas, la vía anterior intacta. */
    unsigned char *stay = NULL;
    if (k > KEEP_BACKUPS - 1) {
        stay = calloc(k, 1);
        if (stay) {
            size_t heap[KEEP_BACKUPS - 1], hn = 0;
            for (size_t i = 0; i < k; i++) {
                if (hn < KEEP_BACKUPS - 1) {
                    size_t j = hn++;
                    heap[j] = i;
                    while (j > 0) {
                        size_t parent = (j - 1) / 2;
                        if (backup_cmp(&v[heap[j]], &v[heap[parent]]) >= 0) break;
                        size_t tmp = heap[j]; heap[j] = heap[parent]; heap[parent] = tmp;
                        j = parent;
                    }
                } else if (backup_cmp(&v[i], &v[heap[0]]) > 0) {
                    heap[0] = i;
                    size_t j = 0;
                    for (;;) {
                        size_t left = j * 2 + 1, right = left + 1, smallest = j;
                        if (left < hn && backup_cmp(&v[heap[left]], &v[heap[smallest]]) < 0)
                            smallest = left;
                        if (right < hn && backup_cmp(&v[heap[right]], &v[heap[smallest]]) < 0)
                            smallest = right;
                        if (smallest == j) break;
                        size_t tmp = heap[j]; heap[j] = heap[smallest]; heap[smallest] = tmp;
                        j = smallest;
                    }
                }
            }
            for (size_t j = 0; j < hn; j++) stay[heap[j]] = 1;
        } else if (k > 1) {
            qsort(v, k, sizeof *v, backup_cmp);   // r108 (06-6): date and suffix, not raw name order
        }
    }
    for (size_t i = 0; stay ? i < k : i + (KEEP_BACKUPS - 1) < k; i++) {
        if (stay && stay[i]) continue;
        char p[PATH_MAX];
        /* r161 (06-4): strlen re-recorría cada nombre
         * al borrar (hasta 1.000.000); is_backup ya
         * fijó la forma «<sello> <side>[ k]», así que
         * el largo es 20+side_len y solo el sufijo
         * numérico, si lo hay, se mide. Mismo largo. */
        size_t name_len = 20 + side_len;
        if (v[i][name_len]) name_len += 1 + strlen(v[i] + name_len + 1);
        if (dir_len + 1 + name_len >= sizeof p) continue;   /* r53: truncado podía ser otro backup (el prefijo) */
        memcpy(p, dir, dir_len); p[dir_len] = '/'; memcpy(p + dir_len + 1, v[i], name_len + 1);   // r157 (06-5)
        if (rm_tree(p)) { char b[176]; SRED("cannot remove the old backup %s (errno=%d)", log_safe(p, b, sizeof b), errno); } else gone++;
    }
    // r122 (06-9): the fsync result was dropped and the
    // deletions logged as durable either way.
    if (gone) { if (fsync_dir(dir)) { char b[176]; SRED("cannot fsync %s after removing old backups (errno=%d); the removals may not survive a power cut", log_safe(dir, b, sizeof b), errno); } SLOG("removed %zu old %s backup%s (the newest %d stay)", gone, side, gone == 1 ? "" : "s", KEEP_BACKUPS); }   // r120 (06-9): deletions durable too
    free(stay); /* r174 (06-9) */
    free_names(v, k);
}

// A folder for a save about to be replaced: <save>-backups/<date> <side> (local: this device's, cloud: the cloud's); the oldest of that side beyond KEEP_BACKUPS go
static int backup_dir(const char *save, const char *side, char *out, size_t n) {
    // Checked stamp (r106, 06-7): localtime/strftime failing left
    // an uninitialised name the pruner could not recognise.
    char stamp[32]; time_t t = time(NULL); struct tm tm;
    if (!localtime_r(&t, &tm) || !strftime(stamp, sizeof stamp, "%Y-%m-%d %H.%M.%S", &tm)) return -1;
    // r121 (06-4): a clock past 2100 (or before 1970) named a
    // backup is_backup does not recognise, so prune_backups
    // never counted or removed it and they piled up without
    // bound. Refuse before touching anything rather than
    // widen is_backup onto a player's own folder so named.
    if (tm.tm_year + 1900 < 1970 || tm.tm_year + 1900 > 2100) return -1;
    /* r167 (06-4): cada sonda (hasta 1.000) re-formateaba
     * save/stamp/side enteros con snprintf y el padre se
     * re-formateaba al final; la base una vez y el sufijo
     * en su sitio, mismos bytes y mismo juicio de n. */
    int base_len = snprintf(out, n, "%s-backups/%s %s", save, stamp, side);
    if (base_len >= (int)n) return -1;
    // lstat, not access (r107, 06-5): a broken link with the backup's name did not "exist" for access,
    // mkdirs then took EEXIST as success and handed the link back as the backup folder, so the clone or
    // unpack went into whatever it pointed at. The destination -- and <save>-backups itself -- must end
    // up a real folder, not a link, as sync_tmp_prepare already judges its parent.
    struct stat st;
    // r116 (06-6): the free name was probed suffix by suffix
    // without a cap -- thousands of planted "<stamp> local k"
    // folders in <save>-backups (visible in Files) made every
    // backup lstat them all. Past the cap, a unique numeric
    // suffix (pid + a process sequence, still the form
    // is_backup/prune recognise), probed a bounded number of
    // times as the mkstemp temporaries elsewhere here.
    {
        int k = 2;
        while (!lstat(out, &st)) {
            if (k > 1000) {
                static _Atomic unsigned backup_seq;
                int placed = 0;
                for (int tries = 0; tries < 100 && !placed; tries++) {
                    unsigned seq = atomic_fetch_add(&backup_seq, 1);
                    long unique = 100000000L + (long)((unsigned)getpid() % 10000u) * 10000L
                                + (long)((seq * 7919u) % 10000u);
                    if (snprintf(out + base_len, n - (size_t)base_len, " %ld", unique) >= (int)(n - (size_t)base_len)) return -1;
                    if (lstat(out, &st)) {
                        if (errno != ENOENT) return -1;
                        placed = 1;
                    }
                }
                if (!placed) return -1;
                break;
            }
            if (snprintf(out + base_len, n - (size_t)base_len, " %d", k++) >= (int)(n - (size_t)base_len)) return -1;
        }
        if (errno != ENOENT) return -1;
    }
    // No pruning here (r106, 06-2): the folder is still empty, and
    // pruning now dropped the oldest good backup even when filling
    // this one then failed. Callers prune once it holds the save.
    char parent[PATH_MAX];
    /* r167 (06-4): el padre es el prefijo de out hasta
     * "-backups" (save_len + 8); sin re-formatear save,
     * mismo juicio de PATH_MAX. */
    size_t parent_len = strlen(save) + 8;
    if (parent_len >= sizeof parent) return -1;
    memcpy(parent, out, parent_len); parent[parent_len] = 0;
    if (!lstat(parent, &st) ? !S_ISDIR(st.st_mode) : errno != ENOENT) return -1;   // a linked <save>-backups is not followed into
    // r119 (06-4, sospecha): mkdirs(out) took EEXIST as
    // success and the failure path rmdir'd `out` -- a backup
    // folder another process had just made at the probed
    // name (empty, so rmdir took it) was deleted by a call
    // that never made it. Make the parent, then mkdir the
    // backup itself exclusively; EEXIST is a failure and
    // nothing of another's is removed. An empty folder we
    // did make is still not left for the pruner (r108).
    if (mkdirs(parent) || lstat(parent, &st) || !S_ISDIR(st.st_mode)) return -1;
    front_save_backup_exclude(parent);   /* r208 (06-2): existia en save_sync_apple.m sin ningun llamador: el dead-strip la tiraba y <save>-backups entraba en la copia del dispositivo */
    if (mkdir(out, 0755)) return -1;
    if (lstat(out, &st) || !S_ISDIR(st.st_mode)
        || lstat(parent, &st) || !S_ISDIR(st.st_mode)) { rmdir(out); return -1; }
    // r120 (06-9): the backup folder's creation was never
    // fsynced in its parent -- a power cut could lose the
    // folder the caller then fills and prunes against, as the
    // damaged-bundle backup's folder did (r119 06-7).
    if (fsync_dir(parent)) { rmdir(out); return -1; }
    return 0;
}

// DM_SAVE_SYNC → <folder>/<title ID>/save.dmsync; 0 when sync is off
// 1 on, 0 off (not asked for), -1 asked for but impossible
// (r123, 06-10): invalid used to read as off, so a flush or
// after-exit answered "sent" for a save that could never sync.
static int cloud_file(const char *title, char *out, size_t n) {
    const char *v = getenv("DM_SAVE_SYNC"); char dir[PATH_MAX], id[24];
    if (!v || !*v || !strcmp(v, "0")) return 0;
    if (!title || !*title || strnlen(title, sizeof id) >= sizeof id) {   /* r162 (06-8): gemelo de ss_pack */
        SLOG("off: the title ID is missing or too long, so its save cannot sync");
        return -1;
    }
    // r118 (06-6): a control in DM_SAVE_SYNC entered the
    // mount/send logs whole (spoofed lines) and named a
    // folder no picker chose; off, as a bad title is.
    /* r162 (06-10): controles, snprintf y strlen
     * recorrían v tres veces; una pasada juzga y mide,
     * memcpy copia con el largo sabido, mismo juicio. */
    size_t vlen = 0;
    for (const char *c = v; *c; c++, vlen++)
        if ((unsigned char)*c < 0x20 || *c == 0x7f) {
            SLOG("off: DM_SAVE_SYNC is not printable, so its save cannot sync");
            return -1;
        }
    if (vlen >= sizeof dir) return -1;
    memcpy(dir, v, vlen + 1);
    size_t L = vlen; while (L > 1 && dir[L - 1] == '/') dir[--L] = 0;
    // r122 (06-10): "icloud/" (or "icloud//") was not the
    // recognised spelling -- the trailing slashes came off
    // after the comparison, so it synced into a relative
    // folder literally named icloud instead of saying off.
    if (L == 6 && !memcmp(dir, "icloud", 6)) {   /* r162 (06-10): L ya sabido tras el recorte */
        SLOG("off: DM_SAVE_SYNC=icloud named the Mac's iCloud Drive folder; on this device, set DM_SAVE_SYNC to a folder path");
        return 0;
    }
    // r115 (06-7): the same title judgement ss_pack makes
    // (r114, 06-6) -- a title with a control created its cloud
    // folder and entered the mount/fetch logs, yet the send
    // could never pack it: cloud "on" to an impossible folder
    // with nothing said. Off, with the reason (not the title:
    // it is the spoofing part).
    for (const char *c = title; *c; c++)
        if ((unsigned char)*c < 0x20 || *c == 0x7f || *c == '/' || *c == '\\') {
            SLOG("off: the title ID is not printable, so its save cannot sync");
            return -1;
        }
    upper_title(title, id, sizeof id);
    /* r162 (06-10): title ya se juzgó sin '/' ni '\\' y
     * upper_title solo cambia la caja, así que los dos
     * strchr nunca casaban; «.»/«..» por bytes. */
    if (!*id || (id[0] == '.' && (!id[1] || (id[1] == '.' && !id[2])))) return -1;
    // The game's own folder chosen instead of the one above it (a picker shows <folder>/<title ID> once another device has synced): taken as it is, not given a second <title ID>
    const char *last = strrchr(dir, '/');
    const char *base_name = last ? last + 1 : dir;
    size_t id_len = strlen(id);
    /* r166 (06-10): strcasecmp recorría base e id enteros; con
     * los largos sabidos (L e id_len) basta memcmp sin caja del
     * mismo largo, mismo veredicto. */
    int own = (size_t)(dir + L - base_name) == id_len && !strncasecmp(base_name, id, id_len);
    if (snprintf(out, n, own ? "%s/save.dmsync" : "%s/%s/save.dmsync", dir, id) >= (int)n) return -1;
    // r120 (06-7): a symlink planted at <folder>/<title ID> in
    // the chosen cloud folder was followed by both directions
    // -- the fetch read another folder's bundle as the cloud's
    // and the send's mkdirs/store wrote this save's bundle
    // outside the chosen folder, over whatever save.dmsync
    // stood there. The title folder itself must be a real
    // folder when it exists, as <save>-backups and sync-tmp
    // already judge theirs. Absent is fine: the send makes it.
    { char parent[PATH_MAX]; struct stat pst;
      /* r166 (06-10): snprintf copiaba out entero y strrchr lo
       * re-recorría para la carpeta padre; es dir (own) o
       * dir/id, con el mismo juicio de PATH_MAX sobre out. */
      size_t out_len = L + (own ? 12 : id_len + 13);   /* "/save.dmsync" y "/<id>/save.dmsync" */
      if (out_len >= sizeof parent) return -1;
      memcpy(parent, dir, L);
      if (!own) { parent[L] = '/'; memcpy(parent + L + 1, id, id_len + 1); }
      else parent[L] = 0;
      if (!lstat(parent, &pst) && !S_ISDIR(pst.st_mode)) {
          SLOG("off: the cloud folder for this game is not a folder, so its save cannot sync");
          return -1;
      } }
    return 1;
}

// The platform's fetch, given at most `ms`: a download iCloud never finishes must not hold the game at its first save mount. One that comes too late is dropped
typedef struct { pthread_mutex_t mu; pthread_cond_t cv; int done, abandoned, result, error; char cloud[PATH_MAX], local[PATH_MAX], part[PATH_MAX]; } fetch_job; // r123 (06-9): errno kept
static _Atomic unsigned fetch_seq;
static void *fetch_thread(void *p) {
    fetch_job *j = p;
    // Its own part file, renamed over `local` only if the caller is
    // still waiting (r106, 06-1): an abandoned fetch (iCloud can
    // take 60 s, the caller waits 10) used to unlink `local` when
    // it finally landed, which by then could be the next send's
    // fresh copy -- read as damaged, the cloud was replaced
    // without the backup a changed cloud is owed.
    int r = front_save_sync_fetch(j->cloud, j->part);
    int error = r < 0 ? errno : 0;   // r123 (06-9): the caller's errno log read a stale one
    pthread_mutex_lock(&j->mu);
    int late = j->abandoned;
    // r119 (06-3): a failed rename left the part file in
    // sync-tmp (only the late path unlinked it).
    if (!late && r == 1 && rename(j->part, j->local)) { r = -1; error = errno; unlink(j->part); }
    // r120 (06-2): the fetch fsynced its own rename onto part
    // (r119), this second rename onto local never -- a power
    // cut could bring back the previous local bundle after
    // this fetch was read as landed.
    else if (!late && r == 1 && fsync_parent(j->local)) { r = -1; error = errno; }
    j->done = 1; j->result = r; j->error = error; pthread_cond_signal(&j->cv); pthread_mutex_unlock(&j->mu);
    if (late) { unlink(j->part); pthread_mutex_destroy(&j->mu); pthread_cond_destroy(&j->cv); free(j); }
    return NULL;
}
static void deadline(int ms, struct timespec *ts) {
    // r119 (06-1): a negative timeout (flush(-1)) made an
    // invalid/past timespec; the wait loops only leave on
    // ETIMEDOUT, so an EINVAL answer spun them for ever.
    if (ms < 0) ms = 0;
    clock_gettime(CLOCK_MONOTONIC, ts);   /* r81: un salto de reloj de pared acortaba/alargaba la espera iCloud */
    ts->tv_sec += ms / 1000; ts->tv_nsec += (long)(ms % 1000) * 1000000;
    if (ts->tv_nsec >= 1000000000) { ts->tv_sec++; ts->tv_nsec -= 1000000000; }
}
static int fetch_timed(const char *cloud, const char *local, int ms) {   // front_save_sync_fetch's answer, or -1 at the time limit (or with no thread to wait on)
    /* r133 (06-6): malloc + campos; calloc ponía a cero las
       tres rutas PATH_MAX que snprintf sobrescribe enteras. */
    fetch_job *j = malloc(sizeof *j); pthread_t t;
    if (!j) return -1;
    j->done = 0; j->abandoned = 0; j->result = 0; j->error = 0;
    pthread_mutex_init(&j->mu, NULL); plat_cond_init_mono(&j->cv);   /* r81 */
    // r107 (06-6): cloud/local truncated in silence fetched a different path than the bundle's, and
    // ss_read then judged another file (or none) as the cloud. Abort the sync, as cloud_file does.
    if (snprintf(j->cloud, sizeof j->cloud, "%s", cloud) >= (int)sizeof j->cloud
        || snprintf(j->local, sizeof j->local, "%s", local) >= (int)sizeof j->local) { pthread_mutex_destroy(&j->mu); pthread_cond_destroy(&j->cv); free(j); SRED("the cloud save path is too long: not fetched"); return -1; }
    if (snprintf(j->part, sizeof j->part, "%s.part-%d-%u", local, (int)getpid(), atomic_fetch_add(&fetch_seq, 1)) >= (int)sizeof j->part) { pthread_mutex_destroy(&j->mu); pthread_cond_destroy(&j->cv); free(j); return -1; }
    int e = pthread_create(&t, NULL, fetch_thread, j);
    if (e) { pthread_mutex_destroy(&j->mu); pthread_cond_destroy(&j->cv); free(j); SRED("no thread to fetch the cloud's save (error %d)", e); return -1; }   // not fetched on this thread: a download that never finishes would hold the game
    pthread_detach(t);
    struct timespec ts; deadline(ms, &ts);
    pthread_mutex_lock(&j->mu);
    while (!j->done && plat_cond_timedwait_mono(&j->cv, &j->mu, &ts) != ETIMEDOUT) {}   /* r81 */
    int r = j->done ? j->result : -1, mine = j->done, error = j->done ? j->error : 0;
    if (!mine) j->abandoned = 1;   // the thread frees it when it ends
    pthread_mutex_unlock(&j->mu);
    if (r < 0 && error) errno = error;   // r123 (06-9)
    if (mine) { pthread_mutex_destroy(&j->mu); pthread_cond_destroy(&j->cv); free(j); }
    else SLOG("the cloud's save did not come within %d s", ms / 1000);
    return r;
}

// <save>.sync-tmp/<sub>, made ready without following a planted link
// (r103, 06-6): rm_tree/mkdirs through a sync-tmp symlink deleted and
// wrote inside whatever folder it pointed at in the visible saves/.
// A link (or a file) in its place is unlinked itself, never followed;
// the subfolder goes through rm_tree, which unlinks a link the same way.
static int sync_tmp_prepare(const char *save, const char *sub, char *out, size_t n) {
    char parent[PATH_MAX]; struct stat st;
    if (snprintf(parent, sizeof parent, "%s.sync-tmp", save) >= (int)sizeof parent) return -1;
    if (!lstat(parent, &st)) {
        if (!S_ISDIR(st.st_mode) && unlink(parent)) return -1;
    } else if (errno != ENOENT) return -1;
    if (mkdirs(parent) || lstat(parent, &st) || !S_ISDIR(st.st_mode)) return -1;
    if (snprintf(out, n, "%s/%s", parent, sub) >= (int)n) return -1;
    return rm_tree(out) || mkdirs(out) ? -1 : 0;
}
// The same, taking it away: if sync-tmp was swapped for a link while
// the game ran, only the link goes, not what it points at.
static void sync_tmp_clean(const char *save, const char *sub, int parent_too) {
    char parent[PATH_MAX], tmp[PATH_MAX]; struct stat st;
    if (snprintf(parent, sizeof parent, "%s.sync-tmp", save) >= (int)sizeof parent) return;
    if (lstat(parent, &st) || !S_ISDIR(st.st_mode)) { unlink(parent); return; }
    /* r244 (06-3): la limpieza se tragaba su fallo --
     * el bundle empaquetado/bajado quedaba en
     * sync-tmp sin constancia hasta el proximo mount.
     * Se dice; el barrido siguiente lo reintenta. */
    if (snprintf(tmp, sizeof tmp, "%s/%s", parent, sub) < (int)sizeof tmp
        && rm_tree(tmp)) { char b[176]; SRED("the sync temp %s could not be removed (errno=%d); it stays until the next start sweeps it", log_safe(tmp, b, sizeof b), errno); }
    if (parent_too) rmdir(parent);
}

/* r239 (06-2): un corte entre las dos partes de la fase dos del
 * pull dejaba main de la nube junto a save_device local, sin diario
 * del pull entero: al remontar, ss_decide lo leia como «ambos
 * cambiaron» y por fechas podia empujar la mezcla a la nube. El
 * marcador <save>.sync-pull (huella de la nube que entra) se escribe
 * durable antes de mover nada vivo y se retira al completar; con el
 * presente, el mount vuelve a bajar la nube entera y el envio no
 * empuja la mezcla. */
static int pull_marker_path(const char *save, char *out, size_t n) {
    return snprintf(out, n, "%s.sync-pull", save) < (int)n ? 0 : -1;
}
static int pull_marker_write(const char *save, const char *hash) {
    char p[PATH_MAX], t[PATH_MAX + 16];
    if (pull_marker_path(save, p, sizeof p)
        || snprintf(t, sizeof t, "%s.tmp.XXXXXX", p) >= (int)sizeof t) return -1;
    int fd = mkstemp(t);
    if (fd < 0) return -1;
    int bad = fchmod(fd, 0644) != 0;
    FILE *f = bad ? NULL : fdopen(fd, "w");
    if (!f) { close(fd); unlink(t); return -1; }
    if (fprintf(f, "pull\t%s\n", hash) < 0 || fflush(f) || fsync(fileno(f))) bad = 1;
    if (fclose(f)) bad = 1;
    if (!bad && rename(t, p)) bad = 1;
    if (bad) { unlink(t); return -1; }
    return fsync_parent(p);
}
/* r242 (06-2): 0 si el marcador ya no esta (retirado o
 * ausente), -1 si sigue ahi. Antes el fallo de unlink se
 * ignoraba: un pull entero con el marcador sin retirar
 * dejaba el envio bloqueado y el proximo mount bajaba la
 * nube entera sobre el progreso hecho tras el pull. */
static int pull_marker_clear(const char *save) {
    char p[PATH_MAX];
    if (pull_marker_path(save, p, sizeof p)) return -1;
    /* r244 (06-1): el fsync del padre se tragaba --
     * marcador retirado sin durabilidad: un corte lo
     * resucitaba y el proximo mount re-bajaba la nube
     * sobre el progreso tras el pull, lo mismo que
     * r242 evito para el unlink. Su fallo es fallo. */
    if (!unlink(p)) return fsync_parent(p) ? -1 : 0;
    return errno == ENOENT ? 0 : -1;
}
static int pull_marker_pending(const char *save) {
    char p[PATH_MAX];
    if (pull_marker_path(save, p, sizeof p)) return 0;
    struct stat st;
    /* r241 (06-3): cualquier cosa en el sitio del marcador
     * cuenta como pendiente, no solo un archivo regular: un
     * enlace/carpeta plantado (o un marcador corrupto) se
     * ignoraba y el envio empujaba la posible mezcla y el
     * mount decidia por fechas. Fallar seguro: con algo ahi
     * se baja la nube entera o se espera; el rename de
     * pull_marker_write sustituye un enlace/archivo y solo
     * una carpeta ahi bloquea el pull, sin empujar nada. */
    return !lstat(p, &st);
}

// ---------- the two directions ----------
// The cloud's save replaces this one. It is unpacked beside it first, so a pull that fails leaves this save as it was; then each folder is swapped in at once
// (renamex_np, as a Commit swaps), and the one it replaced goes to the backups. kept: that backup, "" when this device had no save
static int pull(const char *save, const char *bundle, ss_meta *r, char *kept, size_t kn) {
    char tmp[PATH_MAX];
    kept[0] = 0;
    if (sync_tmp_prepare(save, "in", tmp, sizeof tmp) || ss_read(bundle, tmp, r)) { sync_tmp_clean(save, "in", 0); return -1; }
    // Two phases (r105, 06-2): everything that can fail
    // slowly (the backup, both clones, the journals, both
    // .new parks) happens before either live folder moves,
    // so a failure there leaves this save whole instead of
    // main from the cloud beside a local save_device. Only
    // the swaps/renames themselves remain in phase two.
    // Every failure leaves by the one path below (r108,
    // 06-5): the temp cleaned, the .new parks this call made
    // retired and a backup left empty or partial removed
    // instead of counted as good by the pruner. A part that
    // already entered in phase two is put back (r108, 06-4)
    // from the backup clone, so a failure between the two
    // parts does not leave main from the cloud beside a
    // local save_device; if it cannot be put back, that
    // mixture is logged as such and the backup stays.
    char here[2][PATH_MAX], incoming[2][PATH_MAX], neu[2][PATH_MAX];
    int fresh[2] = {0, 0}, had[2] = {0, 0}, swap[2] = {0, 0}, parked[2] = {0, 0}, entered[2] = {0, 0};
    int kept_made = 0, journal_part = -1;
    /* r241 (06-1): si este pull es el reintento de uno cortado,
     * el marcador ya estaba al entrar y la viva puede seguir
     * mezclada aunque este intento no mueva nada o revierta
     * entero (revierte a la mezcla de antes, no a una partida
     * entera): el fail de abajo no debe retirarlo. */
    int marker_was_pending = pull_marker_pending(save);
    for (int i = 0; i < 2; i++) {
        if (folder_path(save, i, here[i], sizeof here[i])
            || snprintf(incoming[i], sizeof incoming[i], "%s/%s", tmp, FOLDERS[i]) >= (int)sizeof incoming[i]
            || snprintf(neu[i], sizeof neu[i], "%s.new", here[i]) >= (int)sizeof neu[i]) goto fail;   // r107 (06-6)
        fresh[i] = exists_any(incoming[i]);   // r110 (06-3)
        had[i] = has_entries(here[i]);
        // r107 (06-1): unreadable is not empty -- abort before any swap, the live folder untouched.
        if (had[i] < 0) { { char b[176]; SRED("this device's save %s cannot be read: not replaced", log_safe(here[i], b, sizeof b)); } goto fail; }
        swap[i] = fresh[i] && exists_any(here[i]);   // r110 (06-3)
        if (swap[i]) {
            plat_swap_recover(here[i]);
            char pj[PATH_MAX + 8];
            if (snprintf(pj, sizeof pj, "%s.pend1", here[i]) >= (int)sizeof pj || exists_any(pj)) goto fail;   // a journal left unfinished keeps here.new for the next mount
            if (snprintf(pj, sizeof pj, "%s.pend2", here[i]) >= (int)sizeof pj || exists_any(pj)) goto fail;
        }
        if (had[i] && !kept_made) {
            if (backup_dir(save, "local", kept, kn)) goto fail;
            kept_made = 1;
        }
    }
    // r118 (06-9, sospecha): the backup folder was made
    // empty, but its save/save_device names were never
    // re-judged before the clone/rename into them -- a
    // folder planted there since backup_dir was cloned
    // into or renamed over in phase two. Judge in phase
    // one, before anything live moves.
    for (int i = 0; i < 2; i++) if (had[i]) {
        char old[PATH_MAX];
        if (snprintf(old, sizeof old, "%s/%s", kept, FOLDERS[i]) >= (int)sizeof old || exists_any(old)) goto fail;
    }
    for (int i = 0; i < 2; i++) if (swap[i]) {
        char old[PATH_MAX]; if (snprintf(old, sizeof old, "%s/%s", kept, FOLDERS[i]) >= (int)sizeof old) goto fail;   // r107 (06-6)
        // Android updates here in place and keeps nothing of it, so this device's save is copied to the backup first; the cloud's moves beside here
        // (here.new), so that a stopped update's marker names a folder plat_swap_recover takes
        if ((had[i] && plat_clone_tree(here[i], old)) || (exists_any(neu[i]) && rm_tree(neu[i])) || rename(incoming[i], neu[i])) goto fail;
        parked[i] = 1;
    }
    /* r239 (06-2): el marcador, durable antes de la fase dos; sin
     * el no se mueve nada vivo (la vuelta de abajo retira los
     * .new aparcados y el backup, como cualquier fallo de fase uno). */
    if (pull_marker_write(save, r->hash)) goto fail;
    for (int i = 0; i < 2; i++) {
        if (swap[i]) {
            int sr = plat_rename_swap(neu[i], here[i]);
            if (sr) { if (sr == -2) journal_part = i; else { rm_tree(neu[i]); parked[i] = 0; } goto fail; }
            entered[i] = 1;
            /* r244 (06-3): idem -- la carpeta vieja en
             * .new junto a la viva sin constancia si no
             * se dejaba retirar; el proximo pull la
             * barre comprobado, pero el exito de este
             * no la fingia retirada. */
            if (rm_tree(neu[i])) { char b[176]; SRED("this device's old save folder %s could not be removed after the cloud's came in (errno=%d); it stays beside the live save until the next pull sweeps it", log_safe(neu[i], b, sizeof b), errno); }
            parked[i] = 0;   // this device's old folder; its clone is in the backup
        } else if (fresh[i]) {
            if (rename(incoming[i], here[i])) goto fail;
            entered[i] = 1;
        } else if (had[i]) {
            char old[PATH_MAX]; if (snprintf(old, sizeof old, "%s/%s", kept, FOLDERS[i]) >= (int)sizeof old) goto fail;   // r107 (06-6)
            if (rename(here[i], old)) goto fail;   // a folder the cloud's save does not have: this device's goes, so both hold the same
            entered[i] = 1;
        }
    }
    // r120 (06-5, sospecha): the phase-two renames (incoming
    // to .new/here, here to the backup) were never fsynced in
    // their parents -- a power cut could revert a landed pull
    // while write_base says the cloud's save is live. Best
    // effort and logged: failing the pull now would roll a
    // landed swap back over a durability doubt.
    for (int i = 0; i < 2; i++)
        if (entered[i] && fsync_parent(here[i]))
            SRED("the pulled save's folder could not be made durable (errno=%d)", errno);
    if (kept_made && fsync_dir(kept))
        SRED("the local backup's folder could not be made durable (errno=%d)", errno);
    /* r239 (06-2): las dos partes entraron. r242 (06-2):
     * si el marcador no se deja retirar se dice: sigue
     * pendiente y el proximo mount re-baja la nube. */
    if (pull_marker_clear(save))
        SRED("the pulled save is in whole but its pull marker could not be removed (errno=%d): sending stays blocked and the next start brings the cloud's save in again", errno);
    sync_tmp_clean(save, "in", 0);
    if (kept_made) prune_backups(save, "local", kept);   // r106, 06-2: only once it holds the save
    return 0;
fail:;
    int saved_errno = errno, mixed = 0;
    if (!kept_made) kept[0] = 0;
    if (journal_part >= 0) {
        // Failed after the journal marker: that part's .new stays for plat_swap_recover at
        // the next mount and rolling the other part back would only mix against the part
        // the journal then completes. Say so, and keep the backup.
        SRED("bringing the cloud's save in stopped inside a swap journal: this device's save may mix the cloud's and this device's until the journal finishes at the next mount; this device's is kept in %s", kept_made ? log_safe(kept, (char[176]){0}, 176) : "(no backup)");
        mixed = 1;
    } else {
        for (int i = 1; i >= 0; i--) if (entered[i]) {
            if (swap[i]) {
                if (rename(here[i], incoming[i])) { mixed = 1; continue; }   // the cloud's part aside first
                if (had[i]) {
                    char old[PATH_MAX];
                    if (snprintf(old, sizeof old, "%s/%s", kept, FOLDERS[i]) >= (int)sizeof old || rename(old, here[i])) { rename(incoming[i], here[i]); mixed = 1; }
                    else rm_tree(incoming[i]);
                } else if (mkdirs(here[i])) { rename(incoming[i], here[i]); mixed = 1; }   // it was an empty folder
                else rm_tree(incoming[i]);
            } else if (fresh[i]) {
                if (rm_tree(here[i])) mixed = 1;   // there was nothing here before; the bundle can be pulled again
            } else {
                char old[PATH_MAX];
                if (snprintf(old, sizeof old, "%s/%s", kept, FOLDERS[i]) >= (int)sizeof old || rename(old, here[i])) mixed = 1;
            }
        }
        if (mixed) SRED("bringing the cloud's save in failed partway and this device's save could not be put back whole: it may mix the cloud's and this device's; this device's is kept in %s", kept_made ? log_safe(kept, (char[176]){0}, 176) : "(no backup)");
        else if (entered[0] || entered[1]) SLOG("bringing the cloud's save in failed partway; this device's save was put back whole");
    }
    /* r244 (06-3): idem en la vuelta -- el .new
     * aparcado que no se retira queda junto a la viva. */
    for (int i = 0; i < 2; i++) if (parked[i] && i != journal_part && rm_tree(neu[i])) { char b[176]; SRED("the parked cloud save folder %s could not be removed after the pull was put back (errno=%d); it stays beside the live save until the next pull sweeps it", log_safe(neu[i], b, sizeof b), errno); }
    char kept_path[PATH_MAX]; snprintf(kept_path, sizeof kept_path, "%s", kept);
    int kept_removed = 0;
    if (!mixed && kept_made) { kept_removed = !rm_tree(kept); kept[0] = 0; }   // empty, partial or a duplicate of the restored live save
    sync_tmp_clean(save, "in", 0);
    // r121 (06-3, sospecha): the rollback's renames/removals
    // were never fsynced in their parents, as the landed
    // pull's were not before r120 (06-5) -- a cut after a
    // put-back pull could resurrect the mixture or the
    // removed backup. Best effort and logged, as there.
    for (int i = 0; i < 2; i++)
        if (entered[i] && fsync_parent(here[i]))
            SRED("the put-back save's folder could not be made durable (errno=%d)", errno);
    if (kept_made && mixed && fsync_dir(kept))
        SRED("the local backup's folder could not be made durable (errno=%d)", errno);
    if (kept_removed && fsync_parent(kept_path))
        SRED("the removed backup's folder could not be made durable (errno=%d)", errno);
    if (fsync_parent(tmp))
        SRED("the sync temp's folder could not be made durable (errno=%d)", errno);
    /* r239 (06-2): vuelta entera (o nada entro) = sin mezcla que
     * recuperar; si quedo mezcla, el marcador se queda y el proximo
     * mount baja la nube entera en vez de decidir por fechas.
     * r241 (06-1): solo se retira el marcador que este pull
     * puso; uno anterior (re-pull de un corte) se queda aunque
     * este intento falle en fase uno, al escribir el marcador
     * o revierta entero, porque la mezcla que senala sigue ahi
     * y sin el el proximo mount decidiria por fechas y el
     * envio empujaria la mezcla a la nube. */
    /* r244 (06-1): este llamante tragaba el retorno --
     * vuelta entera con el marcador sin retirar (o sin
     * durabilidad) y nada en el log: el envio quedaba
     * bloqueado y el proximo mount re-bajaba la nube
     * sin que el fallo constara, como ya se dice en
     * el pull que aterriza. */
    if (!mixed && !marker_was_pending && pull_marker_clear(save))
        SRED("this device's save was put back whole but its pull marker could not be removed (errno=%d): sending stays blocked and the next start brings the cloud's save in again", errno);
    errno = saved_errno;
    return -1;
}

/* r218 (06-1): el backup de la nube (danada o cambiada) se hacia
 * antes de store y la poda solo tras store (r118); si store
 * fallaba, cada reintento (flush/commit) volvia a guardar la
 * misma copia de la nube en una carpeta nueva, sin poda que lo
 * acotara: backups identicos sin cota mientras la nube siguiera
 * sin poder escribirse. Se recuerda la ultima copia guardada de
 * esta nube (clave: huella de la partida de la nube, o del
 * bundle danado entero) y un reintento con la misma la da por
 * guardada si su carpeta sigue ahi con su contenido; si la poda
 * o el jugador la quito, se guarda otra vez. send_save va bajo
 * g_send_mu (sender y after_exit), como el resto de su estado. */
static struct { char save[PATH_MAX], cloud[PATH_MAX], key[SS_HASH + 2], dir[PATH_MAX]; } g_kept_cloud;
static void damaged_key(const char *bundle, char *key, size_t n);   /* r224 (06-1): abajo */
static int kept_cloud_already(const char *save, const char *cloud, const char *key, char *dir, size_t n) {
    if (!key[0] || strcmp(g_kept_cloud.save, save) || strcmp(g_kept_cloud.cloud, cloud)
        || strcmp(g_kept_cloud.key, key)) return 0;
    struct stat st;
    if (lstat(g_kept_cloud.dir, &st) || !S_ISDIR(st.st_mode)) return 0;
    char marker[PATH_MAX];
    /* r224 (06-1): el marcador de r222/r223 (bundle no
     * vacio, o save/ con entradas) aun era de pega: un
     * save.dmsync de un byte, o un save/ con un archivo
     * vacio recreado tras vaciar el backup, daba la
     * copia por guardada y el reintento pisaba la nube
     * sin backup. La clave ya es la huella del contenido
     * guardado: se re-hashea lo que hay y tiene que ser
     * esa huella -- el bundle danado entero
     * (damaged_key) o la partida desempaquetada
     * (ss_scan sobre <dir>/save, cuyo _device hermano es
     * <dir>/save_device; la huella no lleva fechas).
     * Solo en el reintento con la misma clave, que ya
     * re-lee y re-hashea la nube. Si no casa, se guarda
     * otra vez, como cuando la carpeta falta. */
    if (key[0] == 'd') {
        char kept_key[SS_HASH + 2];
        if (snprintf(marker, sizeof marker, "%s/save.dmsync", g_kept_cloud.dir) >= (int)sizeof marker)
            return 0;
        damaged_key(marker, kept_key, sizeof kept_key);
        if (strcmp(kept_key, key)) return 0;
    } else {
        ss_meta kept_meta;
        if (snprintf(marker, sizeof marker, "%s/save", g_kept_cloud.dir) >= (int)sizeof marker
            || ss_scan(marker, &kept_meta) || strcmp(kept_meta.hash, key + 1)) return 0;
    }
    return snprintf(dir, n, "%s", g_kept_cloud.dir) < (int)n;
}
static void kept_cloud_remember(const char *save, const char *cloud, const char *key, const char *dir) {
    if (!key[0] || snprintf(g_kept_cloud.save, sizeof g_kept_cloud.save, "%s", save) >= (int)sizeof g_kept_cloud.save
        || snprintf(g_kept_cloud.cloud, sizeof g_kept_cloud.cloud, "%s", cloud) >= (int)sizeof g_kept_cloud.cloud
        || snprintf(g_kept_cloud.key, sizeof g_kept_cloud.key, "%s", key) >= (int)sizeof g_kept_cloud.key
        || snprintf(g_kept_cloud.dir, sizeof g_kept_cloud.dir, "%s", dir) >= (int)sizeof g_kept_cloud.dir)
        g_kept_cloud.key[0] = 0;
}
/* La clave de un bundle danado: 'd' y la huella de su contenido
 * entero (ss_read no da una de lo que rechaza). "" si no se pudo
 * leer: entonces se guarda como antes, sin darlo por guardado. */
static void damaged_key(const char *bundle, char *key, size_t n) {
    key[0] = 0;
    int fd = ss_open_regular(bundle); if (fd < 0) return;
    plat_sha256_t sha; plat_sha256_init(&sha);
    uint8_t *buf = malloc(CHUNK); uint64_t total = 0; int bad = !buf;
    ssize_t k;
    while (!bad && (k = read(fd, buf, CHUNK)) != 0) {
        if (k < 0) { if (errno == EINTR) continue; bad = 1; break; }
        total += (uint64_t)k;
        if (total > SS_MAX_BUNDLE) { bad = 1; break; }
        plat_sha256_update(&sha, buf, (size_t)k);
    }
    free(buf); close(fd);
    if (bad || n < SS_HASH + 2) return;
    uint8_t d[32]; plat_sha256_final(d, &sha);
    key[0] = 'd'; hex(d, key + 1);
}

// What this device committed goes to the cloud, unless the cloud already has it. A cloud save changed since this device's last sync (another device sent it) is kept first.
// 1 = in step with the cloud, 0 = not: the cloud cannot be read or written now (the next Commit, a flush or the Mac launcher tries again)
static int send_save(const char *save, const char *title, const char *cloud) {
    char tmp[PATH_MAX], snap[PATH_MAX], packed[PATH_MAX], theirs[PATH_MAX], base[SS_HASH + 1], dir[PATH_MAX], kept[PATH_MAX], kept_prune[PATH_MAX] = "", t[32];
    ss_meta mine, other; int ok = 0, got;
    /* r239 (06-2): con un pull cortado sin resolver, la viva puede
     * ser la mezcla; no se empuja a la nube hasta que un mount la
     * baje entera (o case con ella). */
    if (pull_marker_pending(save)) { SRED("not sent: an earlier pull was cut off partway and this save may mix the cloud's and this device's; it is brought in whole at the next start"); return 0; }
    if (sync_tmp_prepare(save, "out", tmp, sizeof tmp)) { { char b[176]; SRED("cannot make %s.sync-tmp/out (errno=%d)", log_safe(save, b, sizeof b), errno); } goto done; }
    if (snprintf(snap, sizeof snap, "%s/s", tmp) >= (int)sizeof snap
        || snprintf(packed, sizeof packed, "%s/save.dmsync", tmp) >= (int)sizeof packed
        || snprintf(theirs, sizeof theirs, "%s/cloud.dmsync", tmp) >= (int)sizeof theirs) { SRED("the save path is too long: not sent"); goto done; }   // r107 (06-6)
    // A clone of the committed folders, taken while no Commit can swap them: the game may commit again while this packs
    for (int i = 0; i < 2; i++) {
        char from[PATH_MAX], to[PATH_MAX];
        if (folder_path(save, i, from, sizeof from) || folder_path(snap, i, to, sizeof to)) { SRED("the save path is too long: not sent"); goto done; }
        int he = has_entries(from);
        // r107 (06-1): unreadable is not empty -- packing empty would replace the cloud with nothing.
        if (he < 0) { { char b[176]; SRED("this device's save %s cannot be read: not sent", log_safe(from, b, sizeof b)); } goto done; }
        if (he && dm_fs_clone_committed(from, to)) { { char b[176]; SRED("cloning %s failed (errno=%d)", log_safe(from, b, sizeof b), errno); } goto done; }
    }
    /* r243 (06-1): scan first, pack only if sending.
     * Packing wrote the whole bundle (up to the 4 GiB
     * cap, fsynced) on every quiet period after a
     * Commit, before knowing whether the cloud
     * already held this hash or had moved on without
     * us -- disk and heat for a file then thrown
     * away, and on a nearly full disk the pack itself
     * was the failure that kept a save that needed
     * no sending from reading as in step. The clone
     * is frozen, so the late pack below hashes the
     * same save the scan judged. */
    if (ss_scan(snap, &mine)) { { char b[176]; SRED("reading %s failed (errno=%d)", log_safe(save, b, sizeof b), errno); } goto done; }
    read_base(save, base);
    if (!mine.files) { ok = 1; goto done; }   // no save yet
    // Even unchanged since the last sync the cloud is
    // looked at (r105, 06-5): deleted or emptied there,
    // this device's copy goes back; changed there by
    // another device, it is not clobbered from here (the
    // next mount pulls it).
    // r125 (06-1): cloud_file judged the title folder real at
    // mount, but the sender can run long after -- a link
    // planted there since was followed by the fetch (another
    // folder's bundle read as the cloud's, backed up, and on a
    // hash match written as the base with nothing sent to the
    // chosen folder). Judge again before fetching; absent is
    // still fine, the store's mkdirs makes it.
    { char parent[PATH_MAX]; struct stat pst;
      char *pslash;
      if (snprintf(parent, sizeof parent, "%s", cloud) >= (int)sizeof parent
          || !(pslash = strrchr(parent, '/'))) { SRED("the cloud save path is too long: not sent"); goto done; }   /* r162 (06-9): strrchr dos veces sobre la misma ruta */
      *pslash = 0;
      if (!lstat(parent, &pst) && !S_ISDIR(pst.st_mode)) {
          { char b[176]; SRED("the cloud folder for this game %s is not a folder: not sent", log_safe(parent, b, sizeof b)); }
          goto done;
      } }
    if ((got = fetch_timed(cloud, theirs, FETCH_MS)) < 0) { { char b[176]; SLOG("the cloud's save %s cannot be read now; sending later", log_safe(cloud, b, sizeof b)); } goto done; }
    if (got && ss_read(theirs, NULL, &other)) {
        // Keep the damaged bundle itself before replacing it
        // (r106, 06-3): bit rot in a newer save was overwritten
        // with nothing left to recover from.
        char kept_dmg[PATH_MAX] = "", dmg[PATH_MAX];
        // r114 (06-4): plain open followed a link swapped in
        // for the fetched copy and hung on a FIFO, and the
        // copy had no cap: the damaged bundle kept could be
        // any file, of any size, in save-backups.
        char dmg_key[SS_HASH + 2]; damaged_key(theirs, dmg_key, sizeof dmg_key);   // r218 (06-1)
        int in = -1, out = -1, kept_ok = kept_cloud_already(save, cloud, dmg_key, kept_dmg, sizeof kept_dmg);
        if (kept_ok) snprintf(kept_prune, sizeof kept_prune, "%s", kept_dmg);
        else if ((in = ss_open_regular(theirs)) >= 0 && !backup_dir(save, "cloud", kept_dmg, sizeof kept_dmg)
            && snprintf(dmg, sizeof dmg, "%s/save.dmsync", kept_dmg) < (int)sizeof dmg
            && (out = open(dmg, O_WRONLY | O_CREAT | O_EXCL, 0644)) >= 0) {
            // r112 (06-9): durable before the cloud copy is
            // replaced, as ss_pack/store already fsync; a power
            // cut could keep an empty damaged-bundle backup.
            // r119 (06-7): the file was fsynced, its backup
            // folder never -- a power cut could lose the
            // kept damaged bundle before the cloud copy it
            // protects was replaced.
            // r124 (06-3): out cleared before close, not
            // after a successful one -- close itself failing
            // left out >= 0 and the failure path below closed
            // the same number again (another thread's fd by
            // then, in the worst case).
            int copy_bad = copy_fd_limit(in, out, SS_MAX_BUNDLE) != 0;
            if (!copy_bad && fsync(out)) copy_bad = 1;
            int fd_out = out; out = -1;
            if (close(fd_out)) copy_bad = 1;
            if (!copy_bad && !fsync_dir(kept_dmg)) { kept_ok = 1; snprintf(kept_prune, sizeof kept_prune, "%s", kept_dmg); }   // r118 (06-3): prune only once the store lands, below
        }
        if (out >= 0) close(out);
        if (in >= 0) close(in);
        if (!kept_ok) { rm_tree(kept_dmg); { char b[176]; SRED("the cloud's save %s is damaged and could not be kept before replacing it; not sent", log_safe(cloud, b, sizeof b)); } goto done; }   /* r109 (06-2): no empty/partial backup left for the pruner to count */
        kept_cloud_remember(save, cloud, dmg_key, kept_dmg);   // r218 (06-1)
        { char b1[176], b2[176]; SRED("the cloud's save %s is damaged; this device's replaces it and the damaged bundle is kept in %s", log_safe(cloud, b1, sizeof b1), log_safe(kept_dmg, b2, sizeof b2)); }
    }
    else if (got && strcasecmp(other.title, title)) {
        // Another game's bundle at this path (r105, 06-1):
        // the mount refuses it, and sending used to back
        // it up and replace it all the same.
        { char b[176]; SRED("the cloud's save %s is %s's, not %s's: not sent", log_safe(cloud, b, sizeof b), other.title, title); }
        goto done;
    }
    else if (got && !strcmp(other.hash, mine.hash)) { write_base(save, mine.hash); ok = 1; goto done; }
    else if (!strcmp(mine.hash, base) && got && other.files) {
        SLOG("the cloud's save changed on another device and this one has not; not sent over it");
        ok = 1; goto done;
    }
    else if (got && other.files && strcmp(other.hash, base)) {
        kept[0] = 0;
        char kept_key[SS_HASH + 2];   // r218 (06-1)
        snprintf(kept_key, sizeof kept_key, "g%s", other.hash);
        if (!kept_cloud_already(save, cloud, kept_key, kept, sizeof kept)) {
            if (backup_dir(save, "cloud", kept, sizeof kept) || ss_read(theirs, kept, &other)) { if (*kept) rm_tree(kept); SRED("cannot keep the cloud's save before replacing it (errno=%d); not sent", errno); goto done; }   /* r109 (06-2): idem */
            kept_cloud_remember(save, cloud, kept_key, kept);
        }
        snprintf(kept_prune, sizeof kept_prune, "%s", kept);   // r118 (06-3): as above
        when(other.saved, t, sizeof t);
        { char b[176]; SLOG("the cloud's save (from %s, saved %s) changed since this device's last sync; this device's newer one replaces it, and it is kept in %s", other.device, t, log_safe(kept, b, sizeof b)); }
    }
    char *dslash;
    if (snprintf(dir, sizeof dir, "%s", cloud) >= (int)sizeof dir || !(dslash = strrchr(dir, '/'))) { { char b[176]; SRED("the cloud save path %s is too long: not sent", log_safe(cloud, b, sizeof b)); } goto done; }   // r107 (06-6), r162 (06-9): strrchr una vez
    *dslash = 0;
    /* r243 (06-1): the pack itself, only now that
     * this save is really going to the cloud. A
     * cloud backup above may already be kept when
     * the pack refuses (over the caps): it is not
     * pruned (that waits for the store) and the
     * kept-cloud dedup recognises it next time. */
    int packed_r = ss_pack(snap, title, packed, &mine);
    if (packed_r == -2) { SRED("not sent: this device's save is past the sync limits (%d entries or %llu bytes of contents), so its cloud copy would be unreadable here; it stays on this device", SS_MAX_ENTRIES, (unsigned long long)SS_MAX_BYTES); goto done; }
    if (packed_r) { { char b[176]; SRED("packing %s failed (errno=%d)", log_safe(save, b, sizeof b), errno); } goto done; }
    if (mkdirs(dir) || front_save_sync_store(packed, cloud) != 1) { { char b[176]; SRED("sending to %s failed (errno=%d)", log_safe(cloud, b, sizeof b), errno); } goto done; }
    // r118 (06-3): the cloud backup was pruned before the
    // store, so a failed store still deleted the oldest
    // good backup for a replacement that never landed.
    if (*kept_prune) prune_backups(save, "cloud", kept_prune);
    write_base(save, mine.hash); ok = 1;
    when(mine.saved, t, sizeof t);
    { char b[176]; SLOG("sent: %d files, saved %s, to %s", mine.files, t, log_safe(cloud, b, sizeof b)); }
done:
    sync_tmp_clean(save, "out", 1);   // <save>.sync-tmp too, once nothing else is in it (a fetch that came too late may still be)
    return ok;
}

// ---------- the host: the first mount, the sender, flushes ----------
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER, g_mount_mu = PTHREAD_MUTEX_INITIALIZER;
// r115 (06-1): one send at a time, whoever asks. The sender
// thread and save_sync_after_exit (the external launcher; no
// caller in this tree) both called send_save directly, sharing
// <save>.sync-tmp/out, packed/theirs and write_base -- each
// rm_tree'd the other's temp. g_mu only guards the counters,
// so the send itself takes this.
static pthread_mutex_t g_send_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int g_on, g_mounting;   // r123 (06-1): mount in flight, g_on not yet set
static int g_mounted, g_want, g_busy, g_failed, g_sync_broken;   // g_sync_broken: sync was on but no sender could start (r106, 06-8)   // the mount ran; a send asked for without a Commit (the mount found this save newer, a flush); a send running; the last one failed
static uint64_t g_commits, g_sent;                // Commits seen; the Commits the last send covered
static char g_save[PATH_MAX], g_title[24], g_cloud[PATH_MAX];

static void *sender(void *arg) {
    (void)arg;
    pthread_mutex_lock(&g_mu);
    for (;;) {
        while (g_commits == g_sent && !g_want) pthread_cond_wait(&g_cv, &g_mu);
        for (uint64_t seen = g_commits; !g_want; ) {   // quiet for QUIET_MS since the last Commit (a flush does not wait)
            struct timespec ts; deadline(QUIET_MS, &ts);
            int r = 0;
            while (!g_want && g_commits == seen && r != ETIMEDOUT) r = plat_cond_timedwait_mono(&g_cv, &g_mu, &ts); /* r83: deadline() es monotonic; la cond estatica era realtime y la espera de silencio vencia al instante */
            if (g_commits == seen) break;
            seen = g_commits;
        }
        uint64_t upto = g_commits; g_want = 0; g_busy = 1;
        pthread_mutex_unlock(&g_mu);
        pthread_mutex_lock(&g_send_mu);   // r115 (06-1)
        int ok = send_save(g_save, g_title, g_cloud);
        pthread_mutex_unlock(&g_send_mu);
        pthread_mutex_lock(&g_mu);
        g_busy = 0; g_sent = upto; g_failed = !ok;
        pthread_cond_broadcast(&g_cv);
    }
    return NULL;
}

static void mount_once(const char *save, const char *title) {
    char cloud[PATH_MAX], tmp[PATH_MAX], theirs[PATH_MAX], base[SS_HASH + 1], kept[PATH_MAX], t[32];
    ss_meta mine, other; memset(&other, 0, sizeof other);
    { int on = cloud_file(title, cloud, sizeof cloud);
      if (on <= 0) { if (on < 0) g_sync_broken = 1; return; } }   // r123 (06-10)
    { char b[176]; SLOG("on: %s", log_safe(cloud, b, sizeof b)); }
    // r107 (06-6): tmp/theirs -- and the sender's g_save/g_cloud below -- truncated in silence synced
    // against a different path than the save's. Abort the sync and say so, as cloud_file does.
    if (snprintf(tmp, sizeof tmp, "%s.sync-tmp", save) >= (int)sizeof tmp
        || snprintf(theirs, sizeof theirs, "%s/in.dmsync", tmp) >= (int)sizeof theirs
        || snprintf(g_save, sizeof g_save, "%s", save) >= (int)sizeof g_save
        || snprintf(g_cloud, sizeof g_cloud, "%s", cloud) >= (int)sizeof g_cloud) { SRED("the save path is too long: off"); g_sync_broken = 1; return; }
    if (rm_tree(tmp) || mkdirs(tmp)) { { char b[176]; SRED("cannot make %s (errno=%d): off", log_safe(tmp, b, sizeof b), errno); } g_sync_broken = 1; return; }   // rm_tree: what an earlier session left
    { /* r246 (06-4): temporales de write_base/marcador
       * de una sesión muerta a mitad, junto a la viva. */
      char parent[PATH_MAX], prefix[PATH_MAX];
      const char *slash = strrchr(save, '/');
      const char *base = slash ? slash + 1 : save;
      if (snprintf(parent, sizeof parent, "%s", save)
              < (int)sizeof parent) {
          char *cut = strrchr(parent, '/');
          if (cut == parent) cut[1] = 0;
          else if (cut) *cut = 0;
          else snprintf(parent, sizeof parent, ".");
          if (snprintf(prefix, sizeof prefix, "%s.sync.tmp.", base)
                  < (int)sizeof prefix)
              sweep_stale_temps(parent, prefix, "");
          if (snprintf(prefix, sizeof prefix,
                       "%s.sync-pull.tmp.", base)
                  < (int)sizeof prefix)
              sweep_stale_temps(parent, prefix, "");
      } }
    if (ss_scan(save, &mine)) { { char b[176]; SRED("this device's save %s cannot be read (errno=%d): off", log_safe(save, b, sizeof b), errno); } g_sync_broken = 1; return; }
    read_base(save, base);
    int got = fetch_timed(cloud, theirs, FETCH_MS), both = 0, failed = 0;
    if (got > 0 && ss_read(theirs, NULL, &other)) { { char b[176]; SRED("the cloud's save %s is damaged: playing on with this device's, which replaces it", log_safe(cloud, b, sizeof b)); } got = 0; }
    else if (got > 0 && strcasecmp(other.title, title)) { { char b[176]; SRED("the cloud's save %s is %s's, not %s's: not used", log_safe(cloud, b, sizeof b), other.title, title); } got = -1; }
    if (got < 0) { SLOG("playing on with this device's save; it is sent after the game saves, unless the cloud's has changed meanwhile (then that one is kept)"); failed = 1; }
    /* r239 (06-2): pull cortado a mitad (marcador presente): la
     * viva puede mezclar nube y local, asi que no se decide por
     * fechas ni se empuja; con la nube legible se baja entera otra
     * vez (la mezcla queda en el backup del pull), y si ya casa
     * con la nube el marcador sobra. Sin nube legible se juega con
     * la viva y el marcador espera al proximo mount. */
    int pull_pending = pull_marker_pending(save);
    if (pull_pending && got > 0 && mine.files && !strcmp(mine.hash, other.hash)
        && !pull_marker_clear(save))   /* r242 (06-2): si no se retira, sigue pendiente y se re-baja */
        pull_pending = 0;
    switch (pull_pending ? (got > 0 ? SS_PULL : SS_KEEP)
            : got < 0 ? SS_KEEP : ss_decide(mine.hash, base, got ? other.hash : "", mine.saved, other.saved, &both)) {
    case SS_PULL:
        when(other.saved, t, sizeof t);
        if (pull(save, theirs, &other, kept, sizeof kept)) { SRED("bringing the cloud's save in failed (errno=%d): playing on with this device's", errno); failed = 1; break; }
        if (pull_marker_pending(save)) failed = 1;   /* r242 (06-2): marcador sin retirar, el flush no da por sincronizado */
        write_base(save, other.hash);
        { char b[176]; SLOG("brought in the cloud's save (from %s, saved %s%s)%s%s", other.device, t, both ? ", the newer of two that both changed" : "", *kept ? "; this device's is kept in " : "", log_safe(kept, b, sizeof b)); }
        break;
    case SS_PUSH:
        when(mine.saved, t, sizeof t);
        SLOG("this device's save (saved %s) %s: it goes to the cloud", t, !got ? "is not in the cloud yet" : both ? "is the newer of two that both changed" : "changed since the last sync");
        // r125 (06-6, sospecha): g_want/g_failed written here
        // unlocked while a flush reads them under g_mu.
        pthread_mutex_lock(&g_mu); g_want = 1; pthread_mutex_unlock(&g_mu);
        break;
    case SS_KEEP:
        if (got > 0 && mine.files) { write_base(save, mine.hash); SLOG("in step with the cloud"); }
        else if (!got) SLOG("no save here or in the cloud yet");
        break;
    }
    /* r244 (06-3): idem -- el bundle bajado en
     * sync-tmp sin constancia si no se retiraba. */
    if (rm_tree(tmp)) { char b[176]; SRED("the sync temp %s could not be removed (errno=%d); it stays until the next start sweeps it", log_safe(tmp, b, sizeof b), errno); }
    upper_title(title, g_title, sizeof g_title);   // g_save/g_cloud already hold save/cloud, length-checked above (r107, 06-6)
    pthread_mutex_lock(&g_mu); g_failed = failed; pthread_mutex_unlock(&g_mu); // r125 (06-6)
    /* r232 (06-2): g_cv se inicializa en save_sync_mount,
     * antes de anunciar el mount; aqui un Commit ya podia
     * estar haciendo broadcast sobre ella. */
    pthread_t th;
    if (pthread_create(&th, NULL, sender, NULL)) { SRED("cannot start the sender: saves are not sent this session"); g_sync_broken = 1; return; }
    pthread_detach(th);
    atomic_store(&g_on, 1);
}

void save_sync_mount(const char *save, const char *title) {   // the first mount does it; a second one (the device save) waits for it
    pthread_mutex_lock(&g_mount_mu);
    if (!g_mounted) {
        g_mounted = 1;
        /* r232 (06-2): la cond se (re)inicializaba al final
         * de mount_once, pero save_sync_committed ya hace
         * broadcast sobre ella en cuanto g_mounting es 1:
         * pthread_cond_init concurrente con un broadcast es
         * UB. Inicializar antes de anunciar el mount; antes
         * de eso committed vuelve sin tocarla y g_mounted
         * impide una segunda inicializacion. */
        plat_cond_init_mono(&g_cv); /* r83: deadline monotonic */
        atomic_store(&g_mounting, 1);   // r123 (06-1)
        mount_once(save, title);
        atomic_store(&g_mounting, 0);
    }
    pthread_mutex_unlock(&g_mount_mu);
}

void save_sync_committed(void) {
    // r123 (06-1): a Commit during the mount/pull was dropped
    // (g_on still 0); counted, the sender sends it on starting.
    if (!atomic_load(&g_on) && !atomic_load(&g_mounting)) return;
    pthread_mutex_lock(&g_mu); g_commits++; pthread_cond_broadcast(&g_cv); pthread_mutex_unlock(&g_mu);
}

int save_sync_flush(int timeout_ms) {
    // r124 (06-10): one deadline for mount + send -- r123
    // computed a fresh full timeout for the send wait, so
    // a flush could block twice its timeout at suspension.
    struct timespec ts; deadline(timeout_ms, &ts);
    // r123 (06-1): suspension during the mount/pull answered
    // "sent" while the pull was still in flight. Wait for the
    // mount within the same timeout (polling: mount_once
    // reinitialises g_cv, so no cond wait is safe here).
    if (atomic_load(&g_mounting)) {
        while (atomic_load(&g_mounting)) {
            struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec > ts.tv_sec ||
                (now.tv_sec == ts.tv_sec && now.tv_nsec >= ts.tv_nsec))
                return 0;
            usleep(5000);
        }
    }
    // Sync on but broken is not "sent" (r106, 06-8): flush used to
    // answer ok and the suspension log never said a word.
    if (!atomic_load(&g_on)) return !g_sync_broken;
    pthread_mutex_lock(&g_mu);
    if (g_commits != g_sent || g_failed || g_busy) { g_want = 1; pthread_cond_broadcast(&g_cv); }
    while ((g_want || g_busy || g_commits != g_sent) && plat_cond_timedwait_mono(&g_cv, &g_mu, &ts) != ETIMEDOUT) {} /* r83: idem, el flush no esperaba su timeout */
    int ok = !g_want && !g_busy && g_commits == g_sent && !g_failed;
    pthread_mutex_unlock(&g_mu);
    return ok;
}

int save_sync_after_exit(const char *save, const char *title) {   // save: DM_SAVE, its trailing slashes stripped as h_fs_MountSave strips them (the same <save>.sync and <save>-backups)
    char cloud[PATH_MAX], dd[PATH_MAX];
    if (!save || !*save) return 1;
    if (snprintf(dd, sizeof dd, "%s", save) >= (int)sizeof dd) { SRED("the save path is too long: not sent"); return 0; }   // r107 (06-6)
    size_t L = strlen(dd); while (L > 1 && dd[L - 1] == '/') dd[--L] = 0;
    { int on = cloud_file(title, cloud, sizeof cloud);
      if (on <= 0) return on == 0; }   // r123 (06-10): impossible is not sent
    // r115 (06-1): through the same send lock as the sender --
    // a flush that timed out with a send still running no
    // longer races it over the shared temp. It waits for that
    // send, then sends the final state itself.
    pthread_mutex_lock(&g_send_mu);
    int ok = send_save(dd, title, cloud);
    pthread_mutex_unlock(&g_send_mu);
    return ok;
}

// ---------- the platform's parts: these defaults are plain file copies, which the Mac's iCloud Drive takes (it downloads a file a read asks for) ----------
// r112 (06-5): the weak defaults opened plainly, where the
// Apple fetch already refuses: a FIFO at the cloud name hung
// the open for ever and a planted symlink was read through.
// Regular file, no-follow, as open_regular there.
static int ss_open_regular(const char *path) {
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) return -1;
    struct stat st;
    // r123 (06-4): a failed fstat read as EINVAL, and close
    // could replace either errno before the caller logged it.
    if (fstat(fd, &st)) { int e = errno; close(fd); errno = e; return -1; }
    if (!S_ISREG(st.st_mode)) { close(fd); errno = EINVAL; return -1; }
    return fd;
}
__attribute__((weak)) int front_save_sync_fetch(const char *cloud, const char *local) {
    int in = ss_open_regular(cloud); if (in < 0) return errno == ENOENT ? 0 : -1;
    struct stat st;   // r108 (06-2): no bundle ss_read accepts is bigger; do not copy it whole first
    // r114 (06-5): a failed fstat was read as "not too big"
    // and the copy ran to the cap before failing.
    if (fstat(in, &st)) { int e = errno; close(in); errno = e; return -1; }
    if ((uint64_t)st.st_size > SS_MAX_BUNDLE) { close(in); errno = EFBIG; return -1; }
    // r113 (06-6): the weak default unlinked `local` first (the
    // Apple fetch stopped doing that long ago): a copy that then
    // failed left no local bundle at all, and there was no fsync.
    // Beside it and renamed over it, as ss_pack.
    char part[PATH_MAX + 16];
    if (snprintf(part, sizeof part, "%s.tmp.XXXXXX", local) >= (int)sizeof part) { close(in); errno = ENAMETOOLONG; return -1; }
    int out = mkstemp(part); if (out < 0) { int e = errno; close(in); errno = e; return -1; }
    // r123 (06-4): first failure's errno kept across close/
    // unlink, which used to replace it before the log.
    int r = fchmod(out, 0644) ? -1 : copy_fd_limit(in, out, SS_MAX_BUNDLE);
    int error = r ? errno : 0; close(in);
    if (!r && fsync(out)) { r = -1; error = errno; }
    if (close(out) && !r) { r = -1; error = errno; }
    int renamed = 0;
    if (!r && rename(part, local)) { r = -1; error = errno; } else if (!r) renamed = 1;
    if (!r && fsync_parent(local)) { r = -1; error = errno; }   // r119 (06-2): as the store (r118)
    if (r && !renamed) unlink(part);
    if (r && error) errno = error;
    return r ? -1 : 1;
}

// Written beside the cloud file under a .nosync name (iCloud Drive does not upload those) and renamed over it: iCloud sees one whole new file
__attribute__((weak)) int front_save_sync_store(const char *local, const char *cloud) {
    // r114 (06-3): the predictable pid name was unlinked
    // first, deleting a player's file of that name in the
    // cloud folder, and the copy had no cap, so a local
    // bundle past what ss_read accepts uploaded whole --
    // the Apple store's r113 (06-7) twin. mkstemps beside
    // the destination, as there, and the same cap, judged
    // from the size before writing any of it (06-5).
    char part[PATH_MAX]; if (snprintf(part, sizeof part, "%s.XXXXXX.nosync", cloud) >= (int)sizeof part) { errno = ENAMETOOLONG; return 0; }
    // r117 (06-2): a symlink planted at the cloud name was
    // replaced by the rename itself, so the send "landed" as a
    // plain file beside the link's target and the cloud copy
    // the other device reads never changed -- logged as sent.
    // ss_pack already refuses a symlink at its output (r111,
    // 06-8); the store does the same.
    { struct stat cst; if (!lstat(cloud, &cst) && S_ISLNK(cst.st_mode)) { errno = ELOOP; return 0; } }
    { /* r246 (06-4): el .nosync de un store muerto a
       * mitad, antes de crear el de este. */
      char parent[PATH_MAX], prefix[PATH_MAX];
      const char *slash = strrchr(cloud, '/');
      const char *base = slash ? slash + 1 : cloud;
      if (snprintf(parent, sizeof parent, "%s", cloud)
              < (int)sizeof parent) {
          char *cut = strrchr(parent, '/');
          if (cut == parent) cut[1] = 0;
          else if (cut) *cut = 0;
          else snprintf(parent, sizeof parent, ".");
          if (snprintf(prefix, sizeof prefix, "%s.", base)
                  < (int)sizeof prefix)
              sweep_stale_temps(parent, prefix, ".nosync");
      } }
    int in = ss_open_regular(local); if (in < 0) return 0;   // r112 (06-5)
    struct stat st;
    if (fstat(in, &st)) { int e = errno; close(in); errno = e; return 0; }
    if ((uint64_t)st.st_size > SS_MAX_BUNDLE) { close(in); errno = EFBIG; return 0; }
    int out = mkstemps(part, 7); if (out < 0) { int e = errno; close(in); errno = e; return 0; }
    int r = fchmod(out, 0644) ? -1 : copy_fd_limit(in, out, SS_MAX_BUNDLE);
    int error = r ? errno : 0;   // r123 (06-4): as fetch above
    if (!r && fsync(out)) { r = -1; error = errno; }
    close(in);
    if (close(out) && !r) { r = -1; error = errno; }
    int renamed = 0;
    if (!r && rename(part, cloud)) { r = -1; error = errno; } else if (!r) renamed = 1;
    // r118 (06-2): the file was fsynced, its folder never
    // was -- a power cut could lose the rename after the
    // send was logged as done, as ss_pack (r117, 06-3).
    if (!r) {
        char dir[PATH_MAX];
        if (snprintf(dir, sizeof dir, "%s", cloud) < (int)sizeof dir) {
            char *slash = strrchr(dir, '/');
            if (slash == dir) slash[1] = 0; else if (slash) *slash = 0; else snprintf(dir, sizeof dir, ".");
            if (fsync_dir(dir)) { r = -1; error = errno; } // r124 (06-4)
        } else { r = -1; error = ENAMETOOLONG; }
    }
    if (r && !renamed) unlink(part);
    if (r && error) errno = error;
    return !r;
}

__attribute__((weak)) int dm_fs_clone_committed(const char *dir, const char *to) { return plat_clone_tree(dir, to); }
__attribute__((weak)) void front_save_backup_exclude(const char *dir) { (void)dir; }   /* r208 (06-2) */
