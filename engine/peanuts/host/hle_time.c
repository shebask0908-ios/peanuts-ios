// nn::time: a real device gets the network-calibrated user clock through the time service; the host reads the system clock directly (single machine, offline).
// Layout follows the public Horizon ABI: PosixTime = int64 seconds; CalendarTime = {s16 year, s8 month/day/hour/minute/second};
// CalendarAdditionalInfo = {u32 day of week, u32 day of year, char time zone name[8], u32 DST, s32 UTC offset in seconds}.
#include "hle.h"
#include <stdatomic.h>
#include <sys/stat.h>   /* r133 (04-3) */
#include <time.h>
#include <unistd.h>

typedef struct { int16_t year; int8_t month, day, hour, minute, second; int8_t pad; } CalendarTime;
typedef struct { uint32_t wday, yday; char tzname[8]; uint32_t dst; int32_t offset; } CalendarAdditionalInfo;
/* r122 (04-7): los outs/entradas guest se leian/escribian en sitio
 * (solo guarda de nulo desde r86): al borde de pagina tumbaban el
 * host. Copia acotada a host; si no cabe, RES_FAIL/neutro sin
 * afirmar exito. Y los env de reloj se parseaban laxos (basura tras
 * el numero valia, basura sin digitos fijaba epoch 0). */
static int time_read(const void *guest, void *out, size_t n) { return guest && !plat_mem_read((uint64_t)(uintptr_t)guest, out, n); }
static int time_write(void *guest, const void *in, size_t n) { return guest && !plat_mem_write((uint64_t)(uintptr_t)guest, in, n); }
/* r161 (04-1): log por llamada guest sin acotar / out mudo; primeras 8 por sitio. */
#define TIME_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)
static int time_dec(const char **pp, uint64_t max, uint64_t *out) {
    const char *p = *pp; if (!p || *p < '0' || *p > '9') return 0;
    uint64_t v = 0;
    for (; *p >= '0' && *p <= '9'; p++) {
        uint64_t d = (uint64_t)(*p - '0');
        if (v > (max - d) / 10) return 0;
        v = v * 10 + d;
    }
    *pp = p; *out = v; return 1;
}
// r86: mktime/timegm silently normalise an impossible calendar (Feb 31 -> Mar 3, month 13
// -> next January), so a corrupt save's date came back as a different, plausible one with
// RES_OK. A calendar the host is handed must be a real one first.
static int calendar_ok(int year, int mon, int day, int hour, int min, int sec) {
    static const int8_t dim[12] = {31,28,31,30,31,30,31,31,30,31,30,31};
    if (mon < 1 || mon > 12 || day < 1 || hour < 0 || hour > 23 || min < 0 || min > 59 || sec < 0 || sec > 59) return 0;   /* r179 (04-1): sec=60 pasaba: ToPosixTime lo daba por inexistente (count 0 con RES_OK) y ToPosixTimeFromUtc lo convertia en el minuto siguiente; PosixTime no representa el segundo intercalar, se rechaza en ambas */
    int leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    return day <= dim[mon - 1] + (mon == 2 && leap);
}

/* r152 (04-3): los env de reloj no se recortaban (" 3600\r\n" de
 * env.txt fallaba) y los [RED] ecoaban el valor crudo (controles
 * forjaban lineas). Vista recortada y sin eco. */
size_t strnlen(const char *, size_t);   /* r225 (04-2) */
static const char *time_env_view(const char *e, size_t *len) {
    if (!e) { *len = 0; return NULL; }
    /* r225 (04-2): sin cota, el recorte/strlen escaneaba un env
     * enorme entero por un valor de como mucho 19 caracteres
     * (DM_TIME) o 13 digitos; pasado eso, invalido como la basura
     * y cada lector lo dice en rojo sin fijar reloj. */
    if (strnlen(e, 257) > 256) { *len = 5; return "largo"; }
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    *len = n;
    return n ? e : NULL;
}
// DM_FIXED_TIME=seconds (for deterministic comparison): the user clock always returns this value (and main.c pins the host time zone to UTC)
static int64_t g_fixed = -1;
static void fixed_time_init(void) {
    size_t en; const char *e = time_env_view(getenv("DM_FIXED_TIME"), &en);   /* r21: vacío no fija el reloj en epoch 0 */
    if (!e) return;
    const char *p = e; uint64_t v;
    /* r38: 9999-12-31 sobra para un reloj de usuario; r122: exacto,
     * basura/negativo/enorme no fija nada dicho en rojo. */
    if (!time_dec(&p, 253402300799ULL, &v) || p != e + en) { LOG("[RED] DM_FIXED_TIME: want decimal seconds 0..253402300799: not fixing the clock"); return; }   /* r152 (04-3) */
    g_fixed = (int64_t)v;
    LOG("DM_FIXED_TIME=%lld: the user clock returns a fixed value", (long long)g_fixed);
}
static int64_t fixed_time(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, fixed_time_init);
    return g_fixed;
}
// one clock under the steady clock and the user clock, the host's real-time clock (GitHub issue #329). Horizon's steady clock counts from the
// RTC: it runs on while the console sleeps and across restarts, and its source ID changes only when the RTC is reset. The steady clock here was the host's
// monotonic clock under one fixed source ID: on Android CLOCK_MONOTONIC stops in deep sleep and starts again at 0 at every boot. The user clock context's
// offset (user time minus steady time) then grew by every hour the phone slept, and CalculateStandardUserSystemClockDifferenceByUser reported that sleep as
// the user setting the clock forward; after a reboot the steady clock went back. Tomodachi Life: Living the Dream shifts every timestamp of its save by such a
// change (main+0x8713a8 on 1.0.4), so the hours the phone slept never counted, and warns at any change, even of a second: the context, read from the two clocks one
// after the other, could also come out a second off between two starts. Now the steady clock is that clock in seconds
// and the user clock is the same reading plus the custom time's offset (DM_TIME, DM_TIME_OFFSET below): the offset stays the same through sleep and restarts and
// changes only when a custom time is set or changed, which games are meant to see. Changing the phone's own clock moves both, so a game counts it as time that
// passed. The source ID is new: time points of the monotonic steady clock belong to another clock, and a span to them is unknown, as after an RTC reset
#define STEADY_SOURCE "dmhost-steady-02"

