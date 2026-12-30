// See CloudSaves.h.

#import <Foundation/Foundation.h> // r126 (06-8): NSString/NSURL/NSUserDefaults below, not via CloudSaves.h
#import "CloudSaves.h"
#include <errno.h>
#include <stddef.h> // r126 (06-5): size_t in log_safe below
#include <os/lock.h>
// r124 (06-5): fprintf/getenv/setenv/unsetenv below had
// no declaration of their own -- they rode on whatever
// CloudSaves.h/Foundation happened to pull in.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>   /* r140 (01-4): strlen/strncmp del recorte */

static NSString *const kCloudSaves = @"cloudSavesBookmark";

// Keep the exact URL whose scope was opened. The host writes there after every save, so keep
// access until the launcher changes the folder or the process exits.
static NSURL *opened = nil;

// r107 (06-9): opened is shared by the screen refresh (main thread), the picker (store/clear) and the
// launch env, and was read, closed and reassigned with no lock: two overlapping calls could close the
// same scope twice, leak the new one unclosed, or hand back a path whose scope another thread had just
// closed, and the engine's writes then failed under a folder shown as chosen. The four entry points
// serialize on this lock; the *_locked bodies are the old functions, called only with it held.
static os_unfair_lock cloud_lock = OS_UNFAIR_LOCK_INIT;


// r119 (06-8): picked-folder paths and error descriptions
// went to stderr whole -- a folder name with a newline
// spoofed log lines, as DM_SAVE_SYNC did (r118 06-6).
// Bounded, controls out, into a caller buffer.
static const char *log_safe(const char *text, char *buf, size_t n) {
    if (!text) text = "?";
    size_t i = 0;
    for (; i + 1 < n && i < 160; i++) {   /* r168 (01-1): text[i] en la condicion y tres veces en el cuerpo, por caracter */
        char c = text[i]; if (!c) break;
        buf[i] = ((unsigned char)c < 0x20 || c == 0x7f) ? '?' : c;
    }
    /* r194 (01-7): el corte a 160 partia una secuencia UTF-8
     * valida (carpeta con acentos en el borde) y el log quedaba
     * no UTF-8, como env_log/nombre_log ya evitan. Retroceder
     * las continuaciones huerfanas del final. */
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

static void close_scope(void) {
    [opened stopAccessingSecurityScopedResource];
    opened = nil;
}

static NSData *fresh_bookmark(NSURL *url) {
    // The picker grants a security scope that lasts while it is held: the bookmark is written with
    // the scope on. One written without it reads back on this run and resolves to nothing from the
    // next launch on.
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *bookmark = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
    return bookmark;
}

// r99: a bookmark that now resolves to a file (the picked folder replaced by one, or a stale
// bookmark to a file) was handed to the host as the sync folder: every save then failed under
// <file>/<title ID>/ and the launcher never asked for a new pick, stale staying NO.
static BOOL is_folder(NSURL *url) {
    if (!url.isFileURL) return NO;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    id dir_value = nil; /* r209 (06-2): getResourceValue: pide id*, no NSNumber** (puntero incompatible) */
    BOOL ok = [url getResourceValue:&dir_value forKey:NSURLIsDirectoryKey error:nil] && [dir_value boolValue];
    if (scoped) [url stopAccessingSecurityScopedResource];
    return ok;
}

// r104 (06-2): the picker can reach the app's own visible folder
// (Archivos > Peanuts, saves/, the live save, importadas/). Taken as the
// cloud folder, the engine writes <picked>/<title ID>/save.dmsync inside
// the save itself and the next send packs it into itself, growing every
// save. The visible root or anything under it is refused, links resolved
// before comparing and case/Unicode form folded as APFS folds them; a
// cloud folder proper (iCloud Drive or another outside folder) is taken
// as before. The launcher refuses it too, with its own notice; this is
// the second lock, and it also catches a pick stored before the refusal.
static NSString *folded_path(NSURL *url) {
    NSString *path = url.URLByResolvingSymlinksInPath.standardizedURL.path;
    // Case only, as APFS and the app's own fold (r105,
    // 06-6): diacritic folding also refused a sibling
    // folder APFS keeps distinct (Documents/Péanuts).
    return [path stringByFoldingWithOptions:NSCaseInsensitiveSearch
                                     locale:nil].precomposedStringWithCanonicalMapping;
}

static BOOL is_own_folder(NSURL *url) {
    if (!url.isFileURL) return NO;
    /* r160 (01-8): Documents y la raiz plegada se reconstruian
     * en cada llamada; la raiz no cambia en el proceso. Sin
     * Documents sigue fallando cerrado y se reintenta. */
    static NSString *root, *root_slash;   /* r161 (01-7): root + "/" se reconstruia en cada llamada */
    static os_unfair_lock root_mu = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&root_mu);
    if (!root.length) {
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (documents.length) {
            NSURL *visible = [NSURL fileURLWithPath:[documents stringByAppendingPathComponent:@"Peanuts"] isDirectory:YES];
            root = folded_path(visible);
            root_slash = [root stringByAppendingString:@"/"];
        }
    }
    NSString *root_snap = root, *root_slash_snap = root_slash;
    os_unfair_lock_unlock(&root_mu);
    // r125 (06-8, sospecha): no Documents to compare against
    // read as "not our folder" and let the pick through --
    // the one case the refusal exists for. Fail closed.
    if (!root_snap.length) return YES;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *picked = folded_path(url);
    if (scoped) [url stopAccessingSecurityScopedResource];
    return [picked isEqualToString:root_snap] || [picked hasPrefix:root_slash_snap];   /* r161 (01-7) */
}

