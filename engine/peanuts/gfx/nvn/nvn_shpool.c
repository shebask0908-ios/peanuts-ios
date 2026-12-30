// Shader-code pools: which uses place them (DM_VK_PLACE_SHADER_POOLS, DM_VK_SHPOOL_LOG)
#include "nvn_internal.h"
__attribute__((weak)) int dm_gfx_fileback_line(char *b, size_t n) { (void)b; (void)n; return 0; }   // vka_mem.c: the file-backed pools' totals (0: none moved)
// ---------- Shader-code pools (DM_VK_PLACE_SHADER_POOLS, DM_VK_SHPOOL_LOG) ----------
// From Anka Native (EddizEge's MIT fork, v0.2.2; app/NOTICE.md), with its default changed: off (0) on Android for every game, not a profile key.
// A pool with NVN_MEMORY_POOL_FLAGS_SHADER_CODE holds the game's shader programs. On the Vulkan replay the GPU never reads them: nvnProgramSetShaders hands the host the
// code's address, the host hashes the code on the CPU from guest memory (keys_hash) and draws with its own SPIR-V library. Yet such pools became placed Vulkan memory
// (vka_mem.c gpb_pool_need) as soon as the game took their address (nvnMemoryPoolGetBufferAddress, to compute program addresses) or made a buffer object over them: Ocarina
// of Time (Anka Native's fb8) holds 205 of them, 345 MiB, all placed, the largest 244 MiB, unswappable driver memory the GPU never reads; placed, they also undo the
// file-backed pools' shader kind (vka_mem.c "File-backed pools": the placement punches the pool out of the file at once).
// DM_VK_PLACE_SHADER_POOLS=0 (read once; the default on Android, every game; 1 = placed for their address as before)
// places such a pool only for a use that hands the GPU data in it:
//   - a command that gives the GPU an address inside it, recorded (shp_bind, at record time, on the game's thread, as every other placement): vertex, index, uniform,
//     storage and transform-feedback buffers, indirect and multi-draw arguments and counts, buffer copies and clears (both ends), buffer <-> texture copies, uniform
//     updates, counter reports, conditional render. That is every NVN command that carries an address (the list of NVNbufferAddress parameters in nvn.h); the replay
//     resolves only addresses that came in commands (vka_addr), so a range no command named is never looked up. The part placed is the command's range (a pool placed by
//     parts: its granules; a smaller pool: whole), the rest of the pool's end when the command's size is not known here (index buffers of indirect draws, copies to or
//     from textures, transform-feedback state)
//   - a texture over it (nvnTextureInitialize; the replay reads texture storage on the CPU, but a linear texture's write-back and a texture's address are GPU uses),
//     and a mapping of it into a virtual pool: placed at once, as before, whatever their use
//   - not: its address (GetBufferAddress) and buffer objects over it (BufferInitialize, GetAddress), the two ways a game names program addresses. A buffer object's data
//     reaches the GPU only through a command naming its address, which places it then.
// What is not covered: a shader that dereferences a raw pointer (raw global memory, vka_draw.c gmem_map) into a shader-code pool that no command named. Such a pointer
// comes from the game's own data, not from NVN; the replay's pointer table holds placed memory only, so the load would read the sink (a wrong picture, no fault). Run with
// DM_VK_SHPOOL_LOG=1 first: it lists every use of each shader-code pool (count and bytes by kind) with the pools placed as before, so a game that keeps data there shows
// it with DM_VK_PLACE_SHADER_POOLS=1. A pointer of that kind into a pool no NVN call names was already the sink's for every other pool the replay places lazily;
// a shader-code pool differs only in that its address taken no longer places it.
// DM_VK_SHPOOL_LOG=1 (read once): one line per pool and kind of use, the first time (uncapped: each pool once per kind), and a summary at presents 60 and 300 and every
// 1800 after. The table: of the live shader-code pools (at most SHP_MAX: past it a pool is placed as before and said once), read at record time without a
// lock (a sequence count; writers are Initialize and Finalize). With DM_VK_PLACE_SHADER_POOLS=1 and no log: no table, one relaxed load per recorded draw or bind
enum { SHP_MAX = 1024 };
static const char *const g_shk_name[SHK_N] = {"the pool's address", "a buffer object", "a texture", "a virtual pool mapping", "a vertex buffer", "an index buffer", "a uniform buffer",
                                              "a storage buffer", "indirect arguments", "a copy", "a uniform update", "a buffer clear", "a report", "transform feedback", "conditional render"};