// the real-time clock read once, at the first call of a run, then advanced by the clock that counts sleep (follow-up of issue #329, asked for in
// the review of PR #336). CLOCK_REALTIME itself steps when Android corrects the phone's clock (network or carrier time), backwards too, and a span between two
// steady time points of one run then came out negative, which a Switch's steady clock never gives. CLOCK_BOOTTIME only goes forward and counts deep sleep; it
// starts again at a reboot, which is a new run and a new anchor. So within a run the steady clock and the user clock are monotonic and count sleep, and across
// runs they carry on through the real time each run starts from. A correction of the phone's clock reaches the game at its next start, as time that passed.
// Apple has no CLOCK_BOOTTIME; its CLOCK_MONOTONIC counts sleep
#ifdef CLOCK_BOOTTIME
#define HOST_SLEEP_CLOCK CLOCK_BOOTTIME
#else
#define HOST_SLEEP_CLOCK CLOCK_MONOTONIC
#endif
static int64_t g_rt_anchor, g_sleep_anchor;
static pthread_once_t g_anchor_once = PTHREAD_ONCE_INIT;
static void rt_anchor(void) { g_rt_anchor = (int64_t)plat_clock_ns(CLOCK_REALTIME); g_sleep_anchor = (int64_t)plat_clock_ns(HOST_SLEEP_CLOCK); }
static int64_t host_rt_ns(void) { pthread_once(&g_anchor_once, rt_anchor); return g_rt_anchor + ((int64_t)plat_clock_ns(HOST_SLEEP_CLOCK) - g_sleep_anchor); }

// DM_TIME=YYYY-MM-DDTHH:MM[:SS] / DM_TIME_OFFSET=<±seconds>: a custom user clock, as Eden's "set the time" does. The clock runs from
// there instead of the host's: DM_TIME starts it there (it advances as much as the host clock does), DM_TIME_OFFSET
// follows the host clock at that offset. DM_FIXED_TIME= keeps precedence (a replay needs the same calendar time every run).
// both are an offset from the host's real-time clock, fixed at the first call; *steady gets the steady clock's seconds of the same reading (issue #329)
static int uc_mode = -1; static int64_t uc_arg;   // -1 host clock, 0 offset (DM_TIME_OFFSET, or DM_TIME's start minus the host clock at the first call)   //
// set once under pthread_once, so a thread that comes second never reads the mode before its offset (issue #329)
static void user_clock_init(void) {
    int64_t now_ns = host_rt_ns();   // the anchored real-time clock (PR #365)
    size_t ofn, tn; const char *of = time_env_view(getenv("DM_TIME_OFFSET"), &ofn), *t = time_env_view(getenv("DM_TIME"), &tn);   /* r152 (04-3) */
    int mode = -1; int64_t arg = 0;
    if (of) {
        const char *p = of; int neg = *p == '-'; if (neg || *p == '+') p++;
        uint64_t mag;
        if (time_dec(&p, 253402300799ULL, &mag) && p == of + ofn) {   /* r38: cota; r122: exacto, basura ya no es offset 0 valido */
            mode = 0; arg = neg ? -(int64_t)mag : (int64_t)mag;
            LOG("DM_TIME_OFFSET=%lld: the user clock runs %+lld s off the host clock", (long long)arg, (long long)arg);
        } else LOG("[RED] DM_TIME_OFFSET: want signed decimal seconds: the host clock");   /* r152 (04-3): sin eco crudo */
    }
    else if (t) {
        struct tm tm; memset(&tm, 0, sizeof tm); tm.tm_sec = 0;
        /* r38: campos fuera de rango; r122: formato exacto
         * YYYY-MM-DDTHH:MM[:SS], sscanf aceptaba basura tras los
         * segundos y signos/espacios en los campos. */
        int fields[6] = {0, 0, 0, 0, 0, 0}; int shape = 0;
        {
            size_t len = tn;   /* r152 (04-3) */
            if ((len == 16 || len == 19) && t[4] == '-' && t[7] == '-' && t[10] == 'T' && t[13] == ':' && (len == 16 || t[16] == ':')) {
                static const int at[6] = {0, 5, 8, 11, 14, 17};
                shape = 1;
                for (int i = 0; i < (len == 19 ? 6 : 5) && shape; i++) {
                    const char *p = t + at[i]; uint64_t v;
                    shape = time_dec(&p, i == 0 ? 9999 : 99, &v) && p == t + at[i] + (i == 0 ? 4 : 2);
                    fields[i] = (int)v;
                }
            }
        }
        tm.tm_year = fields[0]; tm.tm_mon = fields[1]; tm.tm_mday = fields[2];
        tm.tm_hour = fields[3]; tm.tm_min = fields[4]; tm.tm_sec = fields[5];
        if (shape &&
            tm.tm_year >= 1900 && tm.tm_year <= 9999 && tm.tm_mon >= 1 && tm.tm_mon <= 12 && tm.tm_mday >= 1 && tm.tm_mday <= 31 &&
            calendar_ok(tm.tm_year, tm.tm_mon, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec)) {   // r86: Feb 31 started the clock on Mar 3
            tm.tm_year -= 1900; tm.tm_mon -= 1;
            // local wall-clock time, as Eden's "set the time" means it: the fields are read in the host's zone (the
            // system's), not in UTC. timegm gives the fields as UTC; the zone's offset at that instant moves them back
            int64_t start = (int64_t)timegm(&tm);   // the start as an offset from the host clock (issue #329)
            /* r133 (04-4): el offset se leia en el instante UTC de
             * los campos, no en el instante local buscado: junto a
             * un cambio DST salia una hora corrido. Iterar una vez
             * con el offset del instante ya corregido. */
            { struct tm lt; time_t e = (time_t)start; if (localtime_r(&e, &lt)) { int64_t cand = start - (int64_t)lt.tm_gmtoff; e = (time_t)cand; if (localtime_r(&e, &lt)) cand = start - (int64_t)lt.tm_gmtoff; start = cand; } }
            mode = 0; arg = start - now_ns / 1000000000;
            LOG("DM_TIME=%.*s: the user clock starts there and advances (epoch %lld, local time)", (int)tn, t, (long long)start);
        } else LOG("[RED] DM_TIME: want YYYY-MM-DDTHH:MM[:SS]");   /* r152 (04-3) */
    }
    uc_mode = mode; uc_arg = arg;
}
static void user_clock(int64_t *sec, int64_t *nsec, int64_t *steady) {
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, user_clock_init);
    int64_t now_ns = host_rt_ns();   // the one reading (issue #329), of the anchored real-time clock (its follow-up)
    // the user clock and the steady clock from the one reading (issue #329)
    /* r150 (04-2): now_ns negativo (reloj antes de epoch) truncaba
     * hacia cero y dejaba nsec negativo: un timespec invalido.
     * Division euclidea: nsec siempre en [0, 1e9). */
    int64_t q = now_ns / 1000000000, r = now_ns % 1000000000;
    if (r < 0) { q--; r += 1000000000; }
    *steady = q;
    *sec = q + (uc_mode == 0 ? uc_arg : 0); *nsec = r;
}
// the user time (DM_FIXED_TIME first) and a steady time point of one reading, so a snapshot's or a context's two never fall in different seconds (issue #329)
static void host_now(int64_t *user, int64_t *user_ns, uint8_t *tp) {
    int64_t s, ns, st; user_clock(&s, &ns, &st);
    int64_t ft = fixed_time(); if (ft >= 0) { s = ft; ns = 0; }
    if (user) *user = s;
    if (user_ns) *user_ns = ns;
    if (tp) { memcpy(tp, &st, 8); memcpy(tp + 8, STEADY_SOURCE, 16); }
}
static int64_t user_now(void) { int64_t s; host_now(&s, NULL, NULL); return s; }

