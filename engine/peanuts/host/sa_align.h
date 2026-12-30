// nn::mem::StandardAllocator::Allocate(size): large blocks start on a 64 KB boundary, where a memory pool's GPU address is on hardware (hle_os.c h_mem_SAAllocate).
// The policy and its counters, apart from the hook so a host test can check them (engine/host/tests/t_sa_align.c).
//
// On the Switch a memory pool's storage is the game's (4 KB aligned, NVN's rule), and NVN maps it at a GPU address of its own, aligned to the GPU's big page (64 KB).
// The host has no GPU address space of its own: a pool's GPU address is its CPU address (nvn_pool.c nvnMemoryPoolGetBufferAddress). An engine that cuts a pool at 64 KB
// alignment relative to the pool's GPU address loses up to 60 KB at the front when the storage is only 4 KB aligned (Vanillaware's ring heaps: 13 Sentinels, Unicorn Overlord,
// peanuts-docs/reference/nvn-objects.md). A block of 64 KB or more from the SDK's allocator therefore starts on a 64 KB boundary, so storage taken from it lands where hardware
// would put the pool's GPU address.
//
// What it costs (the SDK's allocator, nlibsdk TlsHeapCentral: blocks above 0xbf0 bytes are whole 4 KB pages; an alignment above 4 KB goes to AllocPagesWithBigAlign_, which
// searches a free span of the size plus the alignment and leaves the pages before and after the block as free spans): no committed memory at the allocation, the block takes
// the same pages; the pages left before a block (0 to 60 KB) are free for any later allocation that fits them, so the most it can hold unused is 60 KB per live aligned block.
// A heap with a free span big enough for the block but not for the block plus 60 KB refuses the aligned request; the hook then asks again without the alignment, as hardware
// would have been asked (a fallback, counted and logged).
#ifndef DM_SA_ALIGN_H
#define DM_SA_ALIGN_H
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L   /* r193 (04-1): strnlen */
#endif
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define SA_BIG_ALIGN 0x10000u          // the GPU's big page: a pool's GPU address on hardware is aligned to it
#define SA_PAGE 0x1000u                // NVN's pool storage alignment and size granularity
#define SA_PAD_MAX (SA_BIG_ALIGN - SA_PAGE)   // the most an aligned block can leave unused before it (whole pages, see above)

// Whether large blocks are aligned: DM_ALLOC_BIG_ALIGN (0 / 1, one run) wins, else on for every game. The profile key alloc_big_align on forces it as before and is now the
// default; it stays readable so the five profiles that set it keep working while the rows wait for the phone runs. *why names the source for the log line
static inline int sa_align_mode(const char *env, int profile_on, const char **why) {
    /* r30: atoi made junk ("yes", "1x") silently off/on; only an exact
     * 0 or 1 decides, anything else keeps the default (map_limit's rule). */
    /* r140 (04-5): " 0 " de un env.txt no decidia y la alineacion
     * quedaba encendida en silencio; recortar como map_limit. */
    if (env && strnlen(env, 257) > 256) { if (why) *why = profile_on ? "game profile alloc_big_align on, also the default" : "the default for every game"; return 1; }   /* r195 (04-1): el recorte de cabeza escaneaba un env enorme de espacios antes del strnlen de r193 */
    if (env) { while (*env == ' ' || *env == '\t' || *env == '\r' || *env == '\n') env++; }   /* r144 (04-9) */
    size_t en = env ? strnlen(env, 257) : 0;   /* r193 (04-1): strlen escaneaba un env enorme entero por un 0/1 (tope como aniso r145) */
    if (en > 256) { if (why) *why = profile_on ? "game profile alloc_big_align on, also the default" : "the default for every game"; return 1; }
    while (en && (env[en - 1] == ' ' || env[en - 1] == '\t' || env[en - 1] == '\r' || env[en - 1] == '\n')) en--;
    if ((en == 1 || (en == 2 && env[0] == '+')) && (env[en - 1] == '0' || env[en - 1] == '1')) { if (why) *why = "DM_ALLOC_BIG_ALIGN"; return env[en - 1] == '1'; }   /* r232 (04-3): idem map_limit */
    if (why) *why = profile_on ? "game profile alloc_big_align on, also the default" : "the default for every game";
    return 1;
}
// The alignment Allocate(size) asks for: 64 KB for 64 KB and more while on, else 0 (the SDK's own Allocate(size))
static inline size_t sa_align_for(size_t size, int on) { return on == 1 && size >= SA_BIG_ALIGN ? SA_BIG_ALIGN : 0; }   // r79

typedef struct {
    _Atomic uint64_t n;          // aligned requests (64 KB and more while on)
    _Atomic uint64_t bytes;      // their sizes summed
    _Atomic uint64_t pool_shape; // of them, sizes that are a whole number of 4 KB pages (what a memory pool's storage must be)
    _Atomic uint64_t fallback;   // refused aligned and taken without the alignment
    _Atomic uint64_t failed;     // refused both ways (the SDK's own answer, null, goes back to the game)
} sa_stats;

// Count one aligned request: result 1 = the aligned call returned a block, 2 = it fell back and the plain call did, 0 = both failed. Returns whether this request should
// be logged: the 1st, 2nd, 4th, 8th … aligned request (a power of two), and every fallback or failure among the first 8 of each
static inline int sa_note(sa_stats *s, size_t size, int result) {
    if (!s || size < SA_BIG_ALIGN || result < 0 || result > 2) return 0;   // r79
    uint64_t k = atomic_fetch_add_explicit(&s->n, 1, memory_order_relaxed) + 1;
    /* r31: the byte total wrapped on a long run of large blocks and
     * the log then reported a small sum; saturate instead. */
    uint64_t b = atomic_load_explicit(&s->bytes, memory_order_relaxed);
    while (b != UINT64_MAX) {
        uint64_t nb = size > UINT64_MAX - b ? UINT64_MAX : b + (uint64_t)size;
        if (atomic_compare_exchange_weak_explicit(&s->bytes, &b, nb, memory_order_relaxed, memory_order_relaxed)) break;
    }
    if (!(size % SA_PAGE)) atomic_fetch_add_explicit(&s->pool_shape, 1, memory_order_relaxed);
    if (result == 2 && atomic_fetch_add_explicit(&s->fallback, 1, memory_order_relaxed) < 8) return 1;
    if (result == 0 && atomic_fetch_add_explicit(&s->failed, 1, memory_order_relaxed) < 8) return 1;
    return !(k & (k - 1));
}
// The most address space the aligned blocks counted so far can leave unused before them (an upper bound: freed blocks and gaps reused by later allocations count too)
static inline uint64_t sa_pad_bound(const sa_stats *s) {   // r31: n * SA_PAD_MAX wrapped to a small bound
    if (!s) return 0;
    uint64_t n = atomic_load_explicit(&s->n, memory_order_relaxed);
    return n > UINT64_MAX / SA_PAD_MAX ? UINT64_MAX : n * SA_PAD_MAX;
}
#endif
