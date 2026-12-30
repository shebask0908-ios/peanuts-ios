// libc passthrough table: C library functions consistent with AAPCS64 and with no struct layout dependency, connected directly to the host libc (Apple libc, Bionic). Goes into the swhle section.
#include "dm.h"
#include <math.h>
#include <ctype.h>
#include <time.h>
#include <stdatomic.h>   /* r110 */
typedef struct { const char *name; void *fn; } hle_ent;
#define L(n) PLAT_TABLE(swhle) static const hle_ent hle_lib_##n = { #n, (void *)n };
#define LW(n) PLAT_TABLE(swhle) static const hle_ent hle_lib_##n = { #n, (void *)hle_##n };
/* r100: the errno-setting entries went straight to the host libc, so
 * strtol("99999999999999999999") returned LONG_MAX with the HOST errno
 * ERANGE while the guest read its own __errno_location, still whatever
 * it held before (usually 0): the standard overflow check never fired.
 * Same for strtod and the domain/range math and time entries. These
 * wrappers clear the host errno, call through, and copy a set host
 * errno into the guest's (Linux numbering: EINVAL/EDOM/ERANGE already
 * agree on Darwin and Android; EOVERFLOW does not). A success that
 * leaves the host errno at 0 leaves the guest's untouched, as C says. */
static void guest_errno_sync(void) {
    int e = errno;
    if (!e) return;
    static _Atomic(void *) loc_p;   /* r110: loc plano se resolvia en dos hilos y loc() podia devolver NULL */
    int *(*loc)(void) = atomic_load_explicit(&loc_p, memory_order_acquire);
    if (!loc) { loc = (int *(*)(void))guest_sym("__errno_location"); if (loc) atomic_store_explicit(&loc_p, (void *)loc, memory_order_release); }
    /* r126 (04-3): el slot guest se escribia en sitio; acotado */
    /* r160 (04-10): slot nulo/desalineado o escritura que no aterriza
     * se callaban y el guest leia su errno rancio (el bug de r100);
     * el gemelo de hle_net.c ya exigia alineacion. */
    if (loc) { int *slot = loc(); int v = e == EOVERFLOW ? 75 : e;
        if (!slot || ((uintptr_t)slot & 3) || plat_mem_write((uint64_t)(uintptr_t)slot, &v, sizeof v)) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] guest errno slot is not writable: errno %d not delivered", v); } }
}
#define W1(ret, n, t1) static ret hle_##n(t1 a) { errno = 0; ret r = n(a); guest_errno_sync(); return r; }
#define W2(ret, n, t1, t2) static ret hle_##n(t1 a, t2 b) { errno = 0; ret r = n(a, b); guest_errno_sync(); return r; }
#define W3(ret, n, t1, t2, t3) static ret hle_##n(t1 a, t2 b, t3 c) { errno = 0; ret r = n(a, b, c); guest_errno_sync(); return r; }
W3(long, strtol, const char *, char **, int)
W3(unsigned long, strtoul, const char *, char **, int)
W3(long long, strtoll, const char *, char **, int)
W3(unsigned long long, strtoull, const char *, char **, int)
W2(double, strtod, const char *, char **)
W2(float, strtof, const char *, char **)
W1(float, sqrtf, float) W1(float, expf, float) W1(float, acosf, float) W1(float, asinf, float)
W2(float, fmodf, float, float)
W1(double, log10, double) W1(float, logf, float) W1(float, log10f, float) W1(double, log, double)
W1(float, exp2f, float) W1(double, exp2, double) W1(float, log2f, float) W1(double, log2, double)
W2(float, powf, float, float) W2(double, pow, double, double)
/* r102 (04-3): atan2/lroundf were still direct host calls, so a domain
 * error / overflow set the HOST errno and the guest read its own stale
 * one, exactly the r100 bug. Same wrapper. The missing float/double
 * pairs below (exp, sqrt, fabs/floor/ceil/round/trunc, tan, atan,
 * asin/acos, fmod, hypot, cbrt, lround) fell to the unimplemented stub,
 * which returns integer 0 in x0 and does not even zero s0/d0: a guest
 * importing sqrtf's double twin got garbage in d0 instead of a result.
 * Passthrough only, same as the entries already here; locale-dependent
 * entries (strcasecmp, strftime) are left alone (parity: fixing the
 * host locale could diverge from the original). */
