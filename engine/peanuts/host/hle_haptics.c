// nn::hid vibration is persistent device state: an unwritten motor keeps its value until stopped.
// No game-specific timing, strength compensation or save-file access belongs here.
#include "hle_haptics.h"
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <stdatomic.h>   /* r188 (04-2) */
#include <stdio.h>   /* r188 (04-2): esta TU no trae LOG */
/* r188 (04-2): jugador/motor invalidos y actualizaciones a un
 * jugador no disponible se descartaban en silencio, y level
 * recortaba n>2 sin decirlo: el front end no sabia que su
 * vibracion no llego. Log acotado, respuestas intactas. */
#define HAP_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) fprintf(stderr, "[dm] " __VA_ARGS__); } while (0)

_Static_assert(sizeof(dm_vibration) == 16, "VibrationValue");
static const dm_vibration idle = {0, 160, 0, 320};
static pthread_mutex_t lock;   /* r109: recursivo, ver abajo */
static void lock_init(void) { pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&lock, &a); pthread_mutexattr_destroy(&a); }
static void hlock(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, lock_init); pthread_mutex_lock(&lock); }
static void hunlock(void) { pthread_mutex_unlock(&lock); }
static dm_haptic_state states[DM_PLAYERS];
static void (*output)(dm_haptic_state);
static uint32_t available;
static unsigned suspended;
static int enabled;

static int valid(int p) { return p >= 0 && p < DM_PLAYERS; }
/* r109: el sink se llama bajo lock (orden de emision garantizado):
 * con un mutex normal, un sink que reentrara en dm_haptics_* se
 * bloqueaba consigo mismo. El lock es recursivo. */
static void clear_locked(int p) {
    states[p].player = p; states[p].epoch++;
    states[p].motor[0] = states[p].motor[1] = idle;
    /* r119 (04-8): init/route/clear emitia idle aun desactivado o
     * suspendido, contra el resto del archivo. */
    if (output && enabled && !suspended) output(states[p]);
}
void dm_haptics_init(void (*sink)(dm_haptic_state), int on) {
    hlock();
    /* r173 (04-9): re-init con otro sink dejaba el motor del sink
     * viejo vibrando (available se ponia a 0 sin emitir idle, contra
     * set_enabled/suspend). Idle al sink saliente antes de cambiar. */
    if (output && enabled && !suspended) for (int p = 0; p < DM_PLAYERS; p++) if (available >> p & 1) {
        dm_haptic_state z = states[p]; z.player = p; z.epoch = states[p].epoch + 1; z.motor[0] = z.motor[1] = idle; output(z); }
    output = sink; enabled = on != 0; available = 0;   /* r180 (04-3): re-init borraba la suspension vigente y un send posterior emitia en segundo plano; la suspension la levantan sus razones, no el init */   /* r157 (04-5): enabled sin normalizar y clear emitia idle a no disponibles en el init */
    /* r176 (04-1): el idle al sink saliente lleva epoch+1 (r173) y
     * este ++ dejaba el estado en ese mismo epoch: la siguiente
     * emision al mismo sink repetia el epoch del idle y podia
     * descartarse como rancia. Dos pasos: el estado queda por
     * encima de lo ya emitido. */
    for (int p = 0; p < DM_PLAYERS; p++) { states[p].player = p; states[p].epoch += 2; states[p].motor[0] = states[p].motor[1] = idle; }
    hunlock();
}
void dm_haptics_route(int p, int on) {
    if (!valid(p)) { HAP_LOG("[RED] haptics route for player %d: dropped\n", p); return; }   /* r188 (04-2) */
    hlock();
    if (on) available |= 1u << p; else available &= ~(1u << p);
    clear_locked(p);
    hunlock();
}
void dm_haptics_clear(int p) {
    if (!valid(p)) { HAP_LOG("[RED] haptics clear for player %d: dropped\n", p); return; }   /* r188 (04-2) */
    hlock(); clear_locked(p); hunlock();
}
uint64_t dm_haptics_epoch(int p) {
    hlock();
    uint64_t e = valid(p) ? states[p].epoch : 0;
    hunlock(); return e;
}
int dm_haptics_enabled(void) {
    hlock();
    int on = enabled && output != NULL;
    hunlock(); return on;
}
/* r114-13: el interruptor en vivo de vibracion del menu
 * (DM_RUMBLE, front_ios.m) llamaba a dm_haptics_set_enabled
 * y el unico simbolo era el debil no-op de
 * front_adaptador.m: apagar no paraba el motor y encender
 * no hacia nada, con el log diciendo «game rumble off».
 * Definicion fuerte aqui: apagar emite idle con epoch
 * nuevo por jugador (invalida la cola, como suspender) y
 * encender re-emite el estado guardado del guest, que
 * dm_haptics_send ahora conserva tambien desactivado. */