/* r161 (01-8): el mismo fallo del bookmark se logueaba en cada
 * consulta (la pantalla de partidas pregunta al aparecer); una vez
 * por fallo distinto, y de nuevo si entre medias hubo exito o se
 * cambio/limpio la carpeta. Solo con cloud_lock tomado. */
static NSString *cloud_fail_prefix, *cloud_fail_value;   /* r181 (01-8): prefijo y valor por separado, sin triple escaneo de la clave unida */
/* r162 (01-6): la clave "prefijo:valor" se asignaba en cada
 * consulta fallida solo para compararla con la dicha; comparar
 * prefijo y valor sin materializarla y asignar solo al decirla. */
static BOOL cloud_fail_first(NSString *prefix, NSString *value) {
    /* r163 (01-1): r162 dejo de materializar la clave, pero la
     * comparacion aun creaba el substring del valor en cada
     * consulta repetida; comparar el rango en el sitio. */
    NSString *v = value ?: @"";
    /* r181 (01-8): una comparacion por parte (el prefijo es corto);
     * antes length + hasPrefix + compare:range sobre la clave unida */
    if ([cloud_fail_prefix isEqualToString:prefix] && [cloud_fail_value isEqualToString:v]) return NO;
    cloud_fail_prefix = prefix; cloud_fail_value = v;
    return YES;
}

