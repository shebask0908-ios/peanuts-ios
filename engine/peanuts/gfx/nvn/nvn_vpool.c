// Virtual and sparse memory pools: MapVirtual, vm_remap aliasing, mapped runs, per-run shadow copies, the sparse API the replay reads, nvn_host_readable
//
// Coherence (corrige-todo 02): this is nxnative's vpool_map/shadow/runs mechanism (upstream/nxnative/dm/gfx/nvn/hle_nvn.c, the sparse
// sections) ported whole onto the Peanuts NVN layer, replacing the tanda-32 page-table-only design whose shadow_* answered
// truthfully "none" and whose GPU buffers at virtual sparse addresses did not resolve to physical pages. Now:
//   - a host-page-aligned mapping vm_remaps the physical pages into the reservation (zero copy, CPU and GPU see the same bytes)
//     and its mapped run is registered with Metal (mtl_pool_replace), so a buffer bound at the virtual address resolves;
//   - a 4 KiB mapping whose physical source is misaligned under the 16 KiB host page becomes a per-run shadow copy in the
//     reservation: CPU writes to the physical pages sync in at submission start (nvn_shadow_sync, dirty-tracked), GPU writes
//     write back to the physical pages at completion through a RW vm_remap alias (nvn_shadow_writeback), with lazy per-page
//     snapshots so concurrent CPU/GPU writes in one host page do not clobber each other;
//   - unmaps keep their pages until the work that may use them completes (vunmap_defer), then return inaccessible pages;
//   - a mapping beyond the reservation (iOS: 1 GiB, as upstream) stays in the 4 KiB page table only: textures read it through
//     nvn_sparse_copy/pages, the GPU cannot address it directly (logged once, as upstream).
// Adaptations from upstream, nothing else: pthread mutex for os_unfair_lock, weak mtl_* (absent backend = no registration,
// fences read 0, never a faked completion), vp_alias_* for the two vm_remap sites (Apple: vm_remap via <mach/mach.h> from
// plat.h; the Linux harness registers memfd-backed physical memory and mmaps it shared -- same coherence, test only),
// vp_host_page() (getpagesize; the harness simulates 16 KiB), the Peanuts pc_use/shp_bind census in MapVirtual, and the
// stale-pool-safe vpool_at. vpool_taken/vshadow_drop_phys are called from the pool/texture/event/command-memory paths.
#include "nvn_internal.h"
uint64_t nvn_pool_live(const void *pool, unsigned *flags, int *sparse);   /* r149 (03-4): nvn_pool.c */
typedef void (*nvn_buffer_range_fn)(uint64_t addr, uint64_t size);
typedef int (*nvn_buffer_range_test)(uint64_t addr, uint64_t size);
#ifndef MIN
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#endif
static inline uint64_t vp_host_page(void) {
#ifdef VPOOL_HOST_PAGE
    return VPOOL_HOST_PAGE;
#else
    return (uint64_t)getpagesize();
#endif
}
// Metal backend (nvn_mtl.m), weak: without it nothing is registered and no fence ever completes, which only keeps pages longer.
/* r247 (02-1): en Mach-O weak a secas en una declaracion externa
 * no es referencia debil (el shim gpb ya lo documenta y usa
 * weak_import): sin backend, el enlace caia en vez de valer
 * NULL en las macros de abajo. En ELF, weak como antes. */
#if defined(__APPLE__)
#define VP_WEAK __attribute__((weak_import))
#else
#define VP_WEAK __attribute__((weak))
#endif
VP_WEAK void mtl_pool_del(const void *);
VP_WEAK void mtl_pool_replace(const void *const *, int, const void *const *, const uint64_t *, int);
VP_WEAK void mtl_pool_unaddress(const void *, uint64_t);
VP_WEAK void mtl_pool_addressed(const void *, uint64_t);
VP_WEAK void mtl_vbuf_drop_range(const void *, uint64_t);
VP_WEAK void mtl_sparse_alias_delta(int);
VP_WEAK void mtl_alias_drop_range(const void *, const void *, uint64_t, uint64_t);
VP_WEAK void mtl_finish(void);
VP_WEAK void mtl_gpu_write_wait_fence(uint64_t);
VP_WEAK uint64_t mtl_completed_fence(void);
VP_WEAK uint64_t mtl_last_fence(void);
VP_WEAK uint64_t mtl_active_fence(void);
VP_WEAK uint64_t mtl_gpu_write_fence_since(uint64_t, uint64_t, uint64_t);
#define mtl_pool_del(p) do { if (mtl_pool_del) mtl_pool_del(p); } while (0)
#define mtl_pool_replace(d, nd, a, s, na) do { if (mtl_pool_replace) mtl_pool_replace(d, nd, a, s, na); } while (0)
#define mtl_pool_unaddress(p, n) do { if (mtl_pool_unaddress) mtl_pool_unaddress(p, n); } while (0)
#define mtl_pool_addressed(p, n) do { if (mtl_pool_addressed) mtl_pool_addressed(p, n); } while (0)
#define mtl_vbuf_drop_range(p, n) do { if (mtl_vbuf_drop_range) mtl_vbuf_drop_range(p, n); } while (0)
#define mtl_sparse_alias_delta(d) do { if (mtl_sparse_alias_delta) mtl_sparse_alias_delta(d); } while (0)
#define mtl_alias_drop_range(p, b, o, n) do { if (mtl_alias_drop_range) mtl_alias_drop_range(p, b, o, n); } while (0)
#define mtl_finish() do { if (mtl_finish) mtl_finish(); } while (0)
#define mtl_gpu_write_wait_fence(f) do { if (mtl_gpu_write_wait_fence) mtl_gpu_write_wait_fence(f); } while (0)
#define mtl_completed_fence() (mtl_completed_fence ? mtl_completed_fence() : 0)
#define mtl_last_fence() (mtl_last_fence ? mtl_last_fence() : 0)
#define mtl_active_fence() (mtl_active_fence ? mtl_active_fence() : 0)
#define mtl_gpu_write_fence_since(lo, n, s) (mtl_gpu_write_fence_since ? mtl_gpu_write_fence_since(lo, n, s) : 0)
/* r146 (03-3): la tabla de shadow copies crecia con die() ante
 * mappings guest sin fin. NULL = sin crecer (la tabla vieja queda
 * intacta); el llamante descarta la entrada nueva. */
static void *grow_pool_table(void *table, size_t *cap, size_t elem_size, size_t initial, const char *name) {
    if (*cap > SIZE_MAX / elem_size / 2) { LOG("[RED] %s table: capacity overflow; the entry is dropped", name); return NULL; }
    size_t next = *cap ? 2 * *cap : initial;
    void *grown = realloc(table, next * elem_size);
    if (!grown) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] %s table: no host memory to grow; the entry is dropped", name); return NULL; }
    *cap = next;
    return grown;
}
static _Atomic uint64_t g_unaddr_gen;   // bumped when a virtual reservation is munmapped (upstream: invalidates addressed-range caches)
// Alias backend: the same physical pages at another address, RW. Apple: vm_remap copy=FALSE (iOS: classic vm_* via plat.h).
// VPOOL_TEST_ALIAS (Linux harness only): physical memory is memfd-backed and registered; the alias is a MAP_SHARED mmap of the
// same file pages, so writes through either address are visible at the other, exactly the coherence vm_remap gives.
#if defined(__APPLE__)
static int vp_alias_fixed(uint8_t *to, const uint8_t *from, uint64_t size) {
    vm_address_t dst = (vm_address_t)to; vm_prot_t cur, max;
    return vm_remap(mach_task_self(), &dst, size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                    (vm_address_t)from, FALSE, &cur, &max, VM_INHERIT_NONE) == KERN_SUCCESS && dst == (vm_address_t)to;
}
static uint8_t *vp_alias_anywhere(const uint8_t *from, uint64_t size) {
    vm_address_t dst = 0; vm_prot_t cur, max;
    if (vm_remap(mach_task_self(), &dst, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                 (vm_address_t)from, FALSE, &cur, &max, VM_INHERIT_NONE) != KERN_SUCCESS) return NULL;
    return (uint8_t *)dst;
}
#elif defined(VPOOL_TEST_ALIAS)
struct vp_test_alias { const uint8_t *base; uint64_t len, off; int fd; };
static struct vp_test_alias g_vp_test_alias[64]; static int g_nvp_test_alias;
int vp_test_alias_register(const void *base, uint64_t len, int fd, uint64_t off) {
    if (g_nvp_test_alias >= 64) return 0;
    g_vp_test_alias[g_nvp_test_alias++] = (struct vp_test_alias){base, len, off, fd};
    return 1;
}
static const struct vp_test_alias *vp_test_alias_of(const uint8_t *from, uint64_t size, uint64_t *off) {
    for (int i = 0; i < g_nvp_test_alias; i++) {
        const struct vp_test_alias *e = &g_vp_test_alias[i];
        if (from >= e->base && (uint64_t)(from - e->base) + size <= e->len) { *off = e->off + (uint64_t)(from - e->base); return e; }
    }
    return NULL;
}
static int vp_alias_fixed(uint8_t *to, const uint8_t *from, uint64_t size) {
    uint64_t off; const struct vp_test_alias *e = vp_test_alias_of(from, size, &off);
    if (!e) return 0;
    return mmap(to, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, e->fd, (off_t)off) != MAP_FAILED;
}
static uint8_t *vp_alias_anywhere(const uint8_t *from, uint64_t size) {
    uint64_t off; const struct vp_test_alias *e = vp_test_alias_of(from, size, &off);
    if (!e) return NULL;
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, e->fd, (off_t)off);
    return p == MAP_FAILED ? NULL : p;
}
#else
static int vp_alias_fixed(uint8_t *to, const uint8_t *from, uint64_t size) { (void)to; (void)from; (void)size; return 0; }
static uint8_t *vp_alias_anywhere(const uint8_t *from, uint64_t size) { (void)from; (void)size; return NULL; }
#endif

// Virtual pool (flags 0x200): a GPU address range with no storage; MapVirtual maps pages of physical pools into it. A request is 0x28 bytes: {physical pool, physical offset, virtual offset, size, storage class}.
// Host approach: if every request can be described by one "base" (same physical pool, same physical offset - virtual offset), the virtual pool's storage points straight at that memory of the physical pool -- the same semantics as one set of physical pages on the real device,
//   and buffer addresses / Metal buffer lookups land on the block the physical pool already registered. SMBW has a single 128 MB virtual pool, mapped whole by one request onto one physical pool at offset 0.
//   Inconsistent mappings (true sparse) are not implemented: reported red, returns failure. It used to always fail: the game treated the pool as unusable, a buffer later carved from it got a null pool, and MemoryPoolGetFlags read NULL+4 and crashed
typedef struct { NVNmemoryPool *phys; int64_t poff, voff; uint64_t size; int32_t storage_class, _pad; } map_req;
_Static_assert(sizeof(map_req) == 0x28, "NVNmappingRequest");
// True sparse virtual pools (Monster Hunter Rise: RE Engine's GPU heap is one 64 GB virtual pool, built from separately allocated 4 MB physical pools mapped at offsets of their own; boot maps 45 of them
// over the first 180 MB). A virtual pool larger than the whole application pool cannot be one alias of a physical pool, so at Initialize it gets an address range of its own (reserved, inaccessible),
// and every mapping request vm_remaps the physical pool's pages over its part of that range: the virtual addresses then read and write the same memory as the physical pool, as the GPU page table does
// on hardware, and buffer / texture addresses stay CPU addresses. Each run of mapped pages is registered with the replay as a pool of its own (mtl_pool_add), rebuilt when a request joins or splits runs.
// Unmapping puts inaccessible pages back. The reservation is the pool's size, at most 64 GB on the Mac and 1 GB on iOS.
// NVN maps at 4 KB, the host aliases at its 16 KB page: a request that is not 16 KB aligned (Monster Hunter Rise's ASTC 6x6 textures, whose mip tail starts 0x81000 into the texture),
// or one beyond the reservation, cannot be aliased. So every request is also kept in a page table at 4 KB (the physical memory behind each virtual page, and the mapping generation
// that set it), and the host reads textures of a sparse pool through it (nvn_sparse_copy): such a texture is uploaded from what the table points at, with unmapped pages read as 0,
// and uploaded again only when a mapping in its range changes or the CPU writes a physical page behind it (nvn_sparse_since; the physical pools are dirty-tracked). The game fills
// its sparse textures (flag 0x20, 32 GB into the pool) that way: it writes the tiles on the CPU into 4 MB physical pools, then maps them; no GPU copy writes them
// Every virtual pool gets that range at Initialize, since the game may create its textures and buffers before mapping anything; its first mapping request then decides (MapVirtual):
// one that maps the whole pool from offset 0 keeps the alias above (Mario's pool: the range is given back), as long as no address of the range has left the host (vpool_taken: a texture,
// buffer, event or command memory made on it, an address asked for), since the alias moves the pool and those would point into the range given back; anything else makes the pool
// sparse. OCTOPATH TRAVELER (Unreal Engine 4) gives each streamed texture a virtual pool of its own (0x20000 to 0x560000 bytes, flags 0x2a1), creates the texture in it, maps its mip
// tail from a 4 MB physical pool and later the higher mips from other pages of it, after writing their texels there on the CPU: aliased, the texture had no storage (created before any
// mapping) and the later mappings were refused (`[RED] MapVirtual: non-contiguous mapping`). A pool larger than the application pool is sparse from the start
enum { VPT_LEAF = 512 };   // a page-table leaf covers 2 MB
typedef struct { const uint8_t *phys; uint64_t gen; uint32_t live, shadow; uint64_t wst; } vpte;   // live: may still be under a live GPU buffer (vunmap_defer); shadow: per-run copy in reservation (vshadow_map); wst: last copy-change stamp
struct vshadow { uint64_t voff, size; const uint8_t *src; const void *span; uint8_t *alias_base, *alias; uint64_t alias_len, stamp; uint8_t **snap; uint32_t np, snap_n; uint64_t snap_fence, snap_sub, map_done, map_active; uint8_t untracked, map_check; };   // misaligned physical mapping kept as a per-run copy; span: cached dirty-tracker range for src; alias: host RW vm_remap of physical pages (0 SIGSEGV writebacks); snap: lazy per-host-page snapshot allocated only while GPU-written, reclaimed once idle behind g_done; map_check: recheck src on submit thread when mapped while GPU work was active
struct vpool { const pool_t *pool; uint8_t *base; uint64_t len, size, top, page_top; int nrun, run_cap, taken, alias_reg; struct vrun { uint64_t lo, hi; } *run; vpte **pt; struct vlog_ent *log; _Atomic uint64_t nlog; struct vshadow *sh; size_t nsh, csh; uintptr_t sh_src_lo, sh_src_hi; };   // top: highest registered run end; page_top includes mappings kept only in the guest page table; sh_src_*: bbox (sobreaproximada) de los src de sh, r148 (03-6)
struct vlog_ent { uint64_t off, len; };   // a mapping request: the pool's change log (nvn_sparse_log_read), kept once a placement sparse texture asks for it
enum { VLOG_N = 4096 };
static struct vpool **g_vp; static int g_nvp, g_cvp, g_nvp_oversized;   // the pools with a range of their own, sorted by base, under g_vp_mu
static _Atomic int g_nvp_count;   // mirror of g_nvp for lockless fast-path checks when no sparse virtual pools exist
static _Atomic uint64_t g_vp_bbox_seq, g_vp_min_lo = UINT64_MAX, g_vp_max_hi = 0;   // seqlock-protected bounding box over all live g_vp reservations
static void vpool_bbox_update_locked(void) {   // caller holds g_vp_mu
    uint64_t lo = UINT64_MAX, hi = 0;
    for (int i = 0; i < g_nvp; i++) {
        uint64_t b = (uint64_t)(uintptr_t)g_vp[i]->base;
        uint64_t span = g_vp[i]->size > g_vp[i]->len ? g_vp[i]->size : g_vp[i]->len;
        uint64_t e = span > UINT64_MAX - b ? UINT64_MAX : b + span;
        if (b < lo) lo = b;
        if (e > hi) hi = e;
    }
    uint64_t s = atomic_load_explicit(&g_vp_bbox_seq, memory_order_relaxed);
    atomic_store_explicit(&g_vp_bbox_seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_seq_cst);   /* r81: idem seqlock ARM */
    atomic_store_explicit(&g_vp_min_lo, lo, memory_order_relaxed);
    atomic_store_explicit(&g_vp_max_hi, hi, memory_order_relaxed);
    atomic_store_explicit(&g_vp_bbox_seq, s + 2, memory_order_release);
}
static inline int vpool_outside_bbox(uint64_t lo, uint64_t hi) {
    uint64_t s1 = atomic_load_explicit(&g_vp_bbox_seq, memory_order_acquire);
    if (s1 & 1u) return 0;
    uint64_t min_lo = atomic_load_explicit(&g_vp_min_lo, memory_order_relaxed);
    uint64_t max_hi = atomic_load_explicit(&g_vp_max_hi, memory_order_relaxed);
    atomic_thread_fence(memory_order_acquire);
    uint64_t s2 = atomic_load_explicit(&g_vp_bbox_seq, memory_order_relaxed);
    return s1 == s2 && (hi <= min_lo || lo >= max_hi);
}
static pthread_mutex_t g_vp_mu = PTHREAD_MUTEX_INITIALIZER;
/* r149 (03-4): conjunto de vpool vivos por puntero, para validar un
 * vp leido de un objeto pool guest sin desreferenciarlo: antes un vp
 * forjado se escribia (vpool_taken), se liberaba (vpool_release) o
 * se mapeaba sobre el (MapVirtual) solo con el magic POOL. Hash
 * abierto con tumbas; sin memoria para crecer se apaga y la
 * validacion escanea g_vp comparando punteros. */
