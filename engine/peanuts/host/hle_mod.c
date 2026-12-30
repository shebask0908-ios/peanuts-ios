// Mod libraries (dm_mod.h): a library of its own beside the host serves observation gates no part of the host serves and may take part in the host decisions
// of dm_mod_hooks_t. After the modules are loaded, dm_mod_load looks for gates that the loaded modules name and nothing serves; only then does it open the
// mod libraries this build ships (DM_MOD_LIBS, the names the build passes in: app/host/CMakeLists.txt makes one per engine/mods/<name>) that list one of
// those gates, and calls their init. In every other run nothing is opened, and each dm_mod_* hook below gives the host's own answer (no file redirected,
// none hidden, nothing added to a commit).
// No host header but dm_mod.h and dm_input.h (dm.h brings the platform's): what it needs of the host is declared below, so its test builds on any desktop.
#include "dm_input.h"
#include "dm_mod.h"
#include <dlfcn.h>
#include <pthread.h>   // r93
#include <stdatomic.h>   // r93
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef DM_MOD_LIBS
#define DM_MOD_LIBS ""   // a build with no mod library (the Mac host); a build off Android may name some with the variable DM_MOD_LIBS
#endif
enum { MOD_MAX = 4 };

int dm_aoc_usable(int index);   // hle_fs.c
uint64_t dm_guest_x18(void);    // hle.c, as the next ones (dm.h)
uint8_t *dm_module_base(const char *name, uint64_t *size);
const char *dm_main_build_id(void);
uint64_t vka_frame(void);   // engine/gfx/vk_android: the frame (vka_exec.c), the vertex hook and this thread's viewport request (vka_draw.c)
extern dm_mod_vertex_hook_t vka_vertex_hook;
dm_mod_vp_adjust_t *vka_vp_adjust_get(void);
int gate_obs_present(int id), gate_obs_attached(int id), gate_obs_max(void);
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param));
#define LOG(fmt, ...) ((void)fprintf(stderr, "[dm] " fmt "\n", ##__VA_ARGS__))   // as dm.h's: one fprintf call, its arguments evaluated before stderr's lock is taken (#2314)
enum { GATES = 256 };   // more than any gate number (OBS_MAX, a gate's low 8 bits)

static _Atomic(const dm_mod_hooks_t *) g_hooks[MOD_MAX];   /* r110: publicacion atomica, ver host_hooks */
static _Atomic int g_nhooks;
/* r177 (04-1): g_loading/g_loading_buf eran globales planos: un mod
 * que registraba gate/vertex hook desde otro hilo (o tras el init)
 * leia el nombre de otro mod o el buffer a medio sobrescribir. Por
 * hilo: el init normal sigue nombrando su libreria y otro hilo lee
 * el vacio, sin carrera. */
static __thread const char *g_loading = "";   // the library whose init runs (its log lines)
/* r158 (04-8): el nombre de la libreria (ruta de DM_MOD_LIBS) iba crudo
 * a los logs de loaded/refused/no-init y a g_loading (gate/vertex):
 * un salto/control forjaba lineas, como el not-opened de r156. Copia
 * saneada y acotada para todo log que lo nombra. */
static __thread char g_loading_buf[128];   /* r177 (04-1) */
static const char *mod_shown(const char *name, char *buf, size_t n) {
    if (!name) name = "(unnamed)";
    size_t sn = strlen(name); if (sn >= n) sn = n - 1;
    memcpy(buf, name, sn); buf[sn] = 0;
    for (size_t k = 0; k < sn; k++) if ((unsigned char)buf[k] < 0x20 || (unsigned char)buf[k] == 0x7f) buf[k] = '?';
    return buf;
}

