// GLSLC at run time. Fire Emblem: Three Houses (KTGL, SDK 6.5.0) compiles 9 built-in GLSL shaders at boot with the game's own runtime compiler (subsdk0, glslcCompile called through a function
// table from main+0x9c89f8; the sources are plain strings in main, e.g. "in vec3 ktglPosition0; …"). Their outputs are in no game file, and shaders are translated offline only, so the
// outputs are captured once on the Mac: DM_GLSLC_CAPTURE=<dir> writes every successful compile's GLSLC output (magic 0x19866891, the whole output's length at +0x44) to
// <dir>/<FNV-1a of the output>.glslc. shader_split.py reads that folder like any other source of GLSLC outputs (the NSP script makes it for a game whose main holds GLSL sources and imports glslcCompile).
// The compile object's first word points at its last results {GLSLCcompilationStatus *, GLSLCoutput *}; the status has "success" at +0xc and "allocation error" at +0xd, which is what the
// game itself reads after the call (main+0x9c8a04)
#include "hle.h"
#include <pthread.h>
#include <stdatomic.h>   /* r106: contador de temporales */
#include <sys/stat.h>
#include <fcntl.h>   /* r126 (04-4) */
#include <unistd.h>
/* r156 (03-9): logs de captura por compile guest sin acotar */
#define GLSLC_LOG(...) do { static _Atomic int said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8 /* r164 (04-5): contador de log sin carga previa, envolvia y reabría el log */) LOG(__VA_ARGS__); } while (0)

static const char *g_capture_dir;
static void capture_init(void) {
    /* r139 (04-2): el dir apuntaba a la cadena de getenv (un
     * setenv posterior la liberaba y colgaba, como DM_VK_CAPTURE
     * en r126), solo-espacios/con espacio final creaba otra
     * carpeta, y la ruta se ecoaba cruda en cada linea. Recortar,
     * copiar (vive lo que el proceso) y no ecoarla. */
    const char *e = getenv("DM_GLSLC_CAPTURE");
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r153 (04-5): CRLF de cabeza, como la cola */
    size_t el = e ? strlen(e) : 0;
    while (el && (e[el - 1] == ' ' || e[el - 1] == '\t' || e[el - 1] == '\r' || e[el - 1] == '\n')) el--;
    /* r169 (04-6): sin memoria para la copia, la captura pedida
     * quedaba apagada en silencio. */
    if (el) { char *copia = malloc(el + 1); if (copia) { memcpy(copia, e, el); copia[el] = 0; g_capture_dir = copia; } else GLSLC_LOG("[RED] glslc: no memory for the DM_GLSLC_CAPTURE path, capture off"); }
    /* r114: dir vacio escribia en "/<hash>.glslc" y un mkdir fallido
     * (ruta ocupada por un archivo) se ignoraba y cada compile fallaba
     * al escribir sin decir por que. Vacio = apagado; si no es carpeta
     * utilizable, apagado con una linea roja. */
    /* r171 (04-3): una carpeta existente pero no escribible pasaba
     * por usable y cada compile fallaba al escribir el temporal. */
    if (g_capture_dir) { struct stat st; if ((mkdir(g_capture_dir, 0755) && (stat(g_capture_dir, &st) || !S_ISDIR(st.st_mode))) || access(g_capture_dir, W_OK | X_OK)) { GLSLC_LOG("[RED] glslc: DM_GLSLC_CAPTURE is not a usable directory, capture off"); g_capture_dir = NULL; }
        else GLSLC_LOG("glslc: run-time compile outputs are saved to DM_GLSLC_CAPTURE"); } }
/* r91: obj, its results and the output are guest pointers. They were
 * dereferenced directly and the header's length (up to 64 MiB) hashed
 * and written to disk as-is: a corrupt or short output read host
 * memory past the guest allocation and saved it. Every read now goes
 * through plat_mem_read into a host copy, and only the copy is used. */