static NSString *_Nullable dm_cloud_saves_path_locked(BOOL *_Nullable stale) /* r127 (06-8): match bridging contract */ {
    if (stale) *stale = NO;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;   /* r170 (01-8): standardUserDefaults pedido al leer y otra vez al reescribir el bookmark caducado */
    NSData *bookmark = [defaults dataForKey:kCloudSaves];
    if (bookmark.length == 0) {
        close_scope();
        cloud_fail_prefix = cloud_fail_value = nil;   /* r228 (01-2): sin bookmark es estado cambiado, como limpiar la carpeta; el mismo fallo posterior se vuelve a decir */
        return nil;
    }
    BOOL isStale = NO;
    NSError *error = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
    if (!url) {
        close_scope();
        // A re-signed build gets a bookmark the system will not resolve for it. Keep the data, the
        // player may install the same signature again, and let the launcher ask for a new pick.
        /* r164 (01-9): localizedDescription se pedia tres veces y
         * UTF8String dos en el mismo fallo; una lectura. */
        NSString *desc = error.localizedDescription;
        if (cloud_fail_first(@"resolve:", desc))   /* r161 (01-8) */
        { char b[176]; const char *du = desc.UTF8String; fprintf(stderr, "boot: the picked cloud-save folder bookmark does not resolve (%s)\n", log_safe(du ? du : "no reason given", b, sizeof b)); }
        if (stale) *stale = YES;
        return nil;
    }
    // Same path, another folder (r106, 06-9): the picked folder
    // deleted and recreated in iCloud resolves to the same path,
    // but the scope held is the old folder's and writes to the
    // new one fail. Compare the file resource identifier too.
    NSString *urlPath = url.path;   /* r164 (01-9): url.path se pedia en cada rama (comparar, logs y retorno) */
    if (opened) {
        id openedID = nil, urlID = nil;
        [opened getResourceValue:&openedID forKey:NSURLFileResourceIdentifierKey error:nil];
        BOOL scopedURL = [url startAccessingSecurityScopedResource];
        [url getResourceValue:&urlID forKey:NSURLFileResourceIdentifierKey error:nil];
        if (scopedURL) [url stopAccessingSecurityScopedResource];
        // r118 (06-5, sospecha): with either identifier
        // unreadable the same-path check alone kept the
        // old scope -- a folder deleted and recreated at
        // the same path kept writes failing under the
        // dead scope. No identifier, no reuse: reopen.
        if (![opened.path isEqualToString:urlPath]   /* r164 (01-9) */
            || !openedID || !urlID || ![openedID isEqual:urlID]) close_scope();
    }
    if (!opened) {
        if (![url startAccessingSecurityScopedResource]) {
            if (cloud_fail_first(@"open:", urlPath))   /* r164 (01-9) */   /* r161 (01-8) */
            { char b[176]; fprintf(stderr, "boot: could not open access to the picked cloud-save folder (%s)\n", log_safe(urlPath.UTF8String, b, sizeof b)); }
            if (stale) *stale = YES;
            return nil;
        }
        opened = url;
    }
    if (!is_folder(url) || !urlPath.length) {   /* r164 (01-9) */
        close_scope();
        if (cloud_fail_first(@"folder:", urlPath))   /* r164 (01-9) */   /* r161 (01-8) */
        { char b[176]; fprintf(stderr, "boot: the picked cloud-save folder is not a folder any more (%s)\n", log_safe(urlPath.UTF8String, b, sizeof b)); }
        if (stale) *stale = YES;
        return nil;
    }
    if (is_own_folder(url)) {
        close_scope();
        if (cloud_fail_first(@"own:", urlPath))   /* r164 (01-9) */   /* r161 (01-8) */
        { char b[176]; fprintf(stderr, "boot: the picked cloud-save folder is Peanuts' own folder or inside it (%s); cloud saves are off until an outside folder is chosen\n", log_safe(urlPath.UTF8String, b, sizeof b)); }
        if (stale) *stale = YES;
        return nil;
    }
    cloud_fail_prefix = cloud_fail_value = nil;   /* r161 (01-8): exito; el mismo fallo futuro se vuelve a decir; r181 (01-8) */
    if (isStale) {
        // The system still resolves it but asks for a rewrite. Same signature, so a fresh bookmark sticks.
        NSData *again = fresh_bookmark(url);
        if (again) [defaults setObject:again forKey:kCloudSaves];   /* r170 (01-8) */
        if (stale) *stale = YES;
    }
    return urlPath;   /* r164 (01-9) */
}

NSString *_Nullable dm_cloud_saves_path(BOOL *_Nullable stale) /* r127 (06-8) */ {
    // r130 (06-7, sospecha): no autorelease pool of its own --
    // dm_cloud_saves_env is called from the engine's boot, not
    // necessarily under one, and every object below would leak
    // until the thread's pool (if any) drained, as save_sync_apple
    // already guards its entries. The strong local keeps the
    // returned path alive past this pool.
    NSString *path = nil;
    @autoreleasepool {
        os_unfair_lock_lock(&cloud_lock);
        path = dm_cloud_saves_path_locked(stale);
        os_unfair_lock_unlock(&cloud_lock);
    }
    return path;
}