HLE_FORCE("_ZN2nn4time10InitializeEv", "connect to the time service; clocks come from the host system time instead", Result, h_time_Initialize, void) { TIME_LOG("[RED] time::Initialize: no time service on the host (clocks come from the host system time), reporting success anyway"); return RES_OK; } /* r187 (04-10) */
HLE_FORCE("_ZN2nn4time13IsInitializedEv", "the time service is taken over, always initialized", int, h_time_IsInitialized, void) { TIME_LOG("[RED] time::IsInitialized: no time service session on the host, answering initialized anyway"); return 1; } /* r187 (04-10) */
// Steady clock (seconds + a clock source ID, a 16-byte UUID): the host's real-time clock in seconds with a fixed source ID (it runs through sleep and restarts as the RTC does, issue #329). GetSpanBetween runs as is in sdk: it subtracts only when the source IDs match
HLE_FORCE("_ZN2nn4time19StandardSteadyClock19GetCurrentTimePointEPNS0_20SteadyClockTimePointE", "steady clock → host real-time clock (seconds), fixed source ID", Result, h_time_SteadyNow, uint8_t *out) {
    if (!out) return RES_FAIL;   // r86: guest NULL outs were written through (here and below)
    uint8_t host[0x18]; host_now(NULL, NULL, host);
    return time_write(out, host, sizeof host) ? RES_OK : RES_FAIL;   /* r122 (04-7) */
}
HLE_FORCE("_ZN2nn4time38GetStandardSteadyClockCurrentTimePointEPNS0_20SteadyClockTimePointE", "steady clock (the free function form, SDK 20) → host real-time clock", Result, h_time_SteadyNowFn, uint8_t *out) { return h_time_SteadyNow(out); }   // issue #329
HLE_FORCE("_ZN2nn4time23StandardUserSystemClock14GetCurrentTimeEPNS0_9PosixTimeE", "user clock → host time()", Result, h_time_GetCurrentTime, int64_t *out) {
    if (!out) return RES_FAIL;
    int64_t now = user_now(); return time_write(out, &now, sizeof now) ? RES_OK : RES_FAIL;   /* r122 (04-7) */
}
// The adjustable user clock (Animal Crossing: New Horizons 3.0.3, whose days follow it): the SDK keeps it in a MonotonicSystemClock that Adjust sets from the user clock's context, and its
// GetCurrentTime reads the time service's shared memory, which the host never maps (an abort in MonotonicSystemClock::GetCurrentTime, sdk+0x4421cc on that build). On the host the user clock
// is the host's own clock, so it is this one too; Adjust runs natively (it reads the user clock context, a host take-over) and only sets the SDK's copy
HLE_FORCE("_ZN2nn4time25AdjustableUserSystemClock14GetCurrentTimeEPNS0_9PosixTimeE", "adjustable user clock → host time(), as the user clock", Result, h_time_AdjGetCurrentTime, int64_t *out) { return h_time_GetCurrentTime(out); }
// The C library's real-time clock (SDK 17): clock_gettime(CLOCK_REALTIME) calls the source that nntimeStartup selects once time::Initialize succeeds (sdk+0x8e414: 1 = the standard user clock,
// 2 = the adjustable one; 0, the system tick, before that), and std::chrono::system_clock::now() throws on its failure. The SDK's getters ask the time service: Ace Attorney Investigations
// Collection called std::terminate at its first real-time read, right after the first-boot language dialog (main+0x3f3f68; found by armyja, GitHub issue #18). The host user clock, to the nanosecond
static int h_time_timespec(int64_t *ts) {
    if (!ts) return -1;
    int64_t host[2]; host_now(&host[0], &host[1], NULL);
    return time_write(ts, host, sizeof host) ? 0 : -1;   /* r122 (04-7) */
}
HLE_FORCE("_ZN2nn4time41GetStandardUserSystemClockCurrentTimespecEP8timespec", "C library real-time clock from the user clock → host real time", int, h_time_StdTimespec, int64_t *ts) { return h_time_timespec(ts); }
HLE_FORCE("_ZN2nn4time43GetAdjustableUserSystemClockCurrentTimespecEP8timespec", "C library real-time clock from the adjustable user clock → host real time", int, h_time_AdjTimespec, int64_t *ts) { return h_time_timespec(ts); }
// The C library's monotonic clock (SDK 22): musl's clock_gettime dispatches CLOCK_MONOTONIC to the steady clock through an ifunc over this symbol, whose SDK implementation asks the time service's
// shared memory, which the host never maps. Unbound, the call fails and std::chrono::steady_clock::now() throws std::system_error: Well Dweller reached that at its first frame timer read (sdk+0x5f2e58
// → std::terminate). The host's monotonic clock answers, as clock_gettime's steadiness wants (not the steady time points' real-time clock, which moves when the phone's
// clock is set; frame timers measure with this one, issue #329)
static int h_time_mono_timespec(int64_t *ts) {
    if (!ts) return -1;
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); int64_t host[2] = {t.tv_sec, t.tv_nsec};
    return time_write(ts, host, sizeof host) ? 0 : -1;   /* r122 (04-7) */
}
HLE_FORCE("_ZN2nn4time37GetStandardSteadyClockCurrentTimespecEP8timespec", "C library monotonic clock from the steady clock → host monotonic time", int, h_time_MonoTimespec, int64_t *ts) { return h_time_mono_timespec(ts); }
// User clock context (0x20 bytes: s64 offset + the steady time point it was made at; user time = offset + a steady time point of the same source ID, the snapshot below fills its +0x00 the same way).
// The SDK reads it from the time service's shared memory, which the host never opens: it returns 0x74 and writes nothing. Unity's DateTime.UtcNow (Engage main+0x4ad40c; Ace Attorney Investigations
// 1&2 per PR #14) then never starts its clock and reads 0001-01-01. Unity takes its time from GetCurrentTime plus system ticks and only compares the context to notice the clock being set, so like a
// Switch's it stays the same until the host clock moves against the guest ticks by more than a second (clock set by hand, a sleep mach_absolute_time did not count); with DM_FIXED_TIME it is made once
// the host clock here is the anchored one (host_rt_ns), which a set of the device's clock does not move within a run; a sleep, which the guest ticks do not count, still renews it
static void time_context_host(uint8_t *out) {   /* r122 (04-7): componer en host, entregar acotado */
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static uint8_t ctx[0x20]; static int64_t drift; static int made;
    pthread_mutex_lock(&mu);   // read under the lock, so a context of an older reading never replaces a newer one (issue #329)
    uint8_t tp[0x18]; int64_t now; host_now(&now, NULL, tp);   // one reading, so the offset is the custom time's own (0 on the phone's clock), issue #329
    int64_t d = now - (int64_t)(guest_ns() / 1000000000ull);
    // the guest-tick rule renews the context after a sleep, whose offset is the same: the guest ticks stop in deep sleep (CLOCK_MONOTONIC) and while the guest
    // clock is frozen, and Unity's clock, its last GetCurrentTime plus the ticks since, re-reads the time only when the context changes; a renewal with the same offset is
    // no user clock change (CalculateStandardUserSystemClockDifferenceByUser compares offsets)
    if (!made || (fixed_time() < 0 && llabs(d - drift) > 1)) {
        int64_t off = now - *(const int64_t *)tp; memcpy(ctx, &off, 8); memcpy(ctx + 8, tp, 0x18);
        if (made) LOG("time: host clock moved %+lld s against the guest ticks, new user clock context", (long long)(d - drift));
        drift = d; made = 1;
    }
    memcpy(out, ctx, 0x20);
    pthread_mutex_unlock(&mu);
}
HLE_FORCE("_ZN2nn4time23StandardUserSystemClock21GetSystemClockContextEPNS0_18SystemClockContextE", "user clock context from the time service; the host's user clock over its steady clock, renewed when the host clock is set",
          Result, h_time_GetContext, uint8_t *out) {
    if (!out) return RES_FAIL;
    uint8_t host[0x20]; time_context_host(host);
    return time_write(out, host, sizeof host) ? RES_OK : RES_FAIL;
}
HLE_FORCE("_ZN2nn4time23StandardUserSystemClock3nowEv", "user clock → host time()", int64_t, h_time_now, void) {
    return user_now(); }   // DM_FIXED_TIME is applied in host_now (issue #329)
