// Cloud saves on iOS: NSFileCoordinator wrapper around the plain file copies
// of Peanuts' save_sync.c weak defaults (peanuts/host/save_sync.h, ABI de 2
// argumentos). Adaptado en la tanda 17 desde el save_sync_apple.m de
// nxnative, cuya ABI de 3 argumentos (ss_cloud_id/ss_fetch_copy/
// ss_store_conditional/SS_STORE_ERR) no existe en el núcleo de Peanuts:
// declarar esos tipos solo habría movido el fallo al enlace, y el símbolo
// front_save_sync_fetch con otra aridad habría pisado el default débil
// leyendo un tercer argumento basura. Se conserva lo de plataforma:
// descargar el item de iCloud listado pero no materializado antes de leer y
// coordinar lectura/escritura con bird/fileproviderd; la copia en sí es la
// misma semántica que los defaults débiles de Peanuts (fetch: 1 copiado,
// 0 no hay, -1 fallo; store: .nosync junto al destino + rename, 1 hecho).
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE  // r126 (06-10): mkstemps/O_NOFOLLOW/usleep declarations, as save_sync.c
#endif
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <ctype.h> // r246 (06-4): isalnum del barrido de temporales
#include <dirent.h> // r246 (06-4): opendir/readdir del barrido
#include <stddef.h> // r126 (06-6): size_t below
#include <stdio.h>
#include <stdlib.h> // r124 (06-6): mkstemps, used by fetch/store below
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h> // r126 (06-6): ssize_t below
#include <unistd.h>
#include "save_sync.h"

// The most a bundle ss_read can accept can weigh (r108, 06-2, SS_MAX_BUNDLE in save_sync.c):
// header, end mark, and per entry its header, a path under PATH_MAX, a guest name up to 1024
// and the 4 GiB contents cap between them. The fetch copies no more than this.
#define SS_MAX_BUNDLE_BYTES (144ull + 8 + 100000ull * (24 + (PATH_MAX - 1) + 1024) + (4ull << 30))
#define MATERIALIZE_S 60   // the longest a fetch waits for a listed iCloud item to download; the host stops waiting sooner at the mount (FETCH_MS in save_sync.c)
/* r249 (01-1): el plazo de materializacion y el tiempo del log
 * iban con NSDate (pared): un salto de hora hacia atras dejaba
 * el fetch sondeando mucho mas de MATERIALIZE_S y uno hacia
 * delante lo rendia al instante como no descargado. Monotonico. */
static double mono_s(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (double)t.tv_sec + (double)t.tv_nsec / 1e9; }