const char *dm_mod_rom_redirect(const char *rest) {
    if (!rest) return NULL;
    for (int i = 0; i < atomic_load_explicit(&g_nhooks, memory_order_acquire) && i < MOD_MAX; i++) {
        const dm_mod_hooks_t *h = atomic_load_explicit(&g_hooks[i], memory_order_acquire); const char *alt = h && h->rom_redirect ? h->rom_redirect(rest) : NULL;   /* r110 */   // r80: a NULL slot crashed the walk
        if (alt && *alt) return alt;   // r80: an empty redirect named no path
    }
    return NULL;
}
void dm_mod_save_commit_extra(const char *name, const char *work_dir) {
    if (!name || !work_dir) return;
    for (int i = 0; i < atomic_load_explicit(&g_nhooks, memory_order_acquire) && i < MOD_MAX; i++) { const dm_mod_hooks_t *h = atomic_load_explicit(&g_hooks[i], memory_order_acquire); if (h && h->save_commit_extra) h->save_commit_extra(name, work_dir); }   /* r110 */
}
int dm_mod_save_hidden(const char *file) {
    if (!file) return 0;
    for (int i = 0; i < atomic_load_explicit(&g_nhooks, memory_order_acquire) && i < MOD_MAX; i++) { const dm_mod_hooks_t *h = atomic_load_explicit(&g_hooks[i], memory_order_acquire); if (h && h->save_hidden && h->save_hidden(file) == 1) return 1; }   /* r110 */   // r80: 2 hid the file too
    return 0;
}

static void host_log(const char *fmt, ...) {
    if (!fmt) return;
    va_list a; va_start(a, fmt);
    flockfile(stderr); fputs("[dm] ", stderr); vfprintf(stderr, fmt, a); fputc('\n', stderr); funlockfile(stderr);
    va_end(a);
}
static int host_gate(const char *name, int number, void (*fn)(uint64_t *, int)) {
    /* r188 (04-5): el nombre del gate (del mod) iba crudo al log:
     * un salto/control forjaba lineas, como el nombre de la
     * libreria antes de r158. Copia saneada, como mod_shown. */
    char shown[128]; const char *nm = mod_shown(name, shown, sizeof shown);
    if (number <= 0 || number >= gate_obs_max() || !fn || gate_obs_attached(number)) { LOG("[RED] mod %s: gate %s = %d refused (out of range or already served)", g_loading, nm, number); return -1; }
    gate_obs_set(number, fn);
    LOG("mod %s: gate %s = %d", g_loading, nm, number);
    return 0;
}
/* r177 (04-2): registro de hooks sin serializar (abierto conocido
 * desde r170): dos registros concurrentes leian el mismo n, se
 * pisaban el slot y uno se perdia; el rollback de try_mod podia
 * retirar hooks ajenos registrados tras su snapshot. Un mutex para
 * registrar y retirar; la publicacion atomica para lectores sigue. */