HLE_FORCE("_ZN2nn4time23StandardUserSystemClock9to_time_tERKNSt3__16chrono10time_pointINS0_17SystemClockTraitsENS3_8durationIlNS2_5ratioILl1ELl1EEEEEEE",
          "the SDK implementation pairs with now(), taken over with it", int64_t, h_time_to_time_t, const int64_t *tp) { int64_t v; return time_read(tp, &v, sizeof v) ? v : 0; }   /* r122 (04-7) */
static pthread_mutex_t g_tz_mu;   /* r109: recursivo (la conversion con regla llama a la plana bajo el lock), inicializado una vez */
static void tz_mu_init(void) { pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&g_tz_mu, &a); pthread_mutexattr_destroy(&a); }
static void tz_lock(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, tz_mu_init); pthread_mutex_lock(&g_tz_mu); }
static void tz_unlock(void) { pthread_mutex_unlock(&g_tz_mu); }
/* r189 (04-10): si strdup(TZ) fallaba, saved era NULL como si no
 * hubiera TZ y al restaurar se hacia unsetenv: la zona del host
 * se perdia para el resto del proceso. Y un setenv fallido se
 * ignoraba convirtiendo en la zona anterior. Intercambio con
 * estado explicito; si no se puede guardar/aplicar, no se toca
 * nada y la conversion falla. Llamar bajo tz_lock. */
typedef struct { char *saved; int had; } tz_swap;
static int tz_swap_begin(tz_swap *sw, const char *zone) {
    const char *old = getenv("TZ");
    sw->had = old != NULL; sw->saved = old ? strdup(old) : NULL;
    if (old && !sw->saved) { TIME_LOG("[RED] time: no memory to save TZ for the rule conversion: not converted"); return 0; }
    if (setenv("TZ", zone, 1)) { TIME_LOG("[RED] time: setenv TZ for the rule conversion failed: not converted"); free(sw->saved); sw->saved = NULL; return 0; }
    tzset();
    return 1;
}
static void tz_swap_end(tz_swap *sw) {
    if (sw->had) { setenv("TZ", sw->saved, 1); free(sw->saved); } else unsetenv("TZ");
    tzset();
}
/* r112: el Impl era la entrada HLE directa y el wrapper con lock
 * solo lo usaban la regla y el snapshot: la llamada plana del guest
 * convertia sin g_tz_mu y una conversion con regla concurrente le
 * cambiaba la zona (lo que r109 creia cerrado). Impl interno; la
 * entrada exportada es el wrapper con lock, abajo. */
static Result h_time_ToCalendarTimeHost(CalendarTime *ct, CalendarAdditionalInfo *ai, int64_t ptv) {   /* r122 (04-7): ct/ai host */
    // A guest PosixTime is any int64 (a save's, a computed date): localtime_r
    // fails on the extremes and leaves tm untouched, and the fields below
    // (tm_zone through strlcpy first) read stack garbage; a year the host
    // does convert can still fall outside CalendarTime's int16 and wrap.
    time_t t = (time_t)ptv; struct tm tm = {0};
    if (!localtime_r(&t, &tm) || tm.tm_year < -34668 || tm.tm_year > 30867) {
        static _Atomic unsigned said; if (atomic_load(&said) < 4 && atomic_fetch_add(&said, 1) < 4) LOG("ToCalendarTime: %lld is outside the calendar the host converts", (long long)t);   /* r171 (04-4): sin carga previa envolvia y reabria */
        return RES_FAIL;
    }
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("ToCalendarTime: first conversion %lld → %04d-%02d-%02d %02d:%02d (time zone %s, offset %ld s)", (long long)t, tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_zone ? tm.tm_zone : "?", (long)tm.tm_gmtoff);
    if (ct) *ct = (CalendarTime){(int16_t)(tm.tm_year + 1900), (int8_t)(tm.tm_mon + 1), (int8_t)tm.tm_mday, (int8_t)tm.tm_hour, (int8_t)tm.tm_min, (int8_t)tm.tm_sec, 0};
    if (ai) { memset(ai, 0, sizeof *ai); ai->wday = tm.tm_wday; ai->yday = tm.tm_yday; strlcpy(ai->tzname, tm.tm_zone ? tm.tm_zone : "UTC", sizeof ai->tzname);
              ai->dst = tm.tm_isdst > 0; ai->offset = (int32_t)tm.tm_gmtoff; }
    return RES_OK;
}
/* r109: la conversion plana tambien bajo g_tz_mu: sin el, un hilo con
 * regla (setenv TZ + tzset) cambiaba la zona de la conversion plana
 * concurrente. El mutex es recursivo para la llamada anidada. */