// r120 (06-3): cloud paths and error descriptions went to
// stderr whole -- a folder name with a newline spoofed log
// lines, as CloudSaves' did (r119 06-8). Bounded, controls
// out, into a caller buffer, as there.
static const char *log_safe(const char *text, char *buf, size_t n) {
    if (!text) text = "?";
    size_t i = 0;
    for (; text[i] && i + 1 < n && i < 160; i++)
        buf[i] = ((unsigned char)text[i] < 0x20 || text[i] == 0x7f) ? '?' : text[i];
    /* r227 (06-2): el corte a 160 partia una secuencia UTF-8
     * valida y el log quedaba no UTF-8; gemelo de CloudSaves
     * (r194) y save_sync.c (r225), que aqui faltaba.
     * Retroceder las continuaciones huerfanas del final. */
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
static int copy_fd_limit(int in, int out, unsigned long long limit) {
    // r130 (06-6): the 64 KiB copy buffer lived on the stack of
    // the fetch/sender thread (512 KiB on iOS) under the file
    // coordinator's frames; save_sync.c's twin already mallocs
    // its CHUNK. Heap here too, freed on every exit below.
    char *buf = malloc(65536);
    if (!buf) return -1;
    unsigned long long total = 0;
    for (;;) {
        ssize_t n = read(in, buf, 65536);
        if (n < 0) { if (errno == EINTR) continue; int e = errno; free(buf); errno = e; return -1; }
        if (!n) { free(buf); return 0; }
        if ((unsigned long long)n > limit - total) { free(buf); errno = EFBIG; return -1; }   /* r108 (06-2): pasado el tope no se sigue escribiendo */
        total += (unsigned long long)n;
        for (ssize_t done = 0; done < n;) {
            ssize_t w = write(out, buf + done, (size_t)(n - done));
            if (w < 0) { if (errno == EINTR) continue; int e = errno; free(buf); errno = e; return -1; }
            if (!w) { free(buf); return -1; }   /* write 0: el bucle no avanzaba nunca */
            done += w;
        }
    }
}
// r123 (06-2): copy_fd (unbounded twin) was dead -- only the
// limited copy is used; a static unused-function warning in
// every build, and an unbounded copy waiting to be called.

// Plain copy, same answers as Peanuts' weak default. Beside the
// destination under a .nosync temp and renamed over it, as store:
// opening local O_TRUNC first destroyed the previous save when the
// copy then failed (and unlink(local) finished the job).
static int open_regular(const char *path) {   /* un FIFO colgaba el open/read para siempre */
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);   /* r109 (06-9): fetch followed a planted cloud symlink outside the chosen folder, while store replaced the link itself */
    if (fd < 0) return -1;
    struct stat st;
    // r123 (06-3): as ss_open_regular -- fstat's errno kept.
    if (fstat(fd, &st)) { int e = errno; close(fd); errno = e; return -1; }
    if (!S_ISREG(st.st_mode)) { close(fd); errno = EINVAL; return -1; }
    return fd;
}
// r119 (06-2): fsync the destination folder after the
// rename, as store_copy (r118) -- the fetch rename alone
// could be lost to a power cut after being read as landed.
static int fsync_parent(const char *path) {
    // r164 (06-10): snprintf copiaba la ruta entera y
    // strrchr la re-recorría para la carpeta padre;
    // barra en el original y copia solo del prefijo,
    // mismo juicio de PATH_MAX y misma carpeta.
    char dir[PATH_MAX];
    size_t path_len = strlen(path);
    if (path_len >= sizeof dir) return -1;
    const char *slash = strrchr(path, '/');
    if (!slash) memcpy(dir, ".", 2);
    else if (slash == path) memcpy(dir, "/", 2);
    else { memcpy(dir, path, (size_t)(slash - path)); dir[slash - path] = 0; }
    int dfd = open(dir, O_RDONLY);
    if (dfd < 0) return -1;
    int r = fsync(dfd) ? -1 : 0;
    int error = r ? errno : 0;   // r123 (06-3)
    if (close(dfd) && !r) { r = -1; error = errno; }
    if (r && error) errno = error;
    return r;
}
static int fetch_copy(const char *cloud, const char *local) {
    int in = open_regular(cloud); if (in < 0) return errno == ENOENT ? 0 : -1;
    struct stat st;   /* r108 (06-2): ningun paquete que ss_read acepte pesa mas; no copiarlo entero antes de juzgarlo */
    /* r114 (06-5): a failed fstat read as "not too big" and
     * the copy ran to the cap before failing. */
    if (fstat(in, &st)) { int e = errno; close(in); errno = e; return -1; }
    if ((unsigned long long)st.st_size > SS_MAX_BUNDLE_BYTES) { close(in); errno = EFBIG; return -1; }
    char part[PATH_MAX];
    if (snprintf(part, sizeof part, "%s.XXXXXX.nosync", local) >= (int)sizeof part) { close(in); errno = ENAMETOOLONG; return -1; }
    int out = mkstemps(part, 7); if (out < 0) { int e = errno; close(in); errno = e; return -1; }
    /* r109 (06-9): mkstemps makes 0600; the renamed bundle changed
     * permissions every store/fetch. r110 (06-10): checked now --
     * a failed fchmod left the renamed bundle 0600 anyway. */
    // r123 (06-3): first failure's errno kept across close/unlink.
    int r = fchmod(out, 0644) ? -1 : copy_fd_limit(in, out, SS_MAX_BUNDLE_BYTES);
    int error = r ? errno : 0; close(in);
    if (!r && fsync(out)) { r = -1; error = errno; }
    if (close(out) && !r) { r = -1; error = errno; }
    int renamed = 0;
    if (!r && rename(part, local)) { r = -1; error = errno; } else if (!r) renamed = 1;
    if (!r && fsync_parent(local)) { r = -1; error = errno; }   // r119 (06-2)
    if (r && !renamed) unlink(part);
    if (r && error) errno = error;
    return r ? -1 : 1;
}