static pthread_mutex_t g_hooks_mu = PTHREAD_MUTEX_INITIALIZER;
static int host_hooks(const dm_mod_hooks_t *h) {
    /* r110: g_nhooks era atomico pero g_hooks[] plano: un hilo del
     * juego en dm_mod_* durante el init leia el puntero a medio
     * publicar. Slot con release y conteo despues, tambien release;
     * los lectores cargan ambos con acquire. */
    pthread_mutex_lock(&g_hooks_mu);
    int n = atomic_load_explicit(&g_nhooks, memory_order_acquire);
    /* r188 (04-5): el registro de hooks rechazado (nulo, tabla
     * llena, duplicado) era mudo, a diferencia de gate/vertex. */
    if (!h || n >= MOD_MAX) { pthread_mutex_unlock(&g_hooks_mu); LOG("[RED] mod %s: hooks refused (%s)", *g_loading ? g_loading : "library", h ? "the hooks table is full" : "none given"); return -1; }
    for (int i = 0; i < n && i < MOD_MAX; i++) if (atomic_load_explicit(&g_hooks[i], memory_order_acquire) == h) { pthread_mutex_unlock(&g_hooks_mu); LOG("[RED] mod %s: hooks refused (the same hooks twice)", *g_loading ? g_loading : "library"); return -1; }   // r80: the same hooks twice ran twice
    atomic_store_explicit(&g_hooks[n], h, memory_order_release);
    atomic_store_explicit(&g_nhooks, n + 1, memory_order_release);
    pthread_mutex_unlock(&g_hooks_mu);
    return 0;
}
static int host_vertex_hook(dm_mod_vertex_hook_t fn) {   // one library's: a second is refused (the draw path calls one hook)
    if (!fn || (vka_vertex_hook && vka_vertex_hook != fn)) { LOG("[RED] mod %s: vertex hook refused (%s)", *g_loading ? g_loading : "library", fn ? "another library's is set" : "none given"); return -1; }
    vka_vertex_hook = fn;
    return 0;
}
int nxhost_env_str(const char *key, char *out, size_t n) __attribute__((weak));   // the live control's switches (vka_ctl.c); NULL on a host without it
static const dm_mod_host_t g_host = {
    .abi = DM_MOD_ABI, .size = sizeof(dm_mod_host_t), .log = host_log, .module_base = dm_module_base, .guest_x18 = dm_guest_x18, .pad_raw = dm_pad_raw,
    .aoc_usable = dm_aoc_usable, .gate = host_gate, .hooks = host_hooks,
    .main_build = dm_main_build_id, .frame = vka_frame, .vertex_hook = host_vertex_hook, .vp_adjust = vka_vp_adjust_get, .env_str = nxhost_env_str,
};

// The gates the loaded modules name that nothing serves: 1 for each in need[]
static int unserved(char need[GATES]) {
    int n = 0;
    for (int id = 1; id < gate_obs_max() && id < GATES; id++) n += need[id] = gate_obs_present(id) && !gate_obs_attached(id);
    return n;
}

#ifdef __APPLE__
// r82 (peso IPA): en el original ctgp/dbfz son .so aparte que el host abre con
// dlopen; en iOS no viajan (no están en las 494 fuentes y DM_MOD_LIBS va vacío),
// así que sus gates 35-37 quedaban sin servir y ese código no iba en el binario.
// Van estáticos, como promete engine/manifests/peanuts-portable.md: las fuentes
// se incluyen al final de esta TU (ya en el manifiesto; no se regenera en esta
// ronda) y se registran aquí con la misma forma gates+init de dm_mod.h. Solo
// se inicializa el mod cuyos gates nombra el pack, igual que con dlopen.
const dm_mod_host_t *ctgp_host, *dbfz_host;   // los mod_ctgp.c/mod_dbfz.c del original
void mk8_cups_attach(void), mk8_hud_attach(void);   // engine/peanuts/mods/ctgp/
int dbfz_aspect_attach(void);   // engine/peanuts/mods/dbfz/
static int ctgp_init(const dm_mod_host_t *host) {
    if (!host || host->abi != DM_MOD_ABI || host->size < sizeof(dm_mod_host_t)) return -1;
    ctgp_host = host; mk8_cups_attach(); mk8_hud_attach(); return 0;
}
static int dbfz_init(const dm_mod_host_t *host) {
    if (!host || host->abi != DM_MOD_ABI || host->size < offsetof(dm_mod_host_t, env_str)) return -1;
    dbfz_host = host; return dbfz_aspect_attach();
}
// Gates fijados en release/obs-gates.tsv (ctgp.h/dbfz.h: OBS_MK8_CUPS/HUD, OBS_DBFZ_RES)
static const struct { const char *name; const int gates[4]; dm_mod_init_t init; } g_static_mods[] = {
    {"ctgp", {35, 36, 0}, ctgp_init}, {"dbfz", {37, 0}, dbfz_init},
};
#endif

