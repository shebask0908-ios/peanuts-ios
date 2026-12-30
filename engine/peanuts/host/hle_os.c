// Host common miscellany: guest object side table, monotonic clock, C library imports that none of the modules define.
// (The former 136 HLE entries for nn::os/mem/lmem/C++ ABI have been deleted: the SDK brings its own nn::os, and at load time not one of these entries was resolved and used.)
#include <pthread.h>
#include <errno.h>
#include <sys/mman.h>   /* r120 (04-6): PROT_WRITE */
#include "hle.h"
#include <stdatomic.h>
#include "sa_align.h"

// ---------- Side table ----------
// Root guards (declared since R9, closed in R15): NULL is the empty
// slot and (void *)1 the tombstone, so neither is a key — a guest NULL
// reaching del used to tombstone empty slots until the table had no
// empty slot left, and every probe is capped at OM_SIZE turns: with
// the table full of live entries (or tombstones, for get/del) the
// uncapped probe spun forever holding g_om_lock, deadlocking every
// objmap user. put also stops only at the key or an empty slot,
// remembering the first tombstone: stopping at the tombstone inserted
// a duplicate when the key already lived past it, and the later del
// removed the new entry and resurrected the old (stale host pointer).
#define OM_SIZE (1u << 18)
typedef struct { const void *k; void *v; } om_ent;   /* r205 (04-1): la copia de vivos de r190 declaraba otro struct anonimo identico: tipos distintos en C, no compilaba */
static om_ent g_om[OM_SIZE];
static unsigned g_om_live, g_om_tomb;   /* r190 (04-9), bajo g_om_lock */
static pthread_mutex_t g_om_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned om_h(const void *k) { uint64_t x = (uint64_t)k; x ^= x >> 29; x *= 0xbf58476d1ce4e5b9ull; return (unsigned)(x >> 40) & (OM_SIZE - 1); }
static int om_key_ok(const void *k) { return k && k != (void *)1; }
void *objmap_get(const void *k) {
    if (!om_key_ok(k)) return NULL;
    pthread_mutex_lock(&g_om_lock);
    void *r = NULL;
    for (unsigned n = 0, i = om_h(k); n < OM_SIZE; n++, i = (i + 1) & (OM_SIZE - 1)) {
        if (g_om[i].k == k) { r = g_om[i].v; break; }
        if (!g_om[i].k) break;
    }
    pthread_mutex_unlock(&g_om_lock);
    return r;
}
void objmap_put(const void *k, void *v) {
    /* r120 (04-7): guardar NULL dejaba una entrada viva que get
     * leia como ausente y del resucitaba como tombstone tardio. */
    if (!om_key_ok(k) || !v) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] objmap: registration with no key or no value dropped; later calls on it fail as absent"); return; }   /* r188 (04-10): registro perdido en silencio */
    pthread_mutex_lock(&g_om_lock);
    unsigned tomb = OM_SIZE;   // first tombstone in the chain, if any
    for (unsigned n = 0, i = om_h(k); n < OM_SIZE; n++, i = (i + 1) & (OM_SIZE - 1)) {
        if (g_om[i].k == k) { g_om[i].v = v; pthread_mutex_unlock(&g_om_lock); return; }
        if (g_om[i].k == (void *)1) { if (tomb == OM_SIZE) tomb = i; continue; }
        if (!g_om[i].k) {
            unsigned at = tomb != OM_SIZE ? tomb : i;
            if (tomb != OM_SIZE && g_om_tomb) g_om_tomb--; g_om_live++;
            g_om[at].k = k; g_om[at].v = v;
            pthread_mutex_unlock(&g_om_lock); return;
        }
    }
    if (tomb != OM_SIZE) {   // no empty slot, but a tombstone to reuse
        if (g_om_tomb) g_om_tomb--; g_om_live++;
        g_om[tomb].k = k; g_om[tomb].v = v;
        pthread_mutex_unlock(&g_om_lock); return;
    }
    pthread_mutex_unlock(&g_om_lock);
    /* r145 (04-1): 262144 objetos guest vivos sin cerrar (AudioOut,
     * Opus, streams...) era die(). No se registra este: get dara
     * NULL y cada llamante responde su error de objeto ausente; el
     * objeto host queda sin registrar (fuga acotada a la tabla). */
    static _Atomic int said;
    if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
        LOG("[RED] objmap full: %u live guest objects; later objects are not registered and their calls fail", OM_SIZE);
}
void *objmap_del(const void *k) {
    if (!om_key_ok(k)) return NULL;
    pthread_mutex_lock(&g_om_lock);
    void *r = NULL;
    for (unsigned n = 0, i = om_h(k); n < OM_SIZE; n++, i = (i + 1) & (OM_SIZE - 1)) {
        if (g_om[i].k == k) { r = g_om[i].v; g_om[i].k = (void *)1; g_om[i].v = NULL; if (g_om_live) g_om_live--; g_om_tomb++; break; }
        if (!g_om[i].k) break;
    }
    /* r190 (04-9): las tumbas nunca se limpiaban: tras ~262k objetos
     * cerrados sin reutilizar hueco, cada get/put/del escaneaba
     * cadenas de tumbas hasta OM_SIZE bajo el lock global. Al pasar
     * media tabla en tumbas se reinsertan los vivos y se limpia;
     * si no hay memoria para la copia, se sigue como antes. */
    if (g_om_tomb > OM_SIZE / 2) {
        om_ent *live = malloc((g_om_live ? g_om_live : 1) * sizeof *live);
        if (live) {
            unsigned m = 0;
            for (unsigned i = 0; i < OM_SIZE; i++) if (g_om[i].k && g_om[i].k != (void *)1) live[m++] = g_om[i];
            memset(g_om, 0, sizeof g_om); g_om_tomb = 0; g_om_live = m;
            for (unsigned j = 0; j < m; j++) { unsigned i = om_h(live[j].k); while (g_om[i].k) i = (i + 1) & (OM_SIZE - 1); g_om[i] = live[j]; }
            free(live);
        }
    }
    pthread_mutex_unlock(&g_om_lock);
    return r;
}
/* r105: tb y la configuracion de DM_DETCLOCK se inicializaban sin
 * sincronizar; dos hilos en el primer uso podian leerlos a medio escribir
 * (denom 0 en now_ns: division por cero). pthread_once, como el resto. */
