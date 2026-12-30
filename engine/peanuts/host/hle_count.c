// DM_HLECOUNT=<output file, may contain %d = process id> (Mac diagnostic, for HLE coverage audit): count how many times each HLE is called by the guest and write a TSV "category name count" on exit (including 0 counts).
// Method: at load time, resolve guest references to host implementations (forced takeover / HLE table / libc passthrough / unimplemented stubs) to a counting stub:
//   ldr x16, =&count; movz x17, #1; stadd x17, [x16]; ldr x16, =implementation; br x16
// Touches only x16 / x17, which may be clobbered between calls; arguments and return values pass through unchanged. Stubs are written in a writable page and sealed read-only executable when loading ends (hlecount_seal).
// svc is counted separately by number (the hle_svc.c dispatch entry calls hlecount_svc). Unavailable on iOS (code written at runtime cannot execute).
#include "dm.h"
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r198 (04-10): -std=c11 estricto no la declara sin feature macros */
#endif
#include <stdatomic.h>
#include <sys/mman.h>
#include <unistd.h>
#include <fcntl.h>   /* r126 (04-7) */
#define HC_MAX 8192
static struct { const char *kind, *name; void *fn; _Atomic uint64_t n; } g_hc[HC_MAX];
static unsigned g_nhc; static uint32_t *g_hcode; static _Atomic int g_hon = -1; static int g_hsealed; static const char *g_hpath;   /* r110 */
static _Atomic uint64_t g_hsvc[256];
/* r140 (04-6): g_hpath apuntaba a la cadena de getenv (un
 * setenv posterior la liberaba, como DM_GLSLC_CAPTURE en r139),
 * ""/solo-espacios encendia el conteo para no escribir nada, y
 * con espacios de env.txt escribia en otra ruta. Copia recortada
 * una sola vez (pthread_once: la publicacion de r110 ya no es
 * una carrera entre resoluciones); vacio = apagado. */
