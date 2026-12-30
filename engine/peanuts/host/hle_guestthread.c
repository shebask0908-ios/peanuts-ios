// Host-initiated guest threads (host background work that calls the game's own allocator / locks, such as the movie player's, needs a complete SDK thread context).
// Approach: on a guest thread (e.g. before guest_main enters nnMain) call the SDK's nn::os::CreateThread / StartThread directly, with a host function as the entry --
// the thread is created by the SDK, so ThreadType, thread handle and TLS slots are all in place, and the game's malloc / nn::os locks work as usual (the lock tag word holds this thread's guest handle).
// Constraints: must be called on a guest thread (SDK thread creation goes through the SVC gate); not exposed to the game.
// Self-test DM_GUEST_SPAWN_TEST=1: before guest_main enters nnMain, start one thread that does "SDK malloc/free + lock an nn::os mutex and check that the owner is itself", and report the result after WaitThread finishes.
#include "hle.h"
#include <stdatomic.h>
#include <unistd.h>
typedef int (*create_fn)(void *tt, void (*fn)(void *), void *arg, void *stack, size_t size, int prio);
typedef void (*tt_fn)(void *tt);
/* r149 (04-3): need() hacia die() si faltaba un simbolo guest: en
 * join/selftest un SDK artesanal con Create/Start pero sin
 * Wait/Destroy/free tumbaba el host. Sin simbolo se degrada. */
// an entry shim: first register the thread as host-created (hle_thread.c dm_yield_to_core_peers does not wait for them), then run fn
typedef struct host_thread host_thread_fwd;
typedef struct { void (*fn)(void *); void *arg; host_thread_fwd *self; } spawn_arg;   /* r136 (cierre r135 04-10) */
typedef struct host_thread { _Alignas(16) uint8_t tt[0x200]; void *stack_alloc; uint64_t stack_region, stack_pages; struct host_thread *next; } host_thread;
/* r93: the live host threads, so a join can tell a live handle from a
 * stale one by pointer comparison alone, without dereferencing it. */
static pthread_mutex_t g_live_mu = PTHREAD_MUTEX_INITIALIZER;
static host_thread *g_live, *g_dead;   /* r110: tumbas, ver join */
// The stack from the SDK's virtual address memory when the game's malloc gives none: WWE 2K18 (SDK 3.4.0) defines malloc in main over a StandardAllocator it never
// initializes (main+0x173c7b8 returns NULL while main+0x3836560 is 0) and hands its whole 1.36 GB heap to allocators of its own in nninitStartup, so the audio renderer's
// render thread died here. AllocateAddressRegion + AllocateMemoryPages take the stack from the alias region through the SDK's own bookkeeping (the game's regions stay
// apart), as guest memory CreateThread can map. 0 = no virtual address memory (no system resource in the NPDM) or the SDK refused
static int stack_from_vam(host_thread *t, size_t size) {
    int (*is_vam)(void) = guest_sym("_ZN2nn2os29IsVirtualAddressMemoryEnabledEv");
    int (*region)(uint64_t *, size_t) = guest_sym("_ZN2nn2os21AllocateAddressRegionEPmm");
    int (*pages)(uint64_t, size_t) = guest_sym("_ZN2nn2os19AllocateMemoryPagesEmm");
    int (*unregion)(uint64_t) = guest_sym("_ZN2nn2os17FreeAddressRegionEm");
    if (!is_vam || !region || !pages || !unregion || !(is_vam() & 1)) return 0;
    if (size > SIZE_MAX - 0x1fffff) return 0;
    size_t rsize = (size + 0x1fffff) & ~(size_t)0x1fffff;   // whole 2 MB blocks for the region, pages for the stack alone
    uint64_t a = 0; int rc = region(&a, rsize);
    if (rc || !a) { LOG("[RED] host guest thread: AllocateAddressRegion %#zx failed %#x", rsize, rc); return 0; }
    if ((rc = pages(a, size))) { LOG("[RED] host guest thread: AllocateMemoryPages %#zx failed %#x", size, rc); unregion(a); return 0; }
    t->stack_region = a; t->stack_pages = size;
    return 1;
}
void dm_thread_mark_host(void);
/* r136 (cierre r135 04-10): el hilo se reconoce a si mismo por TLS:
 * un auto-join esperaria para siempre en WaitThread con el handle ya
 * reclamado de la lista viva. */