// Init de un mod (estático o dlopen) si sirve algún gate que falta; 1 si se intentó
static int try_mod(const char *name, const int *gates, dm_mod_init_t init, char need[GATES]) {
    int wanted = 0;
    for (int i = 0; gates && i < GATES && gates[i]; i++) wanted |= gates[i] > 0 && gates[i] < GATES && need[gates[i]];
    if (!wanted || !init) return 0;
    g_loading = mod_shown(name, g_loading_buf, sizeof g_loading_buf);   /* r158 (04-8) */
    int nh = atomic_load_explicit(&g_nhooks, memory_order_acquire); dm_mod_vertex_hook_t vh = vka_vertex_hook;
    /* r93: snapshot the served gates too. A refused init that had already
     * registered a gate kept it serving (the r80 rollback covered hooks
     * and the vertex hook only), so a mod that said "no" still ran its
     * gate handler on the game's threads. */
    char served[GATES] = {0};
    for (int id = 1; id < gate_obs_max() && id < GATES; id++) served[id] = gate_obs_attached(id) != 0;
    int r = init(&g_host);
    g_loading = "";
    if (r) {   // r80: a refused init (dm_mod.h: it registered nothing) kept its hooks/vertex hook serving
        pthread_mutex_lock(&g_hooks_mu);   /* r177 (04-2): retirar bajo el mismo mutex que registrar */
        while (atomic_load_explicit(&g_nhooks, memory_order_acquire) > nh) { int n = atomic_load_explicit(&g_nhooks, memory_order_acquire) - 1; atomic_store_explicit(&g_nhooks, n, memory_order_release); atomic_store_explicit(&g_hooks[n], NULL, memory_order_release); }   /* r110 */
        pthread_mutex_unlock(&g_hooks_mu);
        vka_vertex_hook = vh;
        for (int id = 1; id < gate_obs_max() && id < GATES; id++) if (!served[id] && gate_obs_attached(id)) gate_obs_set(id, NULL);   // r93
        /* r107 (04-8): el rollback retira hooks/vertex/gates, pero no
         * puede retirar un hilo lanzado ni un &g_host guardado por el
         * init rechazado: el contrato es que un init que devuelve
         * error no deja nada corriendo ni guardado. La libreria dlopen
         * se deja mapeada a proposito (cerrarla desmapearia el codigo
         * de ese hilo si lo hubiera); queda dicho en el log. */
        LOG("[RED] mod %s: its init refused this host (%d): hooks/gates rolled back, library left mapped (a refused init must leave nothing running)", g_loading_buf, r);   /* r158 (04-8) */
    }
    else LOG("mod %s: loaded", g_loading_buf);   /* r158 (04-8) */
    unserved(need);
    return 1;
}