static BOOL dm_store_cloud_saves_locked(NSURL *_Nonnull url) /* r127 (06-8) */ {
    // r117 (06-10, sospecha): the security scope was only
    // opened inside is_folder/fresh_bookmark and closed
    // again, so folded_path below resolved symlinks on a
    // picker URL with no access held; a folder the user
    // just chose could fail to resolve to the path its
    // bookmark resolves to and be refused as another
    // folder. Hold the scope across the whole judgement.
    BOOL scoped = [url startAccessingSecurityScopedResource];
    const char *urlPathUtf8 = url.path.UTF8String;   /* r166 (01-4): url.path.UTF8String en cada rama y en el exito */
    if (!is_folder(url)) {
        { char b[176]; fprintf(stderr, "[RED] cloud-save pick is not a folder: %s\n", log_safe(urlPathUtf8, b, sizeof b)); }
        if (scoped) [url stopAccessingSecurityScopedResource];
        return NO;
    }
    if (is_own_folder(url)) {
        { char b[176]; fprintf(stderr, "[RED] cloud-save pick is Peanuts' own folder or inside it, not a cloud folder: %s\n", log_safe(urlPathUtf8, b, sizeof b)); }   /* r166 (01-4) */
        if (scoped) [url stopAccessingSecurityScopedResource];
        return NO;
    }
    NSData *bookmark = fresh_bookmark(url);
    NSError *error = nil;
    NSURL *back = nil;
    if (bookmark) back = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:nil error:&error];
    // r112 (06-7): resolving again is not enough -- it must
    // come back as this folder, not a file or another folder
    // the bookmark happened to land on.
    // r113 (06-8): exact path equality refused a good pick whose
    // bookmark resolves through a symlink or with a trailing slash
    // (/var vs /private/var): the folder was never saved and every
    // launch asked again. Compare the resolved paths.
    // r116 (06-8, sospecha): exact equality still refused the
    // same folder in another case/Unicode form, which APFS
    // identifies as one -- compare with folded_path's fold, as
    // is_own_folder already does.
    BOOL scopedBack = back && [back startAccessingSecurityScopedResource]; // r117 (06-10)
    /* r179 (01-10): folded_path(url) se calculaba aunque el
     * bookmark no volviera o no fuera carpeta y se tirara en la
     * guarda; solo si hace falta comparar (el scope de url sigue
     * puesto ahi, como antes). */
    BOOL backFolder = back && is_folder(back);
    NSString *backPath = backFolder ? folded_path(back) : nil;   /* r180 (01-9): folded_path(back) se calculaba aunque back no fuera carpeta y se tiraba en la guarda; el scope de back sigue puesto aqui, como antes */
    if (scopedBack) [back stopAccessingSecurityScopedResource];
    if (!bookmark || !back || !backFolder
        || ![backPath isEqualToString:folded_path(url)]) {   /* r179 (01-10) */
        // A bookmark that cannot come back is not saved as if it were good.
        { char b1[176], b2[176];
          const char *descUtf8 = error.localizedDescription.UTF8String;   /* r166 (01-4): descripcion y UTF8String dos veces en el ternario */
          fprintf(stderr, "[RED] could not bookmark %s: %s\n", log_safe(urlPathUtf8, b1, sizeof b1),
                  log_safe((descUtf8 ? descUtf8 : (bookmark ? "the bookmark does not resolve again" : "no bookmark data")) /* r127 (06-9): no GNU ?: */, b2, sizeof b2)); }
        if (scoped) [url stopAccessingSecurityScopedResource];
        return NO;
    }
    [NSUserDefaults.standardUserDefaults setObject:bookmark forKey:kCloudSaves];
    cloud_fail_prefix = cloud_fail_value = nil;   /* r161 (01-8); r181 (01-8) */
    close_scope();
    { char b[176]; fprintf(stderr, "launcher: cloud-save folder set to %s\n", log_safe(urlPathUtf8, b, sizeof b)); }   /* r166 (01-4) */
    if (scoped) [url stopAccessingSecurityScopedResource];
    return YES;
}

BOOL dm_store_cloud_saves(NSURL *_Nonnull url) /* r127 (06-8) */ {
    BOOL ok = NO; // r130 (06-7): own pool, as dm_cloud_saves_path
    @autoreleasepool {
        os_unfair_lock_lock(&cloud_lock);
        ok = dm_store_cloud_saves_locked(url);
        os_unfair_lock_unlock(&cloud_lock);
    }
    return ok;
}

void dm_clear_cloud_saves(void) {
    @autoreleasepool { // r130 (06-7)
        os_unfair_lock_lock(&cloud_lock);
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kCloudSaves];
        cloud_fail_prefix = cloud_fail_value = nil;   /* r161 (01-8); r181 (01-8) */
        close_scope();
        os_unfair_lock_unlock(&cloud_lock);
    }
}