static __thread host_thread *g_self_thread;
static void spawn_tramp(void *p) { spawn_arg a = *(spawn_arg *)p; free(p); g_self_thread = a.self; dm_thread_mark_host(); a.fn(a.arg); g_self_thread = NULL; }
/* r145 (04-8): el guest puede agotar sus hilos (limite Horizon) o
 * su malloc antes de que el host abra audren/movie: CreateThread o
 * la pila rechazados eran die(). NULL y cada llamante sigue sin su
 * hilo host (audren sin render, movie reintenta el diferido). */
static void *spawn_fail(host_thread *t, spawn_arg *sa) {
    if (t) {
        pthread_mutex_lock(&g_live_mu);
        for (host_thread **pp = &g_live; *pp; pp = &(*pp)->next) if (*pp == t) { *pp = t->next; break; }
        pthread_mutex_unlock(&g_live_mu);
        if (t->stack_alloc) {
            void (*gfree)(void *) = guest_sym("free");
            if (gfree) gfree(t->stack_alloc);
        } else if (t->stack_region) {
            int (*freepages)(uint64_t, size_t) = guest_sym("_ZN2nn2os15FreeMemoryPagesEmm");
            int (*unregion)(uint64_t) = guest_sym("_ZN2nn2os17FreeAddressRegionEm");
            if (freepages) freepages(t->stack_region, t->stack_pages);
            if (unregion) unregion(t->stack_region);
        }
        free(t);
    }
    free(sa);
    return NULL;
}
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) {
    if (!fn || stack_size > (size_t)256 << 20) {   // a wrapped size would hand CreateThread a stack of nothing
        LOG("[RED] host guest thread: refused (entry %p, stack %#zx)", (void *)fn, stack_size);
        return NULL;
    }
    spawn_arg *sa = malloc(sizeof *sa);
    /* r170 (04-8): malloc/calloc del spawn fallaban en silencio, a
     * diferencia del resto de fallos de esta ruta, que loguean. */
    if (!sa) { LOG("[RED] host guest thread: no memory for the spawn argument; no host thread"); return NULL; }
    sa->fn = fn; sa->arg = arg; fn = spawn_tramp; arg = sa;
    /* r177 (04-8): un stack pedido de 1..4095 redondeaba a 4 KiB,
     * que r119 ya dijo insuficiente para un hilo SDK (el menor uso
     * interno es 16 KiB, el residente del selftest). Suelo 16 KiB. */
    if (stack_size && stack_size < (16u << 10)) stack_size = 16u << 10;
    stack_size = ((stack_size ? stack_size : 64 << 10) + 0xfff) & ~(size_t)0xfff;   /* r119 (04-7): el default de 4 KB no da para un hilo SDK (el selftest usa 64 KB) */
    host_thread *t = calloc(1, sizeof *t);                       // ThreadType is first, 0x1c0 bytes with headroom
    if (!t) { LOG("[RED] host guest thread: no memory for the thread object; no host thread"); return spawn_fail(NULL, sa); }   /* r170 (04-8) */
    sa->self = t;   /* r136 (cierre r135 04-10) */
    pthread_mutex_lock(&g_live_mu); t->next = g_live; g_live = t; pthread_mutex_unlock(&g_live_mu);   // r93
    // CreateThread borrows this range through MapMemory. Host malloc has no
    // guest backing/state (the audio worker failed here in Tears of the Kingdom).
    // Use SDK malloc, retaining the raw pointer until DestroyThread copies back.
    void *(*gmalloc)(size_t) = guest_sym("malloc");
    t->stack_alloc = gmalloc ? gmalloc(stack_size + 0xfff) : NULL;
    void *stack;
    if (t->stack_alloc) stack = (void *)(((uintptr_t)t->stack_alloc + 0xfff) & ~(uintptr_t)0xfff);
    else if (stack_from_vam(t, stack_size)) {
        stack = (void *)(uintptr_t)t->stack_region;
        static _Atomic int once; if (!atomic_exchange(&once, 1))   /* r170 (04-2): fetch_add int envolvia y repetia el log */ LOG("host guest thread: the game's malloc gave no stack; stacks come from virtual address memory (%#zx at %p)", stack_size, stack);
    } else { LOG("[RED] host guest thread: stack allocation failed; no host thread"); return spawn_fail(t, sa); }
    create_fn create = (create_fn)guest_sym("_ZN2nn2os12CreateThreadEPNS0_10ThreadTypeEPFvPvES3_S3_mi");
    tt_fn start = (tt_fn)guest_sym("_ZN2nn2os11StartThreadEPNS0_10ThreadTypeE");
    if (!create || !start) { LOG("[RED] host guest thread: CreateThread/StartThread missing; no host thread"); return spawn_fail(t, sa); }
    int rc = create(t->tt, fn, arg, stack, stack_size, prio);
    if (rc) { LOG("[RED] host guest thread: CreateThread failed %#x; no host thread", rc); return spawn_fail(t, sa); }
    start(t->tt);
    return t;
}
void dm_guest_thread_join(void *tt) {
    if (!tt) return;
    if (tt == (void *)g_self_thread) { LOG("[RED] host guest thread: join of itself refused (it would wait forever)"); return; }   /* r136 (cierre r135 04-10): sin reclamar el handle, otro puede reaparlo */
    /* r93: a second join (two owners racing to reap the same worker, or a
     * retry after a timeout path) ran Wait/DestroyThread on the freed
     * ThreadType and freed the stack and host_thread again: a plain UAF
     * and double free. Claim the handle from the live list first (pointer
     * comparison only, the stale handle is never dereferenced); a handle
     * that is not live is refused. */
    host_thread *t = NULL;
    pthread_mutex_lock(&g_live_mu);
    for (host_thread **pp = &g_live; *pp; pp = &(*pp)->next) if (*pp == tt) { t = *pp; *pp = t->next; t->next = NULL; break; }
    pthread_mutex_unlock(&g_live_mu);
    if (!t) { LOG("[RED] host guest thread: join of a thread that is not live refused"); return; }
    tt_fn wait = (tt_fn)guest_sym("_ZN2nn2os10WaitThreadEPNS0_10ThreadTypeE");
    tt_fn destroy = (tt_fn)guest_sym("_ZN2nn2os13DestroyThreadEPNS0_10ThreadTypeE");
    if (!wait || !destroy) {
        /* Sin Wait/Destroy no se puede probar que el hilo acabo ni
         * desmapear su pila: el nodo y su pila quedan retenidos como
         * tumba (fuga acotada por join), sin die() ni doble free. */
        LOG("[RED] host guest thread: WaitThread/DestroyThread missing; the thread and its stack are retained");
    } else {
        wait(tt); destroy(tt);
        if (t->stack_alloc) { void (*gfree)(void *) = guest_sym("free"); if (gfree) gfree(t->stack_alloc); else LOG("[RED] host guest thread: free missing; the stack is retained"); }
        else if (t->stack_region) {
            int (*freepages)(uint64_t, size_t) = guest_sym("_ZN2nn2os15FreeMemoryPagesEmm");
            int (*unregion)(uint64_t) = guest_sym("_ZN2nn2os17FreeAddressRegionEm");
            if (freepages) freepages(t->stack_region, t->stack_pages);
            if (unregion) unregion(t->stack_region);
            if (!freepages || !unregion) LOG("[RED] host guest thread: FreeMemoryPages/FreeAddressRegion missing; the stack region is retained");
        }
    }
    /* r110: free(t) permitia que un spawn posterior reutilizara la
     * misma direccion y un join viejo (handle ya reapado) reclamara
     * el hilo nuevo de la lista viva: ABA contra el arreglo r93.
     * El nodo queda como tumba (next enlaza g_dead); su direccion
     * no se reutiliza en el proceso. */
    pthread_mutex_lock(&g_live_mu); t->next = g_dead; g_dead = t; pthread_mutex_unlock(&g_live_mu);
}

