// Guest thread environment: gate slot = this thread's gate entry (guest_gate_stack); x18 slot cleared; tpidr_el0 slot = ELF TLS block; tpidrro_el0 slot = Horizon ThreadLocalRegion (0x200).
// The kernel owns two fields of the ThreadLocalRegion that the SDK reads: the current thread object at TLR[0x1f8] and, since SDK 22, the thread's ID at TLR[0x110] (nn::os 22's internal critical
// section stores it as a mutex's owner and compares it in IsLockedByCurrentThread, where SDK 16 compared the object pointer). Here each thread gets a zero-initialized object allocated and
// written in, and its ID once the thread table has one (guest_thread_set_id)
#include "dm.h"
#include <sys/mman.h>
#define TLS_SIZE 8192
#define TLR_SIZE 0x200
#define THREAD_OBJ_SIZE 0x400
static pthread_key_t g_keyown;   // raw pointers of the TLS block / thread-local region this thread allocated (see the end of guest_thread_init)
static pthread_once_t g_keyown_once = PTHREAD_ONCE_INIT;
static void own_free(void *p) { void **own = p; if (!own) return; free(own[0]); free(own[1]); free(own); }   /* r92 */
static void own_key_init(void) { if (pthread_key_create(&g_keyown, own_free)) die("cannot create the free key for thread-local blocks"); }
/* r148 (04-1): el bloque TLS/TLR se asignaba dentro de thread_main
 * con die() si fallaba: como el gate slot de r147, OOM al crear
 * hilos guest mataba el proceso sin error al guest. CreateThread
 * lo preasigna (guest_tls_alloc, NULL = R_OUT_OF_RES) y el hilo lo
 * adopta; el principal sigue alloc+die al arranque, sin canal de
 * error guest todavia (declarado). */
void *guest_tls_alloc(void) {
    void **own = calloc(2, sizeof *own); uint8_t *tlr = calloc(1, TLR_SIZE + THREAD_OBJ_SIZE);
    if (!own || !tlr) { free(own); free(tlr); return NULL; }
    own[0] = calloc(1, TLS_SIZE); own[1] = tlr;
    if (!own[0]) { own_free(own); return NULL; }
    *(void **)(tlr + 0x1f8) = tlr + TLR_SIZE;               // current thread object
    return own;
}
void guest_tls_free(void *own) { own_free(own); }
void guest_thread_init_own(void *p) {
    dm_slot_set(18, 0);
    // The TLS block and the thread-local region are freed when the thread exits. The guest overwrites the slots of the TLS / thread-local-region keys (it sets its own thread pointer), so they cannot be freed by the current value in the key:
    // the raw pointers that were allocated are recorded separately on this file's own key g_keyown and freed by its destructor (key destructors run at pthread_exit, like crash.c's signal alternate stack; the destructor only calls free, which is safe on a guest thread's small stack too).
    // They used not to be freed: every short-lived thread the game started leaked 8192 + 0x200 + 0x400 = 9728 bytes. The thread-local region and the current thread object are one block (the SDK may also overwrite the TLR[0x1f8] slot)
    pthread_once(&g_keyown_once, own_key_init);
    void **own = p;
    dm_slot_set(tls, own[0]); dm_slot_set(tlr, own[1]);
    void **prev = pthread_getspecific(g_keyown);
    /* r173 (04-7): prev == own (re-init con el mismo bloque) se
     * liberaba y los slots quedaban sobre memoria libre; y un
     * setspecific fallido dejaba el bloque nuevo sin dueno tras
     * liberar el viejo. Publicar primero; si falla, el nuevo se
     * fuga a proposito (los slots lo usan) y el viejo sigue del
     * destructor. */
    if (!pthread_setspecific(g_keyown, own) && prev && prev != own) own_free(prev);
}
void guest_thread_init(void) {   // hilo principal, al arranque
    void *own = guest_tls_alloc();
    if (!own) die("guest thread-local block allocation failed");
    guest_thread_init_own(own);
}
// The thread's kernel ID at TLR[0x110], the one svcGetThreadId answers (hle_thread.c's thr_t id, never 0: 0 is the owner word of an unlocked mutex). Without it every
// unlocked SDK 22 mutex reads as the caller's and the first heap lock aborts (peanuts-docs/reference/threads.md)
void guest_thread_set_id(uint64_t id) { uint8_t *t = dm_slot_get(tlr); if (t) *(uint32_t *)(t + 0x110) = (uint32_t)id; }   /* r92: sin init, escritura en 0x110 */