void dm_cloud_saves_env(void) {
    @autoreleasepool { // r130 (06-7): own pool, as above; the early return below leaves through it
    static BOOL fromPick;   // DM_SAVE_SYNC is the one this set, not an env file's; under cloud_lock too
    os_unfair_lock_lock(&cloud_lock);
    /* r140 (01-4): la mera presencia bloqueaba la eleccion
     * guardada: vacio/solo-espacios (no puesto) la tapaba, y
     * " 0" no era el "0" de apagado que cloud_file
     * (save_sync.c) reconoce y se leia como carpeta. Vacio
     * no bloquea; el 0 recortado se normaliza y sigue
     * bloqueando, como el "0" exacto de antes. */
    { const char *v0 = getenv("DM_SAVE_SYNC");
      if (v0 && !fromPick) {
          /* r162 (01-7): strlen entero de un env enorme (y getenv +
           * strlen otra vez en la comparacion) bajo cloud_lock en
           * cada arranque/consulta; pasado 8192 no es una ruta
           * valida y cuenta como puesto, como multi_program
           * (r146 (01-3)), sin escanearlo ni copiarlo. */
          if (strnlen(v0, 8193) > 8192) { os_unfair_lock_unlock(&cloud_lock); return; }
          const char *v = v0;
          while (*v == ' ' || *v == '\t' || *v == '\r' || *v == '\n') v++;   /* r160 (01-7): CRLF de cabeza, como la cola y el resto de lectores env */
          size_t vtotal = strlen(v), vn = vtotal;   /* r163 (01-2): strlen(v) otra vez en la condicion de recorte */
          while (vn && (v[vn - 1] == ' ' || v[vn - 1] == '\t'
                        || v[vn - 1] == '\r' || v[vn - 1] == '\n')) vn--;
          /* r191 (01-3): si malloc/setenv fallaban, el entorno
           * quedaba con espacios y cloud_file (save_sync.c) leia
           * " 0" como carpeta y " /ruta " como ruta con espacios.
           * Buffer estatico bajo cloud_lock (vn <= 8192 por la
           * cota de arriba) y resultado del setenv mirado: si no
           * se puede normalizar se registra, no se finge. */
          static char trim[8193];
          if (vn == 1 && v[0] == '0') {
              if (setenv("DM_SAVE_SYNC", "0", 1))
                  fprintf(stderr, "[RED] boot: DM_SAVE_SYNC could not be normalized to 0; cloud saves may read it as a folder\n");
          } else if (!vn && *v0) {
              /* r195 (01-5): solo-espacios sin carpeta elegida
               * quedaba en el entorno y cloud_file lo leia como
               * carpeta relativa de espacios; no puesto es no
               * puesto, fuera del entorno. */
              if (unsetenv("DM_SAVE_SYNC"))
                  fprintf(stderr, "[RED] boot: DM_SAVE_SYNC could not be unset; cloud saves may read it as a folder\n");
          } else if (vn && (v != v0 || vn != vtotal)) {
              memcpy(trim, v, vn); trim[vn] = 0;
              if (setenv("DM_SAVE_SYNC", trim, 1))
                  fprintf(stderr, "[RED] boot: DM_SAVE_SYNC could not be trimmed in the environment; cloud saves may not find the folder\n");
          }
          if (vn) { os_unfair_lock_unlock(&cloud_lock); return; }
      } }
    BOOL stale = NO;
    NSString *folder = dm_cloud_saves_path_locked(&stale);
    if (stale && !folder) fprintf(stderr, "boot: the cloud-save folder needs to be chosen again; cloud saves are off\n");
    if (folder.length) {
        // r114 (06-10): a failed setenv still marked the pick
        // as the env's owner and logged cloud saves as on:
        // the engine then synced nowhere, and a later clear
        // unset an env this never set.
        const char *folder_fs = folder.fileSystemRepresentation;   /* r164 (01-9): dos veces, setenv y log */
        if (setenv("DM_SAVE_SYNC", folder_fs, 1) == 0) {
            fromPick = YES;
            { char b[176]; fprintf(stderr, "boot: cloud saves through %s\n", log_safe(folder_fs, b, sizeof b)); }
        } else {
            int set_errno = errno;
            // r115 (06-4): r114 (06-10) fixed no previous env,
            // but with folder A already in the env from the
            // earlier pick and setenv to B failing, this logged
            // "off" while DM_SAVE_SYNC still pointed at A and
            // the engine kept syncing there. Take the old pick
            // out of the env before saying off; if even that
            // fails, say so and keep fromPick so a later clear
            // still knows the env is ours.
            if (fromPick && unsetenv("DM_SAVE_SYNC") != 0) {
                fprintf(stderr, "boot: could not set DM_SAVE_SYNC (errno=%d) nor unset the previous folder (errno=%d); cloud saves stay on the previous folder\n",
                        set_errno, errno);
            } else {
                fromPick = NO;
                fprintf(stderr, "boot: could not set DM_SAVE_SYNC (errno=%d); cloud saves are off\n", set_errno);
            }
        }
    } else if (fromPick) {
        if (unsetenv("DM_SAVE_SYNC") == 0) fromPick = NO;
        else fprintf(stderr, "boot: could not unset DM_SAVE_SYNC (errno=%d)\n", errno);
    }
    os_unfair_lock_unlock(&cloud_lock);
    }
}