HLE_FORCE("_ZN2nn4time14ToCalendarTimeEPNS0_12CalendarTimeEPNS0_22CalendarAdditionalInfoERKNS0_9PosixTimeE",
          "time zone rules of the time service; uses the host localtime_r instead", Result, h_time_ToCalendarTime, CalendarTime *ct, CalendarAdditionalInfo *ai, const int64_t *pt) {
    int64_t ptv; if (!time_read(pt, &ptv, sizeof ptv)) return RES_FAIL;   /* r122 (04-7) */
    CalendarTime host_ct; CalendarAdditionalInfo host_ai;
    tz_lock();
    Result r = h_time_ToCalendarTimeHost(ct ? &host_ct : NULL, ai ? &host_ai : NULL, ptv);
    tz_unlock();
    if (r != RES_OK) return r;
    if (ct && !time_write(ct, &host_ct, sizeof host_ct)) return RES_FAIL;
    if (ai && !time_write(ai, &host_ai, sizeof host_ai)) return RES_FAIL;
    return RES_OK;
}
/* r103: la regla guarda el nombre de zona (magic+nombre en el
 * buffer del guest) y las conversiones con regla usan esa zona via
 * TZ/tzset bajo mutex; nombre invalido falla. (r122: faltaba el
 * apertura de comentario: no compilaba.) */
/* r179 (04-2): "/Europe/Madrid", "Europe//Madrid", "Europe/./Madrid" y
 * "Europe/Madrid/" pasaban la sintaxis (el stat los resolvia igual) y
 * quedaban guardados en la regla como nombre no canonico que luego
 * setenv TZ interpreta a su manera. Componentes no vacios ni ".". */
