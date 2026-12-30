// Host lifecycle: graceful exit (SIGTERM; on iOS the App termination callback calls dm_host_shutdown).
// Pause audio, suspend graphics (wait for in-flight NVN calls to end and drain GPU work), then _exit(0); a 1.5 s fallback goes straight to _exit(0).
// The default action also exits in about 0.08 s (exit code 143); the value of this function is stopping background threads in order, exit code 0, and giving the iOS lifecycle callback an entry.
#include "hle.h"
#include <stdatomic.h>
#include <signal.h>
#include <unistd.h>
void hlecount_flush(void); void dm_rec_finish(void);
static void shutdown_late(void *unused) { (void)unused; LOG("[RED] graceful exit not done in 1.5 seconds, exiting at once"); _exit(0); }
static void on_sigterm(void *unused) { (void)unused; dm_host_shutdown("SIGTERM"); }
void dm_host_shutdown(const char *why) {
    static _Atomic int once;
    /* r93: a second caller (SIGTERM racing the iOS termination callback,
     * or the in-game quit) returned at once while the first shutdown was
     * still flushing: the termination callback returning is what lets
     * the system suspend/kill the process, so the graceful exit it was
     * waiting for could be cut off mid-flush. Shutdown never returns
     * (it ends in _exit, with the 1.5 s fallback armed below), so a
     * later caller parks instead of returning. A re-entrant call from
     * inside the shutdown steps parks too and the fallback still exits. */
    if (atomic_exchange(&once, 1)) { LOG("[RED] graceful exit already under way: this caller (%s) parks until it exits", why ? why : "(unnamed)"); for (;;) pause(); }   /* r188 (04-7): el segundo llamante aparcaba en silencio */
    /* r181 (04-2): plat_after_ns es void y no puede anunciar un
     * fallo al armar; en Apple (plat_apple.c) es dispatch_after_f
     * sobre la cola global, sin retorno de error: armar no falla
     * alli. Otra plat que pudiera fallar necesitaria firma con
     * estado (parcial). */
    plat_after_ns(1500000000ull, shutdown_late, NULL);   /* r116 (04-5): fallback armado lo primero; tras el flush/log, un flush colgado dejaba la salida sin fallback */
    uint64_t t0 = now_ns(); diag_flush_repeats(1); LOG("received %s: graceful exit", why ? why : "(unnamed)");   // #976, the game log's pending repeat count first (trylock)
    hlecount_flush();                               // DM_HLECOUNT: _exit does not run atexit, write a copy here
    dm_rec_finish();                                // DM_REC: the held state and the buffered steps (hle_hid.c)
    dm_audio_suspend_for(1, 1);   /* r205 (04-3): salida, motivo propio */
    dm_gfx_suspend(1);
    dm_cheats_exit();                               /* r116 (04-5): salida limpia solo tras suspender audio/gfx; si el fallback corta en el drenado, el siguiente arranque entra en safe mode */
    uint64_t t1 = now_ns(); LOG("graceful exit done (%.3f s)", (t1 >= t0 ? t1 - t0 : 0) / 1e9);
    _exit(0);
}
void dm_term_install(void) {
    static _Atomic int once; if (atomic_exchange(&once, 1)) return;   // r93: a second install armed a second signal source for the same SIGTERM
    plat_on_signal(SIGTERM, on_sigterm, NULL);      // the default action is not taken: the exit is wrapped up on an ordinary thread
}