W2(double, atan2, double, double) W1(long, lroundf, float) W1(long, lround, double)
W1(double, exp, double) W1(double, sqrt, double)
/* r171 (04-9): el resto de la familia libm con errno seguia sin
 * entrada (sinh/cosh/tanh, expm1/log1p, erf/erfc/tgamma,
 * remainder, scalbn/nextafter, fma y sus f): un guest que las
 * importara caia al stub que devuelve 0 entero sin tocar d0,
 * como las parejas de r102/r118. fmax/fmin/fdim/copysign no
 * fijan errno: directas, como fabs/floor. */
W1(double, sinh, double) W1(float, sinhf, float) W1(double, cosh, double) W1(float, coshf, float)
W1(double, tanh, double) W1(float, tanhf, float) W1(double, expm1, double) W1(float, expm1f, float)
W1(double, log1p, double) W1(float, log1pf, float) W1(double, erf, double) W1(float, erff, float)
W1(double, erfc, double) W1(float, erfcf, float) W1(double, tgamma, double) W1(float, tgammaf, float)
/* r172 (04-10): asinh/acosh/atanh y lgamma (y sus f) seguian
 * sin entrada tras r171: acosh(x<1)/atanh(|x|>=1) fijan EDOM y
 * lgamma tiene polo en enteros no positivos; un guest que las
 * importara caia al stub de retorno 0 entero sin tocar d0. */
W1(double, asinh, double) W1(float, asinhf, float) W1(double, acosh, double) W1(float, acoshf, float)
W1(double, atanh, double) W1(float, atanhf, float)
/* r181 (04-1): lgamma/lgammaf ademas de errno escriben el global
 * signgam de la libc que los ejecuta (el del host): el guest que
 * leia su signgam tras lgamma(x<0) leia su valor rancio. Wrapper
 * propio que copia el signgam del host al global guest definido en
 * sus modulos, acotado y alineado como el slot de errno; si el
 * guest no define signgam no hay donde entregarlo (parcial). */
extern int signgam;
static void guest_signgam_sync(void) {
    static _Atomic(void *) slot_p;
    int *slot = atomic_load_explicit(&slot_p, memory_order_acquire);
    if (!slot) { slot = guest_sym("signgam"); if (slot) atomic_store_explicit(&slot_p, (void *)slot, memory_order_release); }
    if (slot) { int v = signgam;
        if (((uintptr_t)slot & 3) || plat_mem_write((uint64_t)(uintptr_t)slot, &v, sizeof v)) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] guest signgam is not writable: the lgamma sign not delivered"); } }
}
/* r226 (04-1): guest_signgam_sync puede tocar errno del host
 * (guest_sym la primera vez, LOG si el slot no es escribible) y
 * guest_errno_sync leia ese, no el de lgamma: capturar antes. */
static double hle_lgamma(double a) { errno = 0; double r = lgamma(a); int e = errno; guest_signgam_sync(); errno = e; guest_errno_sync(); return r; }
static float hle_lgammaf(float a) { errno = 0; float r = lgammaf(a); int e = errno; guest_signgam_sync(); errno = e; guest_errno_sync(); return r; }
W2(double, remainder, double, double) W2(float, remainderf, float, float)
W2(double, scalbn, double, int) W2(float, scalbnf, float, int)
W2(double, nextafter, double, double) W2(float, nextafterf, float, float)
static double hle_fma(double a, double b, double c) { errno = 0; double r = fma(a, b, c); guest_errno_sync(); return r; }
static float hle_fmaf(float a, float b, float c) { errno = 0; float r = fmaf(a, b, c); guest_errno_sync(); return r; }
W1(double, asin, double) W1(double, acos, double) W1(double, atan, double) W1(double, tan, double)
W2(double, fmod, double, double) W2(float, hypotf, float, float) W2(double, hypot, double, double)
W2(float, ldexpf, float, int) W2(double, ldexp, double, int)
/* r118 (04-3): sin/cos/tan (y sus f) y atan2f seguian directos:
 * sin(inf) fija EDOM y atan2f(0,0) puede fijarlo, pero en el errno
 * del host; el guest leia el suyo rancio (el bug de r100/r102 en
 * las entradas que quedaron). atanf/cbrt/frexp/modff no fijan
 * errno y siguen directos. */