static int tz_syntax_ok(const char *name) {
    if (!name || !*name || strlen(name) > 35 || strstr(name, "..")) return 0;
    if (name[0] == '/' || name[strlen(name) - 1] == '/' || strstr(name, "//") || strstr(name, "/./") || !strncmp(name, "./", 2) || !strcmp(name, ".")) return 0;
    for (const char *p = name; *p; p++) if (!((*p>='A'&&*p<='Z')||(*p>='a'&&*p<='z')||(*p>='0'&&*p<='9')||*p=='/'||*p=='_'||*p=='-'||*p=='+'||*p=='.')) return 0;
    return 1;
}
static int tz_name_ok(const char *name) {
    if (!tz_syntax_ok(name)) return 0;
    char path[128]; snprintf(path, sizeof path, "/usr/share/zoneinfo/%s", name);
    /* r133 (04-3): access(R_OK) aceptaba directorios ("Europe")
     * como zona; TZ=Europe cae a UTC en tzset. Archivo regular. */
    struct stat st; return (stat(path, &st) == 0 && S_ISREG(st.st_mode)) || !strcmp(name, "UTC");
}
// r104: the device location name is an IANA zone name (Europe/Madrid), the name
// LoadTimeZoneRule above takes back -- never tzname[0], the abbreviation (CET in
// winter, CEST in summer: CEST is no zone and CET is fixed +1 without DST, so the
// device's own zone resolved worst of all). Sources, in order: a TZ that names a
// zone (DM_FIXED_TIME pins TZ=UTC in main.c, so deterministic runs stay UTC), the
// /etc/localtime link (Darwin/iOS and Linux point it into zoneinfo/<zone>), and on
// Android the persist.sys.timezone property bionic's tzset itself reads. A POSIX
// TZ rule (CET-1CEST,...) or a bare abbreviation names no zone and is skipped.
// Returns 1 with the name in out (cap bytes), 0 when no source names a zone.
static int zone_name_syntax(const char *name) {
    return tz_syntax_ok(name) && (strchr(name, '/') != NULL || !strcmp(name, "UTC") || !strcmp(name, "GMT"));   /* r179 (04-2) */
}
int dm_device_location_name(char *out, size_t cap) {
    if (!out || cap < 2) return 0;
    const char *tz = getenv("TZ");
    if (tz && *tz == ':') tz++;
    if (tz && zone_name_syntax(tz)) { strlcpy(out, tz, cap); return 1; }
    char linkbuf[256];
    ssize_t ln = readlink("/etc/localtime", linkbuf, sizeof linkbuf - 1);
    if (ln > 0) {
        linkbuf[ln] = 0;
        const char *z = strstr(linkbuf, "zoneinfo/");
        if (z && zone_name_syntax(z + 9)) { strlcpy(out, z + 9, cap); return 1; }
    }
#ifdef __ANDROID__
    {
        // bionic's own source for the system zone (no /etc/localtime there)
        int __system_property_get(const char *, char *);
        char prop[64] = {0};
        if (__system_property_get("persist.sys.timezone", prop) > 0 && zone_name_syntax(prop)) { strlcpy(out, prop, cap); return 1; }
    }
#endif
    return 0;
}
// The name for a LocationName field (0x24 bytes): the device zone, else UTC with
// one RED line -- an abbreviation is never written there again (r104)
static void device_location_name(char *out) {
    memset(out, 0, 0x24);
    if (dm_device_location_name(out, 0x24)) return;
    static _Atomic int said;
    if (!atomic_exchange(&said, 1)) LOG("[RED] time: no IANA name for the device time zone (TZ, /etc/localtime): reporting UTC");
    strlcpy(out, "UTC", 0x24);
}
static const char *tz_rule_name(const void *rule) {
    static __thread char name[36];
    /* r109: rule y name son punteros guest y se leian en sitio
     * (memcmp/memcpy/strnlen): al borde de pagina tumbaban el host. */
    char head[39];
    if (!rule || plat_mem_read((uint64_t)(uintptr_t)rule, head, sizeof head) || memcmp(head, "PNTZ", 4)) return NULL;
    memcpy(name, head + 4, 35); name[35] = 0; return tz_name_ok(name) ? name : NULL;
}
HLE_FORCE("_ZN2nn4time16LoadTimeZoneRuleEPNS0_12TimeZoneRuleERKNS0_12LocationNameE", "time zone rule from the time service; the named zone, validated", Result, h_time_LoadRule,
          void *rule, const char *name) {
    char nm[37] = {0}; int nm_ok = 0;
    if (name) {   /* r109: lectura acotada byte a byte, como ro_read_name */
        /* r133 (04-3): un fallo de lectura a mitad truncaba el
         * nombre y el prefijo podia validar como otra zona
         * ("Europe/Madrid" ilegible tras "Europe"). Solo vale
         * si el NUL aterriza dentro del campo.
         * r150 (04-1): el campo LocationName es 0x24=36 bytes y
         * tz_name_ok admite 35 caracteres, pero se leian solo 35
         * bytes: una zona de exactamente 35 (NUL en el indice 35)
         * nunca validaba. Leer el campo entero. */
        for (int i = 0; i < 36; i++) { if ((uint64_t)(uintptr_t)name > UINT64_MAX - 35 || plat_mem_read((uint64_t)(uintptr_t)name + i, nm + i, 1)) break;   /* r179 (04-2): name+i envolvia a memoria baja */ if (!nm[i]) { nm_ok = 1; break; } }
    }
    if (!nm_ok) nm[0] = 0;
    if (!rule || !tz_name_ok(nm)) { LOG("[RED] time::LoadTimeZoneRule %.36s: unknown location", nm); return RES_FAIL; }
    uint8_t host[64] = {0}; memcpy(host, "PNTZ", 4); memcpy(host + 4, nm, strlen(nm) + 1);
    if (!time_write(rule, host, sizeof host)) return RES_FAIL;   /* r122 (04-7) */
    LOG("time::LoadTimeZoneRule %s", nm); return RES_OK;
}
HLE_FORCE("_ZN2nn4time14ToCalendarTimeEPNS0_12CalendarTimeEPNS0_22CalendarAdditionalInfoERKNS0_9PosixTimeERKNS0_12TimeZoneRuleE", "conversion with an explicit time zone rule",
          Result, h_time_ToCalendarTimeRule, CalendarTime *ct, CalendarAdditionalInfo *ai, const int64_t *pt, const void *rule) {
    const char *zone = tz_rule_name(rule); if (!zone) return RES_FAIL;
    tz_lock();
    tz_swap sw;   /* r189 (04-10) */
    if (!tz_swap_begin(&sw, zone)) { tz_unlock(); return RES_FAIL; }
    Result r = h_time_ToCalendarTime(ct, ai, pt);
    tz_swap_end(&sw);
    tz_unlock(); return r;
}
HLE_FORCE("_ZN2nn4time26StandardNetworkSystemClock20IsAccuracySufficientEv", "network clock accuracy (time service): offline, never sufficient", unsigned, h_time_NetAccurate, void) { TIME_LOG("[RED] time::StandardNetworkSystemClock::IsAccuracySufficient: offline, answering never sufficient anyway"); return 0; } /* r187 (04-10) */
// Clock snapshot (Tears of the Kingdom: CreateWithStandardSystemClock asks the time service, which the host never opens → abort in sm::Initialize). 0xD0 bytes, laid out
// as Ryujinx lays out the service's ClockSnapshot and as this SDK's constructor clears it (its last store is the byte at +0xcd): +0x00 user clock context {offset,
// steady time point}, +0x20 network clock context, +0x40 user time, +0x48 network time, +0x50 / +0x58 user / network calendar, +0x60 / +0x78 their additional info,
// +0x90 steady time point, +0xa8 location name (0x24), +0xcc automatic correction, +0xcd type. A steady time point is {int64 seconds, 16-byte source ID} (h_time_SteadyNow).
// Offline, the network fields stay 0, so CalculateSpanBetween (below) uses the steady time points (same source ID)
static Result h_time_SnapshotType(uint8_t *s, uint8_t type) {   /* r151 (04-5): un solo writeback con el tipo ya puesto */
    if (!s) return RES_FAIL;
    /* r122 (04-7): snapshot guest escrito en sitio entero. */
    uint8_t host[0xd0] = {0};
    uint8_t tp[0x18]; int64_t now; host_now(&now, NULL, tp);   // user time and steady time point of one reading (issue #329)
    time_context_host(host);   // +0x00: the user clock context, the same in every snapshot until the host clock is set
    memcpy(host + 0x40, &now, 8);
    tz_lock();
    /* r150 (04-2): el fallo de conversion se ignoraba y el snapshot
     * salia RES_OK con el calendario a cero. */
    Result cal = h_time_ToCalendarTimeHost((CalendarTime *)(host + 0x50), (CalendarAdditionalInfo *)(host + 0x60), now);
    tz_unlock();
    if (cal != RES_OK) return RES_FAIL;
    memcpy(host + 0x90, tp, 0x18);
    device_location_name((char *)host + 0xa8);   // r104: the IANA zone name, not the tzname abbreviation
    host[0xcd] = type;   // The SDK passes type 1 for standard snapshots, 2 for adjustable snapshots; 0 is uninitialized.
    return time_write(s, host, sizeof host) ? RES_OK : RES_FAIL;
}
// The adjustable user clock already reads host time, so both snapshots share the fill path.
// Its SDK entry otherwise dereferences the time-service session, which the host never opens.
HLE_FORCE("_ZN2nn4time13ClockSnapshot29CreateWithStandardSystemClockEPS1_", "snapshot from the time service; the host fills it on the spot (offline: network clock 0)", Result, h_time_Snapshot, uint8_t *s) { return h_time_SnapshotType(s, 1); }
HLE_FORCE("_ZN2nn4time13ClockSnapshot31CreateWithAdjustableSystemClockEPS1_", "adjustable clock snapshot from host time; the host has no time service session", Result, h_time_AdjSnapshot, uint8_t *s) {
    /* r151 (04-5): era snapshot tipo 1 entero y luego un byte tipo
     * 2: si el segundo write fallaba salia RES_FAIL con un snapshot
     * estandar valido ya aterrizado en el guest. */
    return h_time_SnapshotType(s, 2);
}
// Arithmetic on two snapshots: the SDK hands both to the time service (a call through its session, AbortImpl when there is none: STEINS;GATE RE:BOOT's and Tears of the Kingdom's SDK;
// Tears of the Kingdom imports both); the host computes what the service does (as Ryujinx's time service). TimeSpan is nanoseconds. CalculateSpanBetween returns bool, not a Result:
// true when the span was stored (SDK 12 to 20 end it with `cset w0, eq` on the service's result, Metroid Dread's sdk+0x3ab540, Tears of the Kingdom's sdk+0x440f60); a Result 0 read as false
// (Super Smash Bros. Ultimate's Spirit Board refilled at every visit, found by MacNativeGames)
static int64_t snap64(const uint8_t *s, int off) { int64_t v; memcpy(&v, s + off, 8); return v; }
// (to - from) seconds as a TimeSpan in ns, saturated: a snapshot is guest
// memory (a save's, another console's), so both fields are any int64 and
// the plain subtraction and the * 1e9 overflowed signed (UB, and a span
// that wrapped to the opposite sign) on extreme pairs
static int64_t sec_span_ns(int64_t from, int64_t to) {
    uint64_t d = (uint64_t)to - (uint64_t)from;
    int neg = to < from;
    uint64_t mag = neg ? -d : d;
    if (mag > (uint64_t)INT64_MAX / 1000000000ull) return neg ? INT64_MIN : INT64_MAX;
    int64_t ns = (int64_t)(mag * 1000000000ull);
    return neg ? -ns : ns;
}
static int same_source(const uint8_t *a, const uint8_t *b, int tp) {   /* r179 (04-4): dos snapshots sin inicializar (source todo ceros) casaban como mismo reloj y el span/diferencia salia de tiempos cero con exito */
    if (memcmp(a + tp + 8, b + tp + 8, 16)) return 0;
    for (int i = 0; i < 16; i++) if (a[tp + 8 + i]) return 1;
    return 0;
}   // the source IDs of the steady time points at +tp
// a line for the first few snapshot comparisons a game cannot take at face value (issue #329): two steady clocks, or a user clock change. A save from
// another console or emulator, or from a host before issue #329's fix, has another source ID; the game decides what a change means (Tomodachi Life warns and holds its shops)
static void time_note(const char *what, const uint8_t *a, const uint8_t *b, int tp) {
    static _Atomic int n;
    /* r182 (04-7): fetch_add en cada nota para siempre desbordaba el
     * int con signo tras ~2^31 y reabria el log. Contar solo hasta
     * el tope de 8 con CAS. */
    { int cur = atomic_load(&n); for (;;) { if (cur >= 8) return; if (atomic_compare_exchange_weak(&n, &cur, cur + 1)) break; } }
    char ha[33], hb[33];
    for (int i = 0; i < 16; i++) { snprintf(ha + 2 * i, 3, "%02x", a[tp + 8 + i]); snprintf(hb + 2 * i, 3, "%02x", b[tp + 8 + i]); }
    LOG("time: %s (steady time points %lld of source %s, %lld of source %s)", what, (long long)snap64(a, tp), ha, (long long)snap64(b, tp), hb);
}