static struct vpool **g_vp_known; static size_t g_vp_known_cap, g_vp_known_used; static int g_vp_known_off; static uint64_t g_vp_known_seed;
static size_t vpool_known_slot(const struct vpool *v) { uint64_t x=(uint64_t)(uintptr_t)v ^ g_vp_known_seed; x^=x>>30; x*=0xbf58476d1ce4e5b9ull; x^=x>>27; x*=0x94d049bb133111ebull; x^=x>>31; return (size_t)x & (g_vp_known_cap-1); }
static void vpool_known_add(struct vpool *v) {   // caller holds g_vp_mu
    if (g_vp_known_off) return;
    if (!g_vp_known_cap || (g_vp_known_used+1)*10 >= g_vp_known_cap*7) {
        size_t vivos=0; for (size_t k=0;k<g_vp_known_cap;k++) vivos+=g_vp_known[k] && g_vp_known[k]!=(struct vpool *)1;   /* r266 (03-5) */
        size_t ncap = !g_vp_known_cap ? 128 : (vivos+1)*20<g_vp_known_cap*7 ? g_vp_known_cap : g_vp_known_cap*2;
        struct vpool **nt = calloc(ncap, sizeof *nt);
        if (!nt) { g_vp_known_off = 1; LOG8("[RED] virtual pool table: no memory to grow; validation scans the live pools"); return; }   /* r188 (03-6): apagado mudo */
        if (!g_vp_known_seed) arc4random_buf(&g_vp_known_seed, sizeof g_vp_known_seed);
        struct vpool **ot = g_vp_known; size_t ocap = g_vp_known_cap, live = 0;
        g_vp_known = nt; g_vp_known_cap = ncap;
        for (size_t k = 0; k < ocap; k++) if (ot[k] && ot[k] != (struct vpool *)1) { size_t i = vpool_known_slot(ot[k]); while (g_vp_known[i]) i = (i+1) & (g_vp_known_cap-1); g_vp_known[i] = ot[k]; live++; }
        g_vp_known_used = live; free(ot);
    }
    size_t i = vpool_known_slot(v), tomb = SIZE_MAX;
    for (size_t k = 0; k < g_vp_known_cap; k++) {
        if (g_vp_known[i] == (struct vpool *)1) { if (tomb == SIZE_MAX) tomb = i; }
        else if (!g_vp_known[i]) { size_t at = tomb != SIZE_MAX ? tomb : i; g_vp_known[at] = v; if (tomb == SIZE_MAX) g_vp_known_used++; return; }
        else if (g_vp_known[i] == v) return;
        i = (i+1) & (g_vp_known_cap-1);
    }
    if (tomb != SIZE_MAX) g_vp_known[tomb] = v; else { g_vp_known_off = 1; LOG8("[RED] virtual pool table full: validation scans the live pools"); }   /* r188 (03-6) */
}
static void vpool_known_del(struct vpool *v) {   // caller holds g_vp_mu
    if (g_vp_known_off || !g_vp_known_cap) return;
    size_t i = vpool_known_slot(v);
    for (size_t k = 0; k < g_vp_known_cap; k++) { if (!g_vp_known[i]) return; if (g_vp_known[i] == v) { g_vp_known[i] = (struct vpool *)1; return; } i = (i+1) & (g_vp_known_cap-1); }
}
static int vpool_known_locked(const struct vpool *v, const pool_t *identity) {   // caller holds g_vp_mu; no desreferencia v hasta probarlo vivo
    if (!v) return 0;
    int found = 0;
    if (!g_vp_known_off && g_vp_known_cap) {
        size_t i = vpool_known_slot(v);
        for (size_t k = 0; k < g_vp_known_cap; k++) { if (!g_vp_known[i]) break; if (g_vp_known[i] == v) { found = 1; break; } i = (i+1) & (g_vp_known_cap-1); }
    } else for (int k = 0; k < g_nvp; k++) if (g_vp[k] == v) { found = 1; break; }
    return found && (!identity || v->pool == identity);
}
static int vpool_first_ending_after(uint64_t lo) {   // caller holds g_vp_mu: first pool with base + len > lo (g_vp reservations are disjoint and sorted by base)
    int l = 0, r = g_nvp;
    while (l < r) {
        int m = l + (r - l) / 2;
        if ((uint64_t)(uintptr_t)g_vp[m]->base + g_vp[m]->len <= lo) l = m + 1;
        else r = m;
    }
    return l;
}
static struct vpool *vpool_find_locked(uint64_t a) {   // caller holds g_vp_mu: pool whose [base, base + len) contains a
    int i = vpool_first_ending_after(a);
    return (i < g_nvp && a >= (uint64_t)(uintptr_t)g_vp[i]->base) ? g_vp[i] : NULL;
}
_Atomic uint64_t g_nvn_vp_gen;   // bumped per mapping request (also read inline from nvn_mtl.m)
#define g_vp_gen g_nvn_vp_gen
// Physical pages that have backed a sparse mapping. Retain them across unmaps,
// since submitted work can still use the old Metal buffer. Grow dynamically so
// titles with hundreds of sparse mapping runs do not fall back to the
// conservative overflow rule on every ordinary CPU buffer read.
typedef struct { uint64_t lo, hi; } vp_backing_span;
static vp_backing_span *g_vp_backing;
static int g_vp_backing_n, g_vp_backing_cap;
/* r147 (03-3): spans fisicos disjuntos en orden descendente
 * insertaban desplazando la cola y se retenian para siempre:
 * O(n^2) con n de mapeos guest. Tope con fusion de pares: el uso
 * es conservador (solape = camino seguro), sobreaproximar solo
 * degrada a ese camino. */
