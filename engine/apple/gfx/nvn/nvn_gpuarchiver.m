#import <Foundation/Foundation.h>   /* r130 (02-8): NSString/NSArray propios, no de rebote por nvn_gpuarchiver.h reunida */
#import "nvn_gpuarchiver.h"

#include <TargetConditionals.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <os/lock.h>   /* r160 (02-9) */
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

// gpuarchiver-* folders are Metal's private compiler state: one per pipeline data set serializer, so one per flush period (ep_new), up to about 127 MB each, never removed by
// Metal. Metal puts them in <user cache folder>/<main bundle ID>/com.apple.gpuarchiver, or <user cache folder>/com.apple.gpuarchiver for a process without a bundle ID
// (getCacheMainFolder in Metal; its exported MTLGetGPUArchiverCachePath returns the folder). A host without a bundle (dmhost from a build) shares that folder with every other
// such program: a directory appearing there during our capture or flush may belong to another compiler, so it removes none (scripts/clean_metal_cache.py does, from outside). A
// host with a bundle ID (the Mac app, the iOS app) has a folder of its own, shared only with other copies of the same game's app. Every such host holds a shared lock on
// gpuarchiver.lock beside the folder for its whole run, from before its first serializer; at start it tries an exclusive one first, and with it no other copy is running, so the
// folders there are earlier runs' and it removes them. Never infer ownership from a live directory delta or remove compiler state at flush or exit: serialization success does not
// end a folder's lifetime (docs/reference/shaders.md, "Metal's build folders left by pipeline archive flushes")
NSString *nvn_gpuarchiver_app_dir(void) {
    /* r162 (02-10): bundleIdentifier se pedia antes de mirar la
     * cache en cada llamada; con dir ya puesto no hace falta, y
     * sin bundle sigue devolviendo nil sin cachear. */
    static NSString *dir; static os_unfair_lock dir_mu = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&dir_mu);
    if (dir.length) { NSString *snap0 = dir; os_unfair_lock_unlock(&dir_mu); return snap0; }
    os_unfair_lock_unlock(&dir_mu);
    NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
    if (!bundle.length) return nil;
    /* r160 (02-9): con base nil, dir quedaba nil y dispatch_once
     * lo cacheaba para todo el proceso: la limpieza no volvia a
     * intentarlo. Solo se cachea una ruta valida. */
    os_unfair_lock_lock(&dir_mu);
    if (!dir.length) {
        /* r162 (02-10): dlsym se repetia en cada reintento con dir
         * nil; el simbolo no aparece en runtime, se resuelve una
         * vez (la llamada si se reintenta si devuelve nil). */
        static NSString *(*metal)(void); static int metal_tried;
        if (!metal_tried) { metal_tried = 1; metal = (NSString *(*)(void))dlsym(RTLD_DEFAULT, "MTLGetGPUArchiverCachePath"); }
        NSString *d = metal ? metal() : nil;
        if (![d isKindOfClass:NSString.class] || !d.length) {   // a system without it: the same rule. confstr gives nothing in an iOS simulator app, where Metal takes Library/Caches
            char b[PATH_MAX]; size_t cn = confstr(_CS_DARWIN_USER_CACHE_DIR, b, sizeof b);   /* r99: >sizeof b = truncado, no una ruta */
            NSString *base = cn > 1 && cn <= sizeof b ? @(b) : NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            d = [[base stringByAppendingPathComponent:bundle] stringByAppendingPathComponent:@"com.apple.gpuarchiver"];
        }
        if (d.length) dir = d.stringByStandardizingPath;
    }
    NSString *snap = dir;
    os_unfair_lock_unlock(&dir_mu);
    return snap;
}
// Each snapshotted gpuarchiver-* directory carries its (dev, ino) identity so background removal never deletes a file, symlink, or replacement directory with the same name.
@interface NVNGPUArchiverFolder : NSObject { @public NSString *name; dev_t dev; ino_t ino; } @end
@implementation NVNGPUArchiverFolder @end
static NSArray<NVNGPUArchiverFolder *> *ga_list(NSString *dir) {
    if (!dir) return @[];
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) return @[];
    DIR *dp = fdopendir(dfd);
    if (!dp) { close(dfd); return @[]; }
    int rfd = dirfd(dp);
    NSMutableArray<NVNGPUArchiverFolder *> *out = [NSMutableArray array];
    struct dirent *de;
    /* r146 (02-8): millones de carpetas gpuarchiver-* plantadas se
     * listaban enteras en memoria al arrancar; tope amplio y el
     * resto queda para el siguiente arranque, sin borrar nada no
     * listado (r145 acoto las pasadas de ga_rmtree_fd, no esto). */
    /* r150 (02-6): el tope era de carpetas listadas, no de entradas
     * escaneadas: millones de entradas ajenas plantadas se barrían
     * enteras al arrancar. Tope de escaneo amplio; el resto, como
     * con el tope de 1024, queda para el siguiente arranque. */
    /* r164 (02-3): out.count (mensaje) por entrada escaneada y
     * NSFileManager.defaultManager por carpeta listada. */
    NSFileManager *fm = NSFileManager.defaultManager;
    for (unsigned scanned = 0, listed = 0; listed < 1024 && scanned < 65536 && (de = readdir(dp)); scanned++) {
        /* r163 (02-7): strncmp de 12 sin mirar d_namlen y fstatat
         * tambien para entradas que d_type ya dice que no son
         * directorio (plantadas ajenas al arrancar). */
        if (de->d_namlen < 12 || strncmp(de->d_name, "gpuarchiver-", 12)) continue;
        if (de->d_type != DT_UNKNOWN && de->d_type != DT_DIR) continue;
        struct stat st;
        if (fstatat(rfd, de->d_name, &st, AT_SYMLINK_NOFOLLOW) || !S_ISDIR(st.st_mode)) continue;   // skip files and symlinks; Metal's state is a directory
        NSString *name = [fm stringWithFileSystemRepresentation:de->d_name length:de->d_namlen];   /* r162 (02-10); r164 (02-3) */
        if (!name) continue;
        NVNGPUArchiverFolder *g = [NVNGPUArchiverFolder new]; g->name = name; g->dev = st.st_dev; g->ino = st.st_ino;
        [out addObject:g]; listed++;   /* r164 (02-3) */
    }
    closedir(dp);
    return out;
}
/* r127 (03-10): borrar por nombre tras el fstatat dejaba una ventana: si
 * el nombre se sustituia entre ambos, se borraba el reemplazo, no lo
 * inspeccionado (los directorios ya revalidaban; los archivos no).
 * Renombrar a un nombre unico del proceso y verificar la identidad ya
 * renombrado antes de unlink, como el nivel superior; si no es el
 * inspeccionado se deja donde esta, sin borrarlo ni devolverlo pisando
 * un nombre que ya puede ser de otro. 1 = borrado, 0 = ya no estaba,
 * -1 = no se borro lo inspeccionado. */