/* r246 (06-4): morir a mitad del store dejaba su
 * .nosync parcial en la carpeta de la nube para siempre
 * (sin subir, ocupando en el dispositivo hasta el tope
 * del bundle); nadie barría el patrón. Antes de crear
 * el de este store se barren los de sesiones muertas:
 * patrón exacto <nombre>.XXXXXX.nosync, archivo
 * regular, sin seguir enlaces. El envío va de uno en
 * uno y el .nosync de otro dispositivo no se sube. */
static void sweep_stale_nosync(const char *cloud) {
    char dir[PATH_MAX], prefix[PATH_MAX];
    const char *slash = strrchr(cloud, '/');
    const char *base = slash ? slash + 1 : cloud;
    if (snprintf(dir, sizeof dir, "%s", cloud) >= (int)sizeof dir
        || snprintf(prefix, sizeof prefix, "%s.", base)
               >= (int)sizeof prefix) return;
    char *cut = strrchr(dir, '/');
    if (cut == dir) cut[1] = 0;
    else if (cut) *cut = 0;
    else snprintf(dir, sizeof dir, ".");
    DIR *d = opendir(dir);
    if (!d) return;
    size_t plen = strlen(prefix);
    char **stale = NULL;
    size_t count = 0, cap = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        const char *name = e->d_name;
        if (strlen(name) != plen + 6 + 7
            || memcmp(name, prefix, plen)
            || memcmp(name + plen + 6, ".nosync", 7)) continue;
        int pattern = 1;
        for (size_t i = 0; i < 6; i++) {
            if (!isalnum((unsigned char)name[plen + i])) {
                pattern = 0;
                break;
            }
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
            fprintf(stderr,
                    "[dm] [RED] save sync: cannot remove the stale sync temp %s (errno=%d)\n",
                    log_safe(path, b, sizeof b), errno);
        }
        free(stale[i]);
    }
    free(stale);
}

// Written beside the cloud file under a .nosync name (iCloud Drive does not upload those) and renamed over it: iCloud sees one whole new file.
// mkstemps, not a predictable pid name with O_TRUNC: a planted symlink
// at that name redirected the write outside the cloud folder.
static int store_copy(const char *local, const char *cloud) {
    // r118 (06-1): a symlink planted at the cloud name was
    // replaced by the rename itself, so the send "landed"
    // beside the link's target and the copy the other
    // device reads never changed -- the weak default was
    // fixed in r117 (06-2), this Apple store was not.
    { struct stat cst; if (!lstat(cloud, &cst) && S_ISLNK(cst.st_mode)) { errno = ELOOP; return 0; } }
    sweep_stale_nosync(cloud); // r246 (06-4)
    char part[PATH_MAX];
    if (snprintf(part, sizeof part, "%s.XXXXXX.nosync", cloud) >= (int)sizeof part) { errno = ENAMETOOLONG; return 0; }
    int in = open_regular(local); if (in < 0) return 0;
    /* r114 (06-5): judge the size before writing, as the
     * fetch does: past the cap, the store wrote a whole
     * cap's worth into the cloud folder before failing. */
    struct stat st;
    if (fstat(in, &st)) { int e = errno; close(in); errno = e; return 0; }
    if ((unsigned long long)st.st_size > SS_MAX_BUNDLE_BYTES) { close(in); errno = EFBIG; return 0; }
    int out = mkstemps(part, 7); if (out < 0) { int e = errno; close(in); errno = e; return 0; }
    // r113 (06-7): the store copied without the fetch's cap: a
    // local bundle past what ss_read can accept (planted, or grown
    // by a bug) uploaded whole and filled the cloud folder, to be
    // read back as damaged. Same cap, and the path-too-long answer
    // now carries its errno instead of a stale one.
    int r = fchmod(out, 0644) ? -1 : copy_fd_limit(in, out, SS_MAX_BUNDLE_BYTES);   /* r109 (06-9), r110 (06-10): idem, checked */
    int error = r ? errno : 0;   // r123 (06-3): as fetch above
    if (!r && fsync(out)) { r = -1; error = errno; }
    close(in);
    if (close(out) && !r) { r = -1; error = errno; }
    int renamed = 0;
    if (!r && rename(part, cloud)) { r = -1; error = errno; } else if (!r) renamed = 1;
    // r118 (06-2): fsync the folder too, as ss_pack.
    // r124 (06-4): the inline copy dropped a failing
    // close after a good fsync; fsync_parent (above)
    // already judges both and keeps the first errno.
    if (!r && fsync_parent(cloud)) { r = -1; error = errno; }
    if (r && !renamed) unlink(part);
    if (r && error) errno = error;
    return !r;
}