static void hc_init(void) {
    const char *p = getenv("DM_HLECOUNT");
    if (p && strnlen(p, 1281) > 1280) { LOG("[RED] DM_HLECOUNT: path too long, counting off"); p = NULL; }   /* r198 (04-10): recorte/strlen/malloc copiaban un env enorme entero por una ruta que hc_write_to rechaza pasado 1024 */
    if (p) { while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++; }   /* r145 (04-7): CRLF inicial */
    size_t n = p ? strlen(p) : 0;
    while (n && (p[n - 1] == ' ' || p[n - 1] == '\t' || p[n - 1] == '\r' || p[n - 1] == '\n')) n--;
    if (n) {
        char *copy = malloc(n + 1);
        /* r170 (04-5): sin memoria para la copia, el conteo pedido
         * quedaba apagado en silencio (como glslc en r169). */
        if (copy) { memcpy(copy, p, n); copy[n] = 0; g_hpath = copy; }
        else LOG("[RED] DM_HLECOUNT: no memory for the output path, counting off");
    }
    atomic_store_explicit(&g_hon, g_hpath != NULL, memory_order_release);
}
static int hc_on(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, hc_init);
    return atomic_load_explicit(&g_hon, memory_order_acquire) > 0;
}
static pthread_mutex_t g_hmu = PTHREAD_MUTEX_INITIALIZER;   // r86: the snapshot thread, hlecount_flush and atexit could truncate/write the same file at once
static void hc_write_to(const char *suffix) {
    // r33: the path was the printf format itself: a DM_HLECOUNT with %s/%n read/wrote through varargs that are not there.
    // Only %d is substituted (the process id, parallel runs each write their own copy); every other % is literal.
    // r86: a path (or snapshot suffix) that did not fit was silently truncated and the TSV
    // landed in a different file than DM_HLECOUNT named; refuse instead, as amiibo's put does.
    char pth[1024]; size_t n = 0; const char *q = g_hpath ? g_hpath : "";
    for (; *q && n + 1 < sizeof pth; q++) {
        if (q[0] == '%' && q[1] == 'd') { int w = snprintf(pth + n, sizeof pth - n, "%d", (int)getpid()); if (w < 0 || (size_t)w >= sizeof pth - n) { LOG("[RED] DM_HLECOUNT path too long, not written"); return; } n += (size_t)w; q++; }
        else pth[n++] = *q;
    }
    if (*q || !n) { LOG("[RED] DM_HLECOUNT path too long or empty, not written"); return; }
    pth[n] = 0;
    if (suffix && snprintf(pth + n, sizeof pth - n, "%s", suffix) >= (int)(sizeof pth - n)) { LOG("[RED] DM_HLECOUNT path too long, not written"); return; }
    pthread_mutex_lock(&g_hmu);
    /* r126 (04-7): fopen("w") seguia un symlink plantado en la ruta
     * del TSV y truncaba su destino. O_NOFOLLOW: un symlink no es el
     * archivo de conteo. */
    int fd = open(pth, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r174 (04-2): un FIFO como DM_HLECOUNT colgaba el snapshot/atexit bajo g_hmu sin lector */
    FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
    if (!f) { if (fd >= 0) close(fd); LOG("[RED] DM_HLECOUNT cannot write it")   /* r140 (04-6): sin ecoar la ruta */; pthread_mutex_unlock(&g_hmu); return; }
    /* r118 (04-5): errores de fprintf/fclose ignorados: con el
     * disco lleno quedaba un TSV truncado y el log decia exito. */
    int bad = fprintf(f, "kind\tname\tcount\n") < 0;
    for (unsigned i = 0; i < g_nhc && !bad; i++) bad = fprintf(f, "%s\t%s\t%llu\n", g_hc[i].kind, g_hc[i].name, (unsigned long long)atomic_load(&g_hc[i].n)) < 0;
    for (int k = 0; k < 256 && !bad; k++) if (atomic_load(&g_hsvc[k])) bad = fprintf(f, "SVC\t%#x\t%llu\n", k, (unsigned long long)atomic_load(&g_hsvc[k])) < 0;
    if (fclose(f)) bad = 1;
    if (bad) LOG("[RED] DM_HLECOUNT: not written whole")   /* r140 (04-6) */;
    else LOG("DM_HLECOUNT: %u entries written", g_nhc)   /* r140 (04-6) */;
    pthread_mutex_unlock(&g_hmu);
}
static void hc_write(void) { hc_write_to(NULL); }
// DM_HLECOUNT_AT=<s>[,<s>…]: also a snapshot at those seconds from process start, as <file>.<s>: the difference of two shows what the guest calls in between (where the exit
// never comes, as on Android, where the launcher kills the game process; or to see what a game polls while it waits, Donkey Kong Bananza's boot screen)
extern uint64_t g_t0_ns;
static int hc_at_cmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static void *hc_at_main(void *arg) {
    char *list = arg, *save = NULL;
    /* r118 (04-5): los tokens se esperaban en el orden dado: con
     * "60,10" el snapshot .10 se escribia a los 60 s, mal
     * etiquetado para la diferencia entre snapshots. Parsear
     * todos, ordenarlos y esperar en orden. */
    double *ats = NULL; size_t nats = 0, cap = 0;
    for (char *t = strtok_r(list, ",", &save); t; t = strtok_r(NULL, ",", &save)) {
        /* r157 (04-3): "10, 60\r\n" de env.txt invalidaba el token */
        while (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n') t++;
        { size_t tl = strlen(t); while (tl && (t[tl - 1] == ' ' || t[tl - 1] == '\t' || t[tl - 1] == '\r' || t[tl - 1] == '\n')) t[--tl] = 0; }
        if (!*t) continue;
        /* r107 (04-9): atof laxo: "10junk" contaba como 10 y el sufijo
         * era el token tal cual (un token con '/' escribia en una
         * subruta). Parseo estricto (digitos y un punto) y sufijo
         * construido desde el valor. */
        int digitos = 0, puntos = 0, ok = 1;
        for (const char *q = t; *q; q++) {
            if (*q >= '0' && *q <= '9') digitos++;
            else if (*q == '.' && !puntos) puntos++;
            else { ok = 0; break; }
        }
        if (!ok || !digitos) { LOG("[RED] DM_HLECOUNT_AT token (%zu bytes): not a plain number of seconds, snapshot skipped", strlen(t)); continue; }   /* r126 (04-7): el token entero, con controles, forjaba lineas del log */
        double at = atof(t);
        if (!(at >= 0) || at > 86400) { LOG("[RED] DM_HLECOUNT_AT token (%zu bytes): past a day, snapshot skipped", strlen(t)); continue; }   /* r157 (04-3): se saltaba en silencio */   // r33: Inf/NaN/huge atof spun this thread forever; a day is past any snapshot
        if (nats == cap) { cap = cap ? 2 * cap : 8; double *na = realloc(ats, cap * sizeof *na); if (!na) { LOG("[RED] DM_HLECOUNT_AT: no memory for the snapshot list, no snapshots"); free(ats); free(list); return NULL; } ats = na; }   /* r170 (04-5) */
        ats[nats++] = at;
    }
    /* r188 (04-6): DM_HLECOUNT_AT puesto pero sin ningun token
     * valido (solo comas/espacios) no dejaba snapshots ni linea. */
    if (!nats) LOG("[RED] DM_HLECOUNT_AT: no snapshot times in it, no snapshots");
    if (nats > 1) qsort(ats, nats, sizeof *ats, hc_at_cmp);
    /* r180 (04-6): tiempos duplicados (10 y 10.0) escribian el
     * mismo sufijo y el segundo sobrescribia el primero; y con
     * now < g_t0_ns la espera salia al instante y el snapshot
     * .<s> se escribia a los 0 s, mal etiquetado. */
    { size_t w = 0; for (size_t i = 0; i < nats; i++) if (!w || ats[i] != ats[w - 1]) ats[w++] = ats[i]; nats = w; }
    for (size_t i = 0; i < nats; i++) {
        uint64_t now; while ((now = now_ns()) < g_t0_ns || (now - g_t0_ns) / 1e9 < ats[i]) usleep(20000);
        /* r169 (04-7): %g (6 cifras) hacia colisionar snapshots
         * distintos pero cercanos (10.000001 y 10.000002 -> .10):
         * el segundo sobrescribia el primero. Precision entera. */
        char suf[40]; snprintf(suf, sizeof suf, ".%.17g", ats[i]); hc_write_to(suf);
    }
    free(ats); free(list); return NULL;
}
/* r155 (04-9): resolver k imports escaneaba las entradas previas por
 * cada uno (k^2 strcmp bajo g_hmu, con el tope en HC_MAX=8192).
 * Indice hash abierto (kind, name, fn) -> entrada, estatico; la
 * reutilizacion exacta es la misma y un hueco vacio corta la busca. */
static unsigned g_hc_idx[16384];   // 0 = vacio, si no entrada + 1
static unsigned hc_hash(const char *kind, const char *name, void *fn) {
    uint64_t h = 1469598103934665603ull ^ (uint64_t)(uintptr_t)fn;
    for (const uint8_t *q = (const uint8_t *)kind; *q; q++) h = (h ^ *q) * 1099511628211ull;
    h ^= 0xff;
    for (const uint8_t *q = (const uint8_t *)name; *q; q++) h = (h ^ *q) * 1099511628211ull;
    return (unsigned)(h >> 32) & 16383;
}
void *hlecount_wrap(const char *kind, const char *name, void *fn) {
    if (!hc_on() || !fn) return fn;
    if (!name) name = "?"; if (!kind) kind = "?";   // r33: strcmp/%s on NULL
    /* r107 (04-9): wrap leia/escribia g_nhc/g_hsealed sin lock contra
     * seal (mprotect) y contra el snapshot que lee la tabla bajo
     * g_hmu: una resolucion concurrente escribia un stub en paginas
     * ya selladas o contaba una entrada a medio registrar. */
    pthread_mutex_lock(&g_hmu);
    if (g_hsealed) { static int once; if (!once++) LOG("[RED] DM_HLECOUNT: resolution after the pages were sealed (%s), later entries are not counted", name); pthread_mutex_unlock(&g_hmu); return fn; }
    { unsigned slot = hc_hash(kind, name, fn);
      for (unsigned j = slot; g_hc_idx[j]; j = (j + 1) & 16383) {
          unsigned i = g_hc_idx[j] - 1;
          if (g_hc[i].fn == fn && !strcmp(g_hc[i].name, name) && !strcmp(g_hc[i].kind, kind)) { void *r = g_hcode + 12 * i; pthread_mutex_unlock(&g_hmu); return r; }
      }
    }   // Same kind, name and implementation reuse one stub; r134 (04-5): sin el kind, la segunda categoria heredaba la fila de la primera en el TSV; r155 (04-9): hash en vez de escaneo
    /* r145 (04-7): diagnostico por env: pasar de HC_MAX entradas o
     * no poder mapear los stubs era die() al resolver HLE del guest.
     * Se devuelve la implementacion sin contar (como tras el sello). */
    if (g_nhc == HC_MAX) {
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
            LOG("[RED] DM_HLECOUNT: more than %d entries; later entries are not counted", HC_MAX);
        pthread_mutex_unlock(&g_hmu); return fn;
    }
    if (!g_hcode) {
        void *code = mmap(NULL, HC_MAX * 48, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (code == MAP_FAILED) {
            static _Atomic int said;
            if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
                LOG("[RED] DM_HLECOUNT: cannot map the counting stubs; entries are not counted");
            pthread_mutex_unlock(&g_hmu); return fn;
        }
        g_hcode = code; if (atexit(hc_write)) LOG("[RED] DM_HLECOUNT: cannot register the exit snapshot; counts only land on demand");   /* r200 (04-10) */
    }
    unsigned i = g_nhc; g_hc[i].kind = kind; g_hc[i].name = name; g_hc[i].fn = fn;
    { unsigned j = hc_hash(kind, name, fn); while (g_hc_idx[j]) j = (j + 1) & 16383; g_hc_idx[j] = i + 1; }   /* r155 (04-9) */
    uint32_t *w = g_hcode + 12 * i;                                  // 48 bytes: 5 instructions + 1 empty + two 8-byte literals (offsets 0x18 / 0x20)
    w[0] = 0x58000000 | ((0x18 / 4) << 5) | 16;                      // ldr x16, [pc+0x18]   → &count
    w[1] = 0xD2800031;                                                // movz x17, #1
    w[2] = 0xF8200000 | (17u << 16) | (16u << 5) | 31;               // stadd x17, [x16] (ldadd with destination xzr)
    w[3] = 0x58000000 | (((0x20 - 0xc) / 4) << 5) | 16;              // ldr x16, [pc+0x14]   → implementation
    w[4] = 0xD61F0200;                                                // br x16
    w[5] = 0xD503201F;                                                // nop
    uint64_t a = (uint64_t)&g_hc[i].n, b = (uint64_t)fn; memcpy(w + 6, &a, 8); memcpy(w + 8, &b, 8);
    g_nhc = i + 1;   /* publicada entera, bajo el lock */
    pthread_mutex_unlock(&g_hmu);
    return w;
}
void hlecount_seal(void) {
    if (!hc_on()) return;
    pthread_mutex_lock(&g_hmu);
    /* r188 (04-6): sin stubs (ninguna resolucion contada) el seal
     * salia antes de arrancar los snapshots pedidos en silencio. */
    if (!g_hcode && !g_hsealed && getenv("DM_HLECOUNT_AT")) LOG("[RED] DM_HLECOUNT_AT: no counting stubs were made, no snapshots");
    if (!g_hcode || g_hsealed) { pthread_mutex_unlock(&g_hmu); return; }   // r86: a second seal re-mprotected and spawned a second snapshot thread writing the same files
    int seal_rc = mprotect(g_hcode, HC_MAX * 48, PROT_READ | PROT_EXEC); int seal_errno = errno;   /* r205 (04-5): errno se leia tras unlock/icache, ya pisado */
    g_hsealed = 1;   /* r145 (04-7): sello rechazado = sin entradas nuevas y linea roja, no die() de diagnostico */
    pthread_mutex_unlock(&g_hmu);
    plat_icache_invalidate(g_hcode, HC_MAX * 48);
    if (seal_rc) LOG("[RED] DM_HLECOUNT: cannot seal the counting stubs (errno %d)", seal_errno);
    else LOG("DM_HLECOUNT: %u counting stubs sealed", g_nhc);
    const char *at = getenv("DM_HLECOUNT_AT"); pthread_t th;
    if (at && strnlen(at, 8193) > 8192) { LOG("[RED] DM_HLECOUNT_AT: list too long, no snapshots"); at = NULL; }   /* r198 (04-10): se duplicaba entera y cada token duplicado agrandaba la lista de snapshots sin cota */
    /* r170 (04-5): strdup/pthread_create fallidos dejaban los
     * snapshots pedidos sin hacer y sin una linea. */
    if (at && *at) { char *copy = strdup(at); if (copy && !pthread_create(&th, NULL, hc_at_main, copy)) pthread_detach(th); else { LOG("[RED] DM_HLECOUNT_AT: cannot start the snapshot thread, no snapshots"); free(copy); } }
}
void hlecount_svc(int num) { if (atomic_load_explicit(&g_hon, memory_order_relaxed) > 0 && num >= 0 && num < 256) atomic_fetch_add(&g_hsvc[num], 1); }   /* r110 */
/* r136 (04-7): g_hcode se leia sin lock contra hlecount_wrap, que
 * lo asigna bajo g_hmu: un flush concurrente con la primera
 * resolucion leia el puntero a medio publicar. Bajo el mismo lock
 * (hc_write_to lo toma el mismo, asi que solo se mira y se suelta). */
void hlecount_flush(void) { if (!hc_on()) return; pthread_mutex_lock(&g_hmu); int have = g_hcode != NULL; pthread_mutex_unlock(&g_hmu); if (have) hc_write(); }   // Also write a copy on the graceful exit path (SIGTERM / scene disconnect)