W1(float, sinf, float) W1(float, cosf, float) W1(float, tanf, float)
W1(double, sin, double) W1(double, cos, double) W2(float, atan2f, float, float)
/* r107 (04-10): la tabla se anuncia sin dependencia de layout de
 * struct, pero mktime/timegm/gmtime_r/localtime_r pasaban el struct
 * tm del guest directo a la libc del host: el tm de Darwin lleva
 * tm_gmtoff/tm_zone tras tm_isdst y gmtime_r/localtime_r los
 * escriben pasado el buffer del guest si el suyo es mas corto, y
 * mktime los leia sin inicializar. Wrappers que copian los nueve
 * campos comunes a un tm del host y de vuelta solo esos. */
typedef struct { int32_t sec, min, hour, mday, mon, year, wday, yday, isdst; } guest_tm;
/* r126 (04-3): los wrappers de r107 aislaban el layout pero
 * desreferenciaban el guest_tm (y el time_t, y s/f de strftime) en
 * sitio: un puntero corto/sin mapear tumbaba el host en la via que
 * debia aislarlo. Snapshot acotado a la entrada y entrega acotada a
 * la salida; si no cabe entero, el fallo de la libc. */
static int tm_in(struct tm *h, const guest_tm *g) {
    guest_tm v; memset(h, 0, sizeof *h);
    if (!g || plat_mem_read((uint64_t)(uintptr_t)g, &v, sizeof v)) return 0;
    h->tm_sec = v.sec; h->tm_min = v.min; h->tm_hour = v.hour; h->tm_mday = v.mday;
    h->tm_mon = v.mon; h->tm_year = v.year; h->tm_wday = v.wday; h->tm_yday = v.yday; h->tm_isdst = v.isdst;
    return 1;
}
static int tm_out(guest_tm *g, const struct tm *h) {
    guest_tm v = {h->tm_sec, h->tm_min, h->tm_hour, h->tm_mday, h->tm_mon, h->tm_year, h->tm_wday, h->tm_yday, h->tm_isdst};
    return g && !plat_mem_write((uint64_t)(uintptr_t)g, &v, sizeof v);
}
/* r115 (04-8): un nulo convertia un tm a cero y "tenia exito" con una
 * fecha inventada (y gmtime_r(NULL, &g) llegaba directo a la libc del
 * host). Nulo en cualquier puntero = el fallo de la libc, sin tocar
 * la salida. */
/* r171 (04-2): -1 tambien es un instante valido (1969-12-31
 * 23:59:59): sin mirar errno, ese exito no normalizaba el tm del
 * guest de vuelta, a diferencia de cualquier otro instante. */