HLE_FORCE("_ZN2nn4time20CalculateSpanBetweenEPNS_8TimeSpanERKNS0_13ClockSnapshotES5_", "span between two snapshots (time service): their steady time points, else their network times",
          unsigned, h_time_SpanBetween, int64_t *out, const uint8_t *a, const uint8_t *b) {
    if (!out || !a || !b) return 0;
    uint8_t ha[0xd0], hb[0xd0];   /* r122 (04-7): snapshots guest en sitio */
    if (!time_read(a, ha, sizeof ha) || !time_read(b, hb, sizeof hb)) return 0;
    int64_t from, to;
    if (same_source(ha, hb, 0x90)) { from = snap64(ha, 0x90); to = snap64(hb, 0x90); }
    else if (snap64(ha, 0x48) && snap64(hb, 0x48)) { from = snap64(ha, 0x48); to = snap64(hb, 0x48); time_note("CalculateSpanBetween: two steady clocks, the span comes from the network times", ha, hb, 0x90); }   // issue #329
    else { time_note("CalculateSpanBetween: two steady clocks and no network time, the span is unknown", ha, hb, 0x90); return 0; }   // issue #329. No common clock: the service answers "not found", *out untouched (as the SDK leaves it)
    int64_t span = sec_span_ns(from, to);
    return time_write(out, &span, sizeof span) ? 1 : 0;
}
// How far the user moved the user clock between two snapshots (asked at Pokémon: Let's Go's first save, PR #36): the change of the user clock offset, 0 when the two contexts' steady
// sources differ or both snapshots have automatic correction on. The snapshots carry h_time_GetContext's context, whose offset is the custom time's (DM_TIME,
// DM_TIME_OFFSET; 0 on the phone's clock, issue #329), so setting or changing a custom time shows up here and sleep or a restart does not
HLE_FORCE("_ZN2nn4time48CalculateStandardUserSystemClockDifferenceByUserERKNS0_13ClockSnapshotES3_", "user clock change between two snapshots (time service): from their user clock offsets",
          int64_t, h_time_UserDiff, const uint8_t *a, const uint8_t *b) {
    if (!a || !b) return 0;
    uint8_t ha[0xd0], hb[0xd0];   /* r122 (04-7) */
    if (!time_read(a, ha, sizeof ha) || !time_read(b, hb, sizeof hb)) return 0;
    if (!same_source(ha, hb, 0x08) || (ha[0xcc] && hb[0xcc])) return 0;
    int64_t from = snap64(ha, 0x00), to = snap64(hb, 0x00);   // issue #329
    if (from != to) { char w[96]; snprintf(w, sizeof w, "the user clock was moved between two snapshots (offset %lld -> %lld s)", (long long)from, (long long)to); time_note(w, ha, hb, 0x08); }   // issue #329
    return sec_span_ns(from, to);   // issue #329
}
// The reverse: local calendar → absolute seconds (13 Sentinels). Around a daylight-saving switch one local time maps to 0 or 2 absolute seconds; the host's mktime gives one
static Result h_time_ToPosixTimeImpl(int *count, int64_t *out, int n, const CalendarTime *ct_guest) {   /* r112: idem, la entrada es el wrapper con lock */
    CalendarTime host_ct; const CalendarTime *ct = &host_ct;   /* r122 (04-7) */
    int zero = 0;
    if (n < 0) {   /* r179 (04-3): n negativo se trataba como 0 y volvia RES_OK con count=found: el guest creia entregados unos instantes que no cabian en ningun array */
        if (count && !time_write(count, &zero, sizeof zero)) TIME_LOG("[RED] time::ToPosixTime: the count out is not writable");
        return RES_FAIL;
    }
    if (!time_read(ct_guest, &host_ct, sizeof host_ct) || !calendar_ok(ct->year, ct->month, ct->day, ct->hour, ct->minute, ct->second)) {
        if (count && !time_write(count, &zero, sizeof zero)) TIME_LOG("[RED] time::ToPosixTime: the count out is not writable");   /* r161 (04-1) */
        return RES_FAIL;
    }
    /* r111: la hora local ambigua del cambio DST tiene dos
     * instantes y la inexistente ninguno; la firma (count + array)
     * existe para eso y se devolvia siempre uno (el de mktime con
     * isdst=-1, o un instante inventado en el hueco). Se prueban
     * isdst 0 y 1 y se verifica la vuelta con localtime_r: solo
     * cuentan los que reproducen la hora pedida. */
    int64_t cand[2]; int found = 0;
    for (int dst = 0; dst <= 1; dst++) {
        struct tm tm = {.tm_year = ct->year - 1900, .tm_mon = ct->month - 1, .tm_mday = ct->day, .tm_hour = ct->hour, .tm_min = ct->minute, .tm_sec = ct->second, .tm_isdst = dst};
        time_t t = mktime(&tm);
        struct tm back;
        if (!localtime_r(&t, &back)) continue;
        if (back.tm_year != ct->year - 1900 || back.tm_mon != ct->month - 1 || back.tm_mday != ct->day ||
            back.tm_hour != ct->hour || back.tm_min != ct->minute || back.tm_sec != ct->second) continue;
        if (found && cand[0] == (int64_t)t) continue;
        cand[found++] = (int64_t)t;
    }
    if (found == 2 && cand[0] > cand[1]) { int64_t tmp = cand[0]; cand[0] = cand[1]; cand[1] = tmp; }
    int deliver = found < n ? found : n; if (deliver < 0) deliver = 0;
    if (deliver && !time_write(out, cand, (size_t)deliver * sizeof *cand)) {   /* r122 (04-7) */
        int zero = 0; if (count && !time_write(count, &zero, sizeof zero)) TIME_LOG("[RED] time::ToPosixTime: the count out is not writable");   /* r161 (04-1) */
        return RES_FAIL;
    }
    if (count && !time_write(count, &found, sizeof found)) return RES_FAIL;
    return RES_OK;
}
HLE_FORCE("_ZN2nn4time11ToPosixTimeEPiPNS0_9PosixTimeEiRKNS0_12CalendarTimeE",
          "time zone rules of the time service; uses the host mktime instead", Result, h_time_ToPosixTime, int *count, int64_t *out, int n, const CalendarTime *ct) {   /* r109, r112: mktime bajo g_tz_mu tambien en la llamada plana */
    tz_lock();
    Result r = h_time_ToPosixTimeImpl(count, out, n, ct);
    tz_unlock();
    return r;
}
// With an explicit time zone rule (Pokémon Legends: Z-A, SDK 19; the rule came from the host's LoadTimeZoneRule above and stays unused): the device zone, as for ToCalendarTime
HLE_FORCE("_ZN2nn4time11ToPosixTimeEPiPNS0_9PosixTimeEiRKNS0_12CalendarTimeERKNS0_12TimeZoneRuleE", "conversion with an explicit time zone rule",
          Result, h_time_ToPosixTimeRule, int *count, int64_t *out, int n, const CalendarTime *ct, const void *rule) {
    const char *zone = tz_rule_name(rule); if (!zone) { int zero = 0; if (count && !time_write(count, &zero, sizeof zero)) TIME_LOG("[RED] time::ToPosixTime: the count out is not writable"); return RES_FAIL; }   /* r161 (04-1) */   /* r122 (04-7) */
    tz_lock();
    tz_swap sw;   /* r189 (04-10) */
    if (!tz_swap_begin(&sw, zone)) { tz_unlock(); return RES_FAIL; }
    Result r = h_time_ToPosixTime(count, out, n, ct);
    tz_swap_end(&sw);
    tz_unlock(); return r;
}
// UTC calendar → absolute seconds (Super Mario Odyssey); no time zone involved, the host's timegm
HLE_FORCE("_ZN2nn4time18ToPosixTimeFromUtcERKNS0_12CalendarTimeE", "UTC calendar → absolute seconds; host timegm", int64_t, h_time_ToPosixUtc, const CalendarTime *ct) {
    CalendarTime host_ct;   /* r122 (04-7) */
    if (!time_read(ct, &host_ct, sizeof host_ct) || !calendar_ok(host_ct.year, host_ct.month, host_ct.day, host_ct.hour, host_ct.minute, host_ct.second)) return -1;
    struct tm tm = {.tm_year = host_ct.year - 1900, .tm_mon = host_ct.month - 1, .tm_mday = host_ct.day, .tm_hour = host_ct.hour, .tm_min = host_ct.minute, .tm_sec = host_ct.second};
    return (int64_t)timegm(&tm);
}
// Local time conversion is forced onto the host libc: the SDK's own localtime / localtime_r / mktime have no time zone data and always use UTC
// (a game's local timestamps were off by the time zone's offset). The SDK on a real Switch converts by the system time zone, so only following the host system time zone here is consistent;
// the host TZ normally = the system time zone, and is pinned to UTC only for deterministic comparison with DM_FIXED_TIME (main.c). The struct tm layout is the same on both sides (9 ints, long offset, time zone name pointer).
// gmtime / gmtime_r / timegm are UTC anyway and are not taken over. The same-named pass-through entries in hle_table.c only take effect when the symbol has no definition (the SDK defines them), hence HLE_FORCE
/* r111: estas conversiones de la libc del guest no tomaban g_tz_mu:
 * un hilo convirtiendo con regla (setenv TZ + tzset bajo el lock,
 * r109) cambiaba la zona de un localtime/mktime concurrente del
 * juego. Bajo el mismo lock recursivo. */