// Gate stacks (entry.S dm_gate): the SVC gate's register frame and the host's SVC handlers run on a stack of the thread's own, never below the guest's sp, as on Horizon, whose kernel leaves a
// thread's stack untouched during an SVC. Each thread holds a gate slot k: its KGATE slot points to entry.S stub k, which loads dm_gate_top[k]. A guest thread (hle_thread.c thread_main) runs
// its guest code on the guest stack the SDK gave it, so its gate stack is the rest of its own pthread stack (1 MB), below thread_main's frame: it lives exactly as long as the thread, which
// exits from inside an SVC (ExitThread → pthread_exit on the gate stack). The guest main thread runs its guest code on this pthread's stack, so it gets a mapped stack, never freed
// (the process ends with it). The slot is released when the thread exits, after which another thread may take it with its own stack.
#define GATE_SLOTS 1024                 // = entry.S .rept count and dm_gate_top size
#define GATE_STACK_SIZE (1 << 20)       // = entry.S nesting check
extern uint64_t dm_gate_top[GATE_SLOTS];
extern const uint8_t dm_gate_stubs[];
static pthread_mutex_t g_gate_lock = PTHREAD_MUTEX_INITIALIZER;
static uint16_t g_gate_free[GATE_SLOTS]; static int g_gate_nfree = -1;
static int g_gate_reserved;   // guest threads promised a slot (r147 04-1)
static pthread_key_t g_keygslot; static pthread_once_t g_gslot_once = PTHREAD_ONCE_INIT;
static void gslot_release(void *p) {   // key destructor (pthread_exit): slot + 1 (+ GATE_SLOTS if reserved)
    /* r92: p corrupto o doble release desbordaba g_gate_free / metía
     * un slot fuera de tabla que luego indexaba dm_gate_top */
    uintptr_t k = (uintptr_t)p;
    if (!k || k > 2 * GATE_SLOTS) return;
    int reserved = k > GATE_SLOTS;
    if (reserved) k -= GATE_SLOTS;
    pthread_mutex_lock(&g_gate_lock);
    if (g_gate_nfree >= 0 && g_gate_nfree < GATE_SLOTS) g_gate_free[g_gate_nfree++] = (uint16_t)(k - 1);
    if (reserved && g_gate_reserved > 0) g_gate_reserved--;
    pthread_mutex_unlock(&g_gate_lock);
}
static void gslot_key_init(void) {
    if (pthread_key_create(&g_keygslot, gslot_release)) die("cannot create the gate slot key");
    if ((uintptr_t)dm_gate_top & 0xfff) die("gate stack table %p is not page-aligned (entry.S stubs address it with adrp alone)", (void *)dm_gate_top);
}
void dm_gate_nested(uint64_t sp) { die("SVC gate entered on its own gate stack (sp %#llx): a gate handler ran guest code", (unsigned long long)sp); }
/* r147 (04-1): habia 1024 gate slots pero la tabla de handles
 * admite 4096 hilos: el hilo guest 1024 (con el principal) hacia
 * die() dentro de thread_main, sin error posible al guest. La
 * capacidad se reserva en CreateThread antes del pthread (tope
 * GATE_SLOTS-1, el principal guarda el suyo) y sin reserva se
 * responde R_OUT_OF_RES; la reserva se suelta en el destructor,
 * cuando el slot vuelve de verdad. */