static int grd(uint64_t a, void *out, size_t n) { return a >= 0x1000 && !plat_mem_read(a, out, n); }
static pthread_mutex_t g_capture_mu = PTHREAD_MUTEX_INITIALIZER;   /* r157 (03-8): dos compiles con el mismo hash se pisaban la guarda de colision de r118 */
static uint64_t g_capture_bytes; static unsigned g_capture_files;   /* r262 (04-5): cuota de disco de la captura, bajo g_capture_mu */
static void capture_locked(const void *obj) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    if (!obj) return;
    pthread_once(&once, capture_init);
    const char *dir = g_capture_dir; if (!dir) return;
    /* r237 (04-5): la carpeta se juzgaba usable una sola vez; si se
     * borraba o dejaba de ser escribible a mitad de partida cada
     * compile fallaba al escribir sin reintentar crearla. Se recrea/
     * revalida por captura (via de desarrollo, solo con el env
     * puesto) y un fallo solo salta esta captura: la siguiente
     * reintenta, sin apagarla para el proceso. */
    { struct stat dst; if ((mkdir(dir, 0755) && (stat(dir, &dst) || !S_ISDIR(dst.st_mode))) || access(dir, W_OK | X_OK)) { GLSLC_LOG("[RED] glslc: DM_GLSLC_CAPTURE is not a usable directory, this output not saved"); return; } }
    uint64_t res = 0, status = 0, outp = 0;
    /* r188 (03-10): con la captura pedida, un objeto/resultados/
     * estado ilegibles o un estado sin exito (pese al ok de
     * glslcCompile) se saltaban en silencio: no se guardaba nada
     * y nada decia por que. */
    if (!grd((uint64_t)(uintptr_t)obj, &res, sizeof res) || res > UINT64_MAX - 16 || !grd(res, &status, sizeof status) ||
        !grd(res + sizeof status, &outp, sizeof outp)) { GLSLC_LOG("[RED] glslc: the compile results are not readable, output not saved"); return; }
    uint8_t st[2];
    if (status > UINT64_MAX - 0xe || !grd(status + 0xc, st, sizeof st)) { GLSLC_LOG("[RED] glslc: the compile status is not readable, output not saved"); return; }
    if (!st[0] || st[1]) { GLSLC_LOG("[RED] glslc: the compile status says no success (success %u, allocation error %u), output not saved", st[0], st[1]); return; }
    uint8_t hdr[0x48]; uint32_t n, magic;
    if (!grd(outp, hdr, sizeof hdr)) { GLSLC_LOG("[RED] glslc: the output header is not readable, output not saved"); return; }
    memcpy(&n, hdr + 0x44, 4); memcpy(&magic, hdr, 4);   // the output need not be aligned
    if (magic != 0x19866891 || n < 0x48 || n > (64u << 20)) { GLSLC_LOG("[RED] glslc: unknown output header (magic %#x length %#x), not saved", magic, n); return; }
    uint8_t *out = malloc(n);
    if (!out || !grd(outp, out, n)) { free(out); GLSLC_LOG("[RED] glslc: output of %u bytes is not readable whole, not saved", n); return; }
    uint64_t h = 0xcbf29ce484222325ull; for (uint32_t i = 0; i < n; i++) h = (h ^ out[i]) * 0x100000001b3ull;
    char path[1024]; if (snprintf(path, sizeof path, "%s/%016llx.glslc", dir, (unsigned long long)h) >= (int)sizeof path) { GLSLC_LOG("[RED] glslc: DM_GLSLC_CAPTURE path too long, output not saved"); free(out); return; }
    /* r106: mismo tamano no es mismo contenido (una save corrupta del
     * mismo tamano, o una colision del hash, se quedaba para siempre),
     * y fopen("wb") truncaba la buena antes de saber si la escritura
     * cabia: un fallo la borraba. Se compara el contenido y se escribe
     * a un temporal que se renombra encima. */
    struct stat fst;
    /* r134 (04-4): un archivo ajeno de mas de 64 MiB (o no regular)
     * en la ruta del hash se sobrescribia por rename sin compararlo:
     * la guarda de colision solo miraba 1..64 MiB. Se conserva. */
    if (!stat(path, &fst) && (!S_ISREG(fst.st_mode) || fst.st_size > (off_t)(64u << 20))) {
        GLSLC_LOG("[RED] glslc: the capture path already holds something that is not a GLSLC output (%lld bytes): keeping it, this output not saved", (long long)fst.st_size);
        free(out); return;
    }
    if (!stat(path, &fst) && fst.st_size > 0 && fst.st_size <= (off_t)(64u << 20)) {
        /* r118 (04-9): con distinto tamano no se comparaba y el
         * rename sobrescribia igual: una colision FNV (o un archivo
         * ajeno valido) destruia la captura anterior. Si lo que hay
         * es un GLSLC valido entero (magic y longitud = tamano) y
         * difiere, se conserva y se dice en rojo; solo se reescribe
         * lo corrupto/truncado. */
        /* r153 (04-5): entre stat y fopen la ruta podia cambiar a
         * FIFO (fopen colgaba el compile) o a otro regular de otro
         * tamano. Solo regular sin bloquear y del tamano visto. */
        int ofd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        struct stat ost; if (ofd >= 0 && (fstat(ofd, &ost) || !S_ISREG(ost.st_mode) || ost.st_size != fst.st_size)) { close(ofd); ofd = -1; }
        FILE *old = ofd >= 0 ? fdopen(ofd, "rb") : NULL; if (!old && ofd >= 0) close(ofd);
        uint8_t *prev = old ? malloc((size_t)fst.st_size) : NULL;
        int read_ok = prev && fread(prev, 1, (size_t)fst.st_size, old) == (size_t)fst.st_size;
        if (old) fclose(old);
        if (read_ok && fst.st_size == (off_t)n && !memcmp(prev, out, n)) { free(prev); free(out); return; }
        if (read_ok && fst.st_size >= 0x48) {
            uint32_t pmagic, plen; memcpy(&pmagic, prev, 4); memcpy(&plen, prev + 0x44, 4);
            if (pmagic == 0x19866891 && plen == (uint32_t)fst.st_size) {
                GLSLC_LOG("[RED] glslc: the capture path already holds a different valid output (%lld bytes, this one %u): hash collision or foreign file, keeping the existing capture", (long long)fst.st_size, n);
                free(prev); free(out); return;
            }
        }
        /* r158 (03-3): si lo existente no se pudo leer entero (malloc/
         * open/read), se reescribia sin comparar: la guarda de colision
         * de r118 se saltaba y una captura valida se perdia. Solo se
         * reescribe lo leido y corrupto; lo ilegible se conserva. */
        if (!read_ok) { free(prev); free(out); GLSLC_LOG("[RED] glslc: the capture path exists but could not be read whole to compare it: keeping it, this output not saved"); return; }
        free(prev);
        GLSLC_LOG("[RED] glslc: the capture path exists but is not a valid whole output, rewriting it");
    }
    /* r126 (04-4): el temporal era predecible (path.tmp<N>) y fopen
     * seguia un symlink plantado ahi, truncando su destino; ademas
     * stat/fopen/rename era una carrera. mkstemp junto al destino
     * (O_EXCL, nombre impredecible) y fsync antes del rename. */
    /* r262 (04-5): cada salida distinta de hasta 64 MiB se escribia a
     * disco para siempre, sin cuota: compiles guest sin fin llenaban
     * el disco por un diagnostico. Pasada la cuota no se captura mas
     * en este proceso; el compile del juego no cambia. */
    if (g_capture_files >= 4096 || g_capture_bytes > (256u << 20) - n) {
        GLSLC_LOG("[RED] glslc: DM_GLSLC_CAPTURE quota reached (%u files, %llu bytes): capture off for this process", g_capture_files, (unsigned long long)g_capture_bytes);
        free(out); return;
    }
    char tmp[1056]; if (snprintf(tmp, sizeof tmp, "%s.tmpXXXXXX", path) >= (int)sizeof tmp) { free(out); return; }
    int fd = mkstemp(tmp); FILE *f = fd >= 0 ? fdopen(fd, "wb") : NULL;
    if (!f) { if (fd >= 0) { close(fd); remove(tmp); } GLSLC_LOG("[RED] glslc: cannot write the capture temporary"); free(out); return; }
    int wrote = fwrite(out, 1, n, f) == n; free(out);
    if (wrote && (fflush(f) || fsync(fileno(f)))) wrote = 0;
    if (fclose(f) || !wrote || rename(tmp, path)) { GLSLC_LOG("[RED] glslc: short write of a capture"); remove(tmp); return; }
    g_capture_files++; g_capture_bytes += n;   /* r262 (04-5) */
    GLSLC_LOG("glslc: saved a run-time compile output (%u bytes)", n);
}