void dm_haptics_set_enabled(int on) {
    hlock();
    on = on != 0;
    if (enabled != on) {
        enabled = on;
        for (int p = 0; p < DM_PLAYERS; p++) {
            states[p].player = p; states[p].epoch++;
            /* r171 (04-5): se emitia a jugadores no disponibles,
             * contra route/clear/send/actual (y el init de r157). */
            if (!output || suspended || !(available >> p & 1)) continue;
            if (on) output(states[p]);
            else {
                dm_haptic_state z = states[p];
                z.motor[0] = z.motor[1] = idle;
                output(z);
            }
        }
    }
    hunlock();
}
uint32_t dm_haptics_available(void) {
    hlock();
    uint32_t m = enabled && output ? available : 0;
    hunlock(); return m;
}
void dm_haptics_suspend(unsigned reason, int on) {
    hlock();
    unsigned before = suspended;
    if (on) suspended |= reason; else suspended &= ~reason;
    /* r105: suspender borraba el estado del guest (clear_locked) y un
     * send durante la suspension se descartaba: al volver a primer plano
     * el motor quedaba idle aunque el juego no reenviara el valor, contra
     * el estado persistente de nn::hid. El estado se conserva; al
     * suspender se emite idle con epoch nuevo (invalida la cola) y al
     * reanudar se re-emite el estado guardado. clear/route siguen
     * borrando, como esperan sus llamantes. */
    if (before != suspended) for (int p = 0; p < DM_PLAYERS; p++) {
        states[p].player = p; states[p].epoch++;
        if (!output || !(available >> p & 1)) continue;   /* r171 (04-5) */
        /* r114-13: reanudar desactivado emite idle, no el
         * estado guardado. */
        if (suspended || !enabled) { dm_haptic_state z = states[p]; z.motor[0] = z.motor[1] = idle; output(z); }
        else output(states[p]);
    }
    hunlock();
}
static float amplitude(float x) { return isfinite(x) ? fmaxf(0, fminf(1, x)) : 0; }
static float frequency(float x, float fallback) { return isfinite(x) && x > 0 ? fmaxf(40, fminf(1250, x)) : fallback; }
void dm_haptics_send(const dm_vibration_update *u, int n) {
    if (!u || n <= 0) { if (n > 0 || u) HAP_LOG("[RED] haptics send with no updates or a negative count (%d): dropped\n", n); return; }   /* r188 (04-2) */
    hlock();
    /* r105: suspendido, el valor se guarda pero no se emite.
     * r114-13: desactivado igual; antes se descartaba y al
     * reactivar en vivo el motor quedaba idle hasta que el
     * juego reenviara un valor que cree ya puesto. */
    /* r119 (04-8): sin output el valor se descartaba, a diferencia de
     * desactivado/suspendido que lo conservan; se guarda igual. */
    uint32_t changed = 0;
    for (int i = 0; i < n; i++) {
        int p = u[i].player, m = u[i].motor;
        if (!valid(p) || m < 0 || m > 1 || !(available >> p & 1)) { HAP_LOG("[RED] haptics update for player %d motor %d (not valid or not available): dropped\n", p, m); continue; }   /* r188 (04-2) */
        dm_vibration v = u[i].value;
        v.amplitude_low = amplitude(v.amplitude_low); v.amplitude_high = amplitude(v.amplitude_high);
        v.frequency_low = frequency(v.frequency_low, 160); v.frequency_high = frequency(v.frequency_high, 320);
        if (!memcmp(&v, &states[p].motor[m], sizeof v)) continue;
        states[p].motor[m] = v; changed |= 1u << p;
    }
    if (output && enabled && !suspended) for (int p = 0; p < DM_PLAYERS; p++) if (changed >> p & 1) output(states[p]);
    hunlock();
}
dm_vibration dm_haptics_actual(int p, int m) {
    hlock();
    dm_vibration v = enabled && !suspended && valid(p) && m >= 0 && m < 2 && (available >> p & 1) ? states[p].motor[m] : idle;
    hunlock(); return v;
}
dm_haptic_level dm_haptics_level(const dm_vibration *v, int n, float gain) {
    /* r91: NULL with a count dereferenced, and an unbounded count summed
     * power to inf -- sqrt(inf) * 0 gain is NaN and fminf(1, NaN) is 1,
     * full intensity from overflow. One motor or a phone mix: at most 2. */
    if (!v || n <= 0) return (dm_haptic_level){0, 0};
    if (n > 2) { HAP_LOG("[RED] haptics level with %d motors: only the first 2 count\n", n); n = 2; }   /* r188 (04-2) */
    float power = 0, weighted = 0;
    for (int i = 0; i < n; i++) {
        float lo = amplitude(v[i].amplitude_low), hi = amplitude(v[i].amplitude_high);
        lo *= lo; hi *= hi; power += lo + hi;
        weighted += lo * logf(frequency(v[i].frequency_low, 160) / 40) + hi * logf(frequency(v[i].frequency_high, 320) / 40);
    }
    if (!isfinite(gain) || gain < 0) gain = 0;
    return (dm_haptic_level){fminf(1, sqrtf(power) * gain), power > 0 ? fminf(1, weighted / (power * logf(1250.0f / 40))) : 0};
}