static int ga_unlink_ident(int dfd, const char *name, const struct stat *want, int flags) {
    char trash[160]; struct stat tst;
    snprintf(trash, sizeof trash, ".gpuarchiver-remove-%d-%llu-%08x", (int)getpid(),
             (unsigned long long)want->st_ino, arc4random());
    if (!fstatat(dfd, trash, &tst, AT_SYMLINK_NOFOLLOW)) return -1;   // destino ocupado: no pisarlo
    if (renameat(dfd, name, dfd, trash)) return errno == ENOENT ? 0 : -1;
    if (fstatat(dfd, trash, &tst, AT_SYMLINK_NOFOLLOW) || tst.st_dev != want->st_dev || tst.st_ino != want->st_ino ||
        (tst.st_mode & S_IFMT) != (want->st_mode & S_IFMT)) return -1;
    if (!unlinkat(dfd, trash, flags)) return 1;
    return errno == ENOENT ? 0 : -1;
}
// Recursively empty an already-opened directory fd without following symlinks; always consumes fd. Returns 1 when every entry was removed (or already gone).
static int ga_rmtree_fd(int fd, int depth) {
    if (depth > 64) { close(fd); return 0; }
    DIR *dp = fdopendir(fd);
    if (!dp) { close(fd); return 0; }
    int dfd = dirfd(dp), ok = 1;
    if (dfd < 0) { closedir(dp); return 0; }
    /* r145 (02-10): entradas plantadas sin parar mientras se borra
     * hacian el bucle de pasadas infinito al arrancar; unas pocas
     * pasadas bastan para lo que readdir salta al borrar. */
    for (int pass = 0; pass < 128; pass++) {
        int saw = 0, unlinked = 0;
        struct dirent *de;
        while ((de = readdir(dp))) {
            /* r163 (02-7): dos strcmp y un strncmp de 20 por entrada
             * y pasada; d_namlen ya dice el largo. */
            if (de->d_namlen <= 2 && de->d_name[0] == '.' && (de->d_namlen == 1 || de->d_name[1] == '.')) continue;
            /* r127 (03-10): nuestro nombre temporal: un reemplazo dejado
             * ahi por identidad distinta no se reinspecciona ni se borra
             * en la siguiente pasada del bucle. */
            if (de->d_namlen >= 20 && !strncmp(de->d_name, ".gpuarchiver-remove-", 20)) continue;
            saw = 1;
            struct stat st;
            if (fstatat(dfd, de->d_name, &st, AT_SYMLINK_NOFOLLOW)) {
                if (errno != ENOENT) ok = 0;
                continue;
            }
            if (S_ISDIR(st.st_mode)) {
                int sub = openat(dfd, de->d_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
                if (sub < 0) {
                    if (errno != ENOENT) ok = 0;
                    continue;
                }
                /* r125 (03-10): el nivel superior comprobaba (dev, ino)
                 * y la recursion no: sustituir el nombre entre el
                 * fstatat y el openat hacia vaciar el directorio
                 * reemplazo, y el unlinkat final podia borrar otro
                 * directorio vacio puesto con ese nombre. */
                struct stat sst;
                if (fstat(sub, &sst) || sst.st_dev != st.st_dev || sst.st_ino != st.st_ino) {
                    close(sub);
                    ok = 0;
                    continue;
                }
                if (!ga_rmtree_fd(sub, depth + 1)) ok = 0;
                /* r127 (03-10): identidad verificada ya renombrado */
                int ur = ga_unlink_ident(dfd, de->d_name, &st, AT_REMOVEDIR);
                if (ur > 0) unlinked = 1;
                else if (ur < 0) ok = 0;
            } else {
                int ur = ga_unlink_ident(dfd, de->d_name, &st, 0);   /* r127 (03-10) */
                if (ur > 0) unlinked = 1;
                else if (ur < 0) ok = 0;
            }
        }
        if (!saw || !unlinked) break;
        if (pass == 127) ok = 0;
        rewinddir(dp);
    }
    closedir(dp);
    return ok;
}
int nvn_gpuarchiver_remove(NSString *dir, NSArray<NVNGPUArchiverFolder *> *old) {
    if (!dir || !old.count) return 0;
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) return 0;
    int removed = 0;
    for (NVNGPUArchiverFolder *g in old) {
        const char *name = g->name.fileSystemRepresentation;
        /* r163 (02-7): strchr escaneaba el nombre entero tras el
         * prefijo; el nombre listado no lleva '/' si tras el
         * prefijo no hay ninguno, y eso se mira en el resto. */
        if (!name || strncmp(name, "gpuarchiver-", 12) || strchr(name + 12, '/')) continue;
        int cfd = openat(dfd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (cfd < 0) continue;   // gone, or replaced by a file or symlink
        struct stat st;
        if (fstat(cfd, &st) || !S_ISDIR(st.st_mode) || st.st_dev != g->dev || st.st_ino != g->ino) {
            close(cfd);   // replaced by a different directory with the same name
            continue;
        }
        if (!ga_rmtree_fd(cfd, 0)) continue;   // consumes cfd
        // Recheck (dev, ino) before removing the directory entry itself; AT_REMOVEDIR also refuses non-empty dirs, files, and symlinks.
        if (fstatat(dfd, name, &st, AT_SYMLINK_NOFOLLOW) || !S_ISDIR(st.st_mode) || st.st_dev != g->dev || st.st_ino != g->ino) continue;
        /* r123 (03-3): entre el recheck y el unlinkat otra copia
         * podia sustituir el nombre por un directorio vacio nuevo y
         * se borraba ese. Renombrar a un nombre unico del proceso y
         * verificar la identidad ya renombrada: si no es la nuestra,
         * se deja donde esta (no se borra ni se devuelve pisando un
         * nombre que ya puede ser de otro). */
        /* r183 (02-10): ese renombrado+verificacion+unlink ya lo hace
         * ga_unlink_ident (r127 (03-10), con el mismo nombre temporal
         * aleatorio de r125 (03-10) y la misma comprobacion de tipo);
         * la copia de aqui era la segunda implementacion a mantener. */
        if (ga_unlink_ident(dfd, name, &st, AT_REMOVEDIR) > 0) removed++;
    }
    close(dfd);
    return removed;
}
// The lock beside dir, held shared from here on through *fd (left open for the run: the lock ends with the process, a forked child sharing it). → the folders of earlier runs
// to remove, when no other copy holds the lock; nil otherwise. Listed under the exclusive lock, before this process makes a serializer: a copy starting meanwhile waits for the
// listing at its shared lock, so no folder of a running copy is ever among them. A copy that cannot take the lock at all removes nothing and goes on unprotected
NSArray<NVNGPUArchiverFolder *> *nvn_gpuarchiver_claim(NSString *dir, int *fd) {
    if (!fd) return nil;
    *fd = -1;
    /* r218 (02-4): claim es de arranque, una vez por proceso.
     * Sin guarda, una segunda llamada en iOS listaba también la
     * carpeta gpuarchiver-* que este proceso ya creó con su
     * primer serializer y el llamante la borraba como de una
     * ejecución anterior; en Mac abría otro fd y pisaba *fd,
     * fugando el primero. Solo se marca al reclamar bien: un
     * fallo (sin dir, sin lock) se puede reintentar. */
    static os_unfair_lock claim_mu = OS_UNFAIR_LOCK_INIT;
    static int claimed;
    os_unfair_lock_lock(&claim_mu);
    if (claimed) { os_unfair_lock_unlock(&claim_mu); return nil; }
    if (!dir || ![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
        os_unfair_lock_unlock(&claim_mu);
        return nil;
    }
#if TARGET_OS_IPHONE
    // iOS runs one process per app container and terminates a suspended app holding a file lock (RunningBoard 0xdead10cc):
    // snapshot earlier runs' folders before the first serializer without opening or holding gpuarchiver.lock.
    NSArray<NVNGPUArchiverFolder *> *old = ga_list(dir);
    claimed = 1;
    os_unfair_lock_unlock(&claim_mu);
    return old;
#else
    /* r144 (03-10): un symlink plantado como gpuarchiver.lock se seguia y
     * el flock caia sobre otro archivo; O_NOFOLLOW: si no es el archivo
     * regular de siempre, no se reclama nada y se sigue sin proteccion. */
    int f = open([dir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"gpuarchiver.lock"].fileSystemRepresentation, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (f < 0) { os_unfair_lock_unlock(&claim_mu); return nil; }
    NSArray<NVNGPUArchiverFolder *> *old = flock(f, LOCK_EX | LOCK_NB) ? nil : ga_list(dir);
    int r; while ((r = flock(f, LOCK_SH)) && errno == EINTR) {}   // from the exclusive lock, or after a starting copy's listing
    if (r) { close(f); os_unfair_lock_unlock(&claim_mu); return nil; }
    claimed = 1;
    *fd = f;
    os_unfair_lock_unlock(&claim_mu);
    return old;
#endif
}