static plat_timebase_t g_tb;
static void tb_init(void) { plat_timebase(&g_tb); }
uint64_t now_ns(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, tb_init);
    /* r114: abs*numer envolvia a los ~anos de uptime (numer>1 en Apple)
     * y el reloj monotono retrocedia. Dividir primero con resto. */
    uint64_t t = plat_abs_time();
    return t / g_tb.denom * g_tb.numer + t % g_tb.denom * g_tb.numer / g_tb.denom;
}
// Guest clock: the system counters the guest can read (mrs cntpct gate, svc GetSystemTick) all go through here. Default = now_ns().
// Freeze (only for the test driver DM_TICK_HOLD): while frozen the guest clock does not advance ⇒ the game's next tick never comes due; after unfreezing the frozen duration is subtracted, the guest clock is continuous with no jump
// DM_DETCLOCK=<step ns> (for replay / test runs; product runs do not set it = wall clock): from the first present on the guest clock becomes "advance a fixed step per present", not following the wall clock --
// the client's per-frame dt and the server tick catch-up snapshots are both determined by the present count, so frame N in a run is byte-for-byte comparable between two passes of the same replay (the foundation of byte-for-byte picture proof).
// Before the first frame the wall clock is still used (the boot period has waits that poll by time, freezing would hang them). At the switch it jumps forward to a fixed base (r240, r238 04-1: continuing from the wall value made the absolute tick differ every pass, so a game seeding its RNG or an animation phase from the absolute tick never reproduced; the base is past any device uptime, so the jump is always forward, never back over a boot deadline already read). Product runs do not set DM_DETCLOCK and never see the jump. It does not advance while frozen.
static _Atomic uint64_t g_gfrozen, g_glag, g_gdet, g_guest_frame; static _Atomic int g_gfz, g_gdet_on; static uint64_t g_gdet_step = 1;
uint64_t dm_guest_frame(void) { return atomic_load(&g_guest_frame); }
static int g_detclock_c;
static int detclock_cfg(void);   /* r118 (04-6) */
static void detclock_init(void) {
    /* r118 (04-6): strtoull(e,0,0) aceptaba "10junk" como 10,
     * hex/octal por la base 0 y "-1" como un paso enorme: el reloj
     * determinista se encendia con un paso no pretendido. Digitos
     * decimales exactos y tope de 10 s por present; basura =
     * apagado con linea roja. */
    const char *e = getenv("DM_DETCLOCK"); g_gdet_step = 0;
    /* r144 (04-9): " 1000\r\n" de env.txt apagaba el reloj y el valor
     * crudo entero se ecoaba en el log. Recorte y sin eco. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
    size_t en = e ? strlen(e) : 0;
    while (en && (e[en-1] == ' ' || e[en-1] == '\t' || e[en-1] == '\r' || e[en-1] == '\n')) en--;
    if (en) {
        uint64_t v = 0; int ok = 1;
        for (size_t i = 0; i < en; i++) {
            if (e[i] < '0' || e[i] > '9' || v > 1000000000ull) { ok = 0; break; }
            v = v * 10 + (uint64_t)(e[i] - '0');
        }
        if (ok && v <= 10000000000ull) g_gdet_step = v;
        else LOG("[RED] DM_DETCLOCK: want a plain decimal step in ns (at most 10 s); deterministic clock off");
    }
    g_detclock_c = g_gdet_step > 0;
}
uint64_t dm_detclock_step(void) { return detclock_cfg() ? g_gdet_step : 0; }   /* r118 (04-6): el paso ya validado, para el pace de present */
static int detclock_cfg(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;   // r105
    pthread_once(&once, detclock_init);
    return g_detclock_c;
}
/* r120 (04-6): now-lag envolvia a un reloj enorme si el lag
 * guardado pasaba el now leido (carrera freeze/unfreeze). */
static uint64_t wall_guest_ns(void) { if (atomic_load(&g_gfz)) return atomic_load(&g_gfrozen); uint64_t now = now_ns(), lag = atomic_load(&g_glag); return now >= lag ? now - lag : 0; }
uint64_t guest_ns(void) { return atomic_load(&g_gdet_on) ? atomic_load(&g_gdet) : wall_guest_ns(); }
/* Tanda 23 (CI #47): proyección host->guest idéntica a nxnative
 * (dm/host/hle_os.c); la mitad Apple la usa para los timestamps GPU.
 * Sin ella quedaba la débil identidad de nvn_mtl.m y una pausa o
 * DM_DETCLOCK desalineaba los reportes del guest clock. */
int guest_clock_pinned(void) { return atomic_load(&g_gdet_on) || atomic_load(&g_gfz); }
int guest_clock_frozen(void) { return atomic_load(&g_gfz); }
uint64_t guest_ns_at_host_time(uint64_t host_ns) {
    if (atomic_load(&g_gdet_on)) return atomic_load(&g_gdet);
    if (atomic_load(&g_gfz)) return atomic_load(&g_gfrozen);
    uint64_t lag = atomic_load(&g_glag);
    return host_ns >= lag ? host_ns - lag : 0;
}
// The system counter on that clock: 19.2 MHz on the Switch, 31.25 MHz (32 ns a tick) on the Switch 2, whose SDK reads cntpct_el0 and converts with that rate
// (nn::os::GetSystemTickFrequency answers 0x1dcd650, sdk 20.5.19 Ounce). Read at 19.2 MHz, every tick span a Switch 2 game measured came out 1.63 times too short, and the
// same clock's GPU timestamps 1.63 times too late: Donkey Kong Bananza's frame-rate controller took its frame for seconds long and held it at 20 fps (present interval 3)
/* r120 (04-6): guest_ns()*12 envolvia antes de dividir. */
uint64_t guest_ticks(void) { uint64_t ns = guest_ns(); return dm_sdk_ounce() ? ns / 32 : (uint64_t)((__uint128_t)ns * 12 / 625); }
int dm_detclock_enabled(void) { return detclock_cfg() && atomic_load(&g_gdet_on); }
void dm_guest_frame_tick(void) {
    crash_watch_frame();
    atomic_fetch_add(&g_guest_frame, 1);
    if (!detclock_cfg()) return;
    if (!atomic_load(&g_gdet_on)) {
        /* r240 (r238 04-1): base fija 2^58 ns (~9.1 anos, mas que
         * cualquier uptime): el tick absoluto del frame N es el mismo
         * en cada pasada, como promete el comentario de arriba. */
        uint64_t pared = wall_guest_ns(), base = 1ull << 58;
        atomic_store(&g_gdet, pared > base ? pared : base); atomic_store(&g_gdet_on, 1);
        /* r241 (04-4): el salto tambien es un avance del reloj guest
         * (cruza todo deadline leido en pared), pero no avisaba:
         * quien esperaba en WaitSynchronization dormia su timeout de
         * pared entero antes de verlo vencido, a diferencia de cada
         * present posterior. Avisar como en el avance por present. */
        dm_guest_clock_advanced();
        LOG("DM_DETCLOCK: from the first present on, the guest clock advances by presents, step %llu ns", (unsigned long long)g_gdet_step); return;
    }
    if (!atomic_load(&g_gfz)) { atomic_fetch_add(&g_gdet, g_gdet_step); dm_guest_clock_advanced(); }
}
static void guest_clock_freeze_apply(int on) {
    if (on && !atomic_load(&g_gfz)) { atomic_store(&g_gfrozen, now_ns() - atomic_load(&g_glag)); atomic_store(&g_gfz, 1); }
    else if (!on && atomic_load(&g_gfz)) { atomic_store(&g_glag, now_ns() - atomic_load(&g_gfrozen)); atomic_store(&g_gfz, 0); }
}
// Freezing has several unrelated reasons (0 freeze tick for testing / loading screen, 1 App in background, 2 system keyboard up): freeze if any holds, release only when all are lifted --
// otherwise "switch to background and back while the keyboard is up" would be released early by the unfreeze on returning to foreground
static pthread_mutex_t g_gfz_mu = PTHREAD_MUTEX_INITIALIZER; static unsigned g_gfz_reasons;
// A suspended application does not run: Horizon suspends the whole process out of focus, iOS suspends a background app. The host freezes the guest clock in the background but its
// guest threads go on until they block, so a guest reading the clock twice there saw no time pass. Super Mario Galaxy 2's frame pacing (main+0x5926a8) took the interval between two
// frames as its period, got 0, and the next frame's loop that steps by it (main+0x9abd0) never ended. Guest reads of the system counter (the cntpct gate, svc GetSystemTick) wait while
// the app is in the background (reason 1); host work (dm_host_work: inside a submit or present, which the graphics suspend waits for) reads the frozen clock, as do the other reasons
static pthread_cond_t g_gfz_cv = PTHREAD_COND_INITIALIZER; static _Atomic int g_gfz_bg;
void guest_clock_read_wait(void) {
    if (!atomic_load(&g_gfz_bg) || atomic_load(&dm_host_work)) return;
    pthread_mutex_lock(&g_gfz_mu);
    while (g_gfz_reasons & 2u) pthread_cond_wait(&g_gfz_cv, &g_gfz_mu);
    pthread_mutex_unlock(&g_gfz_mu);
}
void guest_clock_freeze_for(int reason, int on) {
    if (reason < 0 || reason >= 32) return;   // r105: 1u << reason era UB fuera de 0..31
    pthread_mutex_lock(&g_gfz_mu);
    if (on) g_gfz_reasons |= 1u << reason; else g_gfz_reasons &= ~(1u << reason);
    guest_clock_freeze_apply(g_gfz_reasons != 0);
    atomic_store(&g_gfz_bg, (g_gfz_reasons & 2u) != 0);
    if (!(g_gfz_reasons & 2u)) pthread_cond_broadcast(&g_gfz_cv);   // after the clock is running again: a released read sees it continue
    pthread_mutex_unlock(&g_gfz_mu);
}
void guest_clock_freeze(int on) { guest_clock_freeze_for(0, on); }
// The suspended application (Android: the game paused by the user or on its return, and in the background; nxhost_lifecycle). The clock freeze above stops only the threads
// that read the clock: guest sleeps and timed waits run on host time, so a thread looping on a timed wait, a sleep, a yield or a spin gate went on waking hundreds of times a
// second with the game frozen, which burns power for nothing. Horizon suspends the whole process; here each guest thread stops at its next SVC (hle.c gate_dispatch), spin
// gate (dm_spin_wait) or sleep (dm_guest_sleep_ns), and waits on a condition variable without waking until the suspend ends. Host work (a submit or present that is under way)
// is never stopped. Set after the graphics suspend has drained the GPU work, lifted before the graphics resume
static pthread_mutex_t g_gs_mu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t g_gs_cv = PTHREAD_COND_INITIALIZER; static _Atomic int g_gs;
void dm_guest_suspend(int on) {
    pthread_mutex_lock(&g_gs_mu);
    atomic_store(&g_gs, on != 0);
    if (!on) pthread_cond_broadcast(&g_gs_cv);
    pthread_mutex_unlock(&g_gs_mu);
}
int dm_guest_suspended(void) { return atomic_load(&g_gs); }
// Only guest threads stop: a host thread that runs guest code (the movie decoder calling the game's operator delete, hle_movie.c) is no guest thread of the suspended app.
// hle_thread.c answers by its thread record; a unit linked without it has no guest threads to stop
__attribute__((weak)) int dm_is_guest_thread(void) { return 0; }
void dm_guest_suspend_wait(void) {
    if (!atomic_load(&g_gs) || atomic_load(&dm_host_work) || !dm_is_guest_thread()) return;
    pthread_mutex_lock(&g_gs_mu);
    while (atomic_load(&g_gs)) pthread_cond_wait(&g_gs_cv, &g_gs_mu);
    pthread_mutex_unlock(&g_gs_mu);
}
// Entropy source: true random by default (arc4random); with DM_DETCLOCK on it becomes a fixed-seed splitmix64 stream (so that replay pictures are byte-for-byte comparable, the camp blue fire particles differed between two passes).
// r240 (r238 04-2): the stream is per thread, seeded by the guest thread ID (never reused, hle.h), not one shared stream: which word a thread got used to depend on scheduling, and the byte outlet discarded the tail of the last u64 of every 4 KiB chunk, so the stream also depended on how sizes were split. Now each thread's words are its own sequence whatever the scheduling, and the byte outlet keeps its leftover bytes, so a thread's byte stream is the same however its calls are chunked. Host threads (ID 0) take a slot in first-use order. The word count is reported in the log (first word and every 1000).
static _Atomic uint64_t g_detrng_n, g_detrng_host;
typedef struct { uint64_t seed, ctr, resto, id; int resto_n, listo; } detrng_t;   /* r241 (04-3): id = guest ID sembrado, 0 = ranura host */
static _Thread_local detrng_t g_detrng_tls;
static detrng_t *detrng(void) {
    detrng_t *s = &g_detrng_tls;
    uint64_t id = dm_thread_id_self();
    /* r241 (04-3): el TLS se sembraba una vez por pthread, pero un
     * pthread puede pedir entropia como host (ranura por orden de
     * primer uso) y despues ser el hilo guest principal, o reusarse
     * para otro guest: heredaba la semilla host/ajena y su flujo
     * dependia de quien pidio antes, no de su ID. Al aparecer un ID
     * guest distinto del sembrado se resiembra por ese ID; una
     * llamada host posterior en el mismo pthread conserva el flujo
     * guest, como conserva su identidad. */
    if (!s->listo || (id && s->id != id)) {
        uint64_t semilla = id ? id : (1ull << 32) + atomic_fetch_add(&g_detrng_host, 1);
        s->seed = 0x5357444554524e47ull ^ semilla * 0x9E3779B97F4A7C15ull;
        s->ctr = 0; s->resto = 0; s->resto_n = 0; s->id = id;
        s->listo = 1;
    }
    return s;
}
static uint64_t detrng_word(detrng_t *s) {
    uint64_t z = s->seed + ++s->ctr * 0x9E3779B97F4A7C15ull;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull; z = (z ^ (z >> 27)) * 0x94D049BB133111EBull; z ^= z >> 31;
    uint64_t n = atomic_fetch_add(&g_detrng_n, 1) + 1; if (n == 1 || n % 1000 == 0) LOG("DM_DETCLOCK: deterministic entropy word %llu", (unsigned long long)n);
    return z;
}
uint64_t dm_entropy64(void) {
    if (!detclock_cfg()) return ((uint64_t)arc4random() << 32) | arc4random();
    detrng_t *s = detrng(); s->resto_n = 0;   // a word call drops the byte leftover: mixing outlets on one thread follows their order, as before
    return detrng_word(s);
}
// The deterministic byte stream of this thread (getentropy/csrng/svc): continuous across calls and chunk sizes
static void det_entropy_bytes(uint8_t *buf, size_t k) {
    detrng_t *s = detrng();
    for (size_t i = 0; i < k; ) {
        if (!s->resto_n) { s->resto = detrng_word(s); s->resto_n = 8; }
        size_t toma = k - i < (size_t)s->resto_n ? k - i : (size_t)s->resto_n;
        memcpy(buf + i, (uint8_t *)&s->resto + (8 - s->resto_n), toma);
        s->resto_n -= (int)toma; i += toma;
    }
}
HLE("getentropy", int, g_getentropy, void *p, size_t n) {
    /* r94: p is a guest pointer and was filled in place: a buffer at a
     * page end (or in read-only guest memory, or NULL with n > 0) crashed
     * the host instead of failing. Fill a host chunk and copy it out
     * through plat_mem_write; what does not fit whole is EFAULT. */
    if (!n) return 0;
    if (!p) { errno = EFAULT; return -1; }
    /* r120 (04-6): un buffer que cruzaba el final de pagina recibia
     * los trozos que cabian y luego EFAULT, contra lo que promete el
     * comentario de r94 (entero o nada). Se comprueba el rango
     * entero antes de escribir el primer trozo. */
    if ((uint64_t)(uintptr_t)p > UINT64_MAX - n) { errno = EFAULT; return -1; }
    for (uint64_t cur = (uint64_t)(uintptr_t)p, end = cur + n; cur < end;) {
        uint64_t at, sz; int prot;
        if (plat_mem_region(cur, &at, &sz, &prot) || at > cur || !sz || at > UINT64_MAX - sz || at + sz <= cur || !(prot & PROT_WRITE)) { errno = EFAULT; return -1; }   /* r180 (04-1): una region que acaba en cur no hacia avanzar el bucle (la plat de Apple ya lo garantiza; la guarda no depende de ella) */
        cur = at + sz;
    }
    int det = detclock_cfg();
    for (size_t i = 0; i < n; ) {
        uint8_t buf[4096]; size_t k = n - i < sizeof buf ? n - i : sizeof buf;
        if (!det) arc4random_buf(buf, k);
        else det_entropy_bytes(buf, k);   /* r240 (r238 04-2): flujo continuo por hilo, sin descartar la cola de cada trozo */
        if (plat_mem_write((uint64_t)(uintptr_t)p + i, buf, k)) { errno = EFAULT; return -1; }
        i += k;
    }
    return 0;
}
// The SDK's own getentropy (Unicorn Overlord, SDK 16.2.4: std::random_device at nnMain) fills through nn::crypto::GenerateCryptographicallyRandomBytes, which opens the csrng service;
// Pokémon Legends: Z-A (SDK 19) calls it first thing in nnMain (main+0x1734b4)
// (InitializeCsrng → sm::Initialize, the game aborted there). The call goes through the sdk's PLT, so the takeover gives it the same stream as getentropy above
HLE_FORCE("_ZN2nn6crypto36GenerateCryptographicallyRandomBytesEPvm", "csrng service; host entropy (the getentropy stream)", void, g_csrng_bytes, void *p, size_t n) {
    /* r105: el EFAULT de g_getentropy se ignoraba y el buffer del guest
     * quedaba sin rellenar en silencio (la API no tiene canal de error:
     * al menos queda dicho en rojo, no se finge entropia). */
    /* r168 (04-6): said++ sin carga previa contaba para siempre:
     * overflow con signo (UB) y el aviso resucitaba, el patron
     * que r163/r164 cerraron en el resto. Idem codec/fs/movie. */
    if (g_getentropy(p, n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] csrng: %zu bytes to %p not filled whole (EFAULT); the guest buffer may be partly filled", n, p);   /* r226 (04-3): getentropy escribe por trozos de 4 KiB; un fallo a mitad ya habia rellenado los anteriores */ }
}

// ---------- getenv: the game profile's game_env ----------
// Horizon gives a program no environment, and the SDK's C library starts with an empty environ. Runtimes that take their settings from the environment then run on defaults sized for the
// Switch's 64 GB alias region: Absolum's .NET GC (NativeAOT) reserves 5 × its heap limit as its region range, 3.75 GB, unless DOTNET_GCRegionRange says otherwise.
// The profile's game_env (KEY=VALUE, separated by spaces; DM_GAME_ENV overrides it, also from Documents/env.txt) answers getenv for those names; any other name goes to the SDK's own getenv
static const char **g_env_kv;   // "KEY=VALUE" strings, NULL-terminated
static void game_env_init(void) {
    const char *e = getenv("DM_GAME_ENV"); if (!e) e = DM_GAME_ENV; if (!e) e = "";   /* r37: perfil sin env */
    /* r148 (04-7): DM_GAME_ENV artesanal (env.txt) sin cota: el
     * dup-check era O(k^2) con k claves del archivo y OOM en el
     * primer getenv guest era die(). Tope de entradas y de tokens
     * procesados (un perfil real trae unas pocas), y sin memoria
     * el entorno queda vacio con linea roja, no abort. */
    int n = 0; for (const char *p = e; *p; p++) n += *p == '=';
    if (n > 1024) n = 1024;
    static const char *empty_env[] = { NULL };
    if (!(g_env_kv = calloc((size_t)n + 1, sizeof *g_env_kv))) { g_env_kv = empty_env; LOG("[RED] game_env: no memory; the game environment is empty"); return; }
    char *s = strdup(e);
    if (!s) { free((void *)g_env_kv); g_env_kv = empty_env; LOG("[RED] game_env: no memory; the game environment is empty"); return; }
    int k = 0;
    /* r52: strtok_r, not strtok: this runs on the guest's first getenv,
     * with other guest threads live and sharing the host libc, so the
     * global strtok state raced a guest strtok on another thread (and
     * could hand it this copy's tokens, or take its). The other strtok
     * sites run in host preload, before any guest thread exists. */
    char *save = NULL;
    /* r120 (04-7): una clave repetida dejaba la primera mandando en
     * silencio (DM_GAME_ENV no podia corregir el perfil) y "=x"
     * ocupaba sitio sin nombre. La ultima gana; sin clave, fuera. */
    int ntok = 0, dropped = 0;   /* r168 (04-4) */
    char *t;   /* r226 (04-2): con 4096 tokens exactos ntok llegaba a 4096 y el aviso de abajo decia que sobraban */
    for (t = strtok_r(s, " \t\r\n", &save); t && ntok < 4096; t = strtok_r(NULL, " \t\r\n", &save), ntok++) {   /* r144 (04-9): tabs/CRLF de env.txt quedaban pegados a clave/valor */
        char *eq = strchr(t, '='); if (!eq || eq == t) continue;
        int dup = -1; for (int i = 0; i < k; i++) if (!strncmp(g_env_kv[i], t, (size_t)(eq - t)) && g_env_kv[i][eq - t] == '=') dup = i;
        if (dup >= 0) g_env_kv[dup] = t; else if (k < n) g_env_kv[k++] = t; else dropped++;   /* r168 (04-4) */
    }
    /* r168 (04-4): pasadas 1024 claves distintas el resto se
     * descartaba en silencio (el aviso era solo por tokens):
     * getenv devolvia el defecto del SDK sin decir que la
     * entrada puesta no entro. */
    if (dropped) LOG("[RED] game_env: %d entries past the 1024 kept are ignored", dropped);
    if (t) LOG("[RED] game_env: more than 4096 entries; the rest are ignored");   /* r226 (04-2): t es el token 4097, el primero sin procesar */
    if (k) LOG("game environment (%s): %d entries", getenv("DM_GAME_ENV") ? "DM_GAME_ENV" : "game profile game_env", k);   /* r144 (04-9): valores enteros al log (controles/sensibles) */
    else free(s);   // no accepted entry points into the copy
}
static const char *const *game_env(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, game_env_init); return g_env_kv; }
HLE_FORCE("getenv", "the game profile's game_env answers its names; the SDK's own getenv (an empty environ on Horizon) the rest", char *, g_getenv, const char *name) {
    /* r52: atomic: two guest threads' first getenv raced the plain
     * static's read/write (same value, but a data race all the same). */
    static _Atomic(char *(*)(const char *)) orig;
    /* r113: name es guest y strlen lo recorria en sitio: un nombre
     * sin NUL al final de una pagina tumbaba el host. Copia acotada;
     * sin NUL en 254 bytes no es un nombre que responder. */
    if (!name) return NULL;   /* r114: NULL llegaba al getenv del SDK como "" */
    if ((uint64_t)(uintptr_t)name > UINT64_MAX - 255) return NULL;   /* r180 (04-8): name+n envolvia cerca del fin del espacio guest y la copia acotada leia memoria baja ajena como continuacion del nombre, como nvn_lookup en r178 */
    char shown[256]; size_t n = 0;
    if (name) {
        while (n + 1 < sizeof shown && !plat_mem_read((uint64_t)(uintptr_t)name + n, shown + n, 1) && shown[n]) n++;
        if (n + 1 >= sizeof shown || plat_mem_read((uint64_t)(uintptr_t)name + n, shown + n, 1) || shown[n]) return NULL;
    }
    shown[n] = 0;
    for (const char *const *p = game_env(); n && *p; p++) if (!strncmp(*p, shown, n) && (*p)[n] == '=') return (char *)*p + n + 1;
    char *(*f)(const char *) = atomic_load(&orig);
    if (!f) { f = guest_sym("getenv"); if (!f) return NULL; atomic_store(&orig, f); }
    return f(shown);
}

// ---------- nn::mem::StandardAllocator::Allocate(size): blocks of 64 KB and more start on a 64 KB boundary, as a memory pool's GPU address does on hardware (sa_align.h) ----------
// Found on 13 Sentinels 1.10's own malloc (main 4b632573…, main+0x310550), which is StandardAllocator::Allocate(size). It gets the storage of a GPU memory pool from malloc rounded only to 4 KB (main+0x3073b8),
//   then cuts three ring heaps out of the pool at 64 KB alignment relative to the GPU address (main+0x30c118), and the pool size is exactly their sum (main+0x307adc). On the Switch a pool's GPU address is aligned to a big page;
//   the host's GPU address is the CPU address, which is only 4 KB aligned, so up to 60 KB is lost at the start, the third ring heap (16 MB, used by the main thread's allocations while a command buffer is recorded) does not fit and keeps base 0,
//   and the first allocation while recording writes through a null pointer (main+0x2fa9a0, when the prologue enters its first battle).
// Unicorn Overlord 1.05 (main c841ffe2…), the same engine: operator new (main+0x5a55d4) takes the calling thread's ring heap (bump allocator main+0x5b8504: cursor +0x20 starts at the base) and one kept base 0.
//   Past the title screen the first allocation from it returned 0, which operator new's null check skipped, and the next returned 0x200; its constructor (main+0x5a3224 via main+0x4c754) wrote to 0x268.
// This was the profile key alloc_big_align (those two games' five profiles); it is now the default for every game, so a pool's storage from the SDK's allocator gets the alignment
//   its GPU address has on hardware whatever engine cuts it. DM_ALLOC_BIG_ALIGN=0 turns it off for one run. An aligned request the heap refuses is asked again without the
//   alignment (the request hardware would have seen). Counters and the cost model: sa_align.h; the log line at the 1st, 2nd, 4th … aligned block gives them with the heap's free space
static void *(*g_sa_alloc)(void *, size_t), *(*g_sa_alloc_al)(void *, size_t, size_t);
static size_t (*g_sa_free_size)(const void *), (*g_sa_free_big)(const void *);   // GetTotalFreeSize / GetAllocatableSize, for the log line only (NULL in an SDK without them)
static int g_sa_big_align;
static sa_stats g_sa_st;
static pthread_once_t g_sa_once = PTHREAD_ONCE_INIT;
static void sa_init(void) {
    module_t *ms = NULL; for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "sdk")) ms = &g_mod[i];
    g_sa_alloc = ms ? module_sym(ms, "_ZN2nn3mem17StandardAllocator8AllocateEm") : NULL;
    g_sa_alloc_al = ms ? module_sym(ms, "_ZN2nn3mem17StandardAllocator8AllocateEmm") : NULL;
    if (!g_sa_alloc) die("StandardAllocator::Allocate not found in the SDK");
    /* r118 (04-10): sin la variante alineada Allocate(size,alignment)
     * la primera asignacion moria, aunque la normal existiera: se
     * pasa a la SDK sin alineacion extra (como con
     * DM_ALLOC_BIG_ALIGN=0) y se dice en rojo. */
    g_sa_free_size = ms ? module_sym(ms, "_ZNK2nn3mem17StandardAllocator16GetTotalFreeSizeEv") : NULL;
    g_sa_free_big = ms ? module_sym(ms, "_ZNK2nn3mem17StandardAllocator18GetAllocatableSizeEv") : NULL;
    const char *sae = getenv("DM_ALLOC_BIG_ALIGN");
    /* r137 (04-7): un DM_ALLOC_BIG_ALIGN invalido caia al defecto
     * (encendido) en silencio; el log de abajo lo anunciaba como
     * "the default" sin decir que el valor puesto no valia. */
    { const char *x = sae;   /* r144 (04-9): el aviso usaba strcmp crudo y " 0 " se anunciaba invalido aunque sa_align_mode lo aceptaba y apagaba */
      if (x) { while (*x == ' ' || *x == '\t' || *x == '\r' || *x == '\n') x++; }
      size_t xn = x ? strlen(x) : 0;
      while (xn && (x[xn-1] == ' ' || x[xn-1] == '\t' || x[xn-1] == '\r' || x[xn-1] == '\n')) xn--;
      if (xn && !(xn == 1 && (x[0] == '0' || x[0] == '1')))
          LOG("[RED] DM_ALLOC_BIG_ALIGN: want 0 or 1; using the default (on)"); }
    const char *why; g_sa_big_align = sa_align_mode(sae, DM_GAME_ALLOC_BIG_ALIGN, &why);
    if (!g_sa_alloc_al && g_sa_big_align) { g_sa_big_align = 0; LOG("[RED] StandardAllocator::Allocate(size, alignment) not in this SDK: big allocations keep the SDK's alignment"); }   /* r118 (04-10) */
    LOG("StandardAllocator::Allocate: allocations ≥ 64 KB %s (%s; a memory pool's GPU address on hardware, see sa_align.h)", g_sa_big_align ? "are 64 KB aligned" : "keep the SDK's alignment", why);
}
HLE_FORCE("_ZN2nn3mem17StandardAllocator8AllocateEm", "blocks of 64 KB and more 64 KB aligned for every game (a memory pool's GPU address on hardware, sa_align.h; DM_ALLOC_BIG_ALIGN=0 off), smaller ones passed straight to the SDK", void *, h_mem_SAAllocate, void *self, size_t size) {
    pthread_once(&g_sa_once, sa_init);
    size_t al = sa_align_for(size, g_sa_big_align);
    if (!al) return g_sa_alloc(self, size);
    void *p = g_sa_alloc_al(self, size, al); int res = 1;
    if (!p) { p = g_sa_alloc(self, size); res = p ? 2 : 0; }
    if (sa_note(&g_sa_st, size, res)) {
        double M = 1048576.0;
        LOG("%sStandardAllocator::Allocate: %s %#zx at %p; aligned so far %llu (%.1f MiB, %llu a whole number of 4 KB pages), refused aligned %llu, refused %llu; at most %.1f MiB left unused before them; heap free %.1f MiB, largest block %.1f MiB",
            res == 1 ? "" : "[RED] ", res == 1 ? "64 KB aligned" : res == 2 ? "refused 64 KB aligned, given unaligned:" : "refused:", size, p,
            (unsigned long long)atomic_load(&g_sa_st.n), atomic_load(&g_sa_st.bytes) / M, (unsigned long long)atomic_load(&g_sa_st.pool_shape),
            (unsigned long long)atomic_load(&g_sa_st.fallback), (unsigned long long)atomic_load(&g_sa_st.failed), sa_pad_bound(&g_sa_st) / M,
            g_sa_free_size ? g_sa_free_size(self) / M : -1.0, g_sa_free_big ? g_sa_free_big(self) / M : -1.0);
    }
    return p;
}