int guest_gate_reserve(void) {
    pthread_mutex_lock(&g_gate_lock);
    int ok = g_gate_reserved < GATE_SLOTS - 1;
    if (ok) g_gate_reserved++;
    pthread_mutex_unlock(&g_gate_lock);
    return ok;
}
void guest_gate_unreserve(void) {
    pthread_mutex_lock(&g_gate_lock);
    if (g_gate_reserved > 0) g_gate_reserved--;
    pthread_mutex_unlock(&g_gate_lock);
}
__attribute__((noinline)) void guest_gate_stack(int own_stack, int reserved) {
    pthread_once(&g_gslot_once, gslot_key_init);
    uintptr_t prev0 = (uintptr_t)pthread_getspecific(g_keygslot);
    uint8_t *top;
    if (own_stack) top = (uint8_t *)__builtin_frame_address(0);   // this function's frame record: everything above it is the caller's frame, everything below is free once the guest runs elsewhere
    else if (prev0 && prev0 <= 2 * GATE_SLOTS) {
        /* r173 (04-8): una segunda llamada sin own_stack mapeaba otro
         * MiB y fugaba el anterior (nadie guarda la base); reusar el
         * top ya publicado de este hilo. */
        int k0 = (int)(prev0 > GATE_SLOTS ? prev0 - GATE_SLOTS : prev0) - 1;
        top = (uint8_t *)(uintptr_t)dm_gate_top[k0];
    } else {
        uint8_t *m = mmap(NULL, GATE_STACK_SIZE + 16384, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (m == MAP_FAILED || mprotect(m, 16384, PROT_NONE)) die("cannot map a gate stack (errno %d)", errno);   // guard page at the bottom
        top = m + 16384 + GATE_STACK_SIZE;
    }
    uintptr_t prev = prev0;
    int k;
    if (prev && prev <= 2 * GATE_SLOTS) { k = (int)(prev > GATE_SLOTS ? prev - GATE_SLOTS : prev) - 1;   // set again on the same thread: keep its slot   /* r92: prev corrupto indexaba dm_gate_top fuera */
        /* r173 (04-8): si la reserva de esta llamada difiere de la
         * codificada, el destructor soltaba (o no) una reserva que no
         * era la suya y g_gate_reserved quedaba descompensado. */
        int was_reserved = prev > GATE_SLOTS;
        if (!!reserved != was_reserved) {
            pthread_mutex_lock(&g_gate_lock);
            if (reserved) g_gate_reserved++; else if (g_gate_reserved > 0) g_gate_reserved--;
            pthread_mutex_unlock(&g_gate_lock);
            /* r176 (04-2): setspecific fallido se ignoraba: el
             * destructor nunca soltaba el slot y la reserva quedaba
             * descompensada en silencio. Se dice; el slot sigue en
             * uso por este hilo (dm_slot_set de abajo). */
            if (pthread_setspecific(g_keygslot, (void *)(uintptr_t)(k + 1 + (reserved ? GATE_SLOTS : 0))))
                LOG("[RED] gate stack: cannot record the slot for release at thread exit (slot %d leaks)", k);
        } }
    else {
        pthread_mutex_lock(&g_gate_lock);
        if (g_gate_nfree < 0) { g_gate_nfree = 0; for (int i = GATE_SLOTS - 1; i >= 0; i--) g_gate_free[g_gate_nfree++] = (uint16_t)i; }
        if (!g_gate_nfree) die("more than %d threads with a gate stack", GATE_SLOTS);   /* r147 (04-1): invariante, la reserva lo hace inalcanzable por CreateThread */
        k = g_gate_free[--g_gate_nfree];
        pthread_mutex_unlock(&g_gate_lock);
        if (pthread_setspecific(g_keygslot, (void *)(uintptr_t)(k + 1 + (reserved ? GATE_SLOTS : 0))))   /* r176 (04-2): idem */
            LOG("[RED] gate stack: cannot record the slot for release at thread exit (slot %d leaks)", k);
    }
    dm_gate_top[k] = (uint64_t)(uintptr_t)top & ~15ull;
    dm_slot_set(gate, (void *)(dm_gate_stubs + 16 * k));
}
