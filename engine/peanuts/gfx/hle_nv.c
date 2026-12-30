// nv:: (the GPU driver glue layer beneath NVN: creates transfer memory, connects to the nvdrv service). NVN has been replaced wholesale with a host null device, so this layer has nothing to do.
// The allocator callbacks are recorded in the host global g_nv_alloc; the graphics layer takes them from here later when it needs to allocate memory with the game's allocator.
#include "../host/hle.h"
#include <pthread.h>   /* r116 (04-3) */
#include <stdatomic.h>   /* r156 (03-1): logs acotados */

typedef void *(*nv_alloc_fn)(unsigned long size, unsigned long align, void *user);
typedef void (*nv_free_fn)(void *p, void *user);
typedef void *(*nv_realloc_fn)(void *p, unsigned long size, void *user);
struct nv_allocator { nv_alloc_fn alloc; nv_free_fn free; nv_realloc_fn realloc; void *user; };
struct nv_allocator g_nv_alloc, g_nv_devtools_alloc;
static pthread_mutex_t g_nv_alloc_mu = PTHREAD_MUTEX_INITIALIZER;   /* r156 (03-2): los setters escribian el struct entero sin lock: dos a la vez se pisaban campos (alloc de uno, user de otro) */
// The graphics pool the game installs (nv::MemoryInfo reports on it). Nothing is allocated from it on the host: the graphics layer allocates its own Metal objects
static struct { void *mem; unsigned long size; int inited; } g_nv_pool;
static pthread_mutex_t g_nv_pool_mu = PTHREAD_MUTEX_INITIALIZER;   /* r116 (04-3): Initialize/Finalize lo escribian entero mientras MemInfo/InitCheck lo leian de otros hilos */
static int nv_pool_snapshot(unsigned long *size) {
    pthread_mutex_lock(&g_nv_pool_mu);
    int inited = g_nv_pool.inited; if (size) *size = g_nv_pool.size;
    pthread_mutex_unlock(&g_nv_pool_mu);
    return inited;
}