typedef struct { const pool_t *p; uint64_t gen, size, nuse, buse; uint32_t flags, kinds, data; } shp_info;   // kinds: the kinds of use seen (bits); data: a data use placed it (gate 0)
static _Atomic uint64_t g_shp_lo[SHP_MAX], g_shp_hi[SHP_MAX];   // sorted by lo
static shp_info g_shp[SHP_MAX];                                  // (under g_shp_mu)
_Atomic int g_shp_n; static _Atomic uint64_t g_shp_seq;   /* r133 (03-8) */ static pthread_mutex_t g_shp_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_shk_n[SHK_N], g_shk_b[SHK_N]; static int g_shp_over;   // (under g_shp_mu)
/* r154 (03-9): se escribian bajo pthread_once (shp_on) pero
 * shp_use/shp_skip/shp_bind_slow/shp_report y nvn_texture.c los leen
 * directos: shp_report en present 60 sin pools corria contra el
 * primer shp_on de otro hilo. Atomicos. */
_Atomic int g_shp_place = -1, g_shp_log;   // DM_VK_PLACE_SHADER_POOLS, DM_VK_SHPOOL_LOG
static void shp_init(void) {
    {
        enum { SHP_PLACE_DEFAULT = 0 };   // (the Vulkan replay: the GPU never reads shader code)
        /* r116 (03-2): solo 0/1 exactos en las dos; "00"/"false"/"-1"
         * colocaban (y el log usaba otro alfabeto). El resto, el defecto. */
        const char *e = getenv("DM_VK_PLACE_SHADER_POOLS"); atomic_store_explicit(&g_shp_place, nvn_env_es(e, "1") ? 1 : nvn_env_es(e, "0") ? 0 : SHP_PLACE_DEFAULT, memory_order_relaxed);   /* r142 (03-10) */
        /* r135 (03-10): un valor no 0/1 caia al defecto en silencio y el
         * log de abajo lo anunciaba como =0 puesto a mano. En rojo. */
        if (!nvn_env_vacio(e) && !nvn_env_es(e, "0") && !nvn_env_es(e, "1")) LOG("[RED] DM_VK_PLACE_SHADER_POOLS: want 0 or 1; using the default %d", SHP_PLACE_DEFAULT);
        e = getenv("DM_VK_SHPOOL_LOG"); atomic_store_explicit(&g_shp_log, nvn_env_es(e, "1"), memory_order_relaxed);
        if (!nvn_env_vacio(e) && !nvn_env_es(e, "0") && !nvn_env_es(e, "1")) LOG("[RED] DM_VK_SHPOOL_LOG: want 0 or 1; log off");   /* r135 (03-10); r142 recorte */
        if (!atomic_load_explicit(&g_shp_place, memory_order_relaxed) || atomic_load_explicit(&g_shp_log, memory_order_relaxed))
            LOG("[nvn] shader-code pools: %s%s", atomic_load_explicit(&g_shp_place, memory_order_relaxed) ? "placed as before (DM_VK_PLACE_SHADER_POOLS=1)" : "placed only for a command or texture that hands the GPU data in them, not for program addresses (DM_VK_PLACE_SHADER_POOLS=0)",
                atomic_load_explicit(&g_shp_log, memory_order_relaxed) ? "; every use logged once per pool and kind (DM_VK_SHPOOL_LOG=1)" : "");
    }
}
int shp_on(void) {
    /* r91: pool Initialize on two threads both ran the env read and the
     * log, racing the plain ints (atomicos desde r154 (03-9)). */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, shp_init);
    return !atomic_load_explicit(&g_shp_place, memory_order_relaxed) || atomic_load_explicit(&g_shp_log, memory_order_relaxed);
}
static int shp_defer(void) { return shp_on() && !atomic_load_explicit(&g_shp_place, memory_order_relaxed); }
int nvn_shader_pools_deferred(void) { return shp_defer(); }   // vka_mem.c fb_kinds: shader-code pools stay unplaced for their address (the file-backed shader kind pays off)
static int shp_lower(uint64_t a, int n) { int L = 0, H = n; while (L < H) { int m = (L + H) / 2; if (atomic_load_explicit(&g_shp_lo[m], memory_order_relaxed) < a) L = m + 1; else H = m; } return L; }   // first lo >= a
static void shp_wbegin(void) { atomic_store_explicit(&g_shp_seq, atomic_load_explicit(&g_shp_seq, memory_order_relaxed) + 1, memory_order_relaxed); atomic_thread_fence(memory_order_seq_cst); }   /* r81: release no ordena store(secuencia impar)->stores(datos) en ARM */
static void shp_wend(void) { atomic_store_explicit(&g_shp_seq, atomic_load_explicit(&g_shp_seq, memory_order_relaxed) + 1, memory_order_release); }
static void shp_remove(int i) {   // caller holds g_shp_mu, inside shp_wbegin / shp_wend
    int n = atomic_load_explicit(&g_shp_n, memory_order_relaxed);
    for (int k = i; k + 1 < n; k++) { atomic_store_explicit(&g_shp_lo[k], atomic_load_explicit(&g_shp_lo[k + 1], memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_shp_hi[k], atomic_load_explicit(&g_shp_hi[k + 1], memory_order_relaxed), memory_order_relaxed); g_shp[k] = g_shp[k + 1]; }
    atomic_store_explicit(&g_shp_n, n - 1, memory_order_relaxed);
}
void shp_add(const pool_t *o, const pool_t *identity, uint64_t gen) {   // nvnMemoryPoolInitialize: a pool with storage and SHADER_CODE; r132 (03-6): campos de la foto host o, identidad guest aparte
    if (!o || !o->mem || !o->size) { LOG8("[RED] shader-code pool with no storage: not in the table, placed as before"); return; }   /* r188 (03-4): alta muda */
    pthread_mutex_lock(&g_shp_mu); shp_wbegin();
    int n = atomic_load_explicit(&g_shp_n, memory_order_relaxed);
    for (int i = 0; i < n; i++) if (g_shp[i].p == identity) { shp_remove(i); n--; break; }   // initialized again without a Finalize
    if (n == SHP_MAX) { shp_wend(); int first = !g_shp_over; if (g_shp_over < 0x7fffffff) g_shp_over++; pthread_mutex_unlock(&g_shp_mu);   /* r144 (03-7): saturar, no desbordar con signo */
        if (first) LOG("[RED] [nvn] shader-code pools: more than %d live: pool %p+%#llx and later ones are placed as before (not in the table)", SHP_MAX, (const void *)o->mem, (unsigned long long)o->size);
        return; }
    uint64_t lo = (uint64_t)(uintptr_t)o->mem; int i = shp_lower(lo, n);
    // (shp_find needs pools that do not overlap: one over a pool in the table stays out of it and is placed as before)
    uint64_t hi = lo + o->size; if (hi < lo) hi = UINT64_MAX;
    if ((i > 0 && atomic_load_explicit(&g_shp_hi[i - 1], memory_order_relaxed) > lo) || (i < n && atomic_load_explicit(&g_shp_lo[i], memory_order_relaxed) < hi)) {
        shp_wend(); static int told; int first = !told; if (told < 0x7fffffff) told++; pthread_mutex_unlock(&g_shp_mu);   /* r144 (03-7) */
        if (first) LOG("[nvn] shader-code pools: pool %p+%#llx overlaps one in the table: it and later such pools are placed as before (not in the table)", (const void *)o->mem, (unsigned long long)o->size);
        return; }
    for (int k = n; k > i; k--) { atomic_store_explicit(&g_shp_lo[k], atomic_load_explicit(&g_shp_lo[k - 1], memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_shp_hi[k], atomic_load_explicit(&g_shp_hi[k - 1], memory_order_relaxed), memory_order_relaxed); g_shp[k] = g_shp[k - 1]; }
    atomic_store_explicit(&g_shp_lo[i], lo, memory_order_relaxed); atomic_store_explicit(&g_shp_hi[i], hi, memory_order_relaxed);
    g_shp[i] = (shp_info){identity, gen, o->size, 0, 0, (uint32_t)o->flags, 0, 0};
    atomic_store_explicit(&g_shp_n, n + 1, memory_order_relaxed);
    shp_wend(); pthread_mutex_unlock(&g_shp_mu);
}
void shp_del(const pool_t *o) {   // nvnMemoryPoolFinalize
    if (!o) { LOG8("[RED] shader-code pool finalize with no pool: nothing removed"); return; }   /* r188 (03-4) */
    if (!atomic_load_explicit(&g_shp_n, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_shp_mu);
    int n = atomic_load_explicit(&g_shp_n, memory_order_relaxed);
    int found = 0; for (int i = 0; i < n; i++) if (g_shp[i].p == o) { shp_wbegin(); shp_remove(i); shp_wend(); found = 1; break; } if (!found) LOG8("[nvn] shader-code pool finalize for a pool not in the table (it may never have entered it: overlap or table full, placed as before): nothing removed");   /* r191 (03-8): rojo para un caso legitimo ya anunciado al alta */   /* r188 (03-4): baja muda (tabla no vacia) */
    pthread_mutex_unlock(&g_shp_mu);
}
// The shader-code pool over [a, a+n) (n 0: one byte), its range in *lo, *hi: 1 = one. Without a lock: the sequence count says whether a writer changed the table meanwhile
// Each thread remembers answers (nvn_shpcache.h): the search over the sorted table was most of shp_use, a host hot spot on the game's threads (LEGO Horizon Adventures on
// a Lenovo TB520FU: about 550,000 lookups a second on one thread over some 415 pools). Measured on the tablet's profile: the search alone 1,703 samples; one answer 1,422,
// four (round robin) 1,193, 16 all checked 1,571, 64 by address 826
static __thread shpc_slot t_shp[SHPC_N];
/* r243 (03-1): la busqueda sobre una tabla estable (seq par sin
 * cambiar, o g_shp_mu tomado: los escritores lo tienen durante
 * shp_wbegin/shp_wend). El primero que intersecta (r179 (03-1)):
 * el que contiene a, o el siguiente si empieza antes de e. */
static int shp_search(uint64_t a, uint64_t e, uint64_t *l, uint64_t *h, uint64_t *nx) {
    int c = atomic_load_explicit(&g_shp_n, memory_order_relaxed), j = shp_lower(a, c), i = -1; *l = 0; *h = 0;
    if (j > 0) { *l = atomic_load_explicit(&g_shp_lo[j - 1], memory_order_relaxed); *h = atomic_load_explicit(&g_shp_hi[j - 1], memory_order_relaxed); if (*h > a) i = j - 1; }
    if (i < 0 && j < c) { uint64_t nl = atomic_load_explicit(&g_shp_lo[j], memory_order_relaxed); if (nl < e) { i = j; *l = nl; *h = atomic_load_explicit(&g_shp_hi[j], memory_order_relaxed); } }
    int hit = i >= 0;
    *nx = hit ? (i + 1 < c ? atomic_load_explicit(&g_shp_lo[i + 1], memory_order_relaxed) : UINT64_MAX)
              : (j < c ? atomic_load_explicit(&g_shp_lo[j], memory_order_relaxed) : UINT64_MAX);   // where the next pool starts (a miss's gap ends there)
    return hit;
}
static int shp_find(uint64_t a, uint64_t n, uint64_t *lo, uint64_t *hi, uint64_t *seq_out) {   /* r116 (03-3): seq de la tabla al encontrar */
    uint64_t e = a + (n ? n : 1); if (e < a) e = UINT64_MAX;
    { uint64_t cs = atomic_load_explicit(&g_shp_seq, memory_order_acquire); int r = shpc_get(t_shp, cs, a, e, lo, hi); if (r >= 0) { if (seq_out) *seq_out = cs; return r; } }   // (an odd count, a writer busy, matches no answer)
    /* r243 (03-1): el giro era sin cota: bajo presion de CPU/thermal
     * un escritor desalojado a mitad de shp_add/shp_del (seq impar)
     * o una rafaga de Initialize/Finalize dejaba a cada lector en
     * sched_yield quemando un nucleo, agravando la presion que lo
     * causo. Tras unos giros se busca bajo g_shp_mu, que el
     * escritor tiene todo el cambio: progreso garantizado y la
     * misma respuesta. */
    for (int spin = 0; ; spin++) {
        if (spin >= 64) {
            pthread_mutex_lock(&g_shp_mu);
            uint64_t l, h, nx; int hit = shp_search(a, e, &l, &h, &nx);
            uint64_t s = atomic_load_explicit(&g_shp_seq, memory_order_relaxed);
            pthread_mutex_unlock(&g_shp_mu);
            shpc_put(t_shp, s, a, hit, l, h, h, nx);
            if (seq_out) *seq_out = s;
            if (hit) { *lo = l; *hi = h; } return hit;
        }
        uint64_t s = atomic_load_explicit(&g_shp_seq, memory_order_acquire);
        if (s & 1) { sched_yield(); continue; }
        uint64_t l, h, nx; int hit = shp_search(a, e, &l, &h, &nx);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&g_shp_seq, memory_order_relaxed) == s) {
            shpc_put(t_shp, s, a, hit, l, h, h, nx);   /* r179 (03-1): en un miss h es el fin del pool anterior (0 si no hay): el hueco */
            if (seq_out) *seq_out = s;
            if (hit) { *lo = l; *hi = h; } return hit;
        }
    }
}
// Whether [a, a+n) lies in one live shader-code pool (the host reads program code there on the CPU: keys_hash, vka_shader.c shdump)
int nvn_shader_code_readable(uint64_t a, uint64_t n) {
    uint64_t lo, hi;
    /* r91: a + n wrapped for a huge n, so a range far past the pool
     * read as inside it and the caller hashed guest memory out of bounds. */
    return n && atomic_load_explicit(&g_shp_n, memory_order_relaxed) && shp_find(a, n, &lo, &hi, NULL) && a >= lo && a < hi && n <= hi - a && !dm_guest_unmapped((uintptr_t)a, n);
}
// A use of kind k at [a, a+n) (n 0: size not known here, to the pool's end): counted, logged the first time for its pool and kind. Returns 0: not in a shader-code pool of
// the table (placed as before), 1: a program-address use (the pool's address, a buffer object: not placed for it under DM_VK_PLACE_SHADER_POOLS=0), 2: a data use (the
// range from *plo, *pn bytes, placed for it under DM_VK_PLACE_SHADER_POOLS=0; as before under 1)
int shp_use(int k, uint64_t a, uint64_t n, uint64_t *plo, uint64_t *pn) {
    if (k < 0 || k >= SHK_N || !a) { LOG8("[RED] shader-code pool use kind %d at %#llx: dropped", k, (unsigned long long)a); return 0; }   /* r188 (03-4): uso invalido mudo */ if (!atomic_load_explicit(&g_shp_n, memory_order_relaxed)) return 0;   // k indexes the kind table and shifts 1u << k
    uint64_t lo, hi; uint64_t seq = 0; if (!shp_find(a, n, &lo, &hi, &seq)) return 0;   /* r116 (03-3) */
    if (a < lo) { n = n ? n - (lo - a) : 0; a = lo; }   // (a range from before the pool: its part in the pool)
    uint64_t len = n && a <= hi && n <= hi - a ? n : hi - a;
    int data = k != SHK_ADDR && k != SHK_BUFOBJ, first = 0; shp_info inf = {0};
    // The counts, kinds and bytes below are read only by the log (the first-use line here, shp_report's summary): without DM_VK_SHPOOL_LOG (read once, at the start)
    // the lock is skipped. Every game thread took it at each uniform buffer, texture and vertex buffer bound in a shader-code pool
    if (!atomic_load_explicit(&g_shp_log, memory_order_relaxed)) { if (plo) *plo = a; if (pn) *pn = len; return data ? 2 : 1; }
    pthread_mutex_lock(&g_shp_mu);
    int c = atomic_load_explicit(&g_shp_n, memory_order_relaxed), i = shp_lower(lo, c);
    /* r116 (03-3): solo atribuir si la tabla no cambio desde shp_find;
     * si el pool se finalizo y otro ocupo ese lo, el uso cuenta solo en
     * los globales, sin linea de primera vez del pool nuevo. */
    if (atomic_load_explicit(&g_shp_seq, memory_order_relaxed) == seq &&
        i < c && atomic_load_explicit(&g_shp_lo[i], memory_order_relaxed) == lo &&
        atomic_load_explicit(&g_shp_hi[i], memory_order_relaxed) == hi) {
        shp_info *s = &g_shp[i]; s->nuse++; s->buse += len; first = !(s->kinds >> k & 1); s->kinds |= 1u << k; if (data && !atomic_load_explicit(&g_shp_place, memory_order_relaxed)) s->data = 1; inf = *s; }
    g_shk_n[k]++; g_shk_b[k] += len;
    pthread_mutex_unlock(&g_shp_mu);
    if (first && atomic_load_explicit(&g_shp_log, memory_order_relaxed)) LOG("[nvn] shader-code pool %#llx+%.1f MiB (flags %#x, Initialize %llu): first %s at %#llx+%#llx: %s", (unsigned long long)lo, inf.size / 1048576.0, inf.flags,
                                (unsigned long long)inf.gen, g_shk_name[k], (unsigned long long)a, (unsigned long long)len,
                                atomic_load_explicit(&g_shp_place, memory_order_relaxed) ? (k == SHK_ADDR || k == SHK_BUFOBJ ? "placed (as before: the GPU is given the range)" : "a data use (placed as before)")
                                            : data ? "a data use: that range placed (DM_VK_PLACE_SHADER_POOLS=0)" : "not placed for it (program addresses; DM_VK_PLACE_SHADER_POOLS=0)");
    if (plo) *plo = a; if (pn) *pn = len;
    return data ? 2 : 1;
}
int shp_skip(int k, uint64_t a, uint64_t n) { return shp_use(k, a, n, NULL, NULL) == 1 && !atomic_load_explicit(&g_shp_place, memory_order_relaxed); }   // a program-address use not placed for (gate 0)
// A command recorded with an address (the record functions below): with the table on, a data use in a shader-code pool; placed there under DM_VK_PLACE_SHADER_POOLS=0
void shp_bind_slow(int k, uint64_t a, uint64_t n) {
    /* r107 (03-2): un rango que cruza dos pools shader-code adyacentes
     * solo colocaba la parte del primero (shp_use recorta al pool que
     * encuentra) y la del segundo quedaba sin nombrar para el replay.
     * Se itera la interseccion con cada pool que el rango toca. */
    uint64_t end = n ? (a + n < a ? UINT64_MAX : a + n) : 0;
    for (int iter = 0; iter <= SHP_MAX; iter++) {
        uint64_t pa, pn;
        int r = shp_use(k, a, n, &pa, &pn);
        if (r == 2 && !atomic_load_explicit(&g_shp_place, memory_order_relaxed)) gpb_pool_need((const void *)(uintptr_t)pa, pn, "a command naming an address in a shader-code pool");
        if (!r || !n || !pn || pa + pn >= end || pa + pn <= a) return;
        a = pa + pn; n = end - a;
    }
}
void shp_report(uint64_t presents) {
    if (!(presents == 60 || presents == 300 || (presents && presents % 1800 == 0))) return;
    { char fb[420] = ""; if (dm_gfx_fileback_line(fb, sizeof fb)) { fb[sizeof fb - 1] = 0;   /* r190 (03-8): un relleno que llena los 420 sin NUL hacia leer %s fuera de fb */ LOG("[nvn] file-backed pools at present %llu: %s", (unsigned long long)presents, fb); } }   // (DM_MEM_FILEBACK; the per-pool lines stop at 8, then every 64th)
    if (!atomic_load_explicit(&g_shp_log, memory_order_relaxed)) return;
    char b[1400]; size_t o = 0; double M = 1048576.0;
    pthread_mutex_lock(&g_shp_mu);
    int n = atomic_load_explicit(&g_shp_n, memory_order_relaxed), naddr = 0, nobj = 0, ngpu = 0; uint64_t all = 0, gpu = 0;
    for (int i = 0; i < n; i++) { const shp_info *s = &g_shp[i]; uint32_t dk = s->kinds & ~(1u << SHK_ADDR | 1u << SHK_BUFOBJ);
        all += s->size; naddr += !!(s->kinds >> SHK_ADDR & 1); nobj += !!(s->kinds >> SHK_BUFOBJ & 1);
        if (dk) { ngpu++; gpu += s->size; } }
    for (int k = 0; k < SHK_N && o + 1 < sizeof b; k++) if (g_shk_n[k]) { int w = snprintf(b + o, sizeof b - o, "%s%s %llu (%.1f MiB)", o ? ", " : "", g_shk_name[k], (unsigned long long)g_shk_n[k], g_shk_b[k] / M);
        if (w > 0) o += (size_t)w < sizeof b - o ? (size_t)w : sizeof b - o - 1; }   // snprintf counts what it would have written
    int over = g_shp_over;
    pthread_mutex_unlock(&g_shp_mu);
    LOG("[nvn] shader-code pools at present %llu: %d live, %.0f MiB%s; address taken in %d, buffer objects in %d; pools with a GPU data use: %d (%.0f MiB)%s; uses (all pools, since the start): %s",
        (unsigned long long)presents, n, all / M, over ? " (more not in the table: placed as before)" : "", naddr, nobj, ngpu, gpu / M,
        atomic_load_explicit(&g_shp_place, memory_order_relaxed) ? "" : ": their ranges placed (DM_VK_PLACE_SHADER_POOLS=0; the rest stays guest memory)", o ? b : "none");
}