void dm_mod_load(void) {
    /* r93: loaded was a plain static: two threads reaching the load at
     * once both ran every init (gates refused the second time, hooks
     * duplicated, g_loading raced). One load at a time; the rest wait
     * and then see loaded. */
    static pthread_mutex_t load_mu = PTHREAD_MUTEX_INITIALIZER;
    static int loaded;
    pthread_mutex_lock(&load_mu);
    if (loaded) { pthread_mutex_unlock(&load_mu); return; }   // r80: a second load duplicated hooks and re-refused every gate
    char need[GATES] = {0};
    if (!unserved(need)) { pthread_mutex_unlock(&load_mu); return; }   // the usual run: no mod library is opened
    const char *names = DM_MOD_LIBS;
#if !defined(__ANDROID__) && !defined(__APPLE__)
    if (getenv("DM_MOD_LIBS")) names = getenv("DM_MOD_LIBS");   // a desktop build or a test: the libraries' paths
#endif
    /* r208 (05-1): en Apple el override por entorno dejaba que un
     * env.txt nombrara una libreria cualquiera para dlopen, contra
     * lo declarado arriba (DM_MOD_LIBS va vacio y los mods van
     * estaticos); el override es de escritorio/test, no de iOS. */
    /* r107 (04-8): loaded se marcaba antes del strdup: si esa
     * asignacion fallaba, la carga quedaba marcada hecha y ningun
     * intento posterior cargaba los mods. Primero la lista (y los
     * estaticos despues, para no re-inicializarlos en un reintento). */
    /* r199 (04-10): strdup escaneaba/copiaba una lista enorme
     * entera y cada segmento era un dlopen con su linea de log:
     * millones de intentos al cargar. Las rutas de los mods que
     * el build nombra caben en 8192; pasado eso no se abre ninguno
     * y se dice en rojo (la carga queda sin marcar, como sin
     * memoria, para que un reintento con la lista corregida cargue). */
    size_t strnlen(const char *, size_t);
    if (strnlen(names, 8193) > 8192) { LOG("[RED] mod libraries: list too long: none opened"); pthread_mutex_unlock(&load_mu); return; }
    char *list = strdup(names), *save = NULL;
    if (!list) { LOG("[RED] mod libraries: no memory for their list: load not marked done, a later call retries"); pthread_mutex_unlock(&load_mu); return; }   // r93
    loaded = 1;
#ifdef __APPLE__
    for (unsigned i = 0; i < sizeof g_static_mods / sizeof *g_static_mods; i++)
        try_mod(g_static_mods[i].name, g_static_mods[i].gates, g_static_mods[i].init, need);
#endif
    for (char *name = strtok_r(list, ":", &save); name; name = strtok_r(NULL, ":", &save)) {
        /* r143 (04-10): DM_MOD_LIBS de env.txt con espacios/CRLF por
         * segmento abria otra ruta (o ninguna) en silencio. */
        while (*name == ' ' || *name == '\t' || *name == '\r' || *name == '\n') name++;   /* r156 (04-8): CRLF inicial de segmento, como la cola r143 */
        size_t nn = strlen(name); while (nn && (name[nn-1] == ' ' || name[nn-1] == '\t' || name[nn-1] == '\r' || name[nn-1] == '\n')) name[--nn] = 0;
        if (!nn) continue;
        void *lib = dlopen(name, RTLD_NOW | RTLD_LOCAL);
        if (!lib) { /* r156 (04-8): nombre/dlerror crudos forjaban lineas del log */ char shown[128]; size_t sn = strlen(name); if (sn >= sizeof shown) sn = sizeof shown - 1; memcpy(shown, name, sn); shown[sn] = 0; for (size_t k = 0; k < sn; k++) if ((unsigned char)shown[k] < 0x20 || (unsigned char)shown[k] == 0x7f) shown[k] = '?'; LOG("[RED] mod %s: not opened", shown); continue; }
        const int *gates = dlsym(lib, DM_MOD_GATES); dm_mod_init_t init = (dm_mod_init_t)dlsym(lib, DM_MOD_INIT);
        if (!try_mod(name, gates, init, need)) { if (!init) { char shown[128]; LOG("[RED] mod %s: no %s", mod_shown(name, shown, sizeof shown), DM_MOD_INIT); } dlclose(lib); }   /* r158 (04-8) */   // serves none of this run's gates
    }
    free(list);
    for (int id = 1; id < GATES; id++) if (need[id]) LOG("[RED] observation gate %d: the loaded modules name it and no part of the host or a mod library serves it (the code it stands for does not run)", id);
    pthread_mutex_unlock(&load_mu);   // r93
}

#ifdef __APPLE__
// r82: fuentes de los mods estáticos (ver g_static_mods). LOG pasa a ser el de
// cada mod (ctgp_host/dbfz_host->log, en sus cabeceras); mk8_hud.c redefine
// NZCV/GATE_SP/main_base de mk8_cups.c, renombrados solo para esta TU.
#undef LOG
#include "../mods/ctgp/mk8_cups.c"
#define NZCV mk8_hud_NZCV
#define GATE_SP mk8_hud_GATE_SP
#define main_base mk8_hud_main_base
#include "../mods/ctgp/mk8_hud.c"
#undef NZCV
#undef GATE_SP
#undef main_base
#undef LOG
#include "../mods/dbfz/dbfz_aspect.c"
#undef LOG
#endif