int front_save_sync_fetch(const char *cloud, const char *local) {
    if (!cloud || !*cloud || !local || !*local) return -1;
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager new];
        /* r96: una ruta no-UTF8 daba @(cloud)=nil y fileURLWithPath:nil
         * lanzaba NSInvalidArgumentException: el host moría en vez de
         * responder -1 como el default débil. */
        NSString *cloud_s = @(cloud);
        if (!cloud_s) { errno = EINVAL; return -1; }
        NSURL *src = [NSURL fileURLWithPath:cloud_s];
        // Not there, not even as the placeholder iCloud lists for a file it has not downloaded (.<name>.icloud): no save in the cloud yet
        NSString *placeholder = [src.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@".%@.icloud", src.lastPathComponent]].path;
        // r125 (06-9, sospecha): a nil placeholder (a path with
        // no last component) reached lstat(NULL) below.
        if (!placeholder) { errno = EINVAL; return -1; }
        struct stat st;
        // A broken symlink at the cloud name is no save yet
        // (r110, 06-8): lstat saw it, fetch_copy's no-follow
        // open answered ELOOP and the sync read the cloud as
        // unreadable for ever, while the weak default reads
        // ENOENT there and store replaces the link itself.
        // A link to something that exists still refuses.
        if (!lstat(cloud, &st) && S_ISLNK(st.st_mode)
            && stat(cloud, &st) && errno == ENOENT) return 0;
        int placeholder_seen = 0;
        if (lstat(cloud, &st) != 0) {
            if (errno != ENOENT) return -1;
            if (lstat(placeholder.fileSystemRepresentation, &st) != 0) return errno == ENOENT ? 0 : -1;
            placeholder_seen = 1;   // r111 (06-2): the cloud lists a save here
            // Listed but not on this device: asked for, and waited for until the file is here or iCloud says the download failed (offline, say), so a fetch with no
            // network ends at once instead of at the caller's time limit.
            double start = mono_s();   /* r249 (01-1) */
            NSError *ask = nil;
            BOOL asked = [fm startDownloadingUbiquitousItemAtURL:src error:&ask];   // refused: no wait here, the coordinated read is left to download it, as before
            if (!asked) { char b[176]; fprintf(stderr, "[dm] save sync: iCloud did not take the download request (%s); reading the cloud's save as it is\n", log_safe((ask.localizedDescription.UTF8String ? ask.localizedDescription.UTF8String : "no reason given") /* r127 (06-9): no GNU ?: */, b, sizeof b)); }
            double deadline = mono_s() + MATERIALIZE_S;   /* r249 (01-1) */
            while (asked && lstat(cloud, &st) != 0) {
                if (errno != ENOENT) return -1;
                /* r129 (06-8): up to MATERIALIZE_S of polls, each
                 * autoreleasing its resource values into the one
                 * pool around the whole fetch -- nothing drained
                 * until the fetch returned. One pool per poll. */
                int poll_failed = 0;
                @autoreleasepool {
                    id failed_value = nil; /* r209 (06-2): getResourceValue: pide id*, no NSError** (puntero incompatible) */
                    [src removeAllCachedResourceValues];
                    [src getResourceValue:&failed_value forKey:NSURLUbiquitousItemDownloadingErrorKey error:nil];
                    NSError *failed = failed_value;
                    if (failed || mono_s() >= deadline) {   /* r249 (01-1) */
                        { char b[176]; fprintf(stderr, "[dm] save sync: the cloud's save did not download in %.0f s%s%s\n", mono_s() - start,
                                failed ? ": " : "", failed ? log_safe((failed.localizedDescription.UTF8String ? failed.localizedDescription.UTF8String : "no reason given") /* r127 (06-9): no GNU ?: */, b, sizeof b) : ""); }
                        poll_failed = 1;
                    }
                }
                if (poll_failed) return -1;
                usleep(150 * 1000);
            }
            if (asked) fprintf(stderr, "[dm] save sync: the cloud's save downloaded in %.1f s\n", mono_s() - start);   /* r249 (01-1) */
        }
        __block int r = -1;
        __block int saved_errno = 0;
        NSError *error = nil;
        [[[NSFileCoordinator alloc] initWithFilePresenter:nil] coordinateReadingItemAtURL:src options:0 error:&error byAccessor:^(NSURL *u) {
            r = fetch_copy(u.fileSystemRepresentation, local);
            if (r < 0) saved_errno = errno;
        }];
        if (error) {
            { char b1[176], b2[176]; fprintf(stderr, "[dm] [RED] save sync: reading %s from the cloud failed: %s\n", log_safe(cloud, b1, sizeof b1), log_safe((error.localizedDescription.UTF8String ? error.localizedDescription.UTF8String : "no reason given") /* r127 (06-9): no GNU ?: */, b2, sizeof b2)); }
            errno = EIO;
            return -1;
        }
        if (r < 0 && saved_errno) errno = saved_errno;
        // Listed in the cloud but still not here (r111, 06-2):
        // the download was refused or never landed and the
        // coordinated read found nothing, which read as "no save
        // in the cloud" -- and the next send replaced the cloud's
        // save with this device's, unbacked. Unreadable, not absent.
        if (r == 0 && placeholder_seen) { errno = EIO; return -1; }
        return r;
    }
}