static time_t hle_mktime(guest_tm *g) { struct tm h; if (!tm_in(&h, g)) { errno = EINVAL; guest_errno_sync(); return (time_t)-1; } errno = 0; time_t r = mktime(&h); int e = errno; guest_errno_sync(); if ((r != (time_t)-1 || !e) && !tm_out(g, &h)) { errno = EINVAL; guest_errno_sync(); return (time_t)-1; } return r; }
static time_t hle_timegm(guest_tm *g) { struct tm h; if (!tm_in(&h, g)) { errno = EINVAL; guest_errno_sync(); return (time_t)-1; } errno = 0; time_t r = timegm(&h); int e = errno; guest_errno_sync(); if ((r != (time_t)-1 || !e) && !tm_out(g, &h)) { errno = EINVAL; guest_errno_sync(); return (time_t)-1; } return r; }   /* r171 (04-2) */
static guest_tm *hle_gmtime_r(const time_t *t, guest_tm *g) { time_t tv; if (!t || !g || plat_mem_read((uint64_t)(uintptr_t)t, &tv, sizeof tv)) { errno = EINVAL; guest_errno_sync(); return NULL; } struct tm h; errno = 0; struct tm *r = gmtime_r(&tv, &h); guest_errno_sync(); if (!r) return NULL; if (!tm_out(g, &h)) { errno = EINVAL; guest_errno_sync(); return NULL; }   /* r134 (04-3): NULL sin errno guest si la entrega no aterrizaba, a diferencia de mktime */ return g; }
static guest_tm *hle_localtime_r(const time_t *t, guest_tm *g) { time_t tv; if (!t || !g || plat_mem_read((uint64_t)(uintptr_t)t, &tv, sizeof tv)) { errno = EINVAL; guest_errno_sync(); return NULL; } struct tm h; errno = 0; struct tm *r = localtime_r(&tv, &h); guest_errno_sync(); if (!r) return NULL; if (!tm_out(g, &h)) { errno = EINVAL; guest_errno_sync(); return NULL; }   /* r134 (04-3): idem */ return g; }
static size_t hle_strftime(char *s, size_t n, const char *f, const guest_tm *g) {
    struct tm h;
    if (!s || !f || !tm_in(&h, g) || n > (16u << 20)) { errno = EINVAL; guest_errno_sync(); return 0; }
    /* formato guest copiado acotado (sin NUL en 4 KiB no es un formato) */
    char fmt[4096]; size_t done = 0; int have = 0;
    while (done + 1 < sizeof fmt) { size_t want = sizeof fmt - 1 - done < 64 ? sizeof fmt - 1 - done : 64;
        /* r169 (04-2): si el NUL caia dentro del trozo pero bytes
         * posteriores del trozo cruzaban a una pagina sin mapear,
         * la lectura entera fallaba y se rechazaba un formato
         * valido al borde de pagina. Reintentar byte a byte hasta
         * el NUL o el fallo real, como hle_nvdrv. */
        if (plat_mem_read((uint64_t)(uintptr_t)f + done, fmt + done, want)) {
            while (done + 1 < sizeof fmt && !plat_mem_read((uint64_t)(uintptr_t)f + done, fmt + done, 1)) {
                if (!fmt[done]) { have = 1; break; }
                done++;
            }
            break;
        }
        char *z = memchr(fmt + done, 0, want); if (z) { done = (size_t)(z - fmt); have = 1; break; } done += want; }
    if (!have) { errno = EINVAL; guest_errno_sync(); return 0; }
    fmt[done] = 0;
    char *host = malloc(n ? n : 1); if (!host) { errno = ENOMEM; guest_errno_sync(); return 0; }
    errno = 0; size_t r = strftime(host, n, fmt, &h); guest_errno_sync();
    /* r158 (04-10): la entrega que no aterrizaba devolvia 0 sin errno
     * guest, a diferencia de gmtime_r/localtime_r (r134): el guest
     * leia su errno rancio tras el fallo. */
    if (r && plat_mem_write((uint64_t)(uintptr_t)s, host, r + 1)) { r = 0; errno = EINVAL; guest_errno_sync(); }
    free(host); return r;
}
L(memcpy) L(memset) L(memmove) L(memcmp) L(memchr) L(strlen) L(strnlen) L(strcmp) L(strncmp)
L(strcpy) L(strncpy) L(strcat) L(strncat) L(strchr) L(strrchr) L(strstr) L(strspn) L(strcspn)
L(strpbrk) L(strcasecmp) L(strncasecmp) L(atoi) L(atof) LW(strtol) LW(strtoul) LW(strtoll) LW(strtoull)
LW(strtod) LW(strtof) LW(sqrtf) L(cbrtf) LW(expf) LW(acosf) LW(cosf) LW(sinf) LW(atan2f) LW(fmodf) LW(cos)
LW(sin) LW(powf) L(atanf) LW(tanf) LW(asinf) LW(log10) LW(pow) LW(logf) LW(ldexpf) LW(log10f) LW(log)
LW(ldexp) L(frexp) LW(atan2) L(modff) LW(exp2f) LW(exp2) LW(log2f) LW(log2) LW(lroundf) LW(lround)
LW(exp) LW(sqrt) LW(asin) LW(acos) LW(atan) LW(tan) LW(fmod) LW(hypotf) LW(hypot)
L(fabsf) L(fabs) L(floorf) L(floor) L(ceilf) L(ceil) L(roundf) L(round) L(truncf) L(trunc) L(cbrt)
LW(mktime) LW(timegm) LW(gmtime_r) LW(localtime_r) LW(strftime)   /* r107 (04-10) */
LW(sinh) LW(sinhf) LW(cosh) LW(coshf) LW(tanh) LW(tanhf) LW(expm1) LW(expm1f) LW(log1p) LW(log1pf)   /* r171 (04-9) */
LW(erf) LW(erff) LW(erfc) LW(erfcf) LW(tgamma) LW(tgammaf) LW(remainder) LW(remainderf)
LW(asinh) LW(asinhf) LW(acosh) LW(acoshf) LW(atanh) LW(atanhf) LW(lgamma) LW(lgammaf)   /* r172 (04-10) */
LW(scalbn) LW(scalbnf) LW(nextafter) LW(nextafterf) LW(fma) LW(fmaf)
L(fmax) L(fmaxf) L(fmin) L(fminf) L(fdim) L(fdimf) L(copysign) L(copysignf)
