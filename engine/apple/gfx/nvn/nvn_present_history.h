// Drawable callbacks and queue-drop paths publish presentation history on different threads
// while guest timing readers inspect it. Keep each sequence number and its timing fields as
// one coherent snapshot under a private leaf mutex (never acquires renderer or queue locks).
#pragma once
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>   /* r207 (02-4): memset en nvn_link_history_get, propio */

#define NVN_PRESENT_HISTORY_CAP 1024
// Negative receipt from the drawable callback. A queue merge/discard is a known drop (-1).
#define NVN_PRESENT_UNTIMED (-2.0)
typedef struct { uint64_t n; double t; } nvn_present_time;
typedef struct { uint64_t n; double target, lead_ms, gap_ms; int ticks; } nvn_link_time;
typedef struct {
    pthread_mutex_t mutex;
    uint64_t last_timed;   // most recent ticket with a positive drawable presentation timestamp
    nvn_present_time presented[NVN_PRESENT_HISTORY_CAP];
    nvn_link_time link[NVN_PRESENT_HISTORY_CAP];
    nvn_present_time queued[NVN_PRESENT_HISTORY_CAP];   // t: ms from the present command buffer's commit to its GPU start
} nvn_present_history;
#define NVN_PRESENT_HISTORY_INIT {.mutex = PTHREAD_MUTEX_INITIALIZER}

static inline void nvn_present_history_put(nvn_present_history *h, uint64_t n, double t) {
    /* r31: a NaN timestamp was stored and read back as a real time
     * (every compare with it false); it is no timestamp at all. */
    if (!h || !n || !isfinite(t) || (t < 0 && t != -1 && t != NVN_PRESENT_UNTIMED)) return;
    pthread_mutex_lock(&h->mutex);
    nvn_present_time *e = &h->presented[n % NVN_PRESENT_HISTORY_CAP];
    // A delayed callback for an old wrap must not evict a newer generation.
    /* r102: for the same ticket, a real (positive) timestamp replaces
     * an earlier drop/untimed negative (or a 0), whichever order the
     * callbacks and queue merge/discard publish in; a negative never
     * erases a positive, and a second positive keeps the first. */
    if (n > e->n || (n == e->n && ((e->t <= 0 && t > 0) || (e->t == 0 && t < 0) || (e->t == NVN_PRESENT_UNTIMED && t == -1)))) {   /* r110: un 0 bloqueaba -1/-2; r231 (03-1): -2 primero bloqueaba el drop explicito -1 posterior (el orden de publicacion decidia la evidencia) */
        *e = (nvn_present_time){n, t};
    }
    /* r142 (02-2): un callback positivo tardio cuyo hueco ya
     * ocupo una generacion mas nueva no se guarda (arriba), pero
     * sigue probando que la pantalla da timestamps: sin esto
     * last_timed quedaba atras y un untimed posterior no contaba
     * como drop en pacing. */
    if (t > 0 && n > h->last_timed) h->last_timed = n;
    pthread_mutex_unlock(&h->mutex);
}

static inline double nvn_present_history_get(nvn_present_history *h, uint64_t n) {
    if (!h || !n) return 0;
    pthread_mutex_lock(&h->mutex);
    nvn_present_time e = h->presented[n % NVN_PRESENT_HISTORY_CAP];
    pthread_mutex_unlock(&h->mutex);
    /* r138 (02-3): un negativo corrupto distinto de -1/-2 se leia como drop (-1), la clase que r137 cerro en pacing y no aqui */
    return e.n == n && isfinite(e.t) ? (e.t < 0 ? (e.t == -1 || e.t == NVN_PRESENT_UNTIMED ? -1 : 0) : e.t) : 0;
}