static struct { int malloc_ok, lock_owned, handle; } g_st;
static void selftest_body(void *arg) {
    (void)arg;
    void *(*gmalloc)(size_t) = guest_sym("malloc"); void (*gfree)(void *) = guest_sym("free");
    void (*init_mtx)(void *, int, int) = guest_sym("_ZN2nn2os15InitializeMutexEPNS0_9MutexTypeEbi");
    void (*lock_mtx)(void *) = guest_sym("_ZN2nn2os9LockMutexEPNS0_9MutexTypeE");
    int (*owned_mtx)(const void *) = guest_sym("_ZN2nn2os28IsMutexLockedByCurrentThreadEPKNS0_9MutexTypeE");
    void (*unlock_mtx)(void *) = guest_sym("_ZN2nn2os11UnlockMutexEPNS0_9MutexTypeE");
    if (!gmalloc || !gfree || !init_mtx || !lock_mtx || !owned_mtx || !unlock_mtx) { LOG("[RED] host guest thread selftest: SDK symbols missing; skipped"); return; }   /* r149 (04-3) */
    void *p = gmalloc(4096); if (p) { memset(p, 0x5a, 4096); gfree(p); g_st.malloc_ok = 1; }
    uint8_t mtx[0x40] __attribute__((aligned(16))) = {0};           // nn::os::MutexType (0x20 bytes, with headroom)
    init_mtx(mtx, 0, 0);
    lock_mtx(mtx);
    g_st.lock_owned = owned_mtx(mtx) & 1;
    unlock_mtx(mtx);
    uint32_t thr_cur_handle(void); g_st.handle = (int)thr_cur_handle();
}
static void park_body(void *arg) { (void)arg; for (;;) sleep(3600); }   // resident (=2): simulates the pre-decode thread staying alive for the whole run, occupying the handle
void dm_guest_spawn_selftest(void) {
    const char *e = getenv("DM_GUEST_SPAWN_TEST");
    /* r158 (04-3): sin recorte env.txt, "1\r\n" no corria el
     * self-check y salia en rojo como invalido; solo-espacios = no
     * puesto, como el resto de env. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    char eb[8]; size_t en = e ? strlen(e) : 0;
    while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    if (!en) return;
    if (en < sizeof eb) { memcpy(eb, e, en); eb[en] = 0; e = eb; } else e = "?";
    if (!strcmp(e, "0")) return;   /* r119 (04-7): =0/vacio tambien spawneaba */
    if (strcmp(e, "1") && strcmp(e, "2")) { LOG("[RED] DM_GUEST_SPAWN_TEST: only 1 or 2 run the self-check"); return; }   /* r126 (04-9): el valor entero del entorno, con controles, forjaba lineas del log */
    /* r93: this line's trailing comment ran to end of line over the
     * spawn, the LOG and the closing brace: the whole TU did not
     * compile (expected '}' at end of file) and the resident-thread
     * self-check never ran. Comment on its own line, code restored. */
    /* r170 (04-8): el log anunciaba el hilo residente aunque el
     * spawn hubiera fallado y ningun handle se hubiera movido. */
    if (e[0] == '2' && !e[1]) { if (dm_guest_thread_spawn(park_body, NULL, 16, 16 << 10)) LOG("host guest thread self-check: start a resident thread (later game thread handles shift up by one)"); else LOG("[RED] host guest thread self-check: the resident thread could not start"); }
    /* r181 (04-5): g_st nunca se reiniciaba: en una segunda corrida
     * con spawn fallido o simbolos ausentes el veredicto salia de
     * los valores de la primera y podia anunciar OK sin probar nada. */
    memset(&g_st, 0, sizeof g_st);
    void *tt = dm_guest_thread_spawn(selftest_body, NULL, 16, 64 << 10);
    if (!tt) { LOG("[RED] host guest thread self-check: the selftest thread could not start; broken"); return; }
    dm_guest_thread_join(tt);
    uint32_t thr_cur_handle(void); int mine = (int)thr_cur_handle();
    int ok = g_st.malloc_ok && g_st.lock_owned && g_st.handle && g_st.handle != mine;
    LOG("%shost guest thread self-check: SDK malloc/free %s; mutex owner is this thread %s; thread handle %#x (main thread %#x)", ok ? "" : "[RED] ",
        g_st.malloc_ok ? "ok" : "broken", g_st.lock_owned ? "yes" : "no", g_st.handle, mine);
}