#define WHY "NVN has been replaced wholesale with a host null device, so the driver glue layer has nothing to do"
HLE_FORCE("_ZN2nv20SetGraphicsAllocatorEPFPvmmS0_EPFvS0_S0_EPFS0_S0_mS0_ES0_", WHY "; allocator recorded in g_nv_alloc",
          void, h_nv_SetAlloc, nv_alloc_fn a, nv_free_fn f, nv_realloc_fn r, void *u) { if (!a || !f || !r) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nv::SetGraphicsAllocator with a null callback: recorded anyway"); } pthread_mutex_lock(&g_nv_alloc_mu); g_nv_alloc = (struct nv_allocator){a, f, r, u}; pthread_mutex_unlock(&g_nv_alloc_mu); }   /* r186 (03-1): callbacks nulos pisaban el allocator valido en silencio */   /* r156 (03-2) */
HLE_FORCE("_ZN2nv28SetGraphicsDevtoolsAllocatorEPFPvmmS0_EPFvS0_S0_EPFS0_S0_mS0_ES0_", WHY "; allocator recorded in g_nv_devtools_alloc",
          void, h_nv_SetDevAlloc, nv_alloc_fn a, nv_free_fn f, nv_realloc_fn r, void *u) { if (!a || !f || !r) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nv::SetGraphicsDevtoolsAllocator with a null callback: recorded anyway"); } pthread_mutex_lock(&g_nv_alloc_mu); g_nv_devtools_alloc = (struct nv_allocator){a, f, r, u}; pthread_mutex_unlock(&g_nv_alloc_mu); }   /* r186 (03-1) */   /* r156 (03-2) */
HLE_FORCE("_ZN2nv18InitializeGraphicsEPvm", WHY "; pool recorded for nv::GetGraphicsMemoryInfo", void, h_nv_Init, void *mem, unsigned long size) {
    /* r156 (03-1): mem nulo o size 0 marcaba inicializado igual:
     * InitCheck pasaba sin pool y MemInfo reportaba 0 como un pool
     * real. Sin pool no se marca (y el log, acotado: por llamada). */
    if (!mem || !size) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)   /* r163 (03-9): fetch_add int sin tope, UB al envolver */ LOG("[RED] nv::InitializeGraphics: no pool (mem %p, size %lu): not recorded", mem, size); return; }
    pthread_mutex_lock(&g_nv_pool_mu); g_nv_pool = (__typeof__(g_nv_pool)){mem, size, 1}; pthread_mutex_unlock(&g_nv_pool_mu);   /* r116 (04-3); r211 (03-1): __typeof__ */
    { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("nv::InitializeGraphics: pool %.2f MB, recorded (the host's graphics layer allocates its own)", size / 1048576.0); }   /* r156 (03-1); r163 (03-9) */
}
HLE_FORCE("_ZN2nv16FinalizeGraphicsEv", WHY, void, h_nv_Fin, void) {
    /* r184 (03-10): finalizar sin haber inicializado (o dos veces)
     * era mudo, y el Dump siguiente imprimia un pool de 0.00 MB
     * como si fuera real. */
    if (!nv_pool_snapshot(NULL)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nv::FinalizeGraphics without nv::InitializeGraphics: nothing to finalize"); }
    pthread_mutex_lock(&g_nv_pool_mu); g_nv_pool = (__typeof__(g_nv_pool)){0}; pthread_mutex_unlock(&g_nv_pool_mu); }   /* r116 (04-3); r211 (03-1): __typeof__ */
// nv::InitCheck aborts unless graphics are initialised. Its own implementation tests the SDK's flag, which nv::InitializeGraphics sets, and that runs on the host instead:
// Donkey Kong Bananza (SDK 20.5.19 Ounce) calls it from main+0xe19d04 once gameplay starts, and aborted at sdk+0x57582c. The host's record of the initialisation answers it
HLE_FORCE("_ZN2nv9InitCheckEv", WHY "; nv::InitializeGraphics recorded on the host", void, h_nv_InitCheck, void) {
    if (!nv_pool_snapshot(NULL)) die("nv::InitCheck: graphics not initialised (nv::InitializeGraphics was not called)");   /* r116 (04-3) */
}
// The Switch 2's form of the same check: nn::gs::sdk::CheckGraphicsSystemInitialized(caller name) aborts unless BootGraphicsSystem set the sdk's flag, and BootGraphicsSystem runs only
// inside the driver's nv::InitializeGraphics, which the host takes over. Mario Kart World 1.8.0's nn::camera::Initialize (in its main, main+0xcdebc0, at boot) aborted at sdk+0x46e8b8
HLE_FORCE("_ZN2nn2gs3sdk30CheckGraphicsSystemInitializedEPKcm", "the graphics system's boot is nv::InitializeGraphics, recorded on the host", void, h_gs_CheckInit, const char *who, unsigned long n) {
    /* r91: who is a guest string of n bytes; %.*s read it directly, past
     * its mapping when it ended at a page edge. Copy it bounded first. */
    if (!nv_pool_snapshot(NULL)) {   /* r116 (04-3) */
        char name[68] = "?";
        if (who && n) { size_t k = n < 64 ? (size_t)n : 64; if (!plat_mem_read((uint64_t)(uintptr_t)who, name, k)) { name[k] = 0;
            /* r144 (03-5): el nombre guest iba crudo al die(): ESC/controles
             * forjaban el log/terminal. Saneo como otros nombres guest. */
            for (size_t i = 0; name[i]; i++) if ((unsigned char)name[i] < 0x20 || (unsigned char)name[i] == 0x7f) name[i] = '?';
            /* r172 (03-4): pasado de 64 bytes (o con un NUL embebido)
             * el nombre se cortaba sin marca y el die() parecia
             * nombrar a otro llamante entero, como r171 (04-8). */
            size_t shown = strlen(name); if (n > 64 || shown < k) memcpy(name + shown, "...", 4);
        } else memcpy(name, "?", 2); }
        die("%s: the graphics system is not booted (nv::InitializeGraphics was not called)", name);
    }
}
// nv::MemoryInfo is 64-bit counters, the SDK fills them from sign-extended 32-bit driver counters. Its size follows the SDK: 0x20 bytes (four counters) on SDK 10 and older,
// 0x40 bytes from SDK 11 on (where the SDK zeroes all 0x40 when nv is not initialised). Writing 0x40 on an old SDK overran the caller's record by 32 bytes (Hyrule Warriors:
// Definitive Edition, SDK 3.5.1). Its own implementation reads the NV driver object, which the host never creates, so it faults: Well Dweller crashed there (sdk+0x4656c8,
// x0 = 0) while reporting video memory at startup. Report the pool the game installed, with nothing used from it
HLE_FORCE("_ZN2nv21GetGraphicsMemoryInfoEPNS_10MemoryInfoE", WHY "; pool figures from nv::InitializeGraphics, no driver statistics", void, h_nv_MemInfo, uint64_t *out) {
    if (!out) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nv::GetGraphicsMemoryInfo with no out: nothing delivered"); return; }   /* r186 (03-2): out nulo mudo, a diferencia del no escribible (r159) */
    /* r116 (04-3): record compuesto en el host y copia acotada; en sitio,
     * un record que cruza el final de pagina tumbaba el host. */
    uint8_t rec[0x40] = {0};
    size_t rec_n = DM_SDK_OLD(dm_sdk_major()) ? 0x20 : 0x40;
    unsigned long pool_size = 0;
    /* [0] total, [1] used (0), [2] free: within the four counters of both sizes. */
    if (nv_pool_snapshot(&pool_size)) { uint64_t sz = pool_size; memcpy(rec, &sz, 8); memcpy(rec + 16, &sz, 8); }
    /* r159 (03-1): la entrega no aterrizaba y se callaba: el guest
     * leia su record rancio como las cifras del pool. */
    if (plat_mem_write((uint64_t)(uintptr_t)out, rec, rec_n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)   /* r163 (03-9) */ LOG("[RED] nv::GetGraphicsMemoryInfo: the record is not writable"); }
}
HLE_FORCE("_ZN2nv22DumpGraphicsMemoryInfoEv", WHY "; the dump goes to the host log", void, h_nv_Dump, void) {
    unsigned long pool_size = 0; int inited = nv_pool_snapshot(&pool_size);   /* r116 (04-3); r184 (03-10) */
    { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)
        if (inited) LOG("nv::DumpGraphicsMemoryInfo: pool %.2f MB, 0 used (host graphics layer)", pool_size / 1048576.0);
        else LOG("[RED] nv::DumpGraphicsMemoryInfo: graphics not initialised, there is no pool to dump"); }   /* r156 (03-1): log por llamada guest; r163 (03-9) */
}