enum { VP_BACKING_MAX = 8192 };
static void vpool_note_backing(uint64_t lo, uint64_t hi) {   // caller holds g_vp_mu
    if (g_vp_backing_n < 0 || lo >= hi) return;
    for (;;) {
    int first = 0, hi_i = g_vp_backing_n;
    while (first < hi_i) {
        int mid = first + (hi_i - first) / 2;
        if (g_vp_backing[mid].hi < lo) first = mid + 1;
        else hi_i = mid;
    }
    int end = first;
    while (end < g_vp_backing_n && g_vp_backing[end].lo <= hi) end++;
    if (first < end) {
        if (g_vp_backing[first].lo < lo) lo = g_vp_backing[first].lo;
        if (g_vp_backing[end - 1].hi > hi) hi = g_vp_backing[end - 1].hi;
    } else if (g_vp_backing_n == g_vp_backing_cap) {
        int ncap = g_vp_backing_cap ? g_vp_backing_cap * 2 : 256;
        vp_backing_span *nb = realloc(g_vp_backing, (size_t)ncap * sizeof *nb);
        if (!nb) { g_vp_backing_n = -1; return; }
        g_vp_backing = nb;
        g_vp_backing_cap = ncap;
    }
    if (first == end && g_vp_backing_n >= VP_BACKING_MAX) {
        int w = 0;
        for (int r = 0; r < g_vp_backing_n; r += 2)
            g_vp_backing[w++] = (vp_backing_span){g_vp_backing[r].lo, g_vp_backing[r + 1 < g_vp_backing_n ? r + 1 : r].hi};
        g_vp_backing_n = w;
        continue;   // reintentar sobre la tabla fusionada
    }
    memmove(g_vp_backing + first + 1, g_vp_backing + end, (size_t)(g_vp_backing_n - end) * sizeof *g_vp_backing);
    g_vp_backing[first] = (vp_backing_span){lo, hi};
    g_vp_backing_n += 1 - (end - first);
    return;
    }
}
// Every mapping request's host range [lo, hi), by its generation: the replay turns the requests since its last look into notes for the textures they overlap (nvn_sparse_notes)
enum { VNOTE_N = 8192 };
static struct { uint64_t gen, lo, hi; } g_vnote[VNOTE_N];   // under g_vp_mu
// Shadowed sparse copy writes' host virtual ranges [lo, hi) (vshadow_written -> nvn_sparse_shadow_notes)
static _Atomic uint64_t g_vsh_gen;
static struct { uint64_t gen, lo, hi; } g_vsh_note[VNOTE_N];   // under g_vp_mu
static struct vpool *vpool_of(const pool_t *o) { return o->vp; }
// An address in the pool's own range has left the host before its first mapping: an object keeps it (a texture's or event's storage, command memory) or the game was given it (a buffer
// or texture address, a map). The range then stays, so the first mapping makes the pool sparse rather than giving the range back for an alias (MapVirtual)
void vpool_taken(const pool_t *o) {
    /* r131 (03-7): vp/vmode del pool guest en sitio, con llamantes
     * que solo traen la identidad desde una foto de otro objeto. */
    pool_t oh; if (!o || plat_mem_read((uint64_t)(uintptr_t)o, &oh, sizeof oh) || oh.magic != MAGIC('P', 'O', 'O', 'L') || !oh.vp || oh.vmode != 0) return;
    pthread_mutex_lock(&g_vp_mu);
    pool_t oh2; if (!plat_mem_read((uint64_t)(uintptr_t)o, &oh2, sizeof oh2) && oh2.vp == oh.vp && oh2.vmode == 0 && vpool_known_locked(oh.vp, o)) oh.vp->taken = 1;   /* r149 (03-4): vp forjado no se escribe */
    pthread_mutex_unlock(&g_vp_mu);
}
enum { VRUN_SEG_SHIFT = 22, VRUN_SEG = 1u << VRUN_SEG_SHIFT };   // 4 MiB (= 2 x 2 MiB DMSH_GMEM_HINT_SHIFT): bounds sparse run replacement, dead-predecessor retention, and residency-set churn
uint8_t *vpool_reserve(pool_t *o, const pool_t *identity) {   // → the reserved range, or NULL; r132 (03-6): o foto host, v->pool = identidad guest
    if (!(o->flags & 0x200)) return NULL;
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE   // 1 GB: Monster Hunter Rise's buffers stay under 0x20100000 through its opening, its textures (32 GB in) are read through the page table, and 4 GB guest + 1 GB stays near the 5 GB proven on a phone
    uint64_t len = o->size < (1ull << 30) ? o->size : 1ull << 30;
#else
    uint64_t len = o->size < (64ull << 30) ? o->size : 64ull << 30;
#endif
    len = (len + vp_host_page() - 1) & ~(vp_host_page() - 1);
    void *a = MAP_FAILED;
    {   // Align reservation to VRUN_SEG (small pools: to the host page, which mmap does not guarantee everywhere) so 4 MiB-aligned MapVirtual requests land on one segment and every boundary aligns to 2 MiB gmem_map hints
        uint64_t align = len >= VRUN_SEG ? VRUN_SEG : vp_host_page();
        void *raw = mmap(NULL, len + align, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (raw != MAP_FAILED) {
            uintptr_t r = (uintptr_t)raw, al = (r + align - 1) & ~((uintptr_t)align - 1);
            if (al > r && munmap((void *)r, (size_t)(al - r))) LOG8("[RED] virtual pool alignment head could not be unmapped (errno %d)", errno);   /* r200 (03-9) */
            uintptr_t tail = (r + len + align) - (al + len);
            if (tail && munmap((void *)(al + len), (size_t)tail)) LOG8("[RED] virtual pool alignment tail could not be unmapped (errno %d)", errno);   /* r200 (03-9) */
            a = (void *)al;
        }
    }
    if (a == MAP_FAILED) a = mmap(NULL, len, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (a == MAP_FAILED) { LOG8("[RED] virtual pool %p: cannot reserve %#llx bytes of address space (errno %d)", (const void *)identity, (unsigned long long)len, errno); return NULL; }   /* r162 (03-8): logs de reserva por pool guest sin acotar (este y los tres siguientes) */
    /* r145 (03-2): el size guest manda en la tabla de paginas: uno
     * enorme (o que envuelve al sumar 2 MiB) hacia calloc imposible y
     * die(), aunque el llamante ya acepta NULL (reserva fallida).
     * Entradas sin envolver; sin memoria = deshacer la reserva y NULL. */
    uint64_t pt_n = (o->size >> 21) + ((o->size & ((2u << 20) - 1)) != 0);
    struct vpool *v = calloc(1, sizeof *v);
    if (!v || !(v->pt = calloc(pt_n ? (size_t)pt_n : 1, sizeof *v->pt))) {
        LOG8("[RED] virtual pool %p: cannot allocate the page table for %#llx bytes; no sparse range", (const void *)identity, (unsigned long long)o->size);
        if (v) { free(v->pt); free(v); }
        if (len && munmap(a, (size_t)len)) LOG8("[RED] virtual pool reservation could not be unmapped on failure (errno %d)", errno);   /* r200 (03-9) */
        return NULL;
    }
    v->pool = identity; v->base = a; v->len = len; v->size = o->size;
    pthread_mutex_lock(&g_vp_mu);
    if (g_nvp == g_cvp) {
        int cap = g_cvp ? 2 * g_cvp : 64;
        struct vpool **grown = realloc(g_vp, (size_t)cap * sizeof *g_vp);
        if (!grown) {   /* r145 (03-2): tabla llena/OOM no es die(); la tabla vieja queda intacta */
            pthread_mutex_unlock(&g_vp_mu);
            LOG8("[RED] virtual pool %p: cannot grow the sparse pool table; no sparse range", (const void *)identity);
            free(v->pt); free(v);
            if (len && munmap(a, (size_t)len)) LOG8("[RED] virtual pool reservation could not be unmapped on failure (errno %d)", errno);   /* r200 (03-9) */
            return NULL;
        }
        g_vp = grown; g_cvp = cap;
    }
    int ins = vpool_first_ending_after((uint64_t)(uintptr_t)v->base);
    memmove(g_vp + ins + 1, g_vp + ins, (size_t)(g_nvp - ins) * sizeof *g_vp);
    g_vp[ins] = v; g_nvp++; o->vp = v; vpool_known_add(v);   /* r149 (03-4) */
    if (v->size > v->len) g_nvp_oversized++;
    vpool_bbox_update_locked();
    atomic_store_explicit(&g_nvp_count, g_nvp, memory_order_release);
    o->vmode = o->size > DM_GAME_APP_POOL ? 2 : 0;
    pthread_mutex_unlock(&g_vp_mu);
    if (o->vmode == 2) LOG8("[nvn] virtual pool %p (%#llx bytes, flags %#x): sparse, own address range %p+%#llx, physical pages are remapped into it", (const void *)identity, (unsigned long long)o->size, o->flags, a, (unsigned long long)len);
    return a;
}
static void vshadow_free(struct vshadow *e);
static _Atomic uint64_t g_sh_bytes;
static _Atomic uint64_t g_sh_snap_bytes;
static _Atomic uint64_t g_sh_snap_gen = 1;
static _Atomic uint64_t g_sh_cur_fence, g_sh_cur_sub;
static void vpool_drop(pool_t *o) {   // caller holds g_vp_mu
    struct vpool *v = o->vp; if (!v) return;
    for (int k = 0; k < v->nrun; k++) mtl_pool_del(v->base + v->run[k].lo);
    if (v->alias_reg) { mtl_sparse_alias_delta(-1); v->alias_reg = 0; }
    mtl_vbuf_drop_range(v->base, v->len);
    mtl_pool_unaddress(v->base, v->len);
    atomic_fetch_add_explicit(&g_unaddr_gen, 1, memory_order_relaxed);
    /* r200 (03-9): munmap sin comprobar: si fallaba, la reserva
     * seguia mapeada y accesible con su metadata ya liberada, en
     * silencio. No se puede deshacer el drop; se dice acotado. */
    if (munmap(v->base, v->len)) LOG8("[RED] virtual pool %p+%#llx could not be unmapped (errno %d); the range stays mapped", v->base, (unsigned long long)v->len, errno);
    for (uint64_t l = 0; l < (v->size + (2u << 20) - 1) >> 21; l++) free(v->pt[l]);
    int idx = vpool_first_ending_after((uint64_t)(uintptr_t)v->base);
    if (idx < g_nvp && g_vp[idx] == v) {
        memmove(g_vp + idx, g_vp + idx + 1, (size_t)(g_nvp - 1 - idx) * sizeof *g_vp);
        g_nvp--;
    } else {
        for (int i = 0; i < g_nvp; i++) if (g_vp[i] == v) { memmove(g_vp + i, g_vp + i + 1, (size_t)(g_nvp - 1 - i) * sizeof *g_vp); g_nvp--; break; }
    }
    if (v->size > v->len && g_nvp_oversized > 0) g_nvp_oversized--;
    vpool_bbox_update_locked();
    atomic_store_explicit(&g_nvp_count, g_nvp, memory_order_release);
    for (size_t k = 0; k < v->nsh; k++) { atomic_fetch_sub(&g_sh_bytes, v->sh[k].size); vshadow_free(&v->sh[k]); }
    if (v->nsh) atomic_fetch_add_explicit(&g_sh_snap_gen, 1, memory_order_release);
    vpool_known_del(v); free(v->pt); free(v->log); free(v->run); free(v->sh); free(v); o->vp = NULL;   /* r149 (03-4) */
}
static void vunmap_run(int all); static int g_nvun;   // the deferred unmaps (below)
// Pool finalize: the reservation goes (munmap) with its runs' buffers. The GPU finishes the work submitted so far first: the buffers' deferred release keeps them alive for that
// work, but not the pages under them, and inaccessible pages under a buffer still in submitted work or in the residency set are a GPU page fault (see vunmap_defer)
void vpool_release(pool_t *o, const pool_t *identity) {
    /* r149 (03-4): vp viene de la foto de un objeto guest; sin probar
     * que es un vpool vivo de este pool no se desreferencia ni se
     * libera (antes o->vp->nrun ya leia el puntero forjado). */
    pthread_mutex_lock(&g_vp_mu);
    int known = vpool_known_locked(o->vp, identity), nrun = known ? o->vp->nrun : 0;
    pthread_mutex_unlock(&g_vp_mu);
    if (!known) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (03-10): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] virtual pool %p: vp is not a live sparse pool of it; not released", (const void *)identity); o->vp = NULL; return; }
    if (nrun) mtl_finish();
    pthread_mutex_lock(&g_vp_mu);
    if (vpool_known_locked(o->vp, identity)) { if (g_nvun) vunmap_run(0); vpool_drop(o); }
    else o->vp = NULL;
    pthread_mutex_unlock(&g_vp_mu);
}
// Mapped runs of a sparse pool: [lo, hi) sorted, disjoint, each lying inside one absolute VRUN_SEG (4 MiB) bucket so adjacent mappings or unmaps replace only the touched segment(s)
// rather than churning a gigabyte-scale run buffer in g_res and leaving multi-hundred-MB predecessors in the deferred-release queue (GitHub issue #3940). Adjacent runs inside the same
// 4 MiB bucket still merge, and every bucket boundary aligns with the 2 MiB gmem_map hint chunk so raw global memory keeps O(1) hint hits. Cross-segment direct lookups resolve via
// REACH_SPAN in nvn_mtl.m. Caller holds g_vp_mu. The runs' pools change in one step (mtl_pool_replace): an address that stays mapped must stay in a pool
static uint64_t vrun_seg_of(uintptr_t vbase, uint64_t off) { return ((uint64_t)vbase + off) >> VRUN_SEG_SHIFT; }
/* r147 (03-4): antes cada MapVirtual/Unmap reconstruia la lista
 * entera de runs (asignaciones de nrun+nseg y copia de todos):
 * mapear k runs disjuntos uno a uno era O(k^2), y sin memoria era
 * die(). Ahora solo se toca el tramo afectado (busqueda binaria,
 * fusion por segmento como antes) y se empalma en la lista con
 * capacidad geometrica; sin memoria se devuelve 0 sin tocar la
 * lista ni el replay. El desplazamiento de la cola en inserciones
 * descendentes sigue siendo O(nrun) por operacion (memmove de
 * 16 B/run), declarado parcial en el informe. */
static int vrun_set(struct vpool *v, uint64_t lo, uint64_t hi, int mapped) {
    if (lo >= hi) return 1;
    uintptr_t vbase = (uintptr_t)v->base;
    uint64_t s0 = vrun_seg_of(vbase, lo), s1 = vrun_seg_of(vbase, hi - 1);
    size_t nseg = mapped ? (size_t)(s1 - s0 + 1) : 2;
    // tramo afectado [k0, k1): runs que se fusionan (mapped) o se parten/borran (unmap)
    int k0 = 0, k1 = v->nrun;
    {   int l = 0, r = v->nrun;
        while (l < r) { int m = l + (r - l) / 2; if (v->run[m].hi < lo || (!mapped && v->run[m].hi == lo)) l = m + 1; else r = m; }
        k0 = l;
        if (mapped) while (k0 < v->nrun && v->run[k0].hi == lo && vrun_seg_of(vbase, v->run[k0].lo) != s0) k0++;
        l = k0; r = v->nrun;
        while (l < r) { int m = l + (r - l) / 2; if (v->run[m].lo < hi || (mapped && v->run[m].lo == hi && vrun_seg_of(vbase, v->run[m].lo) == s1)) l = m + 1; else r = m; }
        k1 = l;
    }
    int naff = k1 - k0;
    struct vrun *mid = malloc((nseg + 2) * sizeof *mid);
    const void **del = malloc((size_t)(naff + 1) * sizeof *del);
    const void **add = malloc((nseg + 2) * sizeof *add);
    uint64_t *asz = malloc((nseg + 2) * sizeof *asz);
    if (!mid || !del || !add || !asz) {
        free(mid); free(del); free(add); free(asz);
        LOG8("[RED] virtual pool %p: no host memory for the sparse run list; mapping not registered", (const void *)v->pool);   /* r162 (03-9): logs de runs/sombra por llamada guest sin acotar (este y los dos siguientes) */
        return 0;
    }
    int nmid = 0, nd = 0, na = 0;
    if (!mapped) {
        for (int k = k0; k < k1; k++) {
            uint64_t a = v->run[k].lo, b = v->run[k].hi;
            del[nd++] = v->base + a;
            if (a < lo) { mid[nmid++] = (struct vrun){a, lo}; add[na] = v->base + a; asz[na++] = lo - a; }
            if (b > hi) { mid[nmid++] = (struct vrun){hi, b}; add[na] = v->base + hi; asz[na++] = b - hi; }
        }
    } else {
        int k = k0;
        for (uint64_t s = s0; s <= s1; s++) {
            uint64_t slo = (s << VRUN_SEG_SHIFT) > (uint64_t)vbase ? (s << VRUN_SEG_SHIFT) - (uint64_t)vbase : 0;
            uint64_t shi = ((s + 1) << VRUN_SEG_SHIFT) - (uint64_t)vbase;
            uint64_t clo = lo > slo ? lo : slo, chi = hi < shi ? hi : shi;
            uint64_t mlo = clo, mhi = chi;
            while (k < k1) {
                uint64_t a = v->run[k].lo, b = v->run[k].hi;
                if (vrun_seg_of(vbase, a) > s) break;
                del[nd++] = v->base + a;
                if (a < mlo) mlo = a;
                if (b > mhi) mhi = b;
                k++;
            }
            mid[nmid++] = (struct vrun){mlo, mhi};
            add[na] = v->base + mlo;
            asz[na++] = mhi - mlo;
        }
    }
    int nn = v->nrun - naff + nmid;
    if (nn > v->run_cap) {
        int cap = v->run_cap ? v->run_cap : 64;
        while (cap < nn) cap *= 2;
        struct vrun *grown = realloc(v->run, (size_t)cap * sizeof *grown);
        if (!grown) {
            free(mid); free(del); free(add); free(asz);
            LOG8("[RED] virtual pool %p: no host memory to grow the sparse run list; mapping not registered", (const void *)v->pool);
            return 0;
        }
        v->run = grown; v->run_cap = cap;
    }
    if (!mapped) mtl_vbuf_drop_range(v->base + lo, hi - lo);
    if (nd || na) mtl_pool_replace(del, nd, add, asz, na);
    memmove(v->run + k0 + nmid, v->run + k1, (size_t)(v->nrun - k1) * sizeof *v->run);
    memcpy(v->run + k0, mid, (size_t)nmid * sizeof *mid);
    free(mid); free(del); free(add); free(asz);
    if (nn && !v->alias_reg) { mtl_sparse_alias_delta(1); v->alias_reg = 1; }
    if (nn > v->nrun && nn >= 1024 && !(nn & (nn - 1))) LOG("[nvn] virtual pool %p: %d separate mapped runs", (const void *)v->pool, nn);
    v->nrun = nn;
    return 1;
}
// Page table of a sparse pool (see above). Caller holds g_vp_mu
static const vpte *vpt_get(const struct vpool *v, uint64_t o) { const vpte *l = v->pt[o >> 21]; return l ? &l[(o >> 12) & (VPT_LEAF - 1)] : NULL; }
static const uint8_t *vpte_mem(const struct vpool *v, const vpte *e, uint64_t o) { return !e || !e->phys ? NULL : e->shadow ? v->base + (o & ~0xFFFull) : e->phys; }
static void vshadow_written(struct vpool *v, uint64_t lo, uint64_t hi) {   // the shadow copy changed over [lo, hi): textures over it upload again (nvn_sparse_since)
    nvn_dirty_touch(); nvn_dirty_note_sparse_write(); uint64_t st = nvn_dirty_now();
    uint64_t vlo = lo & ~0xFFFull, vhi = hi < v->size ? hi : v->size;
    if (vhi > vlo) {
        uint64_t gen = atomic_fetch_add(&g_vsh_gen, 1) + 1;
        g_vsh_note[gen % VNOTE_N].gen = gen;
        g_vsh_note[gen % VNOTE_N].lo = (uint64_t)(uintptr_t)v->base + vlo;
        g_vsh_note[gen % VNOTE_N].hi = (uint64_t)(uintptr_t)v->base + vhi;
    }
    for (uint64_t o = vlo; o < vhi; o += 0x1000) { vpte *e = (vpte *)vpt_get(v, o); if (e && e->shadow) e->wst = st; }
}
// For the address notes (nvn_mtl.m dm_gfx_addr_note, DM_CTL "addr", the crash dump): the sparse pool an address is in, whether its page is mapped, and the mapped run holding it.
// Takes g_vp_mu only if it is free (the crash dump may run with it held)
void nvn_vpool_note(uint64_t a, char *note, size_t n) {
    if (!n) return; note[0] = 0;
    if (pthread_mutex_trylock(&g_vp_mu)) { snprintf(note, n, " (sparse pools busy)"); return; }
    const struct vpool *v = vpool_find_locked(a);
    if (v) { uint64_t b = (uint64_t)(uintptr_t)v->base;
        const vpte *e = vpt_get(v, a - b); int run = -1;
        for (int r = 0; r < v->nrun; r++) if (a - b >= v->run[r].lo && a - b < v->run[r].hi) { run = r; break; }
        if (e && e->phys)
            snprintf(note, n, " sparse pool %p (+%#llx of %#llx reserved, %d runs): page mapped from physical %#llx%s, %s", (void *)v->pool, (unsigned long long)(a - b), (unsigned long long)v->len, v->nrun,
                     (unsigned long long)(uintptr_t)(e->phys + ((a - b) & 0xfff)), e->shadow ? " (shadow copy)" : "", run >= 0 ? "in a mapped run" : "in no run");
        else
            snprintf(note, n, " sparse pool %p (+%#llx of %#llx reserved, %d runs): page not mapped%s, %s", (void *)v->pool, (unsigned long long)(a - b), (unsigned long long)v->len, v->nrun,
                     e && e->shadow ? " (shadow copy)" : "", run >= 0 ? "in a mapped run" : "in no run"); }
    pthread_mutex_unlock(&g_vp_mu);
}
// An address in a sparse pool's reservation whose page nothing is mapped to: the GPU reads such a page as 0 and drops stores to it (a buffer bound there is the zero buffer, nvn_mtl.m)
int nvn_vpool_unmapped(uint64_t a) {
    if (!atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return 0;
    if (a < UINT64_MAX && vpool_outside_bbox(a, a + 1)) return 0;
    int r = 0; pthread_mutex_lock(&g_vp_mu);
    if (!g_nvp_oversized) {
        const struct vpool *v = vpool_find_locked(a);
        if (v) { uint64_t b = (uint64_t)(uintptr_t)v->base; if (a - b < v->size) { const vpte *e = vpt_get(v, a - b); r = !e || !e->phys; } }
    } else {
        for (int i = 0; i < g_nvp; i++) { const struct vpool *v = g_vp[i]; uint64_t b = (uint64_t)(uintptr_t)v->base;
            if (a < b || a - b >= v->size) continue;
            const vpte *e = vpt_get(v, a - b); r = !e || !e->phys; break; }
    }
    pthread_mutex_unlock(&g_vp_mu); return r;
}
/* r147 (03-8): un MapVirtual guest enorme asignaba leaves de la
 * tabla de paginas dentro de vpt_set y sin memoria era die(), con
 * el alias ya puesto. Las leaves se pre-reservan antes de tocar
 * nada (vpool_map) y vpt_set ya no muere: sin leaf, la pagina
 * queda sin mapear en la tabla y se loguea una vez. */
static int vpt_ensure(struct vpool *v, uint64_t voff, uint64_t size) {
    for (uint64_t o = voff & ~0x1FFFFFull; o < voff + size; o += 2u << 20) {
        vpte **l = &v->pt[o >> 21];
        if (!*l && !(*l = calloc(VPT_LEAF, sizeof **l))) return 0;
        if (o > UINT64_MAX - (2u << 20)) break;
    }
    return 1;
}
static void vpt_set(struct vpool *v, uint64_t voff, uint64_t size, const uint8_t *phys) {
    if (phys) vpool_note_backing((uint64_t)(uintptr_t)phys, (uint64_t)(uintptr_t)phys + size);
    uint64_t gen = atomic_fetch_add(&g_vp_gen, 1) + 1;
    if (phys && voff + size > v->page_top) v->page_top = voff + size;
    g_vnote[gen % VNOTE_N].gen = gen; g_vnote[gen % VNOTE_N].lo = (uint64_t)(uintptr_t)v->base + voff; g_vnote[gen % VNOTE_N].hi = (uint64_t)(uintptr_t)v->base + voff + size;
    if (v->log) { v->log[atomic_load_explicit(&v->nlog, memory_order_relaxed) % VLOG_N] = (struct vlog_ent){voff, size}; atomic_fetch_add_explicit(&v->nlog, 1, memory_order_release); }
    for (uint64_t o = 0; o < size; o += 0x1000) {
        vpte **l = &v->pt[(voff + o) >> 21];
        if (!*l && !phys) continue;   // never mapped: stays unmapped
        if (!*l && !(*l = calloc(VPT_LEAF, sizeof **l))) {
            static _Atomic int said;
            if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
                LOG("[RED] sparse pool page table: no host memory for a leaf; those pages stay unmapped in the table");
            continue;
        }
        vpte *e = &(*l)[((voff + o) >> 12) & (VPT_LEAF - 1)]; *e = (vpte){phys ? phys + o : NULL, gen, phys ? 1u : e->live};
    }
}
// No page under a live buffer changes. A sparse run is a zero-copy buffer over the pages vm_remap put in its range, and the buffer keeps the pages it was made over, not
// the address: a run's buffer leaves the replay at once (vrun_set) but lives on in submitted work and the residency set until its deferred release, at the fence after the
// last commit. So an unmap keeps its pages until that fence has completed and only then makes them inaccessible (unless a newer request has mapped them since: the page
// table's generation moved on), and a mapping over pages mapped before waits for the GPU first (vpool_overwrites). Before, pages changed at once under live buffers: the GPU
// then read or wrote the old physical pages, which the game may have mapped elsewhere since (PRAGMATA: indirect dispatch counts read as another effect's floats, a hung
// GPU, and a render-command list overwritten under the game). After uncraftablexd's sparse safe mode (PR #1407). Caller holds g_vp_mu; the queue is worked through
// on later MapVirtual calls and at pool finalize
enum { VUNMAP_N = 4096 };
static struct { struct vpool *v; uint64_t off, len, gen, fence; } g_vun[VUNMAP_N];
static _Atomic uint64_t g_vp_kept, g_vp_waits, g_vp_released, g_vp_unmap_lost;
static void vunmap_defer(struct vpool *v, uint64_t off, uint64_t len) {
    if (g_nvun == VUNMAP_N) { atomic_fetch_add(&g_vp_unmap_lost, 1); return; }   // full: these pages stay kept (safe; a later mapping over them waits)
    g_vun[g_nvun++] = (__typeof__(g_vun[0])){v, off, len, atomic_load(&g_vp_gen), mtl_last_fence() + 1};
}
static void vunmap_run(int all) {   // caller holds g_vp_mu; all: the pool is going (the GPU has finished, see vpool_release)
    uint64_t done = mtl_completed_fence(), pg = vp_host_page();
    for (int i = 0; i < g_nvun; ) {
        if (!all && g_vun[i].fence > done) { i++; continue; }
        struct vpool *v = g_vun[i].v; uint64_t off = g_vun[i].off, len = g_vun[i].len, gen = g_vun[i].gen;
        int alive = 0; for (int k = 0; k < g_nvp && !alive; k++) alive = g_vp[k] == v;
        g_vun[i] = g_vun[--g_nvun];
        if (!alive) continue;
        for (uint64_t a = (off + pg - 1) & ~(pg - 1); a + pg <= off + len && a + pg <= v->len; a += pg) {   // whole host pages only, none mapped since
            int ok = 1; for (uint64_t q = 0; q < pg && ok; q += 0x1000) { const vpte *e = vpt_get(v, a + q); ok = !e || (!e->phys && e->gen <= gen); }
            if (!ok) continue;
            if (mmap(v->base + a, pg, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) == MAP_FAILED) continue;
            for (uint64_t q = 0; q < pg; q += 0x1000) { vpte *e = (vpte *)vpt_get(v, a + q); if (e) e->live = 0; }
            atomic_fetch_add(&g_vp_released, 1);
        }
    }
}
// Per-run shadow copies for misaligned sparse mappings (4 KB Switch physical source under a 16 KB host page, e.g. Immortals Fenyx Rising).
// Where the virtual range [v->base + voff, +size) is host-page aligned but ph->mem + poff is only 4 KB aligned, Apple Silicon's 16 KB MMU cannot vm_remap it directly.
// Each such request gets anonymous memory in the reservation over its own range and joins the normal run table (vrun_set; resource_vis includes MTL4VisibilityOptionResourceAlias
// for sparse pools so replaced run buffers stay ordered on Metal 4). Unmaps go through normal vrun_set + vunmap_defer, freeing pages and returning zeros.
// Coherence: CPU writes to physical pages are dirty-tracked and synced at submission replay start (nvn_shadow_sync); GPU writes back into physical memory use a zero-copy RW vm_remap
// alias (0 SIGSEGV writeback faults, guest PROT_READ stays intact) and lazily allocate per-host-page snapshots only on GPU-written pages so concurrent CPU/GPU writes in the same host
// page never clobber each other while static assets use 0 snapshot RAM. Caller holds g_vp_mu unless noted.
static uint8_t *vshadow_phys_alias(const uint8_t *src, uint64_t size, uint8_t **base_out, uint64_t *len_out) {
    uint64_t pg = vp_host_page();
    uintptr_t lo = (uintptr_t)src & ~(uintptr_t)(pg - 1), hi = ((uintptr_t)src + size + pg - 1) & ~(uintptr_t)(pg - 1);
    uint8_t *to = vp_alias_anywhere((const uint8_t *)lo, hi - lo);
    if (!to) { *base_out = NULL; *len_out = 0; return (uint8_t *)src; }
    if (mprotect(to, hi - lo, PROT_READ | PROT_WRITE)) {
        // The alias kept the source's protection (e.g. a pool whose max
        // protection has no write): writing back through it would fault
        // unclaimed. Fall back to the source itself, as when the remap
        // failed, and drop the alias.
        static _Atomic int nred;
        if (atomic_load(&nred) < 8 && atomic_fetch_add(&nred, 1) < 8 /* r164 (03-10): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] shadow alias of %#lx+%#zx is not writable (errno %d): writeback goes to the source", (unsigned long)lo, (size_t)(hi - lo), errno);
#if defined(__APPLE__)
        if (vm_deallocate(mach_task_self(), (vm_address_t)to, (vm_size_t)(hi - lo)) != KERN_SUCCESS) LOG8("[RED] shadow alias could not be deallocated");   /* r200 (03-9) */
#else
        if (munmap(to, hi - lo)) LOG8("[RED] shadow alias could not be unmapped (errno %d)", errno);   /* r200 (03-9) */
#endif
        *base_out = NULL; *len_out = 0; return (uint8_t *)src;
    }
    *base_out = to; *len_out = hi - lo;
    return to + ((uintptr_t)src - lo);
}
static uint32_t vshadow_npages(const uint8_t *src, uint64_t size) {
    uint64_t pg = vp_host_page();
    uintptr_t lo = (uintptr_t)src & ~(uintptr_t)(pg - 1), hi = ((uintptr_t)src + size + pg - 1) & ~(uintptr_t)(pg - 1);
    return (uint32_t)((hi - lo) / pg);
}
static _Atomic uint32_t g_sh_untracked, g_sh_map_check;
static void vshadow_snap_drop(struct vshadow *e, uint64_t pg) {   // caller holds g_vp_mu
    if (!e->snap) return;
    uint64_t bytes = (uint64_t)e->np * sizeof *e->snap + (uint64_t)e->snap_n * pg;
    for (uint32_t p = 0; p < e->np; p++) free(e->snap[p]);
    free(e->snap); e->snap = NULL; e->snap_n = 0; e->snap_fence = 0; e->snap_sub = 0;
    atomic_fetch_sub_explicit(&g_sh_snap_bytes, bytes, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_sh_snap_gen, 1, memory_order_release);
}
static void vshadow_free(struct vshadow *e) {
    if (e->untracked) { atomic_fetch_sub(&g_sh_untracked, 1); e->untracked = 0; }
    if (e->map_check) { atomic_fetch_sub_explicit(&g_sh_map_check, 1, memory_order_release); e->map_check = 0; }
    vshadow_snap_drop(e, vp_host_page());
    if (e->alias_base) { if (munmap(e->alias_base, e->alias_len)) LOG8("[RED] shadow alias %p+%#zx could not be unmapped (errno %d); the range stays mapped", e->alias_base, e->alias_len, errno); e->alias_base = NULL; e->alias_len = 0; }   /* r200 (03-9): idem el alias */
}
static struct vshadow vshadow_slice(const struct vshadow *orig, uint64_t voff, uint64_t size) {
    uint64_t pg = vp_host_page();
    const uint8_t *src = orig->src + (voff - orig->voff);
    uint8_t *abase = NULL; uint64_t alen = 0;
    uint8_t *alias = vshadow_phys_alias(src, size, &abase, &alen);
    uint32_t np = vshadow_npages(src, size), snap_n = 0;
    uint8_t **snap = NULL;
    if (orig->snap) {
        uintptr_t obase = (uintptr_t)orig->src & ~(uintptr_t)(pg - 1), nbase = (uintptr_t)src & ~(uintptr_t)(pg - 1);
        for (uint32_t p = 0; p < np; p++) {
            uint32_t op = (uint32_t)((nbase + (uintptr_t)p * pg - obase) / pg);
            if (op < orig->np && orig->snap[op]) {
                /* r146 (03-4): snapshot sin memoria era die() en un
                 * MapVirtual guest; la pieza queda sin snapshot
                 * (como una nunca armada), no muere el proceso. */
                if (!snap && !(snap = calloc(np, sizeof *snap))) break;
                if (!(snap[p] = malloc(pg))) continue;
                memcpy(snap[p], orig->snap[op], pg);
                snap_n++;
            }
        }
        if (snap) atomic_fetch_add_explicit(&g_sh_snap_bytes, (uint64_t)np * sizeof *snap + (uint64_t)snap_n * pg, memory_order_relaxed);
    }
    if (orig->untracked) atomic_fetch_add(&g_sh_untracked, 1);
    if (orig->map_check) atomic_fetch_add_explicit(&g_sh_map_check, 1, memory_order_release);
    return (struct vshadow){voff, size, src, orig->span, abase, alias, alen, orig->stamp, snap, np, snap_n, snap ? orig->snap_fence : 0, snap ? orig->snap_sub : 0, orig->map_done, orig->map_active, orig->untracked, orig->map_check};
}
// Shadows are disjoint and sorted by virtual offset. Start at the first one
// ending past lo so a small GPU write need not scan the whole pool.
static size_t vshadow_first(const struct vpool *v, uint64_t lo) {
    size_t first = 0, last = v->nsh;
    while (first < last) {
        size_t mid = first + (last - first) / 2;
        const struct vshadow *e = &v->sh[mid];
        if (e->voff + e->size <= lo) first = mid + 1;
        else last = mid;
    }
    return first;
}
static int vshadow_room(struct vpool *v) {   /* r146 (03-3): 0 = sin hueco ni memoria */
    if (v->nsh < v->csh) return 1;
    struct vshadow *grown = grow_pool_table(v->sh, &v->csh, sizeof *v->sh, 64, "sparse pool copy");
    if (!grown) return 0;
    v->sh = grown;
    return 1;
}
static void vshadow_add(struct vpool *v, struct vshadow entry) {
    size_t at = vshadow_first(v, entry.voff);
    if (!vshadow_room(v)) { vshadow_free(&entry); return; }   /* r146 (03-3): sin registro, no die(); el alias/snapshot de la entrada se suelta */
    /* r148 (03-6): insercion ordenada con memmove de la cola: runs
     * shadow disjuntos en orden descendente de voff era O(nsh^2)
     * movimientos de 128 B sin tope (cada MapVirtual ya paga mmap+
     * memcpy, pero el memmove crece sin cota). Queda parcial: la
     * bbox de src de abajo si evita el escaneo global al soltar el
     * pool fisico. */
    memmove(v->sh + at + 1, v->sh + at, (v->nsh - at) * sizeof *v->sh);
    v->sh[at] = entry;
    v->nsh++;
    uintptr_t slo = (uintptr_t)entry.src, shi = slo + (uintptr_t)entry.size;
    if (shi < slo) shi = UINTPTR_MAX;
    if (!v->sh_src_hi || slo < v->sh_src_lo) v->sh_src_lo = slo;
    if (shi > v->sh_src_hi) v->sh_src_hi = shi;
}
static void vshadow_cut(struct vpool *v, uint64_t lo, uint64_t hi) {   // drop or trim shadow entries overlapping [lo, hi)
    if (lo >= hi) return;
    size_t first = vshadow_first(v, lo);
    if (first == v->nsh || v->sh[first].voff >= hi) return;
    size_t end = vshadow_first(v, hi);
    if (end < v->nsh && v->sh[end].voff < hi) end++;

    // Only the first and last overlaps can leave a piece outside the cut.
    const struct vshadow *head = &v->sh[first], *tail = &v->sh[end - 1];
    uint64_t tail_end = tail->voff + tail->size;
    int keep_head = head->voff < lo, keep_tail = tail_end > hi;
    struct vshadow left = {0}, right = {0};
    if (keep_head) left = vshadow_slice(head, head->voff, lo - head->voff);
    if (keep_tail) right = vshadow_slice(tail, hi, tail_end - hi);

    uint64_t removed = 0;
    for (size_t i = first; i < end; i++) {
        removed += v->sh[i].size;
        vshadow_free(&v->sh[i]);
    }
    size_t np = keep_head + keep_tail;
    if (np > end - first && !vshadow_room(v)) {   /* r146 (03-3): sin hueco para las dos piezas queda la de cabeza; la de cola se suelta */
        if (keep_tail) { vshadow_free(&right); right.size = 0; keep_tail = 0; np = keep_head; }
    }
    memmove(v->sh + first + np, v->sh + end, (v->nsh - end) * sizeof *v->sh);
    if (keep_head) v->sh[first] = left;
    if (keep_tail) v->sh[first + keep_head] = right;
    v->nsh = v->nsh - (end - first) + np;
    atomic_fetch_sub(&g_sh_bytes, removed - left.size - right.size);
    atomic_fetch_add_explicit(&g_sh_snap_gen, 1, memory_order_release);
}
void vshadow_drop_phys(const uint8_t *mem, uint64_t size) {   // physical pool Finalize: release any shadow entries still pointing into [mem, mem + size)
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed) || !size) return;
    /* r148 (03-6): phi y e.src+e.size podian envolver con un size
     * guest extremo y el solape salia al reves; y se escaneaban
     * todos los vpools x todos sus shadows en cada Finalize fisico
     * bajo g_vp_mu (finalizar k pools con n shadows: O(k*n)). La
     * bbox de src por vpool salta los que no solapan; solo se
     * recalcula en los escaneados. */
    uintptr_t plo = (uintptr_t)mem, phi = plo + (uintptr_t)size;
    if (phi < plo) phi = UINTPTR_MAX;
    int dropped = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp; i++) { struct vpool *v = g_vp[i];
        if (!v->nsh || (v->sh_src_hi && (v->sh_src_hi <= plo || v->sh_src_lo >= phi))) continue;
        size_t kept = 0;
        uintptr_t klo = UINTPTR_MAX, khi = 0;
        for (size_t k = 0; k < v->nsh; k++) { struct vshadow e = v->sh[k];
            uintptr_t elo = (uintptr_t)e.src, ehi = elo + (uintptr_t)e.size;
            if (ehi < elo) ehi = UINTPTR_MAX;
            if (ehi <= plo || elo >= phi) { v->sh[kept++] = e; if (elo < klo) klo = elo; if (ehi > khi) khi = ehi; continue; }
            atomic_fetch_sub(&g_sh_bytes, e.size);
            for (uint64_t o = 0; o < e.size; o += 0x1000) { vpte *pt = (vpte *)vpt_get(v, e.voff + o); if (pt) pt->shadow = 0; }
            vshadow_free(&e); dropped = 1;
        }
        v->nsh = kept;
        v->sh_src_lo = kept ? klo : 0; v->sh_src_hi = khi;
    }
    if (dropped) atomic_fetch_add_explicit(&g_sh_snap_gen, 1, memory_order_release);
    pthread_mutex_unlock(&g_vp_mu);
}
static _Atomic uint64_t g_sh_sync, g_sh_wb;
static int vshadow_covers(const struct vpool *v, uint64_t lo, uint64_t hi) {
    for (size_t i = vshadow_first(v, lo); lo < hi && i < v->nsh; i++) {
        const struct vshadow *e = &v->sh[i];
        if (e->voff > lo) return 0;
        lo = e->voff + e->size;
    }
    return lo >= hi;
}
static int vshadow_map(struct vpool *v, const map_req *r, const uint8_t *src) {   // → 1 when the request is now a per-run shadow copy
    uint64_t pg = vp_host_page(); uint8_t *to = v->base + r->voff;
    if ((uint64_t)r->voff + r->size > v->len || (((uintptr_t)to | r->size) & (pg - 1))) return 0;
    // MapVirtual waits for outstanding users before overwriting these pages.
    // If shadows already cover the span, the host pages and their Metal buffer
    // still describe the same virtual range. Replace the bytes and source only.
    const int reuse = vshadow_covers(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size);
    if (!reuse && mmap(to, r->size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) == MAP_FAILED) {
        LOG8("[RED] virtual pool %p: cannot make %#llx+%#llx a shadow copy (errno %d)", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, errno); return 0;
    }
    vpt_set(v, (uint64_t)r->voff, r->size, src);
    if (v->nsh) vshadow_cut(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size);
    uint64_t done_before = mtl_completed_fence();
    uint64_t stamp = nvn_dirty_now(); nvn_dirty_protect_shadow(src, r->size);
    const void *span = nvn_dirty_span(src, r->size);
    uint8_t untracked = !span && !nvn_dirty_tracked(src, r->size);
    if (untracked) atomic_fetch_add(&g_sh_untracked, 1);
    memcpy(to, src, r->size);
    uint64_t active_after = mtl_active_fence();
    uint8_t map_check = done_before < active_after ? 1 : 0;
    if (map_check) atomic_fetch_add_explicit(&g_sh_map_check, 1, memory_order_release);
    uint8_t *abase = NULL; uint64_t alen = 0;
    uint8_t *alias = vshadow_phys_alias(src, r->size, &abase, &alen);
    vshadow_add(v, (struct vshadow){(uint64_t)r->voff, r->size, src, span, abase, alias, alen, stamp, NULL, vshadow_npages(src, r->size), 0, 0, 0, done_before, active_after, untracked, map_check});
    atomic_fetch_add_explicit(&g_sh_snap_gen, 1, memory_order_release);
    for (uint64_t o = 0; o < r->size; o += 0x1000) { vpte *e = (vpte *)vpt_get(v, (uint64_t)r->voff + o); if (e) e->shadow = 1; }
    vshadow_written(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size);
    if (!reuse) (void)vrun_set(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size, 1);   /* r147 (03-4): sin memoria queda logueado; la sombra ya esta puesta */
    uint64_t end = (uint64_t)r->voff + r->size;
    if (end > v->top) v->top = end;
    uint64_t tot = atomic_fetch_add(&g_sh_bytes, r->size) + r->size;
    if ((tot >> 26) != ((tot - r->size) >> 26) || tot == r->size)
        LOG("[nvn] virtual pool %p: misaligned physical mapping (%#llx+%#llx from %p) kept as a per-run shadow copy (%llu MB live, %d runs)",
            (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, (const void *)src, (unsigned long long)(tot >> 20), v->nrun);
    return 1;
}
void nvn_shadow_sub_begin(uint64_t fence, uint64_t sub) {
    atomic_store_explicit(&g_sh_cur_fence, fence, memory_order_relaxed);
    atomic_store_explicit(&g_sh_cur_sub, sub, memory_order_relaxed);
}
void nvn_shadow_sub_end(void) { atomic_store_explicit(&g_sh_cur_fence, 0, memory_order_relaxed); }
uint64_t nvn_shadow_gen(void) { return atomic_load_explicit(&g_sh_snap_gen, memory_order_acquire); }
int nvn_shadow_active(void) { return atomic_load_explicit(&g_sh_bytes, memory_order_relaxed) != 0; }
void nvn_shadow_stats(uint64_t *shadow_bytes, uint64_t *snap_bytes) {
    if (shadow_bytes) *shadow_bytes = atomic_load_explicit(&g_sh_bytes, memory_order_relaxed);
    if (snap_bytes) *snap_bytes = atomic_load_explicit(&g_sh_snap_bytes, memory_order_relaxed);
}
static void vshadow_arm_entry(const struct vpool *v, struct vshadow *e, uint64_t s0, uint64_t s1) {   // caller holds g_vp_mu: lazily snapshot GPU-written host pages from v->base
    uint64_t f = atomic_load_explicit(&g_sh_cur_fence, memory_order_relaxed);
    uint64_t sub = atomic_load_explicit(&g_sh_cur_sub, memory_order_relaxed);
    if (f) {
        if (f > e->snap_fence) e->snap_fence = f;
        if (sub > e->snap_sub) e->snap_sub = sub;
    } else {
        e->snap_fence = UINT64_MAX;
    }
    if (e->snap_n == e->np) return;   // O(1): every host page of this shadow is already armed
    uint64_t pg = vp_host_page();
    uintptr_t sbase = (uintptr_t)e->src & ~(uintptr_t)(pg - 1);
    uint32_t p0 = (uint32_t)(((uintptr_t)e->src + (s0 - e->voff) - sbase) / pg);
    uint32_t p1 = (uint32_t)(((uintptr_t)e->src + (s1 - 1 - e->voff) - sbase) / pg);
    if (!e->snap) {
        /* r146 (03-4): armar el snapshot sin memoria era die() en
         * una escritura GPU guest; sin armar, como nunca tocada. */
        if (!(e->snap = calloc(e->np, sizeof *e->snap))) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] sparse pool shadow snapshot: no host memory; pages go unarmed"); return; }
        atomic_fetch_add_explicit(&g_sh_snap_bytes, (uint64_t)e->np * sizeof *e->snap, memory_order_relaxed);
    }
    for (uint32_t p = p0; p <= p1 && p < e->np; p++) {
        if (e->snap[p]) continue;
        if (!(e->snap[p] = malloc(pg))) continue;   /* r146 (03-4): esa pagina queda sin armar */
        e->snap_n++;
        atomic_fetch_add_explicit(&g_sh_snap_bytes, pg, memory_order_relaxed);
        uintptr_t plo = sbase + (uintptr_t)p * pg, phi = plo + pg;
        memcpy(e->snap[p], e->alias_base ? e->alias_base + (size_t)p * pg : (const uint8_t *)plo, pg);
        uintptr_t ov0 = plo > (uintptr_t)e->src ? plo : (uintptr_t)e->src;
        uintptr_t ov1 = phi < (uintptr_t)e->src + e->size ? phi : (uintptr_t)e->src + e->size;
        if (ov0 < ov1) memcpy(e->snap[p] + (ov0 - plo), v->base + e->voff + (ov0 - (uintptr_t)e->src), ov1 - ov0);
    }
}
// Arm lazy snapshots for [a, a + n) when a GPU write or completion report targets a shadowed sparse page. → 1 if any shadowed page was hit.
int nvn_shadow_arm(uint64_t a, uint64_t n) {
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed) || !n) return 0;
    uint64_t end = n > UINT64_MAX - a ? UINT64_MAX : a + n;
    int hit = 0; pthread_mutex_lock(&g_vp_mu);
    for (int i = vpool_first_ending_after(a); i < g_nvp; i++) { struct vpool *v = g_vp[i]; uint64_t b = (uint64_t)(uintptr_t)v->base;
        if (b >= end) break;
        if (!v->nsh || a >= b + v->size) continue;
        uint64_t lo = a > b ? a - b : 0, hi = end - b < v->size ? end - b : v->size;
        for (size_t k = vshadow_first(v, lo); k < v->nsh && v->sh[k].voff < hi; k++) {
            struct vshadow *e = &v->sh[k];
            uint64_t s0 = lo > e->voff ? lo : e->voff, s1 = hi < e->voff + e->size ? hi : e->voff + e->size;
            vshadow_arm_entry(v, e, s0, s1); hit = 1;
        }
    }
    pthread_mutex_unlock(&g_vp_mu); return hit;
}
// Batched arming for sorted disjoint raw-global-memory intervals: acquires g_vp_mu once and walks vpools in tandem.
// Only ranges with arm_flags[j] != 0 arm snapshots; cold ranges still report overlap (return 1) so completion inspects their GPU write log.
int nvn_shadow_arm_gml(const uint64_t *los, const uint64_t *his, const uint8_t *arm_flags, int nr) {
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed) || nr <= 0) return 0;
    int hit = 0, r = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp && r < nr; i++) {
        struct vpool *v = g_vp[i];
        if (!v->nsh) continue;
        uint64_t b = (uint64_t)(uintptr_t)v->base, ve = b + v->len;
        while (r < nr && his[r] <= b) r++;
        for (int j = r; j < nr && los[j] < ve; j++) {
            uint64_t lo = los[j] > b ? los[j] - b : 0;
            uint64_t hi = his[j] < ve ? his[j] - b : v->len;
            if (!arm_flags[j]) {
                size_t k = vshadow_first(v, lo);
                if (k < v->nsh && v->sh[k].voff < hi) hit = 1;
            } else {
                for (size_t k = vshadow_first(v, lo); k < v->nsh && v->sh[k].voff < hi; k++) {
                    struct vshadow *e = &v->sh[k];
                    uint64_t s0 = lo > e->voff ? lo : e->voff, s1 = hi < e->voff + e->size ? hi : e->voff + e->size;
                    vshadow_arm_entry(v, e, s0, s1); hit = 1;
                }
            }
            if (his[j] <= ve) r = j + 1;
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return hit;
}
// Reclaim per-page snapshots on shadow entries whose latest armed submission has completed (snap_fence <= done) and been idle for idle_subs submissions.
// After completion, wb_locked has published all GPU writes into physical memory (e->alias == e->src), so future CPU syncs can copy directly and future GPU writes re-arm on demand.
uint64_t nvn_shadow_trim(uint64_t done, uint64_t cur_sub, uint64_t idle_subs) {
    if (!atomic_load_explicit(&g_sh_snap_bytes, memory_order_relaxed)) return 0;
    uint64_t pg = vp_host_page(), before = atomic_load_explicit(&g_sh_snap_bytes, memory_order_relaxed);
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp; i++) {
        struct vpool *v = g_vp[i];
        for (size_t k = 0; k < v->nsh; k++) {
            struct vshadow *e = &v->sh[k];
            if (!e->snap || !e->snap_fence || e->snap_fence > done) continue;
            if (idle_subs && (cur_sub < e->snap_sub || cur_sub - e->snap_sub < idle_subs)) continue;
            vshadow_snap_drop(e, pg);
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    uint64_t after = atomic_load_explicit(&g_sh_snap_bytes, memory_order_relaxed);
    return before > after ? before - after : 0;
}
static void wb_locked(uint64_t a, uint64_t n) {   // caller holds g_vp_mu
    uint64_t pg = vp_host_page(), end = n > UINT64_MAX - a ? UINT64_MAX : a + n;
    int touched = 0;
    for (int i = vpool_first_ending_after(a); i < g_nvp; i++) { struct vpool *v = g_vp[i]; uint64_t b = (uint64_t)(uintptr_t)v->base;
        if (b >= end) break;
        if (!v->nsh || a >= b + v->size) continue;
        uint64_t lo = a > b ? a - b : 0, hi = end - b < v->size ? end - b : v->size;
        for (size_t k = vshadow_first(v, lo); k < v->nsh && v->sh[k].voff < hi; k++) {
            struct vshadow *e = &v->sh[k];
            uint64_t s0 = lo > e->voff ? lo : e->voff, s1 = hi < e->voff + e->size ? hi : e->voff + e->size;
            uintptr_t sbase = (uintptr_t)e->src & ~(uintptr_t)(pg - 1);
            for (uint64_t c = s0; c < s1; ) {
                uint64_t off = c - e->voff; uintptr_t pa = (uintptr_t)e->src + off;
                uint32_t p = (uint32_t)((pa - sbase) / pg);
                uint64_t in_pg = (uint64_t)(pa - (sbase + (uintptr_t)p * pg));
                uint64_t span = pg - in_pg < s1 - c ? pg - in_pg : s1 - c;
                uint8_t *snap = (e->snap && e->snap[p]) ? e->snap[p] + in_pg : NULL;
                // An unarmed page (e.g. cold or newly learned raw-global-memory store) diffs against physical memory directly rather than arming post-write from v->base (which would drop the writeback).
                const uint8_t *base = snap ? snap : e->alias + off;
                const uint8_t *shadow = v->base + c;
                // A shader can bind a whole buffer and write only a few pages.
                // Compare once per page before checking its written chunks.
                if (span > 64 - (in_pg & 63) && !memcmp(base, shadow, span)) {
                    c += span;
                    continue;
                }
                uintptr_t wb_lo = 0, wb_hi = 0;
                for (uint64_t pos = 0; pos < span; ) {
                    uint64_t chunk = 64 - ((in_pg + pos) & 63);
                    if (chunk > span - pos) chunk = span - pos;
                    // Leave concurrent CPU writes in unchanged chunks intact.
                    if (memcmp(base + pos, shadow + pos, chunk)) {
                        memcpy(e->alias + off + pos, shadow + pos, chunk);
                        if (snap) memcpy(snap + pos, shadow + pos, chunk);
                        uintptr_t plo = (uintptr_t)e->src + off + pos, phi = plo + chunk;
                        if (!wb_hi || plo < wb_lo) wb_lo = plo;
                        if (phi > wb_hi) wb_hi = phi;
                        atomic_fetch_add(&g_sh_wb, chunk); touched = 1;
                    }
                    pos += chunk;
                }
                if (wb_hi) nvn_dirty_gpu_written(wb_lo, wb_hi - wb_lo);   // publish writeback to other textures / shadows over the same physical page (g_vp_mu -> g_slot_mu)
                c += span;
            }
        }
    }
    if (touched) {
        static _Atomic uint64_t nl; uint64_t k = atomic_fetch_add(&nl, 1) + 1;
        if (k == 1 || !(k & (k - 1))) LOG("[nvn] sparse pool shadow copies: %llu GPU writebacks to physical pages (%llu KB changed)", (unsigned long long)k, (unsigned long long)(atomic_load(&g_sh_wb) >> 10));
    }
}
void nvn_shadow_writeback(uint64_t a, uint64_t n) {
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed) || !n) return;
    // Fence completion publishes these writes to the CPU. Mapping and
    // teardown release g_vp_mu before waiting for that completion.
    pthread_mutex_lock(&g_vp_mu);
    wb_locked(a, n);
    pthread_mutex_unlock(&g_vp_mu);
}
// Sync CPU writes to physical pages behind shadowed sparse mappings at the start of each submission's replay (mtl_sub_begin)
static uint64_t g_sh_seen_sw, g_sh_seen_adds, g_sh_seen_dirty;
int nvn_shadow_pending(void) {
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed)) return 0;
    if (atomic_load_explicit(&g_sh_map_check, memory_order_acquire)) return 1;
    if (atomic_load_explicit(&g_sh_untracked, memory_order_acquire))
        return nvn_dirty_now() != g_sh_seen_dirty;
    return nvn_dirty_shadow_writes() != g_sh_seen_sw || nvn_dirty_adds() != g_sh_seen_adds;
}
void nvn_shadow_sync(void) {
    if (!atomic_load_explicit(&g_sh_bytes, memory_order_relaxed)) return;
    uint64_t sw = nvn_dirty_shadow_writes(), adds = nvn_dirty_adds();
    int untracked = atomic_load_explicit(&g_sh_untracked, memory_order_acquire) != 0;
    int mchk = atomic_load_explicit(&g_sh_map_check, memory_order_acquire) != 0;
    if (!untracked && !mchk && sw == g_sh_seen_sw && adds == g_sh_seen_adds) return;
    uint64_t pg = vp_host_page(), copied = 0, now = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (;;) {
        sw = nvn_dirty_shadow_writes(); adds = nvn_dirty_adds();
        untracked = atomic_load_explicit(&g_sh_untracked, memory_order_acquire) != 0;
        mchk = atomic_load_explicit(&g_sh_map_check, memory_order_acquire) != 0;
        if (untracked) {
            now = nvn_dirty_now();
            if (!mchk && now == g_sh_seen_dirty) { pthread_mutex_unlock(&g_vp_mu); return; }
        } else if (!mchk && sw == g_sh_seen_sw && adds == g_sh_seen_adds) {
            pthread_mutex_unlock(&g_vp_mu); return;
        }
        // Drain any in-flight GPU writes overlapping dirty or freshly mapped shadow sources before
        // copying e->src and advancing e->stamp. Drop g_vp_mu while waiting so completion writebacks cannot deadlock.
        uint64_t done = mtl_completed_fence(), wait_fence = 0;
        for (int i = 0; i < g_nvp; i++) { struct vpool *v = g_vp[i];
            for (size_t k = 0; k < v->nsh; k++) { struct vshadow *e = &v->sh[k];
                int dirty = nvn_dirty_since_cached(&e->span, e->src, e->size, e->stamp);
                if (e->map_check) {
                    uint64_t mf = mtl_gpu_write_fence_since((uint64_t)(uintptr_t)e->src, e->size, e->map_done);
                    if (mf > done && mf > wait_fence) wait_fence = mf;
                }
                if (dirty) {
                    uint64_t df = mtl_gpu_write_fence_since((uint64_t)(uintptr_t)e->src, e->size, done);
                    if (df > done && df > wait_fence) wait_fence = df;
                    if (e->snap_n < e->np) {
                        uint64_t vf = mtl_gpu_write_fence_since((uint64_t)(uintptr_t)(v->base + e->voff), e->size, done);
                        if (vf > done && vf > wait_fence) wait_fence = vf;
                    }
                }
            }
        }
        if (!wait_fence) break;
        pthread_mutex_unlock(&g_vp_mu);
        mtl_gpu_write_wait_fence(wait_fence);
        pthread_mutex_lock(&g_vp_mu);
    }
    uint64_t last_f = mtl_last_fence();
    for (int i = 0; i < g_nvp; i++) { struct vpool *v = g_vp[i];
        for (size_t k = 0; k < v->nsh; k++) { struct vshadow *e = &v->sh[k];
            int dirty = nvn_dirty_since_cached(&e->span, e->src, e->size, e->stamp);
            int map_hit = 0;
            uint64_t map_done = e->map_done;
            if (e->map_check) {
                uint64_t mf = mtl_gpu_write_fence_since((uint64_t)(uintptr_t)e->src, e->size, map_done);
                if (mf > map_done) map_hit = 1;
                if (e->map_active <= last_f) {
                    e->map_check = 0;
                    atomic_fetch_sub_explicit(&g_sh_map_check, 1, memory_order_release);
                }
            }
            if (!dirty && !map_hit) continue;
            uint64_t old = e->stamp; e->stamp = nvn_dirty_now(); nvn_dirty_protect_shadow(e->src, e->size);
            uintptr_t sbase = (uintptr_t)e->src & ~(uintptr_t)(pg - 1);
            for (uint32_t p = 0; p < e->np; p++) {
                uintptr_t plo = sbase + (uintptr_t)p * pg;
                uintptr_t lo = plo > (uintptr_t)e->src ? plo : (uintptr_t)e->src;
                uintptr_t hi = plo + pg < (uintptr_t)e->src + e->size ? plo + pg : (uintptr_t)e->src + e->size;
                int p_dirty = dirty && nvn_dirty_since_span(e->span, (const void *)lo, hi - lo, old);
                int p_map = map_hit && mtl_gpu_write_fence_since((uint64_t)lo, (uint64_t)(hi - lo), map_done) > map_done;
                if (!p_dirty && !p_map) continue;
                uint64_t o0 = lo - (uintptr_t)e->src, o1 = hi - (uintptr_t)e->src;
                if (!e->snap || !e->snap[p]) {   // CPU-only host page: direct copy, 0 snapshot RAM
                    memcpy(v->base + e->voff + o0, e->src + o0, o1 - o0); copied += o1 - o0;
                    vshadow_written(v, e->voff + o0, e->voff + o1);
                } else {   // GPU-written host page: copy only 64-byte chunks the CPU changed since snap
                    uint64_t clo = ~0ull, chi = 0;
                    for (uint64_t c = o0; c < o1; c += 64) {
                        uint64_t ce = c + 64 < o1 ? c + 64 : o1, sp_off = (lo - plo) + (c - o0);
                        if (!memcmp(e->snap[p] + sp_off, e->src + c, ce - c)) continue;
                        memcpy(e->snap[p] + sp_off, e->src + c, ce - c);
                        memcpy(v->base + e->voff + c, e->snap[p] + sp_off, ce - c);
                        copied += ce - c; if (c < clo) clo = c; chi = ce;
                    }
                    if (chi) vshadow_written(v, e->voff + clo, e->voff + chi);
                }
            }
        }
    }
    g_sh_seen_sw = sw; g_sh_seen_adds = adds;
    if (untracked) g_sh_seen_dirty = now;
    pthread_mutex_unlock(&g_vp_mu);
    if (copied) { uint64_t n = atomic_fetch_add(&g_sh_sync, 1) + 1; if (n == 1 || !(n & (n - 1))) LOG("[nvn] sparse pool shadow copies: %llu CPU syncs (last %llu KB)", (unsigned long long)n, (unsigned long long)(copied >> 10)); }
}
/* r98: (uint64_t)off + size envolvía (voff=8192, size=2^64-4096 sumaba
 * 4096) y poff negativo pasaba en la ruta alias (poff=-4096+4096=0):
 * rangos fuera del pool llegaban a la tabla de páginas / o->mem antes
 * del pool físico. Rango válido sin sumar. */