static void capture(const void *obj) { pthread_mutex_lock(&g_capture_mu); capture_locked(obj); pthread_mutex_unlock(&g_capture_mu); }   /* r157 (03-8) */

// The GPU code version the game's own GLSLC writes (glslcGetVersion returns GLSLCversion {apiMajor, apiMinor, gpuCodeVersionMajor, gpuCodeVersionMinor, package, …}, 0x34 bytes, through x8),
// 0 when the game carries no GLSLC. nvnDeviceGetInteger reports at least this as the driver's newest supported GPU code version (nvn_device.c): a game's driver, in the same SDK, runs that code
static int g_glslc_v[2];
static void glslc_version_load(void) {
    typedef struct { uint32_t w[16]; } glslc_version_t;
    glslc_version_t (*get)(void) = (glslc_version_t (*)(void))guest_sym("glslcGetVersion");
    if (get) { glslc_version_t r = get(); g_glslc_v[0] = r.w[2] > 9999 ? 0 : (int)r.w[2]; g_glslc_v[1] = r.w[3] > 9999 ? 0 : (int)r.w[3]; LOG("glslc: GLSLC API %u.%u, GPU code version %d.%d", r.w[0], r.w[1], g_glslc_v[0], g_glslc_v[1]); }
}
int dm_glslc_gpu_code(int *major, int *minor) {
    if (!major || !minor) return 0;
    /* r110: v plano con v[0]=0 publicado antes de llamar al guest:
     * un segundo hilo leia 0/0 como definitivo y el primero lo
     * pisaba despues. Una sola carga, pthread_once. */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, glslc_version_load);
    *major = g_glslc_v[0]; *minor = g_glslc_v[1];
    return g_glslc_v[0] > 0;
}

HLE_FORCE("glslcCompile", "run-time GLSL compile (the game's own GLSLC compiles as usual; with DM_GLSLC_CAPTURE the outputs are saved to disk for offline translation)", uint8_t, h_glslc_Compile, void *obj) {
    static _Atomic(void *) orig_p;   /* r110: orig plano se resolvia en dos hilos a la vez */
    uint8_t (*orig)(void *) = atomic_load_explicit(&orig_p, memory_order_acquire);
    if (!orig) { orig = guest_sym("glslcCompile"); if (!orig) { GLSLC_LOG("[RED] glslc: glslcCompile missing in the guest: compile refused"); return 0; }   /* r156 (03-9): die() alcanzable por llamada guest si el SDK no trae el simbolo */ atomic_store_explicit(&orig_p, (void *)orig, memory_order_release); }
    uint8_t ok = orig(obj);
    if (ok) capture(obj);
    return ok;
}
