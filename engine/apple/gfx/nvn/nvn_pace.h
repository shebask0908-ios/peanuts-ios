// Present pacer (pure function, shared by Mac / iOS; unit test tests/t_pace.c).
// Semantics as vsync: present slot = previous present slot + period. Early → wait until the present slot; late by less than one period → present immediately and keep the original phase;
// behind by one period or more (stutter) → restart the cadence from the current time, no burst of presents to catch up. Period 0 = no wait (the present slot follows the current time).
#pragma once
#include <stdint.h>

typedef struct { uint64_t target; } nvn_pacer;
static inline uint64_t nvn_pace_at(uint64_t now) { return now ? now : 1; }   /* r197 (03-1): target 0 es «sin slot»; un now 0 guardado tal cual lo borraba y el siguiente present no esperaba */

// now: monotonic clock (ns); period: this frame's period (ns, 0 = no wait). Returns the ns to wait (0 = present immediately) and updates the internal target time.
static inline uint64_t nvn_pace(nvn_pacer *p, uint64_t now, uint64_t period) {
    if (!p) return 0;
    uint64_t target = p->target;   /* r188 (02-5): p->target releido en guarda, next, adelanto y transcurrido, por present */
    if (!period || !target) { p->target = nvn_pace_at(now); return 0; }   /* r197 (03-1) */
    /* r136 (02-1): next = target + period saturado a UINT64_MAX
     * falseaba la espera con periodos enormes (la guarda de
     * r116, period <= UINT64_MAX/4, no entraba y la espera
     * salia astronomica o recortada al fin del reloj). La
     * espera exacta sin formar next: adelanto sobre target
     * mas un periodo, o el resto del periodo en curso. Un
     * adelanto total de mas de 4 periodos reinicia (r116). */
    uint64_t next = target > UINT64_MAX - period ? UINT64_MAX : target + period;   /* r188 (02-5) */
    if (now < target) {
        uint64_t lead = target - now, lead_periods = lead / period;   /* r188 (02-5): lead/period dividido dos veces */
        if (lead_periods > 3 || (lead_periods == 3 && lead % period)) { p->target = nvn_pace_at(now); return 0; }   /* r197 (03-1) */
        p->target = next; return lead > UINT64_MAX - period ? UINT64_MAX : lead + period;
    }
    uint64_t elapsed = now - target;
    if (elapsed < period) { p->target = next; return period - elapsed; }
    p->target = elapsed - period < period ? next : nvn_pace_at(now);   /* r197 (03-1) */
    return 0;
}

// A frame that something other than this beat paced (the display link's ticks, or no pacing at all: present interval 0): the beat follows it and restarts at its present.
// The beat is only a clock while the caller waits for it. Stepped by the period for frames it did not pace, it ran ahead of real time whenever presents came faster than the
// period, without bound (Ocarina of Time on a 120 Hz variable-refresh link: 27.6 s ahead after 18,000 frames), and the fallback that waits for the beat when the display link
// goes silent or times out then slept the whole lead in one go. Restarted here, the fallback's first wait is at most one period from the last present, and nvn_pace steps
// from there; a caller that waits keeps nvn_pace as it is, including a lead of several periods when its swap chain queues frames ahead (three textures: two periods)
static inline void nvn_pace_follow(nvn_pacer *p, uint64_t now) { if (p) p->target = nvn_pace_at(now); }   /* r197 (03-1) */