static int req_range_ok(int64_t off, uint64_t size, uint64_t total) {
    return off >= 0 && size <= total && (uint64_t)off <= total - size;
}
/* r150 (03-1): foto del pool fisico con mem/size/flags registrados
 * de pool vivo; la foto guest sola dejaba mapear desde un mem
 * mutado/forjado de un pool vivo o finalizado. */
static const pool_t *phys_snap(const void *phys, pool_t *h) {
    return phys && !plat_mem_read((uint64_t)(uintptr_t)phys, h, sizeof *h) && h->magic == MAGIC('P', 'O', 'O', 'L') &&
           nvn_pool_registered(phys, &h->mem, &h->size, &h->flags) ? h : NULL;
}
static int vpool_overwrites(const struct vpool *v, const map_req *r) {   // does a mapping request put new pages over pages mapped before? Caller holds g_vp_mu
    if (!r->phys || !req_range_ok(r->voff, r->size, v->size)) return 0;
    for (uint64_t o = 0; o < r->size; o += 0x1000) { const vpte *e = vpt_get(v, (uint64_t)r->voff + o); if (e && e->live) return 1; }
    return 0;
}
static int vpool_changes_mapping(const struct vpool *v, const map_req *r) {   // does a remap replace any currently mapped page with a different physical page? Caller holds g_vp_mu
    if (!r->phys || !req_range_ok(r->voff, r->size, v->size)) return 0;
    pool_t phh; const pool_t *ph = phys_snap(r->phys, &phh); if (!ph) return 0;   /* r131 (03-4); r150 (03-1) */
    if (!ph->mem || !req_range_ok(r->poff, r->size, ph->size)) return 0;
    const uint8_t *src = ph->mem + r->poff;
    for (uint64_t o = 0; o < r->size; o += 0x1000) {
        const vpte *e = vpt_get(v, (uint64_t)r->voff + o);
        if (e && e->phys && e->phys != src + o) return 1;
    }
    return 0;
}
// In one call, keep adjacent shadow requests together when both addresses
// advance through the same physical pool. Each request must fit on its own.
static int vshadow_batch(const struct vpool *v, const map_req *r, int n, map_req *span) {
    if (n < 2 || r->voff < 0 || r->poff < 0 || !r->size) return 1;
    pool_t phh; const pool_t *ph = phys_snap(r->phys, &phh);   /* r131 (03-4); r150 (03-1) */
    if (!ph || !ph->mem || !(ph->flags & NVN_MEMORY_POOL_FLAGS_PHYSICAL)) return 1;
    uint64_t pg = vp_host_page(), va = r->voff, pa = r->poff;
    if (((va | r->size) & (pg - 1)) || (pa & 0xFFF) || !(((uintptr_t)ph->mem + pa) & (pg - 1))) return 1;
    uint64_t limit = v->len < v->size ? v->len : v->size;
    if (va >= limit || pa >= ph->size) return 1;
    uint64_t max_size = limit - va < ph->size - pa ? limit - va : ph->size - pa;
    uint64_t size = r->size;
    if (size > max_size) return 1;
    int i = 1;
    for (; i < n; i++) {
        const map_req *next = &r[i];
        if (next->phys != r->phys || next->storage_class != r->storage_class ||
            (uint64_t)next->voff != va + size || (uint64_t)next->poff != pa + size ||
            !next->size || (next->size & (pg - 1)) || next->size > max_size - size) break;
        size += next->size;
    }
    *span = *r;
    span->size = size;
    return i;
}
static int vpool_map(struct vpool *v, const map_req *r) {   // caller holds g_vp_mu; → 0 on failure
    uint64_t pg = vp_host_page();
    if (!req_range_ok(r->voff, r->size, v->size)) { LOG8("[RED] virtual pool %p: request at %#llx+%#llx is beyond the pool's %#llx", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, (unsigned long long)v->size); return 0; }
    if (((uint64_t)r->voff | r->size | (uint64_t)r->poff) & 0xFFF) { LOG8("[RED] virtual pool %p: request %#llx+%#llx (physical offset %#llx) is not 4 KB aligned", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, (unsigned long long)r->poff); return 0; }
    /* r131 (03-4): el pool fisico guest se leia en sitio (mem/size):
     * foto host; ilegible/sin magic = no puede suministrar. */
    pool_t phh; const pool_t *ph = phys_snap(r->phys, &phh);   /* r150 (03-1) */
    if (r->phys && (!ph || !ph->mem || !req_range_ok(r->poff, r->size, ph->size))) { LOG8("[RED] virtual pool %p: physical pool %p (%#llx bytes, storage %p) cannot supply %#llx+%#llx", (const void *)v->pool, (const void *)r->phys, (unsigned long long)(ph ? ph->size : 0), (void *)(ph ? ph->mem : NULL), (unsigned long long)r->poff, (unsigned long long)r->size); return 0; }
    if (r->phys && !vpt_ensure(v, (uint64_t)r->voff, r->size)) { LOG8("[RED] virtual pool %p: no host memory for the page table of %#llx+%#llx; mapping refused", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size); return 0; }   /* r147 (03-8) */
    uint8_t *to = v->base + r->voff;
    // Not directly vm_remap-able (beyond reservation, or misaligned to host page): misaligned physical sources with host-page-aligned virtual ranges become per-run shadow copies; others stay in the page table only
    int misaligned = (uint64_t)r->voff + r->size > v->len || (((uintptr_t)to | r->size | (uint64_t)r->voff) & (pg - 1)) ||
                     (ph && (((uintptr_t)ph->mem + (uintptr_t)r->poff) & (pg - 1)));
    if (misaligned && ph && vshadow_map(v, r, ph->mem + r->poff)) return 1;
    /* r121 (03-2): el alias y su mprotect van antes de tocar la tabla
     * de paginas y las sombras: si vm_remap/mprotect fallaba, la tabla
     * ya decia «mapeado» (sparse_copy leia el fisico, unmapped decia
     * que no) sin run registrado en el replay. */
    if (!misaligned && r->phys) {
        uintptr_t from = (uintptr_t)ph->mem + (uintptr_t)r->poff;
        if (!vp_alias_fixed(to, (const uint8_t *)from, r->size)) { LOG8("[RED] virtual pool remap %#lx -> %p (%#llx bytes) failed (vm_remap/alias backend)", (unsigned long)from, (void *)to, (unsigned long long)r->size); return 0; }
        if (mprotect(to, r->size, PROT_READ | PROT_WRITE)) {
            LOG8("[RED] virtual pool alias %p+%#llx is not writable (errno %d): mapping refused", (void *)to, (unsigned long long)r->size, errno);
            return 0;
        }
    }
    vpt_set(v, (uint64_t)r->voff, r->size, ph ? ph->mem + r->poff : NULL);
    if (v->nsh) vshadow_cut(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size);
    if (misaligned) {
        static _Atomic uint64_t n; if (!atomic_fetch_add(&n, 1)) LOG("[nvn] virtual pool %p: a request %s (%s %#llx+%#llx) is kept in the page table only (later cases are not logged)",
                                                                   (const void *)v->pool, (uint64_t)r->voff + r->size > v->len ? "beyond the reservation" : "not aligned to the host page", r->phys ? "map" : "unmap", (unsigned long long)r->voff, (unsigned long long)r->size);
        return 1;
    }
    if (!r->phys) {   // unmap: the pages stay until the work that may use them has completed (see vunmap_defer); the page table says unmapped, so textures read 0 at once
        atomic_fetch_add(&g_vp_kept, 1);
        int rok = vrun_set(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size, 0);
        vunmap_defer(v, (uint64_t)r->voff, r->size); return rok;   /* r147 (03-4) */
    }
    if (!vrun_set(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size, 1)) return 0;   /* r147 (03-4): paginas puestas, run sin registrar: fallo declarado, no die() */
    uint64_t end = (uint64_t)r->voff + r->size;
    if (end >> 27 > v->top >> 27) LOG("[nvn] virtual pool %p: mapped up to %#llx (%d runs)", (const void *)v->pool, (unsigned long long)end, v->nrun);
    if (end > v->top) v->top = end;
    return 1;
}
NVN(nvnMemoryPoolMapVirtual, NVNboolean, NVNmemoryPool *p, int n, const NVNmappingRequest *rq) {
    if (!p || n < 0 || (n > 0 && !rq)) return 0;   /* r98 */
    pool_t *o = (pool_t *)p;
    /* r121 (03-1): el array rq guest se leia en sitio (n x 0x28) y los
     * pools virtual/fisico se desreferenciaban sin magic: un rq al final
     * de una pagina o un phys finalizado/ajeno tumbaba el host o mapeaba
     * sobre memoria rancia, y la primera llamada decidia vmode (y tiraba
     * la reserva en la ruta alias) antes de validar ninguna peticion.
     * Copia acotada, magic de ambos pools y rangos de todas
     * las peticiones antes de tocar estado. */
    /* r131 (03-4): magic/size/mem/asked/flags de los pools guest se
     * leian en sitio: fotos host acotadas (la mutacion de identidad
     * o->mem/vmode queda como residual de pool probado en
     * Initialize, r130). */
    pool_t oh; if (plat_mem_read((uint64_t)(uintptr_t)o, &oh, sizeof oh) || oh.magic != MAGIC('P', 'O', 'O', 'L')) { LOG8("[RED] MapVirtual: pool %p is not an initialized memory pool", (void *)p); return 0; }
    /* r151 (03-1): el pool virtual propio seguia con mem/size/flags
     * de la foto guest (r150 registro los fisicos): mutar size/flags
     * validaba peticiones fuera del pool y anunciaba un rango
     * forjado en mtl_pool_addressed. Campos registrados. */
    if (!nvn_pool_registered(p, &oh.mem, &oh.size, &oh.flags)) { LOG8("[RED] MapVirtual: pool %p is not a live pool", (void *)p); return 0; }   /* r149 (03-4): magic forjado no mapea */
    /* r152 (03-1): no se exigia el flag VIRTUAL registrado: un pool
     * fisico vivo entraba por la ruta alias, su mem registrado se
     * movia al storage prestado y Finalize desregistraba ese rango
     * ajeno (dirty/gpb/flushed/reback del dueno). MapVirtual es solo
     * de pools virtuales. */
    if (!(oh.flags & 0x200)) { static _Atomic unsigned said_nv; if (atomic_load_explicit(&said_nv, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_nv,1,memory_order_relaxed)<8 /* r164 (03-10): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] MapVirtual: pool %p is not a virtual pool (flags %#x); refused", (void *)p, oh.flags); return 0; }
    map_req stack_r[16], *heap_r = NULL;
    map_req *r = stack_r;
    if (n > 16) { heap_r = malloc((size_t)n * sizeof *heap_r); if (!heap_r) { LOG8("[RED] MapVirtual: %d requests do not fit host memory", n); return 0; } r = heap_r; }
    if (n && plat_mem_read((uint64_t)(uintptr_t)rq, r, (size_t)n * sizeof *r)) { LOG8("[RED] MapVirtual: the %d mapping requests at %p are not readable", n, (const void *)rq); free(heap_r); return 0; }
    for (int i = 0; i < n; i++) {
        pool_t phh; const pool_t *ph = NULL;
        ph = phys_snap(r[i].phys, &phh);   /* r150 (03-1) */
        if (r[i].phys && !ph) { LOG8("[RED] MapVirtual: request %d names physical pool %p, not an initialized memory pool", i, (const void *)r[i].phys); free(heap_r); return 0; }
        if (r[i].phys && !nvn_pool_live(r[i].phys, NULL, NULL)) { LOG8("[RED] MapVirtual: request %d names physical pool %p, not a live pool", i, (const void *)r[i].phys); free(heap_r); return 0; }   /* r149 (03-4) */
        if (ph && (!ph->mem || !req_range_ok(r[i].voff, r[i].size, oh.size) || !req_range_ok(r[i].poff, r[i].size, ph->size))) {
            LOG8("[RED] MapVirtual: request %d out of range (virtual %#llx+%#llx / pool %#llx, physical %#llx / pool %#llx)", i,
                (unsigned long long)r[i].voff, (unsigned long long)r[i].size, (unsigned long long)oh.size, (unsigned long long)r[i].poff, (unsigned long long)ph->size);
            free(heap_r); return 0;
        }
    }
    pthread_mutex_lock(&g_vp_mu);
    /* r132 (03-7): la identidad se mutaba en sitio (o->vp/vmode/mem
     * tras la foto r131): decisiones sobre la foto oh y writeback
     * acotado por campos; objeto desmapeado a mitad no tumba. */
    { pool_t fresh; if (!plat_mem_read((uint64_t)(uintptr_t)o, &fresh, sizeof fresh) && fresh.magic == MAGIC('P', 'O', 'O', 'L')) { oh = fresh; (void)nvn_pool_registered(p, &oh.mem, &oh.size, &oh.flags); } }   /* r151 (03-1): vp/vmode/asked de la foto, mem/size/flags registrados */
    if ((oh.vp && !vpool_known_locked(oh.vp, o)) || (oh.vmode == 2 && !oh.vp)) {   /* r149 (03-4): vp forjado/ausente no se desreferencia ni cae a la ruta alias */
        pthread_mutex_unlock(&g_vp_mu); free(heap_r);
        static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (03-10): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] MapVirtual: virtual pool %p has no live sparse state", (void *)p);
        return 0;
    }
    if (oh.vp && oh.vmode == 0 && n > 0) {   // the first mapping decides (see the sparse pools above)
        int whole = r[0].phys && r[0].voff == 0 && r[0].size == oh.size;
        /* r150 (03-5): si una peticion posterior no es contigua con
         * la primera, soltar la reserva y fallar en alias dejaba el
         * pool mutado; ese caso es sparse de verdad, no alias. */
        if (whole && !oh.vp->taken) {
            pool_t ph0; const pool_t *p0 = phys_snap(r[0].phys, &ph0);
            uintptr_t base0 = p0 && p0->mem ? (uintptr_t)p0->mem + (uintptr_t)r[0].poff - (uintptr_t)r[0].voff : 0;
            for (int i = 1; base0 && i < n; i++) {
                if (!r[i].phys) continue;
                pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh);
                if (!ph || !ph->mem || (uintptr_t)ph->mem + (uintptr_t)r[i].poff - (uintptr_t)r[i].voff != base0) whole = 0;
            }
            if (!base0) whole = 0;
        }
        if (whole && !oh.vp->taken) { vpool_drop(&oh); oh.mem = NULL; oh.vmode = 1; nvn_pool_set_mem(p, NULL);   /* r150 (03-1) */
            if (plat_mem_write((uint64_t)(uintptr_t)o + offsetof(pool_t, vp), &oh.vp, sizeof oh.vp) | plat_mem_write((uint64_t)(uintptr_t)o + offsetof(pool_t, mem), &oh.mem, sizeof oh.mem) | plat_mem_write((uint64_t)(uintptr_t)o + offsetof(pool_t, vmode), &oh.vmode, sizeof oh.vmode)) LOG8("[RED] MapVirtual: the alias vp/mem/vmode writeback is not writable: the guest pool keeps its sparse state"); }   /* r162 (03-1): writeback mudo */
        else {
            oh.vmode = 2;
            if (plat_mem_write((uint64_t)(uintptr_t)o + offsetof(pool_t, vmode), &oh.vmode, sizeof oh.vmode)) LOG8("[RED] MapVirtual: the sparse vmode writeback is not writable: the guest pool still reads undecided");   /* r162 (03-2): writeback mudo */
            if (whole) LOG8("[nvn] MapVirtual: virtual pool %p (%#llx bytes) gave out addresses of its own range before this first mapping: sparse, its physical pool %p's pages remapped into that range, not aliased",
                           (void *)o, (unsigned long long)oh.size, (const void *)r[0].phys);   /* r162 (03-10): log por pool guest sin acotar */
        }
    }
    struct vpool *v = oh.vmode == 2 ? vpool_of(&oh) : NULL; int ok = 1, over = 0;
    if (g_nvun) vunmap_run(0);   // pages kept by earlier unmaps whose work has completed
    if (v) {   // new pages over ones mapped before: the GPU may still use the old ones through a buffer made over them, so the submitted work finishes first (see vunmap_defer)
        for (int i = 0; i < n && !over; i++) over = vpool_overwrites(v, &r[i]);
        if (over) {
            pthread_mutex_unlock(&g_vp_mu); mtl_finish(); uint64_t w = atomic_fetch_add(&g_vp_waits, 1) + 1; pthread_mutex_lock(&g_vp_mu); v = oh.vmode == 2 ? vpool_of(&oh) : NULL;
            if (g_nvun) vunmap_run(0);
            if (w == 1 || !(w & (w - 1))) LOG("[nvn] sparse pools: %llu mapping requests over pages that may be under a live buffer waited for the GPU first (%llu unmaps deferred, %llu host pages released after their work, %d still queued, %llu kept for good: queue full)",
                                             (unsigned long long)w, (unsigned long long)atomic_load(&g_vp_kept), (unsigned long long)atomic_load(&g_vp_released), g_nvun, (unsigned long long)atomic_load(&g_vp_unmap_lost));
        }
    }
    struct vrun drop_stack[32], *drops = drop_stack;
    int ndrop = 0, drop_cap = 32;
    const void *vbase = v ? v->base : NULL;
    #define DROP_ADD(lo_, hi_) do { \
        uint64_t dlo_ = (lo_), dhi_ = (hi_); \
        if (dhi_ > dlo_) { \
            if (ndrop && dlo_ <= drops[ndrop - 1].hi && dhi_ >= drops[ndrop - 1].lo) { \
                if (dlo_ < drops[ndrop - 1].lo) drops[ndrop - 1].lo = dlo_; \
                if (dhi_ > drops[ndrop - 1].hi) drops[ndrop - 1].hi = dhi_; \
            } else { \
                if (ndrop == drop_cap) { \
                    int nc_ = drop_cap * 2; \
                    struct vrun *nb_ = drops == drop_stack ? malloc((size_t)nc_ * sizeof *nb_) : realloc(drops, (size_t)nc_ * sizeof *nb_); \
                    if (!nb_) { static _Atomic int said_drop; if (!atomic_exchange(&said_drop, 1)) LOG("[RED] sparse pool unmap: no host memory for the drop list; a range goes undropped"); } else {   /* r146 (03-5) */ \
                    if (drops == drop_stack) memcpy(nb_, drop_stack, (size_t)ndrop * sizeof *nb_); \
                    drops = nb_; drop_cap = nc_; } \
                } \
                if (ndrop < drop_cap) drops[ndrop++] = (struct vrun){dlo_, dhi_};   /* r146 (03-5): sin hueco, el rango no se anota */ \
            } \
        } \
    } while (0)
    for (int i = 0; v && i < n && ok;) {
        map_req span;
        int count = vshadow_batch(v, r + i, n - i, &span);
        if (count > 1) {
            pool_t phh; const pool_t *ph = phys_snap(span.phys, &phh);   /* r131 (03-4); r150 (03-1) */
            int chg = over && vpool_changes_mapping(v, &span);
            if (ph && ph->mem && vshadow_map(v, &span, ph->mem + span.poff)) {
                if (chg) DROP_ADD((uint64_t)span.voff, (uint64_t)span.voff + span.size);
                i += count;
                continue;
            }
        }
        int end = i + count;
        for (; i < end && ok; i++) {
            int chg = !r[i].phys || (over && vpool_changes_mapping(v, &r[i]));
            ok = vpool_map(v, &r[i]);
            if (ok && chg && r[i].voff >= 0 && r[i].size) DROP_ADD((uint64_t)r[i].voff, (uint64_t)r[i].voff + r[i].size);
        }
    }
    #undef DROP_ADD
    pthread_mutex_unlock(&g_vp_mu);
    if (v) {
        for (int d = 0; d < ndrop; d++) mtl_alias_drop_range(o, vbase, drops[d].lo, drops[d].hi - drops[d].lo);
        if (drops != drop_stack) free(drops);
        for (int i = 0; i < n; i++) { pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh); if (ph && req_range_ok(r[i].poff, r[i].size, ph->size)) pc_use((const pool_t *)r[i].phys, 'm', r[i].poff, r[i].size); }   /* r151 (03-1): campos registrados, no la foto guest */
        for (int i = 0; i < n; i++) { pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh); if (ph && ph->mem && req_range_ok(r[i].poff, r[i].size, ph->size)) shp_bind(SHK_MAP, (uint64_t)(uintptr_t)ph->mem + r[i].poff, r[i].size); }   /* r151 (03-1) */
        free(heap_r); return (NVNboolean)ok;
    }
    if (drops != drop_stack) free(drops);
    /* r150 (03-5): la ruta alias aplicaba peticion a peticion
     * (oh.mem, writeback y mtl_pool_addressed) y solo despues
     * descubria una base no contigua: una llamada que devolvia 0
     * dejaba el pool parcialmente remapeado y anunciado. Primera
     * pasada de consistencia sin tocar nada; la base se calcula en
     * uintptr_t (voff > poff formaba un puntero antes del objeto
     * fisico, UB en C). */
    uint8_t *cur_mem = oh.mem;
    for (int pass = 0; pass < 2; pass++) {
        uint8_t *want = cur_mem;
        for (int i = 0; i < n; i++) {
            if (!r[i].phys) continue;   // Unmapping (null physical pool): the host keeps the storage as is
            pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh);
            if (!ph || !ph->mem) { LOG8("[RED] MapVirtual: physical pool %p has no storage", (const void *)r[i].phys); free(heap_r); return 0; }
            if (!req_range_ok(r[i].voff, r[i].size, oh.size) || !req_range_ok(r[i].poff, r[i].size, ph->size)) { LOG8("[RED] MapVirtual: request out of range (virtual %#llx+%#llx / pool %#llx, physical %#llx / pool %#llx)", (unsigned long long)r[i].voff, (unsigned long long)r[i].size, (unsigned long long)oh.size, (unsigned long long)r[i].poff, (unsigned long long)ph->size); free(heap_r); return 0; }
            uint8_t *base = (uint8_t *)((uintptr_t)ph->mem + (uintptr_t)r[i].poff - (uintptr_t)r[i].voff);
            if (want && want != base) { LOG8("[RED] MapVirtual: non-contiguous mapping (true sparse) not implemented: virtual pool %p already maps to %p, this request wants %p", (void *)o, (void *)want, (void *)base); free(heap_r); return 0; }
            want = base;
            if (!pass) continue;
            if (!cur_mem) LOG8("[nvn] MapVirtual: the storage of virtual pool %p (%#llx bytes) points at physical pool %p + %#llx", (void *)o, (unsigned long long)oh.size, (const void *)r[i].phys, (unsigned long long)(r[i].poff - r[i].voff));
            oh.mem = base; cur_mem = base; if (plat_mem_write((uint64_t)(uintptr_t)o + offsetof(pool_t, mem), &oh.mem, sizeof oh.mem)) LOG8("[RED] MapVirtual: the alias mem writeback is not writable: the guest pool keeps its old storage");   /* r132 (03-7); r162 (03-3): writeback mudo */
            nvn_pool_set_mem(p, base);   /* r150 (03-1): el registro sigue al alias */
            // An address may have been given out before it had storage (in the pool's own reserved range). Where none was and the CPU cannot reach the pool, it holds only textures whose
            // content Metal keeps apart (tex_bytes_elsewhere), so the mapping does not put the physical pool into the raw pool table; a buffer or the pool's address given out later does.
            if (oh.asked || !(oh.flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) mtl_pool_addressed(cur_mem, oh.size);   /* r131 (03-4) */
        }
    }
    for (int i = 0; i < n; i++) { pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh); if (ph && req_range_ok(r[i].poff, r[i].size, ph->size)) pc_use((const pool_t *)r[i].phys, 'm', r[i].poff, r[i].size); }   /* r151 (03-1): campos registrados, no la foto guest */
    for (int i = 0; i < n; i++) { pool_t phh; const pool_t *ph = phys_snap(r[i].phys, &phh); if (ph && ph->mem && req_range_ok(r[i].poff, r[i].size, ph->size)) shp_bind(SHK_MAP, (uint64_t)(uintptr_t)ph->mem + r[i].poff, r[i].size); }   /* r151 (03-1) */
    free(heap_r); return 1;
}

