// The computation a thread that carries a frame declares in its time-constraint (real-time) policy (hle_nvn.c rt_tick): the CPU time it needs per presented frame.
// The scheduler and the performance controller take the declaration as the thread's need: under it the thread is held up each frame (DARK SOULS: REMASTERED's render
// thread, declared at 2.5 ms where one or two frames in 120 needed 4.4, stalled 30-60 ms about once a second), and the clock is set so that it fits the period.
// So the declaration covers the window's peak as well as its 90th percentile: the larger of 1.25 x the p90 and 1.1 x the peak of the last RT_WIN frames, between 1 ms and
// 0.9 x the period; it is declared again only when it moves by more than 15%. Pure logic, no system calls (dm/gfx/tests/t_thread_rt.c).
#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// hle_nvn.c: a host thread that carries a frame's CPU work registers itself, on the thread (NULL when the table is full), then calls nvn_rt_tick before each piece of its
// work: one sample a presented frame, and the frame's deadline declared with the thread's own computation (DM_RT=0 / DM_RT_FRAME=0 leave it on its QoS)
#ifdef __cplusplus
extern "C" {   /* r265 (02-4): gemelo de r264 (02-2/02-3): definiciones C, un includer Cxx manglaba estos simbolos */
#endif
void *nvn_rt_join(const char *name);
void nvn_rt_tick(void *h);

#define RT_WIN 120
typedef struct {
    uint64_t frame, cpu;   // the frame count and the thread's CPU nanoseconds at its last sample (frame 0: none yet)
    double win[RT_WIN]; int n;   // CPU milliseconds per frame of the current window
    double comp_ms;   // the computation declared (0: none yet)
} nvn_rt;

static inline int nvn_rt_dcmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
// The computation the window asks for, in milliseconds
static inline double nvn_rt_need(const double *win, int n, double period_ms) {
    /* r31: n past the window memcpy'd over the stack copy, n <= 0 read
     * v[-1], and one NaN sample (or a NaN period) made every compare
     * false so NaN itself was declared as the computation. A window
     * that is not whole and finite asks for the floor, no more. */
    if (!win || n <= 0) return 1;
    if (n > RT_WIN) n = RT_WIN;
    double v[RT_WIN]; memcpy(v, win, (size_t)n * sizeof *v);
    for (int i = 0; i < n; i++) if (!isfinite(v[i]) || v[i] < 0) v[i] = 0;
    qsort(v, (size_t)n, sizeof *v, nvn_rt_dcmp);
    int p90_i = (n * 9) / 10;   /* r188 (02-3): el indice p90, p90*1.25, el pico*1.1 y period_ms*0.9 recalculados, por ventana */
    double p90_need = v[p90_i < n ? p90_i : n - 1] * 1.25, peak_need = v[n - 1] * 1.1;
    double c = p90_need > peak_need ? p90_need : peak_need;
    int period_ok = isfinite(period_ms) && period_ms > 0; double cap = period_ok ? period_ms * 0.9 : 0;   /* r188 (02-3) */
    if (period_ok && c > cap) c = cap;
    /* r110: el suelo de 1 ms pisaba el cap de un periodo menor que
     * ~1.1 ms y declaraba mas computacion que el propio periodo. */
    if (period_ok && cap < 1) return isfinite(c) && c > 0 ? c : cap;
    return !isfinite(c) || c < 1 ? 1 : c;
}
// One sample on the thread itself: `frame` is the count of presented frames, `cpu_ns` the thread's CPU time. The CPU since the last sample counts for the frames presented since,
// as one value (their mean): a thread idle through a loading screen adds one small sample, not a window of them. Returns the computation to declare now (ms), 0 for no change
static inline double nvn_rt_sample(nvn_rt *r, uint64_t frame, uint64_t cpu_ns, double period_ms) {
    if (!r) return 0;
    int rn = r->n;   /* r188 (02-4): r->n/frame/cpu/comp_ms releidos en guardas, muestra y umbrales, por frame */
    if (rn < 0 || rn >= RT_WIN) rn = r->n = 0;   // r31: a corrupt count wrote past the window
    double comp = r->comp_ms;
    /* r193 (02-9): un comp finito enorme (1e308) desbordaba
     * comp*1.15 a inf y la declaracion no se movia nunca, como
     * el NaN de r31; ningun periodo real pasa de segundos. */
    if (!isfinite(comp) || comp < 0 || comp > 1e6) comp = r->comp_ms = 0;   // r31: a NaN declaration never moved again
    uint64_t r_frame = r->frame, r_cpu = r->cpu;   /* r188 (02-4) */
    if (!r_frame || frame < r_frame || cpu_ns < r_cpu) { if (r_frame && (frame < r_frame || cpu_ns < r_cpu)) r->n = 0; r->frame = frame; r->cpu = cpu_ns; return 0; }   /* r31: cpu going back underflowed; r231 (03-6): frame/cpu hacia atras (sesion/hilo nuevo) conservaba la ventana vieja y mezclaba muestras de antes y despues en un p90 */
    if (frame == r_frame) return 0;
    r->win[rn] = (double)(cpu_ns - r_cpu) / 1e6 / (double)(frame - r_frame); r->n = rn + 1; r->frame = frame; r->cpu = cpu_ns;
    if (rn + 1 < RT_WIN) return 0;
    r->n = 0;
    double c = nvn_rt_need(r->win, RT_WIN, period_ms);
    return !comp || c > comp * 1.15 || c < comp * 0.85 ? c : 0;
}
#ifdef __cplusplus
}   /* r265 (02-4) */
#endif