// The hold controller needs evidence that a particular frame missed the screen.
// Some virtual displays compose visible windows but return zero for every drawable.
// A callback without a timestamp can establish a miss once this display has supplied
// a positive timestamp. Explicit queue drops remain evidence on any display.
static inline void nvn_present_history_pacing(nvn_present_history *h, uint64_t n, uint64_t since, double *current, double *previous) {
    if (!current || !previous) return;
    /* r230 (03-9): current==previous dejaba solo previous (el
     * segundo escribia sobre el primero); locales y asignar al
     * final, current gana si es el mismo puntero. */
    double cur = 0, prev = 0;
    if (!h || !n) { *current = *previous = 0; return; }   // r31: n = 0 read slot (n - 1) % cap as a previous frame
    pthread_mutex_lock(&h->mutex);
    nvn_present_time a = h->presented[n % NVN_PRESENT_HISTORY_CAP];
    nvn_present_time b = h->presented[(n - 1) % NVN_PRESENT_HISTORY_CAP];
    cur = a.n == n && n >= since && isfinite(a.t) ? a.t : 0;
    if (cur < 0 && cur != -1 && cur != NVN_PRESENT_UNTIMED) cur = 0;   /* r137 (02-2): un negativo corrupto no es evidencia de drop (-1) ni untimed (-2) */
    if (cur == NVN_PRESENT_UNTIMED) cur = h->last_timed && h->last_timed >= since ? -1 : 0;
    prev = n > since && b.n == n - 1 && b.t > 0 && isfinite(b.t) ? b.t : 0;
    pthread_mutex_unlock(&h->mutex);
    *previous = prev; *current = cur;
}

static inline void nvn_link_history_put(nvn_present_history *h, nvn_link_time value) {
    if (!h || !value.n || !isfinite(value.target) || !isfinite(value.lead_ms) || !isfinite(value.gap_ms) || value.target < 0 || value.gap_ms < 0 || value.ticks < 0) return;   /* r193 (03-6): gap_ms negativo imposible se guardaba y se releia */
    pthread_mutex_lock(&h->mutex);
    nvn_link_time *e = &h->link[value.n % NVN_PRESENT_HISTORY_CAP];
    if (value.n >= e->n) *e = value;   /* r108: republicación del mismo ticket (corrección del drain): último gana, como presented */
    pthread_mutex_unlock(&h->mutex);
}

static inline int nvn_link_history_get(nvn_present_history *h, uint64_t n, nvn_link_time *out) {
    if (!h || !n || !out) { if (out) memset(out, 0, sizeof *out); return 0; }   /* r195 (03-3): un fallo dejaba la entrada anterior en out (pacing ya limpia) */
    /* r230 (03-9): out sobre la propia entrada: el memset previo la
     * borraba del historial antes de leerla. Copiar y luego escribir. */
    pthread_mutex_lock(&h->mutex);
    nvn_link_time e = h->link[n % NVN_PRESENT_HISTORY_CAP];
    pthread_mutex_unlock(&h->mutex);
    memset(out, 0, sizeof *out);
    /* r137 (02-2): el put valida, el get no: una entrada corrupta
     * devolvia target/ticks imposibles al lector del drain. */
    if (e.n != n || !isfinite(e.target) || !isfinite(e.lead_ms) || !isfinite(e.gap_ms) || e.target < 0 || e.gap_ms < 0 || e.ticks < 0) return 0;   /* r193 (03-6) */
    *out = e;
    return 1;
}

static inline void nvn_queue_history_put(nvn_present_history *h, uint64_t n, double ms) {
    if (!h || !n || !isfinite(ms) || ms < 0) return;
    pthread_mutex_lock(&h->mutex);
    nvn_present_time *e = &h->queued[n % NVN_PRESENT_HISTORY_CAP];
    if (n >= e->n) *e = (nvn_present_time){n, ms};   /* r108: idem, el ms medido al completar sustituye al estimado */
    pthread_mutex_unlock(&h->mutex);
}

static inline int nvn_queue_history_get(nvn_present_history *h, uint64_t n, double *ms) {
    if (!h || !n || !ms) { if (ms) *ms = 0; return 0; }   /* r195 (03-3): idem en ms */
    pthread_mutex_lock(&h->mutex);
    nvn_present_time e = h->queued[n % NVN_PRESENT_HISTORY_CAP];   /* r230 (03-9): idem, ms sobre la entrada la borraba */
    pthread_mutex_unlock(&h->mutex);
    *ms = 0;
    if (e.n != n || !isfinite(e.t) || e.t < 0) return 0;   /* r137 (02-2): ms negativo corrupto, el put lo rechaza */
    *ms = e.t;
    return 1;
}