// Whether the host can read n bytes at a guest address: outside a sparse virtual pool always; inside one only where pages are mapped (nvn_mtl.m reads multi-draw counts there)
int nvn_host_readable(uint64_t a, uint64_t n) {
    if (!atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return 1;
    uint64_t span = n ? n : 1u;
    uint64_t end = span > UINT64_MAX - a ? UINT64_MAX : a + span;
    if (vpool_outside_bbox(a, end)) return 1;
    int ok = 1; pthread_mutex_lock(&g_vp_mu);
    const struct vpool *v = vpool_find_locked(a);
    if (v) {
        uint64_t o = a - (uint64_t)(uintptr_t)v->base, cur = o, end = o + n; ok = (n == 0);
        if (n <= v->len && o <= v->len - n) {
            for (int r = 0; r < v->nrun && cur < end; r++) {
                if (v->run[r].hi <= cur) continue;
                if (v->run[r].lo > cur) break;
                cur = v->run[r].hi;
            }
            ok = cur >= end;
        }
    }
    pthread_mutex_unlock(&g_vp_mu); return ok;
}
// Sparse virtual addresses alias physical pools, so guest ranges alone cannot
// prove copy independence.
static int vpool_virtual_overlap(uint64_t lo, uint64_t hi) {   // caller holds g_vp_mu
    int i = vpool_first_ending_after(lo);
    return i < g_nvp && (uint64_t)(uintptr_t)g_vp[i]->base < hi;
}
int nvn_sparse_alias(uint64_t lo, uint64_t hi) {
    if (hi <= lo || !atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return 0;
    if (vpool_outside_bbox(lo, hi)) return 0;
    pthread_mutex_lock(&g_vp_mu);
    int r = vpool_virtual_overlap(lo, hi);
    pthread_mutex_unlock(&g_vp_mu); return r;
}
// Range-based GPU write tracking cannot prove a CPU read safe on either side
// of a sparse alias. Ordinary buffer ranges still use the normal write checks.
int nvn_sparse_read_alias(uint64_t lo, uint64_t hi) {
    if (hi <= lo || !atomic_load(&g_vp_gen)) return 0;
    pthread_mutex_lock(&g_vp_mu);
    int r = g_vp_backing_n < 0 || vpool_virtual_overlap(lo, hi);
    if (!r) {
        int first = 0, end = g_vp_backing_n;
        while (first < end) {
            int mid = first + (end - first) / 2;
            if (g_vp_backing[mid].hi <= lo) first = mid + 1;
            else end = mid;
        }
        r = first < g_vp_backing_n && g_vp_backing[first].lo < hi;
    }
    pthread_mutex_unlock(&g_vp_mu); return r;
}
// Normalize a range for byte-overlap checks. A split, unmapped or shadow
// range has no single backing span the caller can safely compare.
uint64_t nvn_sparse_backing_span(uint64_t addr, uint64_t size) {
    if (!addr || !size || size > UINT64_MAX - addr) return 0;
    if (!atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return addr;
    if (vpool_outside_bbox(addr, addr + size)) return addr;
    uint64_t result = addr;
    pthread_mutex_lock(&g_vp_mu);
    int i = vpool_first_ending_after(addr);
    if (i < g_nvp && (uint64_t)(uintptr_t)g_vp[i]->base < addr + size) {
        const struct vpool *v = g_vp[i];
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        result = 0;
        if (addr >= base && addr - base < v->size && size <= v->size - (addr - base)) {
            uint64_t off = addr - base, first = off & ~0xfffull;
            const vpte *p = vpt_get(v, first);
            if (p && p->phys && !p->shadow) {
                uint64_t phys = (uint64_t)(uintptr_t)p->phys;
                uint64_t page;
                for (page = first + 0x1000; page < off + size; page += 0x1000) {
                    const vpte *q = vpt_get(v, page);
                    if (!q || q->shadow || (uint64_t)(uintptr_t)q->phys != phys + (page - first)) break;
                }
                if (page >= off + size) result = phys + (off - first);
            }
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return result;
}
// Textures of a sparse pool, read through its page table (see the sparse pools above): whether a pool is one, a copy of a texture's bytes (unmapped pages read as 0; → bytes not mapped),
// whether its content may have changed since an upload (a mapping in its range newer than gen, or a physical page behind it written after the dirty-page stamp), and the write
// protection of the physical pages behind it (taken before an upload, as for any packaged texture)
static struct vpool *vpool_at(const void *pool, uint64_t a) {   // caller holds g_vp_mu
    // Peanuts: found by address among the live sparse pools, never only through the pool object: a texture keeps its pool's pointer and the game may finalize the
    // pool and reuse its memory while the texture is still registered (Mario Kart World m18: a stale vp was the game's new bytes and faulted). Only the reserved
    // ranges [base, base+len) are disjoint; an address past its pool's reservation (len < size: iOS reserves at most 1 GB) is matched by pool pointer, compared, never read.
    int lo = 0, hi = g_nvp;
    while (lo < hi) { int m = (lo + hi) / 2; if ((uint64_t)(uintptr_t)g_vp[m]->base <= a) lo = m + 1; else hi = m; }
    struct vpool *v = lo ? g_vp[lo - 1] : NULL, *hit = v && a < (uint64_t)(uintptr_t)v->base + v->len && a < (uint64_t)(uintptr_t)v->base + v->size ? v : NULL;
    if (hit && (const void *)hit->pool == pool) return hit;
    for (int k = 0; k < g_nvp; k++) { v = g_vp[k]; if ((const void *)v->pool == pool && a >= (uint64_t)(uintptr_t)v->base && a < (uint64_t)(uintptr_t)v->base + v->size) return v; }
    return hit;
}
/* r221 (03-1): sparse_pool/log_seq/log_read leian vp en sitio del
 * objeto guest y lo desreferenciaban (log_seq hasta escribia el
 * calloc del log en v->log) sin el registro de vivos de r149: un
 * pool forjado con magic POOL y vp arbitrario era dereferencia y
 * escritura host. Foto acotada + vpool_known_locked, como
 * vpool_taken; el vp solo se compara hasta casar. */
static struct vpool *vpool_live_of_locked(const void *pool) {   // caller holds g_vp_mu
    pool_t oh;
    if (!pool || plat_mem_read((uint64_t)(uintptr_t)pool, &oh, sizeof oh) || oh.magic != MAGIC('P', 'O', 'O', 'L')) return NULL;
    return vpool_known_locked(oh.vp, (const pool_t *)pool) ? oh.vp : NULL;
}
int nvn_sparse_pool(const void *pool) { pthread_mutex_lock(&g_vp_mu); int r = vpool_live_of_locked(pool) != NULL; pthread_mutex_unlock(&g_vp_mu); return r; }   /* r221 (03-1): era dereferencia en sitio sin lock ni registro */
uint64_t nvn_sparse_gen(void) { return atomic_load(&g_vp_gen); }
// The host ranges of the mapping requests after generation *seen, up to the current one, which *seen moves on to: → their count, or -1 when there are more than max or the record
// no longer holds them all (the caller then takes every sparse texture as changed). Under g_vp_mu, as a request's generation and range are written together
int nvn_sparse_notes(uint64_t *seen, uint64_t (*out)[2], int max) {
    pthread_mutex_lock(&g_vp_mu);
    uint64_t now = atomic_load(&g_vp_gen); int n = 0;
    if (now - *seen > (uint64_t)max || now - *seen > VNOTE_N) n = -1;
    else for (uint64_t g = *seen + 1; g <= now; g++) {
        if (g_vnote[g % VNOTE_N].gen != g) { n = -1; break; }
        out[n][0] = g_vnote[g % VNOTE_N].lo; out[n][1] = g_vnote[g % VNOTE_N].hi; n++;
    }
    *seen = now; pthread_mutex_unlock(&g_vp_mu); return n;
}
uint64_t nvn_sparse_shadow_gen(void) { return atomic_load(&g_vsh_gen); }
int nvn_sparse_shadow_notes(uint64_t *seen, uint64_t (*out)[2], int max) {
    pthread_mutex_lock(&g_vp_mu);
    uint64_t now = atomic_load(&g_vsh_gen); int n = 0;
    if (now - *seen > (uint64_t)max || now - *seen > VNOTE_N) n = -1;
    else for (uint64_t g = *seen + 1; g <= now; g++) {
        if (g_vsh_note[g % VNOTE_N].gen != g) { n = -1; break; }
        out[n][0] = g_vsh_note[g % VNOTE_N].lo; out[n][1] = g_vsh_note[g % VNOTE_N].hi; n++;
    }
    *seen = now; pthread_mutex_unlock(&g_vp_mu); return n;
}
int nvn_sparse_shadow_since(const void *pool, uint64_t a, uint64_t n, uint64_t stamp) {
    if (!n) return 0;
    pthread_mutex_lock(&g_vp_mu);
    struct vpool *v = vpool_at(pool, a);
    int hit = 0;
    if (v && v->nsh) {
        uint64_t lo = a - (uint64_t)(uintptr_t)v->base, hi = n < v->size - lo ? lo + n : v->size;
        for (size_t k = vshadow_first(v, lo); k < v->nsh && v->sh[k].voff < hi && !hit; k++) {
            uint64_t s0 = (lo > v->sh[k].voff ? lo : v->sh[k].voff) & ~0xFFFull;
            uint64_t s1 = hi < v->sh[k].voff + v->sh[k].size ? hi : v->sh[k].voff + v->sh[k].size;
            for (uint64_t o = s0; o < s1; o += 0x1000) {
                const vpte *e = vpt_get(v, o);
                if (e && e->shadow && e->wst > stamp) { hit = 1; break; }
            }
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return hit;
}
uint64_t nvn_sparse_copy(const void *pool, void *dst, uint64_t a, uint64_t n) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); uint64_t miss = 0;
    if (!v) { pthread_mutex_unlock(&g_vp_mu); memset(dst, 0, n); return n; }
    for (uint64_t p = 0, o = a - (uint64_t)(uintptr_t)v->base; p < n;) {
        uint64_t at = o + p, k = 0x1000 - (at & 0xFFF); if (k > n - p) k = n - p;
        const vpte *e = at < v->size ? vpt_get(v, at) : NULL;
        if (e && e->phys) memcpy((uint8_t *)dst + p, vpte_mem(v, e, at) + (at & 0xFFF), k); else { memset((uint8_t *)dst + p, 0, k); miss += k; }
        p += k;
    }
    pthread_mutex_unlock(&g_vp_mu); return miss;
}
// Runs of consecutive physical pages behind [a, a+n): fn on each (nonzero stops the walk and is returned), or 1 at the first page mapped after gen (gen ~0 = do not look).
// run_buffer_range gets the bytes of [a, a+n) alone, not the rest of its first and last page
static int run_written(const uint8_t *p, uint64_t n, uint64_t stamp);
static int run_buffer_range(const uint8_t *p, uint64_t n, uint64_t arg);
static int run_backing_hits(const uint8_t *p, uint64_t n, uint64_t arg);
static int vpt_walk_locked(const struct vpool *v, uint64_t a, uint64_t n, uint64_t gen, int (*fn)(const uint8_t *, uint64_t, uint64_t), uint64_t arg) {
    int r = 0;
    const uint8_t *rs = NULL, *re = NULL; uint64_t o = a - (uint64_t)(uintptr_t)v->base;
    for (uint64_t at = o & ~0xFFFull; at < o + n && at < v->size && !r; at += 0x1000) {
        const vpte *e = vpt_get(v, at);
        if (!e) { at |= (2u << 20) - 1; at -= 0xFFF; continue; }   // a leaf never mapped: skip its 2 MB
        if (gen != ~0ull && e->gen > gen) { r = 1; break; }
        if (!e->phys) continue;
        if (e->shadow) { if (fn == run_written && e->wst > arg) { r = 1; break; } continue; }   // shadow copy: its own stamp, not under physical dirty protection
        uint64_t b = 0, k = 0x1000;
        if (fn == run_buffer_range || fn == run_backing_hits) { if (at < o) b = o - at; if (k > o + n - at) k = o + n - at; }
        if (rs && e->phys + b == re) { re += k - b; continue; }
        if (rs) r = fn(rs, (uint64_t)(re - rs), arg);
        rs = e->phys + b; re = e->phys + k;
    }
    if (!r && rs) r = fn(rs, (uint64_t)(re - rs), arg);
    return r;
}
static int vpt_walk(const void *pool, uint64_t a, uint64_t n, uint64_t gen, int (*fn)(const uint8_t *, uint64_t, uint64_t), uint64_t arg) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    int r = v ? vpt_walk_locked(v, a, n, gen, fn, arg) : 1;
    pthread_mutex_unlock(&g_vp_mu); return r;
}
static int run_backing_hits(const uint8_t *p, uint64_t n, uint64_t arg) {
    nvn_buffer_range_test hits = *(nvn_buffer_range_test *)(uintptr_t)arg;
    return hits((uint64_t)(uintptr_t)p, n);
}
int nvn_sparse_backing_hits(const void *pool, uint64_t a, uint64_t n, nvn_buffer_range_test hits) {
    // The guest range covers shadow pages, which vpt_walk skips. The other pages may alias physical writes or writes through another virtual pool.
    return hits(a, n) || vpt_walk(pool, a, n, ~0ull, run_backing_hits, (uint64_t)(uintptr_t)&hits);
}
// A CPU read after a drain can compare its backing against the newer physical
// writes. The caller rejects writes through virtual mappings, and a shadow
// mapping retains the conservative wait.
int nvn_sparse_backing_address_hits(uint64_t a, uint64_t n, nvn_buffer_range_test hits) {
    if (!n || !atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return 0;
    uint64_t hi = n > UINT64_MAX - a ? UINT64_MAX : a + n;
    if (vpool_outside_bbox(a, hi)) return 0;
    int found = 0;
    pthread_mutex_lock(&g_vp_mu);
    int i = vpool_first_ending_after(a);
    if (i < g_nvp) {
        const struct vpool *v = g_vp[i];
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        if (a < base) {
            if (n > base - a) found = 1;
        } else {
            uint64_t lo = a - base;
            size_t shadow = vshadow_first(v, lo);
            found = n > v->len - lo || (shadow < v->nsh && v->sh[shadow].voff < lo + n) ||
                    vpt_walk_locked(v, a, n, ~0ull, run_backing_hits, (uint64_t)(uintptr_t)&hits);
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return found;
}
static int run_buffer_range(const uint8_t *p, uint64_t n, uint64_t arg) {
    nvn_buffer_range_fn note = *(nvn_buffer_range_fn *)(uintptr_t)arg;
    note((uint64_t)(uintptr_t)p, n); return 0;
}
// Capture physical attribution with the copy, not at completion: an unmap drops the page-table entry immediately while its Metal buffer keeps the old physical pages alive.
void nvn_buffer_write_ranges(uint64_t a, uint64_t n, nvn_buffer_range_fn note) {
    if (!n) return;
    if (!atomic_load_explicit(&g_nvp_count, memory_order_acquire)) { note(a, n); return; }
    int sparse = 0, sh = 0;
    pthread_mutex_lock(&g_vp_mu);
    struct vpool *v = NULL;
    if (!g_nvp_oversized) {
        struct vpool *cand = vpool_find_locked(a);
        if (cand && a - (uint64_t)(uintptr_t)cand->base < cand->size) v = cand;
    } else {
        for (int i = 0; i < g_nvp; i++) {
            uint64_t base = (uint64_t)(uintptr_t)g_vp[i]->base;
            if (a >= base && a - base < g_vp[i]->size) { v = g_vp[i]; break; }
        }
    }
    if (v) {
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        sparse = 1;
        uint64_t lo = a - base, hi = n < v->size - lo ? lo + n : v->size;
        for (size_t k = vshadow_first(v, lo); k < v->nsh && v->sh[k].voff < hi; k++) {
            struct vshadow *e = &v->sh[k];
            vshadow_arm_entry(v, e, lo > e->voff ? lo : e->voff, hi < e->voff + e->size ? hi : e->voff + e->size);
            sh = 1;
        }
        if (sh) { vshadow_written(v, lo, hi); note(a, n); }   // stamp shadowed pages for texture uploads and commit copy-cut on virtual range
        vpt_walk_locked(v, a, n, ~0ull, run_buffer_range, (uint64_t)(uintptr_t)&note);
    }
    pthread_mutex_unlock(&g_vp_mu);
    if (!sparse) note(a, n);
}
static _Thread_local const void *t_rw_span;   // the dirty tracker's range of the last run (nvn_dirty_since_cached)
static int run_written(const uint8_t *p, uint64_t n, uint64_t stamp) { return nvn_dirty_since_cached(&t_rw_span, p, n, stamp); }
static int run_protect(const uint8_t *p, uint64_t n, uint64_t arg) {
    nvn_dirty_protect_sparse(p, n);
    if (arg && !nvn_dirty_tracked(p, n)) *(int *)(uintptr_t)arg = 1;
    return 0;
}
int nvn_sparse_since(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp) { return vpt_walk(pool, a, n, gen, run_written, stamp); }
// Diagnostic-only breakdown of why nvn_sparse_since returned dirty (DM_NVN_REUPLOADS=1): counts 4 KB guest pages mapped, remapped past gen, shadow-written, physically written, or untracked.
int nvn_sparse_dirty_info(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp, uint32_t out[5]) {
    memset(out, 0, 5 * sizeof *out);
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    if (!v) { pthread_mutex_unlock(&g_vp_mu); return 0; }
    uint64_t o = a - (uint64_t)(uintptr_t)v->base;
    const void *span = NULL;
    for (uint64_t at = o & ~0xFFFull; at < o + n && at < v->size; at += 0x1000) {
        const vpte *e = vpt_get(v, at);
        if (!e) { at |= (2u << 20) - 1; at -= 0xFFF; continue; }
        if (gen != ~0ull && e->gen > gen) out[1]++;
        if (!e->phys) continue;
        out[0]++;
        if (e->shadow) { if (e->wst > stamp) out[2]++; continue; }
        if (!nvn_dirty_tracked(e->phys, 0x1000)) out[4]++;
        else if (nvn_dirty_since_cached(&span, e->phys, 0x1000, stamp)) out[3]++;
    }
    pthread_mutex_unlock(&g_vp_mu);
    return 1;
}
int nvn_sparse_mapped(const void *pool, uint64_t a, uint64_t n) {   // every page of [a, a+n) has memory behind it
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); int ok = v != NULL;
    for (uint64_t o = v ? (a - (uint64_t)(uintptr_t)v->base) & ~0xFFFull : 0, end = v ? a - (uint64_t)(uintptr_t)v->base + n : 0; ok && o < end; o += 0x1000) { const vpte *e = o < v->size ? vpt_get(v, o) : NULL; ok = e && e->phys; }
    pthread_mutex_unlock(&g_vp_mu); return ok;
}
int nvn_sparse_protect(const void *pool, uint64_t a, uint64_t n) {
    int untracked = 0;
    vpt_walk(pool, a, n, ~0ull, run_protect, (uint64_t)(uintptr_t)&untracked);
    return !untracked;
}
// The physical memory behind each 4 KB page of [a, a + n) of a sparse pool (a and n multiples of 4 KB): out[i] that of the page at a + i * 4 KB, NULL where nothing is mapped. 0 when a
// is in no sparse pool, else 1. nvn_mtl.m makes it a table of GPU addresses, through which the GPU gathers such a texture for an upload and stores what it writes into one (sp_pages_gpu)
int nvn_sparse_pages(const void *pool, uint64_t a, uint64_t n, const uint8_t **out) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    if (!v) { pthread_mutex_unlock(&g_vp_mu); return 0; }
    for (uint64_t i = 0, o = a - (uint64_t)(uintptr_t)v->base; i < n >> 12; i++, o += 0x1000) { const vpte *e = o < v->size ? vpt_get(v, o) : NULL; out[i] = vpte_mem(v, e, o); }
    pthread_mutex_unlock(&g_vp_mu); return 1;
}
static int run_protect_tile(const uint8_t *p, uint64_t n, uint64_t unused) { (void)unused; nvn_dirty_protect_sparse(p, n); return 0; }
// Snapshot the pages of a sized storage binding whose first Metal buffer only covers a prefix.
// Keep aliased pages on the guest mapping and shadowed pages on their shadow, just as direct bindings do.
const uint8_t **nvn_sparse_buffer_pages(uint64_t a, uint64_t *n, uint64_t direct_end) {
    if (!atomic_load_explicit(&g_nvp_count, memory_order_acquire)) return NULL;
    const uint8_t **pages = NULL;
    pthread_mutex_lock(&g_vp_mu);
    const struct vpool *v = vpool_find_locked(a);
    if (v) {
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        uint64_t off = a - base, top = v->page_top;
        if (off < top) {
            *n = MIN(*n, top - off);
            if (*n > direct_end) {
                uint64_t start = off & ~0xFFFull, count = ((off + *n - 1 - start) >> 12) + 1;
                for (uint64_t p = (off + direct_end) & ~0xFFFull, run = 0; p < off + *n;) {
                    const vpte *e = vpt_get(v, p);
                    if (e && e->phys) {
                        if (!pages && !(pages = calloc((size_t)count, sizeof *pages))) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] sparse storage page table: no host memory; no table"); pthread_mutex_unlock(&g_vp_mu); return NULL; }   /* r146 (03-5): NULL ya es "sin tabla" para el llamante */
                        while (run < (uint64_t)v->nrun && v->run[run].hi <= p) run++;
                        pages[(p - start) >> 12] = run < (uint64_t)v->nrun && v->run[run].lo <= p ? v->base + p : e->phys;
                    }
                    p = e ? p + 0x1000 : ((p >> 21) + 1) << 21;
                }
            }
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return pages;
}
void nvn_sparse_protect_tile(const void *pool, uint64_t a, uint64_t n) { vpt_walk(pool, a, n, ~0ull, run_protect_tile, 0); }
// The physical memory behind the 64 KB tile at a: its first page when all 16 are mapped and consecutive, NULL otherwise (nvn_mtl.m keys shared sparse tiles by it, sp_share)
const uint8_t *nvn_sparse_tile_phys(const void *pool, uint64_t a) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); const uint8_t *p = NULL;
    uint64_t o = v ? a - (uint64_t)(uintptr_t)v->base : 0;
    if (v && !(o & 0xFFFF) && o + 65536 <= v->size) {
        const vpte *e = vpt_get(v, o); p = vpte_mem(v, e, o);
        for (uint64_t k = 1; p && k < 16; k++) { const vpte *f = vpt_get(v, o + (k << 12)); if (vpte_mem(v, f, o + (k << 12)) != p + (k << 12)) p = NULL; }
    }
    pthread_mutex_unlock(&g_vp_mu); return p;
}
int nvn_sparse_copy_tbuf(const void *pool, uint64_t a, uint64_t n, uint8_t *dst, uint64_t *mapped_end_out) {
    if (mapped_end_out) *mapped_end_out = 0;
    pthread_mutex_lock(&g_vp_mu);
    struct vpool *v = vpool_at(pool, a);
    if (!v || !n) { pthread_mutex_unlock(&g_vp_mu); return 0; }
    uint64_t b = (uint64_t)(uintptr_t)v->base, off = a - b;
    if (off >= v->size) { pthread_mutex_unlock(&g_vp_mu); return 0; }
    uint64_t end = n > v->size - off ? v->size : off + n;
    uint64_t mapped_end = 0;
    int any = 0;
    for (uint64_t p = off & ~0xFFFull; p < end;) {
        const vpte *e = vpt_get(v, p);
        if (!e) { p = ((p >> 21) + 1) << 21; continue; }
        if (e->phys) {
            any = 1;
            uint64_t skip = p < off ? off - p : 0;
            uint64_t len = (p + 0x1000 <= end ? 0x1000 : end - p) - skip;
            uint64_t rel_end = (p + skip - off) + len;
            if (rel_end > mapped_end) mapped_end = rel_end;
            if (dst) memcpy(dst + (p + skip - off), vpte_mem(v, e, p) + skip, len);
            else if (!mapped_end_out) break;
        }
        p += 0x1000;
    }
    pthread_mutex_unlock(&g_vp_mu);
    if (mapped_end_out) *mapped_end_out = mapped_end;
    return any;
}
// A sparse pool's mapping requests, for a placement sparse texture (nvn_mtl.m sparse_look): walking a texture's pages at each look took half of the submit thread's time in Mario Kart World, held
// g_vp_mu against the game's own mapping calls, and the dirty-page generation it was gated on moves with any guest write. The log starts at the first call. How many requests the pool has had
// (no lock, called at each look of a texture)
uint64_t nvn_sparse_log_seq(const void *pool) {
    pthread_mutex_lock(&g_vp_mu);   /* r221 (03-1): vp vivo probado y usado bajo el lock (un Finalize concurrente lo liberaba tras soltarlo) */
    struct vpool *v = vpool_live_of_locked(pool); if (!v) { pthread_mutex_unlock(&g_vp_mu); return 0; }
    if (!v->log && !(v->log = calloc(VLOG_N, sizeof *v->log))) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] sparse pool change log: no host memory; the texture scans instead"); pthread_mutex_unlock(&g_vp_mu); return 0; }   /* r146 (03-5): log_read ya responde -1 sin log */
    uint64_t n = atomic_load_explicit(&v->nlog, memory_order_acquire);
    pthread_mutex_unlock(&g_vp_mu); return n;
}
// The requests from number *seq on as guest address ranges (lo, hi pairs, at most max); *seq moves past them. -1 when the log no longer holds them or there are more than max: scan the texture
int nvn_sparse_log_read(const void *pool, uint64_t *seq, uint64_t (*out)[2], int max) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_live_of_locked(pool); int n = 0;   /* r221 (03-1) */
    uint64_t end = v ? atomic_load_explicit(&v->nlog, memory_order_relaxed) : 0;
    if (!v || !v->log || end - *seq > VLOG_N || end - *seq > (uint64_t)max) n = -1;
    else for (uint64_t k = *seq; k < end; k++, n++) { const struct vlog_ent *e = &v->log[k % VLOG_N]; out[n][0] = (uint64_t)(uintptr_t)v->base + e->off; out[n][1] = out[n][0] + e->len; }
    *seq = end;
    pthread_mutex_unlock(&g_vp_mu); return n;
}
// One tile of a placement sparse texture (nvn_mtl.m sparse_sync) in one walk: bit 0 every page of [a, a+n) has memory behind it, bit 1 a mapping in it is newer than gen or a physical
// page behind it was written after the dirty-page stamp. -1 outside a sparse pool
int nvn_sparse_tile_state(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    if (!v) { pthread_mutex_unlock(&g_vp_mu); return -1; }
    int all = 1, chg = 0; const uint8_t *rs = NULL, *re = NULL;
    for (uint64_t o = (a - (uint64_t)(uintptr_t)v->base) & ~0xFFFull, end = a - (uint64_t)(uintptr_t)v->base + n; o < end; o += 0x1000) {
        const vpte *e = o < v->size ? vpt_get(v, o) : NULL;
        if (e && e->gen > gen) chg = 1;
        if (!e || !e->phys) { all = 0; continue; }
        if (e->shadow) { if (e->wst > stamp) chg = 1; continue; }   // shadow copy: its own stamp
        if (rs && e->phys == re) { re += 0x1000; continue; }
        if (rs && !chg) chg = nvn_dirty_since(rs, (uint64_t)(re - rs), stamp);
        rs = e->phys; re = rs + 0x1000;
    }
    if (rs && !chg) chg = nvn_dirty_since(rs, (uint64_t)(re - rs), stamp);
    pthread_mutex_unlock(&g_vp_mu); return all | chg << 1;
}

// Peanuts-only sparse queries (the Vulkan replay's gmem_map read these; kept exact on the shadow design: a mapped page's
// effective memory is its shadow copy where shadowed, else the physical page -- vpte_mem).
int nvn_sparse_has(void) { return atomic_load_explicit(&g_nvp_count, memory_order_acquire) > 0; }
uint64_t nvn_sparse_run(uint64_t a, uint64_t n, uint64_t *physical) {
    if (!nvn_sparse_has() || !n) return 0;
    pthread_mutex_lock(&g_vp_mu);
    struct vpool *v = vpool_at(NULL, a);
    uint64_t run = 0;
    if (v) {
        uint64_t offset = a - (uint64_t)(uintptr_t)v->base;
        uint64_t cap = v->len < v->size ? v->len : v->size;
        uint64_t limit = offset < cap ? cap - offset : 0;
        if (n > limit) n = limit;
        while (run < n) {
            uint64_t page_off = (offset + run) & 0xfff;
            const vpte *entry = offset + run < v->size ? vpt_get(v, offset + run) : NULL;
            const uint8_t *mem = entry ? vpte_mem(v, entry, offset + run) : NULL;
            if (!mem) break;
            uint64_t ptr = (uint64_t)(uintptr_t)mem + page_off;
            if (!run) *physical = ptr;
            else if (ptr != *physical + run) break;
            uint64_t bytes = 0x1000 - page_off;
            run += bytes < n - run ? bytes : n - run;
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return run;
}
int nvn_sparse_runs(uint64_t *vlo, uint64_t *vhi, uint64_t *plo, int max) {
    if (!nvn_sparse_has() || max <= 0) return 0;
    pthread_mutex_lock(&g_vp_mu);
    int out = 0;
    for (int i = 0; i < g_nvp && out < max; i++) {
        const struct vpool *v = g_vp[i];
        if (!v || !v->pt || !v->base) continue;
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        uint64_t cap = (v->len < v->size ? v->len : v->size) & ~(uint64_t)0xfff;
        uint64_t nleaf = (cap + (2u << 20) - 1) >> 21;
        uint64_t r_vlo = 0, r_vhi = 0, r_plo = 0;
        for (uint64_t l = 0; l < nleaf && out < max; l++) {
            const vpte *leaf = v->pt[l];
            if (!leaf) {
                if (r_vhi > r_vlo) { vlo[out] = r_vlo; vhi[out] = r_vhi; plo[out] = r_plo; out++; r_vlo = r_vhi = r_plo = 0; }
                continue;
            }
            uint64_t rem_pages = (cap - (l << 21)) >> 12;
            uint64_t pend = rem_pages < VPT_LEAF ? rem_pages : VPT_LEAF;
            for (uint64_t p = 0; p < pend && out < max; p++) {
                uint64_t off = (l << 21) + (p << 12);
                const uint8_t *mem = vpte_mem(v, &leaf[p], off);
                uint64_t va = base + off;
                if (mem) {
                    uint64_t pa = (uint64_t)(uintptr_t)mem;
                    if (r_vhi > r_vlo && va == r_vhi && pa == r_plo + (r_vhi - r_vlo)) {
                        r_vhi += 0x1000;
                    } else {
                        if (r_vhi > r_vlo) { vlo[out] = r_vlo; vhi[out] = r_vhi; plo[out] = r_plo; out++; }
                        if (out < max) { r_vlo = va; r_vhi = va + 0x1000; r_plo = pa; }
                    }
                } else if (r_vhi > r_vlo) {
                    vlo[out] = r_vlo; vhi[out] = r_vhi; plo[out] = r_plo; out++; r_vlo = r_vhi = r_plo = 0;
                }
            }
        }
        if (r_vhi > r_vlo && out < max) { vlo[out] = r_vlo; vhi[out] = r_vhi; plo[out] = r_plo; out++; }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return out;
}
static int run_any(const uint8_t *p, uint64_t n, uint64_t unused) { (void)p; (void)n; (void)unused; return 1; }
int nvn_sparse_any(const void *pool, uint64_t a, uint64_t n) {   // some page of [a, a+n) has memory behind it (leaves never mapped are skipped 2 MB at a time)
    pthread_mutex_lock(&g_vp_mu); int in = vpool_at(pool, a) != NULL; pthread_mutex_unlock(&g_vp_mu);
    if (!in) return 0;
    // vpt_walk skips shadow pages (their own stamp); a shadow page is mapped memory, so look for one first.
    pthread_mutex_lock(&g_vp_mu);
    struct vpool *v = vpool_at(pool, a); int sh = 0;
    if (v && v->nsh) {
        uint64_t lo = a - (uint64_t)(uintptr_t)v->base, hi = n < v->size - lo ? lo + n : v->size;
        size_t k = vshadow_first(v, lo);
        sh = k < v->nsh && v->sh[k].voff < hi;
    }
    pthread_mutex_unlock(&g_vp_mu);
    return sh || vpt_walk(pool, a, n, ~0ull, run_any, 0);
}