int front_save_sync_store(const char *local, const char *cloud) {
    if (!local || !*local || !cloud || !*cloud) return 0;
    @autoreleasepool {
        NSString *cloud_s = @(cloud);   /* r96: idem, no-UTF8 = excepción */
        if (!cloud_s) { errno = EINVAL; return 0; }
        NSURL *dst = [NSURL fileURLWithPath:cloud_s];
        __block int r = 0;
        __block int saved_errno = 0;
        NSError *error = nil;
        [[[NSFileCoordinator alloc] initWithFilePresenter:nil] coordinateWritingItemAtURL:dst options:NSFileCoordinatorWritingForReplacing error:&error byAccessor:^(NSURL *u) {
            r = store_copy(local, u.fileSystemRepresentation);
            if (!r) saved_errno = errno;
        }];
        if (error) {
            { char b1[176], b2[176]; fprintf(stderr, "[dm] [RED] save sync: writing %s to the cloud failed: %s\n", log_safe(cloud, b1, sizeof b1), log_safe((error.localizedDescription.UTF8String ? error.localizedDescription.UTF8String : "no reason given") /* r127 (06-9): no GNU ?: */, b2, sizeof b2)); }
            errno = EIO;
            return 0;
        }
        if (!r && saved_errno) errno = saved_errno;
        return r;
    }
}

void front_save_backup_exclude(const char *dir) {
    if (!dir || !*dir) return;
#if !TARGET_OS_OSX
    @autoreleasepool {
        NSString *dir_s = @(dir);   /* r96: idem, no-UTF8 = excepción */
        if (!dir_s) return;
        NSURL *u = [NSURL fileURLWithPath:dir_s isDirectory:YES];
        NSError *e = nil;
        if (![u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:&e])
            { char b1[176], b2[176]; fprintf(stderr, "[dm] save backup: %s could not be excluded from device backup: %s\n",
                    log_safe(dir, b1, sizeof b1), log_safe((e.localizedDescription.UTF8String ? e.localizedDescription.UTF8String : "no reason given") /* r127 (06-9): no GNU ?: */, b2, sizeof b2)); }
    }
#else
    (void)dir;
#endif
}