HLE_FORCE("localtime", "local time -> host localtime (follows the system time zone)", struct tm *, h_localtime, const int64_t *t) { static __thread struct tm tm; int64_t tv; if (!time_read(t, &tv, sizeof tv)) return NULL; time_t v = (time_t)tv; tz_lock(); struct tm *r = localtime_r(&v, &tm); tz_unlock(); return r; } /* r83, r111; r122 (04-7) */
HLE_FORCE("localtime_r", "local time -> host localtime_r (follows the system time zone)", struct tm *, h_localtime_r, const int64_t *t, struct tm *out) { int64_t tv; if (!time_read(t, &tv, sizeof tv) || !out) return NULL; time_t v = (time_t)tv; struct tm host; tz_lock(); struct tm *r = localtime_r(&v, &host); tz_unlock(); if (!r || !time_write(out, &host, sizeof host)) return NULL; return out; }   /* r111; r122 (04-7) */
HLE_FORCE("mktime", "local calendar -> absolute seconds, host mktime (follows the system time zone)", int64_t, h_mktime, struct tm *tm) { struct tm host; if (!time_read(tm, &host, sizeof host)) return -1; tz_lock(); int64_t r = (int64_t)mktime(&host); tz_unlock(); if (!time_write(tm, &host, sizeof host)) TIME_LOG("[RED] mktime: the struct tm writeback is not writable"); return r; }   /* r161 (04-1) */   /* r111; r122 (04-7) */
// the periodic benefit claim (a game's daily reward check against the user clock). The SDK's own version asks the time service session the host never
// opens (nn::time::Initialize is taken over above), so NN_SDK_REQUIRES(g_pStaticService) aborted with "Result 0": Xenoblade Chronicles X: Definitive Edition 1.0.2 stopped
// a minute into play once its save turns the check on (issue #162; caller main+0x13ca180). The claim context lives in the game's save in the SDK's private layout, so it is
// not touched: the answer is 1, nothing to claim now (the caller acts on 0 only and asks again later). That reward does not trigger; the game plays on
HLE_FORCE_BIG("_ZN2nn4time39ClaimPeriodicBenefitWithUserSystemClockEPNS0_27PeriodicBenefitClaimContextERKNS0_13ClockSnapshotERKNS_8TimeSpanES8_PKNS0_25CheckCalendarTimeCallbackE",
              "periodic benefit claim; no time service session on the host, so nothing is claimable (the SDK's version aborts without one)", int, h_time_ClaimBenefit,
              void *ctx, const void *snapshot, const void *max_error, int64_t interval, const void *check) {
    (void)ctx; (void)snapshot; (void)max_error; (void)interval; (void)check;
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("time: ClaimPeriodicBenefitWithUserSystemClock: nothing claimable on the host (no time service session); the game's periodic reward does not trigger");
    return 1;
}

