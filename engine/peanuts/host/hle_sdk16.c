// System service interfaces used by games on newer SDKs (16.x): oe / time / pl (shared font) / vi vsync / diag.
// On the real device all of these go through Horizon system services (IPC); the host gives values directly or makes them "unavailable".
#include "hle.h"
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <strings.h>   /* r239 (04-2): strcasecmp del build ID */
#include <time.h>
#include <unistd.h>
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r227 (04-9): idem hle_uecvar */
#endif

/* r117 (04-3): outs e ins guest en sitio en oe/time/vi/diag/settings
 * (DisplayVersion, volumen, LocationName, PosixTime, IndirectReq,
 * AbortImpl, GetSymbolName, LanguageCode, lista de idiomas): un
 * puntero al borde de pagina o de solo lectura tumbaba el host.
 * Copia acotada como friends (r93). */
static int sdk_put(void *dst, const void *src, size_t len) { return dst && !plat_mem_write((uint64_t)(uintptr_t)dst, src, len); }
static int sdk_get(void *dst, const void *src, size_t len) { return src && !plat_mem_read((uint64_t)(uintptr_t)src, dst, len); }
/* r161 (04-2/04-3/04-10): log por llamada guest sin acotar / out mudo; primeras 8 por sitio. */
#define SDK_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)

// ---------- oe ----------
HLE_FORCE("_ZN2nn2oe15SetCpuBoostModeENS0_12CpuBoostModeE", "CPU boost mode; the host does not scale clocks", void, h_oe_CpuBoost, int m) { if (m) SDK_LOG("[RED] oe::SetCpuBoostMode %d: the host does not scale clocks, mode not applied", m); }   /* r185 (04-9): boost mudo; el modo 0 ya se cumple */
// DisplayVersion = char[16] (the application's display version): the value from that version's control data (NACP), chosen by main's build ID (the game profile's build rows); unknown builds get 1.0.0
HLE_FORCE("_ZN2nn2oe17GetDisplayVersionEPNS0_14DisplayVersionE", "display version (by the main build ID)", void, h_oe_DispVer, char *v) {
    if (!v) return;   /* r115 (04-4): out nulo tumbaba el host en el memset */
    const char *ver = "1.0.0";
    /* r239 (04-2): el build ID es hex y loader.c acepta mayusculas
     * tal cual; con strcmp una fila en la otra caja no casaba aqui y
     * si en cheats/pn_account (strcasecmp), y el guest leia 1.0.0
     * mientras el panel y el id_token decian la version real. Y una
     * fila duplicada para el mismo build ganaba la ultima segun el
     * orden de la tabla: como pn_account (r77), duplicada = no se
     * sabe, queda el 1.0.0 de build desconocido. */
    /* r241 (04-2): seen contaba tambien entre modulos: dos entradas
     * "main" (o dos builds casando una fila cada uno) hacian
     * duplicada una fila unica y el guest leia 1.0.0 mientras
     * cheats/pn_account, que resuelven por dm_main_build (el primer
     * main), decian la version real. El mismo main que ellos. */
    int seen = 0;
    const char *bid = dm_main_build();
#ifdef DM_RUNTIME_PROFILE   // the generic host reads the profile's own table instead of a static const initialized from the macro
    for (unsigned j = 0; j < g_profile.ndisplay_versions; j++) if (*bid && g_profile.display_versions[j].build && g_profile.display_versions[j].ver && !strcasecmp(bid, g_profile.display_versions[j].build)) ver = seen++ ? "1.0.0" : g_profile.display_versions[j].ver;
#else
    static const struct { const char *build, *ver; } k[] = {DM_GAME_DISPLAY_VERSIONS};
    for (unsigned j = 0; j < sizeof k / sizeof *k; j++) if (*bid && k[j].build && k[j].ver && !strcasecmp(bid, k[j].build)) ver = seen++ ? "1.0.0" : k[j].ver;
#endif
    char buf[16] = {0}; strlcpy(buf, ver, sizeof buf); if (!sdk_put(v, buf, sizeof buf)) SDK_LOG("[RED] oe::GetDisplayVersion: the out is not writable");   /* r161 (04-2) */   /* r117 (04-3) */
}
HLE_FORCE("_ZN2nn2oe24GetExpectedVolumeBalanceEPfS1_", "system / application volume balance; the host always reports 1:1", void, h_oe_GetVolBal, float *sys, float *app) { if (!sys || !app) { SDK_LOG("[RED] oe::GetExpectedVolumeBalance with a missing out: nothing written"); return; }   /* r185 (04-9): out ausente mudo */ float one = 1.0f; if (!sdk_put(sys, &one, sizeof one) | !sdk_put(app, &one, sizeof one)) SDK_LOG("[RED] oe::GetExpectedVolumeBalance: an out is not writable"); }   /* r161 (04-2) */   /* r117 (04-3) */   /* r115 (04-4): sin escribir nada si falta un out */
HLE_FORCE("_ZN2nn2oe24SetExpectedVolumeBalanceEff", "volume balance; the host ignores it", void, h_oe_SetVolBal, float sys, float app) { if (sys != 1.0f || app != 1.0f) SDK_LOG("[RED] oe::SetExpectedVolumeBalance %g/%g: ignored by the host (the getter keeps answering 1:1)", (double)sys, (double)app); }   /* r185 (04-9): setter mudo contra getter constante */
// Program total active time (nn::TimeSpan, nanoseconds): the host's monotonic time since startup
HLE_FORCE("_ZN2nn2oe25GetProgramTotalActiveTimeEv", "total active time → time since the host started", int64_t, h_oe_ActiveTime, void) { return (int64_t)(now_ns() - g_t0_ns); }
// r104: the exit-request handling section is real state, per process as on a
// console. The iOS front end (front_ios.m front_ios_quit) asks dm_oe_request_exit
// before quitting: inside the section it waits (Horizon's 15 s) for the depth to
// reach 0 -- the game finishing its save write and commit -- instead of cutting
// straight to dm_host_shutdown/_exit(0) mid-write. This strong definition
// replaces the weak always-0 one in front_adaptador.m.
static pthread_mutex_t g_exit_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_exit_depth;
static long g_exit_excess;   /* r115 (04-5): enters sobre el tope, contados aparte */
static void (*g_exit_done)(void);   // the front end's finish, called on the guest thread that leaves the section for good
// Delivering AppletMessage 4 (ExitRequest) needs the notification queue in
// hle_oe.c, which exposes no push for it: a weak hook that file can implement
// (mq_push(4)); until then the wait itself protects the save in progress and
// the front end's timeout is the net for a section held for the whole game
/* r294: weak a secas no es referencia débil en Mach-O y nadie
 * define el hook aún: weak_import + -Wl,-U en el generador, como
 * peanuts_graph.c; sin eso el enlace final caía. */
#if defined(__APPLE__)
__attribute__((weak_import)) void dm_oe_push_exit_request(void);
#else
__attribute__((weak)) void dm_oe_push_exit_request(void);
#endif
int dm_oe_request_exit(void (*done)(void)) {
    pthread_mutex_lock(&g_exit_mu);
    int depth = g_exit_depth, inside = depth > 0 || g_exit_excess > 0;
    if (inside && !g_exit_done) g_exit_done = done;
    else if (inside && done && done != g_exit_done) { static int said; if (!said++) LOG("[RED] oe: a second exit request with a different finish callback while one is already waiting: keeping the first"); }   /* r115 (04-5): no perderlo en silencio */
    pthread_mutex_unlock(&g_exit_mu);
    if (!inside) return 0;
    LOG("oe: exit requested inside the exit request handling section (depth %d): waiting for the game to leave it", depth);
    if (dm_oe_push_exit_request) dm_oe_push_exit_request();
    else { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) /* r154 (04-10) */ LOG("[RED] oe: AppletMessage 4 (ExitRequest) cannot be delivered: hle_oe.c exposes no notification push yet"); }
    return 1;
}
HLE_FORCE("_ZN2nn2oe31EnterExitRequestHandlingSectionEv", "exit request critical section; the depth the front end waits on (r104)", void, h_oe_EnterExit, void) {
    pthread_mutex_lock(&g_exit_mu);
    /* r115 (04-5): sobre el tope se dejaba de contar pero Leave seguia
     * decrementando: la cuenta llegaba a 0 (y disparaba la salida) con
     * el juego aun dentro de la seccion. El exceso se cuenta aparte. */
    if (g_exit_depth < 1000000) g_exit_depth++;
    else g_exit_excess++;
    pthread_mutex_unlock(&g_exit_mu);
}
HLE_FORCE("_ZN2nn2oe31LeaveExitRequestHandlingSectionEv", "exit request critical section; leaving for good releases a waiting exit (r104)", void, h_oe_LeaveExit, void) {
    void (*done)(void) = NULL;
    pthread_mutex_lock(&g_exit_mu);
    if (g_exit_excess > 0) g_exit_excess--;   /* r115 (04-5) */
    else if (g_exit_depth > 0) g_exit_depth--;
    else { static int said; if (!said++) LOG("[RED] oe: LeaveExitRequestHandlingSection without Enter: ignored"); }
    if (!g_exit_depth && !g_exit_excess && g_exit_done) { done = g_exit_done; g_exit_done = NULL; }
    pthread_mutex_unlock(&g_exit_mu);
    if (done) done();   // outside the lock, on this guest thread (front_ios.m ios_quit_after_unlock never returns)
}

// ---------- time ----------
// CalendarTime = { int16 year; int8 month, day, hour, minute, second }, returned by value (within 8 bytes, in x0)
HLE_FORCE("_ZN2nn4time19ToCalendarTimeInUtcERKNS0_9PosixTimeE", "absolute seconds → UTC calendar (host gmtime_r)", uint64_t, h_time_ToCalUtc, const int64_t *t) {
    /* r95: NULL tumbaba el host y un PosixTime extremo dejaba tm sin
     * inicializar (gmtime_r fallaba) o el año envuelto en 16 bits. */
    int64_t tv; if (!sdk_get(&tv, t, sizeof tv)) return 0;   /* r117 (04-3): PosixTime guest en sitio */
    time_t v = (time_t)tv; struct tm tm;
    if (!gmtime_r(&v, &tm) || tm.tm_year < -34668 || tm.tm_year > 30867) return 0;
    return (uint64_t)(uint16_t)(tm.tm_year + 1900) | (uint64_t)(uint8_t)(tm.tm_mon + 1) << 16 | (uint64_t)(uint8_t)tm.tm_mday << 24 |
           (uint64_t)(uint8_t)tm.tm_hour << 32 | (uint64_t)(uint8_t)tm.tm_min << 40 | (uint64_t)(uint8_t)tm.tm_sec << 48;
}
// LocationName = char[0x24] (time zone name): the IANA name of the device zone
// (Europe/Madrid), the name LoadTimeZoneRule takes back -- r104: tzname[0] here
// gave the abbreviation (CET/CEST), which either is no zone or is fixed-offset
int dm_device_location_name(char *out, size_t cap);   // hle_time.c
HLE_FORCE("_ZN2nn4time21GetDeviceLocationNameEPNS0_12LocationNameE", "device time zone name → the IANA zone name (r104)", Result, h_time_LocName, char *out) {
    if (!out) return RES_FAIL;
    char buf[0x24] = {0};
    if (!dm_device_location_name(buf, sizeof buf)) {
        static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) /* r154 (04-10) */ LOG("[RED] time::GetDeviceLocationName: no IANA name for the device time zone: reporting UTC");
        strlcpy(buf, "UTC", sizeof buf);
    }
    return sdk_put(out, buf, sizeof buf) ? RES_OK : RES_FAIL;   /* r117 (04-3) */
}
HLE_FORCE("_ZN2nn4time26StandardNetworkSystemClock14GetCurrentTimeEPNS0_9PosixTimeE", "network clock (offline, unavailable)", Result, h_time_NetNow, int64_t *out) { (void)out; SDK_LOG("[RED] time::StandardNetworkSystemClock::GetCurrentTime: offline, no network clock, the out is left untouched"); return RES_FAIL; } /* r187 (04-10) */
HLE_FORCE("_ZN2nn4time8FinalizeEv", "pairs with Initialize; the host has no session", Result, h_time_Finalize, void) { SDK_LOG("[RED] time::Finalize: no time service session on the host, reporting success anyway"); return RES_OK; } /* r187 (04-10) */
// "Ensure network clock availability" async task: no request is sent; the finish event fires immediately and the result is failure.
/* r115 (04-6): todas las instancias compartian un unico evento
 * estatico y GetFinishEvent lo senalizaba en cada llamada ignorando
 * el EventClearMode: dos tareas se despertaban la una a la otra y
 * una tarea nueva heredaba el evento ya senalizado antes de
 * StartTask. Un evento por instancia (tabla por self), vinculado en
 * Initialize con el modo pedido, limpio al inicializar y senalizado
 * solo al terminar su StartTask. */
void hle_destroy_system_event(void *ev);   // hle_thread.c
#define NC_MAX 64
/* r117 (04-6): el nodo se devolvia sin referencia y el destructor
 * destruia/memset el evento mientras Start/GetFinishEvent/Initialize
 * de otro hilo lo vinculaban/senalizaban; y GetFinishEvent vinculaba
 * con modo 0 antes de Initialize, cuyo modo luego se ignoraba
 * (hle_bind es idempotente). Referencia por uso (como ec r116), el
 * destructor espera, y el modo vinculado se recuerda para re-vincular
 * si Initialize pide otro. */
static struct { void *self; int mode, bound, refs, busy, binding; _Alignas(16) uint8_t ev[0x100]; } g_nc[NC_MAX];   /* r204 (04-3): binding serializa nc_bind */
static _Alignas(16) uint8_t g_ev_netclock[0x100];   // fallback: self nulo o tabla llena
static pthread_mutex_t g_nc_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_nc_cv = PTHREAD_COND_INITIALIZER;
static uint8_t *nc_event(void *self, int create) {   // con referencia: nc_done la suelta
    if (!self) return g_ev_netclock;
    pthread_mutex_lock(&g_nc_mu);
    uint8_t *ev = NULL;
    for (int i = 0; i < NC_MAX; i++) if (g_nc[i].self == self) { g_nc[i].refs++; ev = g_nc[i].ev; break; }
    if (!ev && create)
        for (int i = 0; i < NC_MAX; i++) if (!g_nc[i].self && !g_nc[i].busy) { g_nc[i].self = self; g_nc[i].mode = 0; g_nc[i].bound = -1; g_nc[i].refs = 1; memset(g_nc[i].ev, 0, sizeof g_nc[i].ev); ev = g_nc[i].ev; break; }
    pthread_mutex_unlock(&g_nc_mu);
    if (!ev && !create) return NULL;
    if (!ev) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) /* r154 (04-10) */ LOG("[RED] time: more than %d network clock tasks at once: sharing the fallback finish event", NC_MAX); return g_ev_netclock; }
    return ev;
}
static void nc_done(void *self, uint8_t *ev) {
    if (!self || !ev || ev == g_ev_netclock) return;
    pthread_mutex_lock(&g_nc_mu);
    for (int i = 0; i < NC_MAX; i++) if (g_nc[i].ev == ev && g_nc[i].refs > 0) { if (--g_nc[i].refs == 0) pthread_cond_broadcast(&g_nc_cv); break; }
    pthread_mutex_unlock(&g_nc_mu);
}
static void nc_bind(void *self, uint8_t *ev, int mode) {
    if (ev == g_ev_netclock) { hle_bind_system_event(ev, mode); return; }
    /* r204 (04-3): dos nc_bind concurrentes (Initialize y
     * GetFinishEvent) leian el mismo bound, vinculaban los dos y
     * el ultimo escribia bound aunque el vinculo vivo era el del
     * primero (o destruia el recien vinculado). Un vinculador por
     * slot; el resto espera con su referencia tomada. El lock no
     * se tiene durante el codigo guest de bind/destroy. */
    int slot = -1, bound = -2;
    pthread_mutex_lock(&g_nc_mu);
    for (;;) {
        slot = -1;
        for (int i = 0; i < NC_MAX; i++) if (g_nc[i].ev == ev) { slot = i; bound = g_nc[i].bound; break; }
        if (slot < 0 || bound == mode) { pthread_mutex_unlock(&g_nc_mu); (void)self; return; }
        if (!g_nc[slot].binding) { g_nc[slot].binding = 1; break; }
        pthread_cond_wait(&g_nc_cv, &g_nc_mu);
    }
    pthread_mutex_unlock(&g_nc_mu);
    if (bound >= 0 && hle_system_event_binding(ev)) hle_destroy_system_event(ev);   // modo distinto: re-vincular limpio
    int ok = hle_bind_system_event(ev, mode);   /* r245 (04-1): bound=mode sin vinculo bloqueaba el reintento para siempre */
    pthread_mutex_lock(&g_nc_mu);
    g_nc[slot].bound = ok ? mode : -1; g_nc[slot].binding = 0; pthread_cond_broadcast(&g_nc_cv);
    pthread_mutex_unlock(&g_nc_mu);
    (void)self;
}
static int nc_mode(void *self) {
    int mode = 0;
    pthread_mutex_lock(&g_nc_mu);
    for (int i = 0; i < NC_MAX; i++) if (g_nc[i].self == self) { mode = g_nc[i].mode; break; }
    pthread_mutex_unlock(&g_nc_mu);
    return mode;
}
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTaskC1Ev", "network clock task constructor; the host opens no session", void, h_time_NcCtor, void *self) { if (!self) return; uint8_t *ev = nc_event(self, 1); if (hle_system_event_binding(ev)) hle_clear_system_event(ev); nc_done(self, ev); }   /* r115 (04-6): self reciclado no hereda la senal; r117; r227 (04-6): self nulo limpiaba el evento fallback compartido (Init/Start/Event ya lo rechazaban, r178) */
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTaskD1Ev", "network clock task destructor; no session to close", void, h_time_NcDtor, void *self) {
    /* r117 (04-6): reclamar el slot y esperar usos en vuelo antes de
     * destruir/memset; el slot no se recicla hasta terminar. */
    int slot = -1;
    pthread_mutex_lock(&g_nc_mu);
    for (int i = 0; i < NC_MAX; i++) if (self && g_nc[i].self == self) { slot = i; g_nc[i].self = NULL; g_nc[i].busy = 1; break; }
    while (slot >= 0 && g_nc[slot].refs > 0) pthread_cond_wait(&g_nc_cv, &g_nc_mu);
    pthread_mutex_unlock(&g_nc_mu);
    if (slot < 0) return;
    uint8_t *ev = g_nc[slot].ev;
    if (hle_system_event_binding(ev)) hle_destroy_system_event(ev);
    pthread_mutex_lock(&g_nc_mu);
    g_nc[slot].mode = 0; g_nc[slot].bound = -1; g_nc[slot].binding = 0; memset(g_nc[slot].ev, 0, sizeof g_nc[slot].ev); g_nc[slot].busy = 0;   /* r204 (04-3) */
    pthread_mutex_unlock(&g_nc_mu);
}
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTask10InitializeENS_2os14EventClearModeE", "network clock task init (offline)", Result, h_time_NcInit, void *self, int mode) {
    /* r178 (04-6): self nulo usaba el evento fallback compartido y
     * un modo fuera de 0/1 se trataba como 0, ambos con RES_OK. */
    if (!self || (mode != 0 && mode != 1)) return RES_FAIL;
    uint8_t *ev = nc_event(self, 1);
    pthread_mutex_lock(&g_nc_mu);
    for (int i = 0; i < NC_MAX; i++) if (g_nc[i].self == self) g_nc[i].mode = mode == 1;   // EventClearMode_AutoClear = 1
    pthread_mutex_unlock(&g_nc_mu);
    nc_bind(self, ev, mode == 1);   /* r117 (04-6): el modo pedido, aunque GetFinishEvent vinculara antes */
    hle_clear_system_event(ev);   // una tarea nueva no hereda la senal de la anterior
    nc_done(self, ev);
    return RES_OK;
}
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTask9StartTaskEv", "network clock task start: finishes at once with failure", Result, h_time_NcStart, void *self) { if (!self) return RES_FAIL; uint8_t *ev = nc_event(self, 1); hle_signal_system_event(ev); nc_done(self, ev); return RES_OK; }   /* r178 (04-6) */   /* r117 (04-6) */
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTask14GetFinishEventEv", "network clock task finish event", void *, h_time_NcEvent, void *self) {
    if (!self) return NULL;   /* r178 (04-6): el fallback compartido como evento propio */
    uint8_t *ev = nc_event(self, 1);
    nc_bind(self, ev, nc_mode(self));   // vinculado si Initialize no lo hizo; no senalizado aqui
    nc_done(self, ev);   /* r117 (04-6) */
    return ev;
}
HLE_FORCE("_ZN2nn4time39AsyncEnsureNetworkClockAvailabilityTask9GetResultEv", "network clock task result: offline, failure", Result, h_time_NcResult, void *self) { (void)self; SDK_LOG("[RED] time::AsyncEnsureNetworkClockAvailabilityTask::GetResult: offline, the network clock is unavailable%s", self ? "" : " (no task)"); return RES_FAIL; } /* r187 (04-10) */

// The host has none of the original system shared fonts (0 standard / 1 Simplified Chinese / 2 Simplified Chinese extension / 3 Traditional Chinese / 4 Korean / 5 Nintendo extension) and uses stand-ins:
//   Nintendo extension = DM_SHARED_FONT_EXT or $DM_FONT_DIR/nintendo_ext.ttf (generated by packer/make_ext_font.py: button icons at the original private-use code points, e.g. U+E0E0 = A button);
//   the Chinese and Korean types (1-4) = DM_SHARED_FONT, else $DM_FONT_DIR/cjk_sc.ttf / cjk_tc.ttf / cjk_kr.ttf, else a plain-TTF CJK font of the phone, else the standard font;
//   the standard font (type 0) = DM_SHARED_FONT or $DM_FONT_DIR/standard.ttf (Android: the APK's Noto Sans, third_party/fonts, so text does not depend on the phone's fonts), then the system's own (SYSTEM_FONT): macOS's
//   Arial Unicode (that path does not exist on iOS; the App ships dm/font/), Android's Roboto (Latin, Greek, Cyrillic; no CJK: the CJK fonts there are CFF .ttc collections, not one TTF). Without any, Splatoon
//   Raiders (SDK 21's GetBuiltInFontData, which then fills nothing) read its font record uninitialised and crashed at boot on the phone (main+0x8109d8).
//   If the extension font cannot be opened it falls back to the standard font (button icons draw as "?", everything else works).
// The game's own text uses the fonts in its RomFS; shared fonts are only used in a few places such as system names and button icons.
// Format: each font is BFTTF - an 8-byte header + the TTF (obfuscated by per-word XOR in the system archive). Wonder calls nn::fontll::ScalableFontEngineHelper::Decode(address, size) on the address
//   (SMBW sdk +0x3093c0), which deobfuscates in place and returns address + 8. Decode first checks the first word: if it is already the "decoded" marker (little-endian 0x18029a7f) it returns address + 8 without touching the data.
//   So the host provides the "decoded" marker + the TTF as is; the second word holds the obfuscated length as in the original (key 0x49621806: stored as bswap(length ^ key)). A raw TTF would be XORed into garbage as if it were ciphertext,
//   and the font engine then crashes on a wild pointer (SMBW main +0x107dbc0). Games that read the address as a TTF get it past the header (font_skip below).
typedef struct { uint8_t *p; size_t n; char src[1024]; } font_t;   /* r144 (04-2): src de 200 truncaba y la dedup por strcmp confundia rutas con el mismo prefijo */
/* r144 (04-2): ruta de env.txt con espacios/CRLF abria otra ruta o fallaba;
 * recorte a un buffer propio, sin truncar en silencio (0 = no cabe/vacia). */
static int font_env_path(char *dst, size_t cap, const char *e) {
    if (!e || !dst || !cap || cap > SIZE_MAX - 257 || strnlen(e, cap + 257) > cap + 256) return 0;   /* r227 (04-9): recorte/strlen escaneaban un env enorme entero para rechazarlo por largo */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    size_t n = strlen(e);
    while (n && (e[n - 1] == ' ' || e[n - 1] == '\t' || e[n - 1] == '\r' || e[n - 1] == '\n')) n--;
    if (!n || n >= cap) return 0;
    memcpy(dst, e, n); dst[n] = 0; return 1;
}
static void font_log_path(char *dst, size_t cap, const char *p) {
    snprintf(dst, cap, "%s", p ? p : "?");
    for (size_t i = 0; dst[i]; i++) if ((unsigned char)dst[i] < 0x20 || (unsigned char)dst[i] == 0x7f) dst[i] = '?';
}   // p: BFTTF header + TTF, n: both; src: the file it came from (for the log and to share one mapping between types)
static font_t font_map(const char *p) {
    font_t f = {0};
    /* r144 (04-2): FIFO plantado colgaba open(); fuente enorme se leia
     * entera en memoria anonima (jetsam) y la longitud BFTTF se truncaba
     * a u32; vacia/device se servia como fuente. Solo regular, 12 B..128 MiB. */
    if (!p || strlen(p) >= sizeof f.src) return f;
    int fd = open(p, O_RDONLY | O_NONBLOCK); struct stat st;
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < 12 || st.st_size > (off_t)(128u << 20)) { if (fd >= 0) close(fd); return f; }
    size_t n = (size_t)st.st_size;
    uint8_t *m = mmap(NULL, n + 8, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (m == MAP_FAILED) { LOG("[RED] shared font memory allocation failed (%zu bytes)", n + 8); close(fd); return f; }
    size_t got = 0; while (got < n) { ssize_t r = pread(fd, m + 8 + got, n - got, (off_t)got); if (r < 0 && errno == EINTR) continue; if (r <= 0) break; got += (size_t)r; }   /* r166 (04-7): EINTR leia la fuente como corta y se descartaba */
    close(fd);
    if (got != n) { char lp[256]; font_log_path(lp, sizeof lp, p); LOG("[RED] shared font read short: %s (%zu / %zu bytes)", lp, got, n); munmap(m, n + 8); return f; }   /* r144 (04-2) */
    uint32_t done = 0x18029a7fu, len = __builtin_bswap32((uint32_t)n ^ 0x49621806u);
    memcpy(m, &done, 4); memcpy(m + 4, &len, 4);
    f.p = m; f.n = n + 8; snprintf(f.src, sizeof f.src, "%s", p); return f;
}
// A TrueType font with variations (an 'fvar' table): its glyf outlines are the default instance, which a renderer without variation support may still not draw
static int font_variable(const font_t *f) {
    const uint8_t *t = f->p + 8; size_t n = f->n - 8;
    if (n < 12) return 0;
    unsigned k = (unsigned)t[4] << 8 | t[5];
    for (unsigned i = 0; i < k && 12 + 16 * (size_t)i + 4 <= n; i++) if (!memcmp(t + 12 + 16 * i, "fvar", 4)) return 1;
    return 0;
}
// Whether the file is a plain single TrueType font the SDK's font engine can be handed: an sfnt header (0x00010000 or 'true'), not a collection ('ttcf': the phones' CJK fonts, which the engine is not known
//   to take) and not CFF outlines ('OTTO': Noto Sans CJK .otf), a table directory that lies inside the file, and the tables a TrueType renderer needs (head, cmap, glyf, loca, maxp). Returns NULL, or why not.
//   A TTC is not unpacked: Android's CJK collection holds CFF faces, which this would reject anyway, and no TrueType-flavoured CJK face has been seen on a phone to test one with.
static const char *font_unusable(const font_t *f) {
    const uint8_t *t = f->p + 8; size_t n = f->n - 8;
    if (n < 12) return "shorter than an sfnt header";
    if (!memcmp(t, "ttcf", 4)) return "a font collection (.ttc)";
    if (!memcmp(t, "OTTO", 4)) return "CFF outlines (OpenType, not TrueType)";
    if (memcmp(t, "\0\1\0\0", 4) && memcmp(t, "true", 4)) return "not an sfnt font";
    unsigned k = (unsigned)t[4] << 8 | t[5], seen = 0;
    if (k == 0 || 12 + 16 * (size_t)k > n) return "table directory outside the file";
    static const char *need[] = {"head", "cmap", "glyf", "loca", "maxp"};
    for (unsigned i = 0; i < k; i++) {
        const uint8_t *r = t + 12 + 16 * (size_t)i;
        uint64_t off = (uint64_t)r[8] << 24 | r[9] << 16 | r[10] << 8 | r[11], len = (uint64_t)r[12] << 24 | r[13] << 16 | r[14] << 8 | r[15];
        if (off + len > n) return "a table lies outside the file";
        for (unsigned j = 0; j < 5; j++) if (!memcmp(r, need[j], 4)) seen |= 1u << j;
    }
    return seen == 31 ? NULL : "no TrueType outlines (head, cmap, glyf, loca, maxp)";
}
// The first of: the switch env (taken as the player's choice, not checked), $DM_FONT_DIR/file, then each of fallback's paths (separated by ':') that opens and is usable (font_unusable)
static font_t font_first(const char *env, const char *file, const char *fallback) {
    char buf[1024], fb[1024], dirb[1024], envb[1024];
    const char *c[2] = {NULL, NULL};
    if (env && font_env_path(envb, sizeof envb, getenv(env))) c[0] = envb;   /* r144 (04-2) */
    if (font_env_path(dirb, sizeof dirb, getenv("DM_FONT_DIR"))) {
        if (snprintf(buf, sizeof buf, "%s/%s", dirb, file) < (int)sizeof buf) c[1] = buf;   /* r144 (04-2): truncado abria otra ruta */
    }
    if (snprintf(fb, sizeof fb, "%s", fallback ? fallback : "") >= (int)sizeof fb) fb[0] = 0;
    char *save = NULL, *next = strtok_r(fb, ":", &save);
    for (int i = 0; i < 2 || next; i++) {
        const char *p = i < 2 ? c[i] : next;
        if (i >= 2) next = strtok_r(NULL, ":", &save);
        if (!p || !*p) continue;
        font_t f = font_map(p);
        if (!f.p) continue;
        const char *why = i == 0 ? NULL : font_unusable(&f);
        if (why) { char lp[256]; font_log_path(lp, sizeof lp, p); LOG("shared font (%s): %s not used: %s", file, lp, why); munmap(f.p, f.n); continue; }   /* r144 (04-2) */
        { char lp[256]; font_log_path(lp, sizeof lp, p); LOG("shared font (%s): %s (%zu bytes, BFTTF 'decrypted' header + TTF as is%s)", file, lp, f.n - 8, font_variable(&f) ? "; a variable font" : ""); }   /* r144 (04-2) */
        return f;
    }
    return (font_t){0};
}
// The standard font (types 0 and the fallback of every other): DM_SHARED_FONT, then $DM_FONT_DIR/standard.ttf (Android: the APK's Noto Sans Regular, third_party/fonts), then the system's own (SYSTEM_FONT), last
// because it differs per phone: Android's RobotoStatic-Regular.ttf (Android 13 and later) before Roboto-Regular.ttf, which since Android 12 is a variable font (fvar, gvar, no kern)
#define SYSTEM_FONT "/system/fonts/RobotoStatic-Regular.ttf:/system/fonts/Roboto-Regular.ttf"
// Types 1-4 (Chinese, Korean): a plain TrueType CJK font of the phone, if it has one (older Androids: DroidSansFallback; some ROMs: NotoSans<script>-Regular.ttf); the stock Noto Sans CJK is a CFF .ttc and is skipped
#define SYSTEM_FONT_SC "/system/fonts/NotoSansSC-Regular.ttf:/system/fonts/NotoSansHans-Regular.ttf:/system/fonts/DroidSansFallbackFull.ttf:/system/fonts/DroidSansFallback.ttf"
#define SYSTEM_FONT_TC "/system/fonts/NotoSansTC-Regular.ttf:/system/fonts/NotoSansHant-Regular.ttf:/system/fonts/DroidSansFallbackFull.ttf:/system/fonts/DroidSansFallback.ttf"
#define SYSTEM_FONT_KR "/system/fonts/NotoSansKR-Regular.ttf:/system/fonts/NotoSansKorean-Regular.ttf:/system/fonts/DroidSansFallbackFull.ttf:/system/fonts/DroidSansFallback.ttf"
// Per shared-font type: its name for the log, the file in $DM_FONT_DIR (the downloaded or bundled CJK fonts, one TTF each), the phone's own plain-TTF CJK fonts. Types 1 and 2 share a file
static const struct { const char *name, *file, *sys; } FONT_TYPE[6] = {
    {"standard", "standard.ttf", NULL}, {"ChineseSimplified", "cjk_sc.ttf", SYSTEM_FONT_SC}, {"ExtChineseSimplified", "cjk_sc.ttf", SYSTEM_FONT_SC},
    {"ChineseTraditional", "cjk_tc.ttf", SYSTEM_FONT_TC}, {"Korean", "cjk_kr.ttf", SYSTEM_FONT_KR}, {"NintendoExtension", "nintendo_ext.ttf", NULL}};
static pthread_mutex_t font_mu = PTHREAD_MUTEX_INITIALIZER;
static font_t type_f[6];   // what each type is served (the same mapping for types that resolved to one file); resolved at the first query of the type, once
static unsigned char type_done[6];
// The order for a type: 0 standard: DM_SHARED_FONT, DM_FONT_DIR/standard.ttf, the system's. 1-4: DM_SHARED_FONT (the player's one font for all of them), else DM_FONT_DIR/cjk_*.ttf, the phone's plain-TTF CJK fonts,
//   then the standard font. 5: DM_SHARED_FONT_EXT, DM_FONT_DIR/nintendo_ext.ttf, then the standard font (which has no button icons: they draw as the notdef box; make_ext_font.py makes the stand-in the apps ship). Called with font_mu held
static font_t font_resolve(int t) {
    if (type_done[t]) return type_f[t];
    type_done[t] = 1;
    font_t f = {0}; int fallback = 0;
    if (t == 0) f = font_first("DM_SHARED_FONT", FONT_TYPE[0].file, SYSTEM_FONT);
    else if (t == 5) f = font_first("DM_SHARED_FONT_EXT", FONT_TYPE[5].file, NULL);
    else { char sfb[1024]; if (!font_env_path(sfb, sizeof sfb, getenv("DM_SHARED_FONT"))) f = font_first(NULL, FONT_TYPE[t].file, FONT_TYPE[t].sys); }   /* r144 (04-2) */
    // with DM_SHARED_FONT set (the app sets it to the firmware's standard font) the Chinese and Korean types got that font, which has only the
    // characters Japanese shares: the rest drew as "?" (Pokemon Shield in Chinese). The firmware's own fonts for these types, when they lie beside the standard
    // one (the importer writes cjk_sc.ttf, cjk_sc_ext.ttf, cjk_tc.ttf, cjk_kr.ttf there), come first
    if (!f.p && t >= 1 && t <= 4) {
        char sfb[1024]; const char *sf = font_env_path(sfb, sizeof sfb, getenv("DM_SHARED_FONT")) ? sfb : NULL, *sl = sf ? strrchr(sf, '/') : NULL;   /* r144 (04-2) */
        const char *cand[2] = {t == 2 ? "cjk_sc_ext.ttf" : FONT_TYPE[t].file, t == 2 ? FONT_TYPE[t].file : NULL};
        for (int i = 0; sl && i < 2 && !f.p; i++) {
            char p[1024];
            if (!cand[i] || (size_t)(sl - sf) + 2 + strlen(cand[i]) > sizeof p) continue;
            snprintf(p, sizeof p, "%.*s/%s", (int)(sl - sf), sf, cand[i]);
            font_t g = font_map(p);
            if (!g.p) continue;
            const char *why = font_unusable(&g);
            if (why) { char lp[256]; font_log_path(lp, sizeof lp, p); LOG("shared font (%s): %s not used: %s", cand[i], lp, why); munmap(g.p, g.n); continue; }   /* r144 (04-2) */
            f = g;
        }
    }

    if (!f.p && t) { f = font_resolve(0); fallback = 1; }
    else if (f.p) for (int u = 0; u < t; u++) if (type_f[u].p && !strcmp(type_f[u].src, f.src)) { munmap(f.p, f.n); f = type_f[u]; break; }
    type_f[t] = f;
    if (f.p) { char lp[256]; font_log_path(lp, sizeof lp, f.src); LOG("shared font type %d (%s): %s, %zu bytes%s", t, FONT_TYPE[t].name, lp, f.n - 8, fallback ? " (the standard font: nothing of its own was found)" : ""); }   /* r144 (04-2) */
    else LOG("shared font type %d (%s): none", t, FONT_TYPE[t].name);
    if (t == 0 && !f.p) LOG("[RED] cannot open a usable standard shared font (point DM_SHARED_FONT or DM_FONT_DIR/standard.ttf at a TrueType font)");
    if (t == 5 && fallback) LOG("[YELLOW] Nintendo extended shared font missing (packer/make_ext_font.py generates nintendo_ext.ttf): button icons will be drawn as the notdef box, not the buttons");
    return f;
}
static font_t font_get(int type) {
    /* r206 (04-1): un tipo fuera de 0..5 caia en la fuente standard
     * y LoadState/Address/Size y el builtin lo anunciaban como el
     * tipo pedido (con su byte de tipo). Sin fuente: no cargada. */
    if (type < 0 || type > 5) { SDK_LOG("[RED] pl shared font type %d: not a known type, answering not loaded", type); return (font_t){0}; }
    pthread_mutex_lock(&font_mu);
    font_t f = font_resolve(type);
    pthread_mutex_unlock(&font_mu);
    return f;
}
// ScalableFontEngine::LoadFont takes the TTF itself, so a game that imports Decode (and gets the header, font_skip below) but hands the address straight to LoadFont gets it past the header:
//   The Legend of Zelda: Echoes of Wisdom (1.1.0, SDK 20.5.1) records shared fonts as type 0, calls no Decode for them, and with the header LoadFont failed with 403 and SetFont with 301 on every font,
//   every glyph lookup then returned null and main+0x8b37c crashed at address 0x38 (GitHub PR #55). Only the host's own BFTTF bases qualify; Decode's result (base + 8), game-owned font data and NULL pass as is.
static const void *font_payload(const void *p) {
    pthread_mutex_lock(&font_mu);
    const void *r = p;
    for (int t = 0; p && t < 6; t++) if (p == type_f[t].p) r = (const uint8_t *)p + 8;
    pthread_mutex_unlock(&font_mu);
    return r;
}
// hle_fontll.c sets these when it is part of the host (a test of this file alone leaves them NULL)
void *(*dm_fontll_enter)(void *engine, const char *what);
void (*dm_fontll_leave)(void *slot);
static uint32_t (*font_load)(void *, char *, const void *, unsigned, unsigned);
static pthread_once_t font_load_once = PTHREAD_ONCE_INIT;
static void font_load_init(void) {
    font_load = guest_sym("_ZN2nn6fontll18ScalableFontEngine8LoadFontEPcPKvjj");
    /* r148 (04-8): simbolo ausente era die() en la llamada guest;
     * LoadFont responde 403 (el error que el propio SDK da con la
     * cabecera BFTTF, arriba; paridad sin fuente exacta para el
     * simbolo ausente, declarado). */
    if (!font_load) LOG("[RED] ScalableFontEngine::LoadFont not found in the guest: LoadFont answers 403");
}
HLE_FORCE("_ZN2nn6fontll18ScalableFontEngine8LoadFontEPcPKvjj", "shared font BFTTF allocation base → TTF payload; parsing and errors stay in the SDK", uint32_t, h_font_LoadFont, void *self, char *name, const void *data, unsigned index, unsigned capacity) {
    pthread_once(&font_load_once, font_load_init);
    if (!font_load) return 403;   /* r148 (04-8) */
    const void *q = font_payload(data);
    void *fe = dm_fontll_enter ? dm_fontll_enter(self, "LoadFont") : NULL;   // one thread at a time in an engine (hle_fontll.c)
    uint32_t r = font_load(self, name, q, index, capacity);
    if (fe) dm_fontll_leave(fe);
    if (q != data) { static int logged; if (r && !__atomic_exchange_n(&logged, 1, __ATOMIC_RELAXED)) {
        /* r144 (04-1): name guest crudo en el log: sin NUL al borde de
         * pagina tumbaba el host y ESC/controles forjaban la linea.
         * Copia acotada por bytes y saneo; el puntero a la impl. no cambia. */
        char nm[65] = "?";
        if (name) { size_t k = 0; while (k < 64 && !plat_mem_read((uint64_t)(uintptr_t)(name + k), nm + k, 1) && nm[k]) k++; nm[k] = 0; if (!k) memcpy(nm, "?", 2);
            for (size_t i = 0; nm[i]; i++) if ((unsigned char)nm[i] < 0x20 || (unsigned char)nm[i] == 0x7f) nm[i] = '?'; }
        LOG("[RED] shared font: ScalableFontEngine::LoadFont(%s) of the host's stand-in returned %u", nm, r); } }
    return r;
}
// A game sizes an engine's work memory for Nintendo's fonts, and the stand-in can be far larger: on the Mac, Arial Unicode's 23 MB did not fit the 50 KB Mario Tennis Fever gives its
//   second engine (nn::font's texture cache keeps one per glyph thread), so FSS_load_font ran out of memory (error 201), SetFont failed with 301, every lookup of the "?" glyph missed
//   and nro0+0xaef8a8 crashed on a null pointer (nxnative b6dbb851). An engine gets at least FONT_WORK_MIN of host memory then; the game's buffer stays unused, and
//   GetPointerToWorkBuffer still gives it back, which is what the game frees. Android's stand-in (Roboto) is much smaller; whether it alone fits 50 KB was not checked
#define FONT_WORK_MIN 0x80000   // what the same game's first engine gets, in which that font loads
#define FONT_ENGINES 16
// r104: the table holds live engines only. A slot is released at Finalize
// (dm_font_work_release, called by hle_fontll.c's Finalize take-over) and
// reconciled at every Initialize, so engines created and destroyed at distinct
// addresses no longer exhaust the 16 slots for good, and a re-Initialize with a
// buffer that now suffices drops the stale mapping instead of GetPointerToWorkBuffer
// handing back the previous buffer. A finalized engine's game buffer is kept in a
// small tombstone ring: a game that asks GetPointerToWorkBuffer after Finalize to
// free its buffer still gets its own, never the host's. The host buffers stay
// cached in the slots for the next engine.
static struct { void *self, *game, *host; } font_work[FONT_ENGINES];
static struct { void *self, *game; } font_tomb[FONT_ENGINES];
static unsigned font_tomb_next;
void dm_font_work_release(void *self) {   // hle_fontll.c Finalize; font_mu taken here
    if (!self) return;
    pthread_mutex_lock(&font_mu);
    for (int i = 0; i < FONT_ENGINES; i++) if (font_work[i].self == self) {
        font_tomb[font_tomb_next++ % FONT_ENGINES] = (__typeof__(font_tomb[0])){self, font_work[i].game};
        font_work[i].self = NULL; font_work[i].game = NULL;
        break;
    }
    pthread_mutex_unlock(&font_mu);
}
static void (*g_font_init)(void *, void *, unsigned);
static void font_init_resolve(void) { g_font_init = guest_sym("_ZN2nn6fontll18ScalableFontEngine10InitializeEPvj"); }
HLE_FORCE("_ZN2nn6fontll18ScalableFontEngine10InitializeEPvj", "a work buffer the stand-in font fits in; the engine itself stays in the SDK", void, h_font_Initialize, void *self, void *buf, unsigned size) {
    /* r178 (04-4): el puntero estatico se leia/escribia sin
     * sincronizar: dos hilos en la primera llamada corrian
     * guest_sym a la vez y se pisaban. Como LoadFont, pthread_once. */
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, font_init_resolve);
    void (*init)(void *, void *, unsigned) = g_font_init;
    /* r148 (04-8): sin el simbolo era die(); la contabilidad de la
     * tabla se mantiene y el motor queda sin inicializar. */
    if (!init) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] ScalableFontEngine::Initialize not found in the guest: engine not initialised"); }
    pthread_mutex_lock(&font_mu);
    for (int i = 0; i < FONT_ENGINES; i++) if (font_tomb[i].self == self) font_tomb[i].self = NULL, font_tomb[i].game = NULL;   // alive again: no tombstone
    if (size < FONT_WORK_MIN) {
        int slot = -1, empty = -1;
        for (int i = 0; i < FONT_ENGINES; i++) {
            if (font_work[i].self == self) slot = i;
            else if (!font_work[i].self && empty < 0) empty = i;
        }
        if (slot < 0) slot = empty;
        if (slot >= 0) {
            if (!font_work[slot].host && !(font_work[slot].host = malloc(FONT_WORK_MIN))) {
                /* r146 (04-6): sin memoria era die() en Initialize
                 * guest; como con la tabla llena, este motor se
                 * queda con el buffer del juego. */
                LOG("[RED] font engine work memory: no host memory; this engine keeps the game's buffer");
                slot = -1;
            } else {
                font_work[slot].self = self; font_work[slot].game = buf;
                buf = font_work[slot].host; size = FONT_WORK_MIN;
            }
        } else LOG("[RED] more than %d live font engines with a small work buffer: this one keeps the game's", FONT_ENGINES);
    } else {
        // the game's buffer suffices now: the slot (and its stale game pointer) goes,
        // GetPointerToWorkBuffer answers from the SDK, which holds the new buffer
        for (int i = 0; i < FONT_ENGINES; i++) if (font_work[i].self == self) font_work[i].self = NULL, font_work[i].game = NULL;
    }
    pthread_mutex_unlock(&font_mu);
    void *fe = dm_fontll_enter ? dm_fontll_enter(self, "Initialize") : NULL;   // one thread at a time in an engine (hle_fontll.c)
    if (init) init(self, buf, size);   /* r148 (04-8) */
    if (fe) dm_fontll_leave(fe);
}
static void *(*g_font_get)(void *);
static void font_get_resolve(void) { g_font_get = guest_sym("_ZN2nn6fontll18ScalableFontEngine22GetPointerToWorkBufferEv"); }
HLE_FORCE("_ZN2nn6fontll18ScalableFontEngine22GetPointerToWorkBufferEv", "the game's own buffer, also when the engine runs on host memory", void *, h_font_WorkBuffer, void *self) {
    static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, font_get_resolve);   /* r178 (04-4): idem */
    void *(*get)(void *) = g_font_get;
    /* r148 (04-8): sin el simbolo era die(); se responde el buffer
     * del juego si consta en la tabla/tumba, si no NULL. */
    if (!get) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] ScalableFontEngine::GetPointerToWorkBuffer not found in the guest"); }
    void *game = NULL;
    pthread_mutex_lock(&font_mu);
    for (int i = 0; i < FONT_ENGINES && !game; i++) if (font_work[i].self == self) game = font_work[i].game;
    for (int i = 0; i < FONT_ENGINES && !game; i++) if (font_tomb[i].self == self) game = font_tomb[i].game;   // after Finalize (r104)
    pthread_mutex_unlock(&font_mu);
    if (game) return game;
    if (!get) return NULL;   /* r148 (04-8) */
    void *sdk = get(self);
    /* r256 (04-2): la tumba es un anillo de 16: un motor
     * finalizado con buffer host cuya tumba ya salio del anillo
     * (17+ finalizaciones antes de preguntar) caia aqui, y el
     * SDK devuelve el buffer HOST que el motor uso. El juego lo
     * libera creyendo que es suyo y el slot lo sigue cacheando
     * para el siguiente motor: uso tras liberar. Una asignacion
     * host retenida no puede ser a la vez el buffer vivo del
     * juego, asi que si coincide con un host cacheado no se
     * entrega: NULL (el buffer del juego se pierde, que es lo
     * menor) y RED una vez. */
    if (sdk) {
        pthread_mutex_lock(&font_mu);
        for (int i = 0; i < FONT_ENGINES; i++) if (font_work[i].host == sdk) {
            pthread_mutex_unlock(&font_mu);
            static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
                LOG("[RED] font engine work buffer: tombstone evicted, the SDK would hand back host memory; NULL instead");
            return NULL;
        }
        pthread_mutex_unlock(&font_mu);
    }
    return sdk;
}
// The address points straight at the TTF (past the 8-byte header) and the size excludes the header, except for a game on SDK 11 or later whose main imports ScalableFontEngineHelper::Decode
//   (dm_sdk_major, dm_game_imports). Super Mario 3D World + Bowser's Fury (SDK 10) records shared fonts as type 0 (main+0x975658), calls no Decode and hands the address
//   as is to ScalableFontEngine::LoadFont; with the header LoadFont fails with error 403 and SetFont with 301, every lookup of the "?" glyph then misses, and main+0x6c73c0 crashes on a null pointer.
//   Odyssey (7), Link's Awakening (8), Age of Calamity (9) and Three Houses (6) take it the same way. Unity's player hands the address and size of every type straight to FreeType's FT_New_Memory_Face
//   (Patrick's Parabox, SDK 13, Unity 2020.3: main+0x2390b0 maps its OS font names Switch_Font_STD … Switch_Font_NIN_Extended to types 0-5, then main+0x23b2e0), as libnx homebrew does with the same pl offsets;
//   with the header every face failed, so text the game's own font lacks (the Japanese, Korean and Chinese names in its language menu) drew nothing. Its main imports no Decode, as none of the Unity games'
//   does (Engage, Ace Attorney Investigations Collection, Brain Memory Training Academy); Wonder, Breath of the Wild, Tears of the Kingdom and Pokémon Legends: Z-A import it and pass the header to it
static size_t font_skip(void) {
    /* r152 (04-2): cache plana entre hilos; el log podia salir dos
     * veces y la lectura/escritura era carrera de datos. */
    static _Atomic int skip = -1;
    int cur = atomic_load_explicit(&skip, memory_order_acquire);
    if (cur < 0) {
        int m = dm_sdk_major(), dec = dm_game_imports("_ZN2nn6fontll24ScalableFontEngineHelper6Decode");
        int nv = DM_SDK_OLD(m) || !dec ? 8 : 0, expect = -1;
        if (atomic_compare_exchange_strong_explicit(&skip, &expect, nv, memory_order_acq_rel, memory_order_acquire)) {
            cur = nv;
            LOG("shared font: %s (SDK %d, main %s ScalableFontEngineHelper::Decode)", cur ? "the TTF itself" : "BFTTF header + TTF", m, dec ? "imports" : "does not import");
        } else cur = expect;
    }
    return (size_t)cur;
}
HLE_FORCE("_ZN2nn2pl22GetSharedFontLoadStateENS0_14SharedFontTypeE", "shared font load state: loaded (1)", int, h_pl_LoadState, int type) { return font_get(type).p ? 1 : 0; }
HLE_FORCE("_ZN2nn2pl20GetSharedFontAddressENS0_14SharedFontTypeE", "shared font address → BFTTF header (the TTF itself for most games: font_skip)", const void *, h_pl_Addr, int type) { const uint8_t *p = font_get(type).p; return p ? p + font_skip() : NULL; }
// SDK 22's request to load the Switch 1 fonts into a buffer of the game's goes through the pl service, which the host does not serve, and any failure aborts (PR 1434): the stand-in fonts come from host memory, so the buffer is left as it is
HLE_FORCE("_ZN2nn2pl17RequestLoadNxFontEPvm", "load the shared fonts into the game's buffer; the stand-in fonts need none of it", void, h_pl_ReqNxFont, void *buf, size_t size) { (void)buf; SDK_LOG("[RED] pl::RequestLoadNxFont %zu bytes: the stand-in fonts are not loaded into the guest buffer on the host", size); } /* r187 (04-10) */
HLE_FORCE("_ZN2nn2pl17GetSharedFontSizeENS0_14SharedFontTypeE", "shared font size → 8-byte header + stand-in font file size (without the header for most games: font_skip)", size_t, h_pl_Size, int type) { font_t f = font_get(type); return f.p ? f.n - font_skip() : 0; }
// Every shared font at once (Rhythm Heaven Groove, SDK 21): the SDK asks the pl service for GetSharedFontInOrderOfPriority and, when the fonts are loaded, fills min(count, max) SharedFontData {u32 type; const void *address; size_t size}
//   (0x18 bytes) with the shared memory base + each font's offset (sdk+0x40f270), then returns whether they are loaded; the game retries every 10 ms until they are (main+0x501f04). The service's offsets point past each font's 8-byte
//   BFTTF header, and the game hands each address straight to ScalableFontEngine::LoadFont (main+0x501ff0), so this always gives the TTF itself, whatever font_skip says. Unhooked, the SDK opens the pl service and aborts
//   in nn::sm::Initialize. All six types in their numeric order, whatever the language, as the pl service reimplementations do; types 0-4 are one font unless a CJK font was found (font_resolve)
typedef struct { uint32_t type, pad; const void *address; size_t size; } pl_font_data_t;
HLE_FORCE("_ZN2nn2pl13GetSharedFontEPiPNS0_14SharedFontDataEiNS_8settings12LanguageCodeE", "every shared font: the stand-in TTFs (past the BFTTF header), types 0-5 in order",           unsigned, h_pl_GetSharedFont, int *count, pl_font_data_t *out, int max, uint64_t lang) {
    /* r124 (04-3): out[n] y *count se escribian en sitio (nulo o al
     * borde de pagina tumbaba el host). Acotado; el conteo es lo
     * escrito cuando hay sitio, y sin count no hay exito. */
    (void)lang; int n = 0, written = 0;
    if (!count || max < 0 || (max > 0 && !out)) return 0;
    for (int t = 0; t < 6; t++) {
        font_t f = font_get(t); if (!f.p) continue;
        if (n < max) {
            pl_font_data_t v = { (uint32_t)t, 0, f.p + 8, f.n - 8 };
            if ((uint64_t)(uintptr_t)out > UINT64_MAX - (uint64_t)n * sizeof v - sizeof v) break;   /* r178 (04-1): out+n envolvia */
            if (!sdk_put(out + n, &v, sizeof v)) break;
            written++;
        }
        n++;
    }
    if (!sdk_put(count, &n, sizeof n)) return 0;
    return written > 0 || (max == 0 && n > 0);
}
// One built-in font (SDK 21's pl, Switch 2 and Switch 1 overloads; Splatoon Raiders, sdk+0x59a2b0 and sdk+0x59a670): fills {u8, u8, pad, const void *address, u64 size} from the service's reply and returns whether
//   it is loaded. Unhooked, the SDK connects to pl:u and aborts. The two bytes are the low bits of the reply's first word, which the game does not read (main+0x36c8518). Types 0-5 are the shared font types, by the
//   file names main maps to them (main+0x36c8020: nintendo_udsg-r_std, _org_zh-cn, _ext_zh-cn, udjxh-db_zh-tw, udsg-r_ko, nintendo_ext). The address is the plain TTF, past the 8-byte BFTTF header, as
//   GetSharedFont's above: the service's offsets point past the header, whatever the older GetSharedFontAddress / Decode convention of the game's main is (the Switch 2 Edition of Super Mario Bros. Wonder,
//   whose main imports Decode, got the header with font_skip's answer; PR #1639 upstream)
typedef struct { uint8_t type, flag, pad[6]; const void *address; uint64_t size; } pl_builtin_font_t;
static unsigned pl_builtin_font(pl_builtin_font_t *out, int type) {
    font_t f = font_get(type); if (!f.p || !out) return 0;   /* r124 (04-3): *out en sitio */
    pl_builtin_font_t v = { .type = (uint8_t)type, .address = f.p + 8, .size = f.n - 8 };
    return sdk_put(out, &v, sizeof v) ? 1 : 0;
}
HLE_FORCE("_ZN2nn2pl18GetBuiltInFontDataEPNS0_17BuiltInFontDataNxENS0_17BuiltInFontTypeNxEb", "one built-in font (Switch 1 type): the stand-in TTFs", unsigned, h_pl_BuiltInNx, pl_builtin_font_t *out, int type, unsigned b) { (void)b; return pl_builtin_font(out, type); }
HLE_FORCE("_ZN2nn2pl18GetBuiltInFontDataEPNS0_20BuiltInFontDataOunceENS0_20BuiltInFontTypeOunceEb", "one built-in font (Switch 2 type): the stand-in TTFs", unsigned, h_pl_BuiltInOunce, pl_builtin_font_t *out, int type, unsigned b) { (void)b; return pl_builtin_font(out, type); }
// Several built-in fonts at once (Kirby and the Forgotten Land - Nintendo Switch 2 Edition, SDK 19.3.7: sdk+0x4fc780, from main+0x65b534): types is an array of n type bytes (the game asks for 0-5);
//   the SDK takes at most 6, asks the pl service for them, fills one entry per font it returns with the same fill as GetBuiltInFontData's (sdk+0x4fc650) and returns whether they are loaded. The game
//   retries every 100 ms until they are. Unhooked, the SDK connects to pl:u and aborts (result 0xe15, sdk+0x4fd4a4). The fonts come in the order asked
HLE_FORCE("_ZN2nn2pl21GetBuiltInFontDataSetEPiPNS0_20BuiltInFontDataOunceEPKNS0_20BuiltInFontTypeOunceEiNS_8settings12LanguageCodeEb", "several built-in fonts (Switch 2 types): the stand-in TTFs, in the order asked",
                    unsigned, h_pl_BuiltInSetOunce, int *count, pl_builtin_font_t *out, const uint8_t *types, int n, uint64_t lang, unsigned b) {
    /* r124 (04-3): types[i], out[k] y *count en sitio. Tipos copiados
     * acotados primero; sin count/out/types no hay exito. */
    (void)lang; (void)b; int k = 0;
    if (!count || n < 0 || (n > 0 && (!out || !types))) return 0;
    uint8_t want[6]; int m = n > 6 ? 6 : n;
    if (m && !sdk_get(want, types, (size_t)m)) return 0;
    for (int i = 0; i < m; i++) { if ((uint64_t)(uintptr_t)out > UINT64_MAX - (uint64_t)k * sizeof *out - sizeof *out) break; k += (int)pl_builtin_font(out + k, want[i]); }   /* r178 (04-1): out+k envolvia */
    if (!sdk_put(count, &k, sizeof k)) return 0;
    return k > 0;
}
// Whether running on a Switch 2 (codename Ounce) (returns bool): what the loaded sdk module was built for (dm_sdk_ounce, its spec string). A Switch 1 program hears no, as before: Mario 1.2.1
// (program 0, SDK 16) uses it to decide whether to count add-on content (the upgrade pack) and suggest the Switch 2 Edition; a Switch 2 program (the Edition's program 1, SDK 21) hears yes (PR #1639 upstream)
HLE_FORCE("_ZN2nn2pl16IsRunningOnOunceEv", "running on Switch 2: as the loaded SDK was built", unsigned, h_pl_IsOunce, void) { return (unsigned)dm_sdk_ounce(); }
// The Legend of Zelda: Breath of the Wild (SDK 20): asks for the shared fonts to be loaded before querying their state; the host's stand-in fonts are there on demand. VR mode (the Labo VR goggles): the host never enters VR; the query is always false,
// and BeginVrMode returns what the SDK's own returns when pctl::CheckStereoVisionPermission refuses (hle_misc.c), 0xd08e (BotW's sdk+0x412970; Super Smash Bros. Ultimate tests it with cbz); EndVrMode is a no-op
HLE_FORCE("_ZN2nn2pl21RequestSharedFontLoadENS0_14SharedFontTypeE", "request shared font load; the stand-in font is always available, no-op", void, h_pl_ReqLoad, int type) { SDK_LOG("[RED] pl::RequestSharedFontLoad type %d: the stand-in font is already available on the host, nothing loaded", type); } /* r187 (04-10) */
HLE_FORCE("_ZN2nn2pl8IsVrModeEv", "VR mode: no", unsigned, h_pl_IsVr, void) { SDK_LOG("[RED] pl::IsVrMode: the host never enters VR, answering no anyway"); return 0; } /* r187 (04-10) */
HLE_FORCE("_ZN2nn2pl11BeginVrModeEv", "enter VR mode (through am); the host does not: stereo vision not permitted", Result, h_pl_BeginVr, void) { SDK_LOG("pl::BeginVrMode (the host does not enter VR)"); return 0xd08e; }   /* r161 (04-10) */
HLE_FORCE("_ZN2nn2pl9EndVrModeEv", "leave VR mode (through am)", void, h_pl_EndVr, void) { SDK_LOG("[RED] pl::EndVrMode: VR was never entered on the host"); } /* r187 (04-10) */

// ---------- ec: shop applet (the upgrade-to-Switch-2-Edition page) ----------
// The shop is out of scope: no-op. The game does not look at the return value (both overloads are handled as returning nothing)
HLE_FORCE_BIG("_ZN2nn2ec40ShowShopApplicationInformationForUpgradeENS0_14UpgradeEditionE", "shop upgrade page, out of scope; no-op", void, h_ec_ShowUpg, int ed) { DM_APPLET("shop"); SDK_LOG("ec::ShowShopApplicationInformationForUpgrade(%d) (cut)", ed); }   /* r161 (04-10) */   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec40ShowShopApplicationInformationForUpgradeENS0_14UpgradeEditionERKNS_7account10UserHandleE", "shop upgrade page (given user), out of scope; no-op", void, h_ec_ShowUpgU, int ed, const void *user) { DM_APPLET("shop"); (void)user; SDK_LOG("ec::ShowShopApplicationInformationForUpgrade(%d, user) (cut)", ed); }   /* r161 (04-10) */   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)

// ---------- nfc: the NFC library beside nfp ----------
// A game can call nn::nfc itself next to nn::nfp (Hyrule Warriors: Definitive Edition, on entering amiibo); left in the SDK, nfc::Initialize connects to nfc:user, which the host lacks → abort.
// The host answers as a console whose NFC is switched off: the game shows its own "NFC is disabled" message. Open: nfp below answers as a console with NFC on and no amiibo,
// so a game that asks both gets two different consoles; answering IsNfcEnabled true would match nfp, but the game's amiibo path after it is untested (peanuts-docs/reference/services.md).
static _Atomic int g_nfc_state;   // 0 uninitialized, 1 initialized
HLE_FORCE("_ZN2nn3nfc10InitializeEv", "NFC library init; the host has no physical NFC reader", void, h_nfc_Init, void) {
    atomic_store(&g_nfc_state, 1); SDK_LOG("nfc::Initialize: NFC is disabled (the host has no NFC reader)");   /* r161 (04-10) */
}
HLE_FORCE("_ZN2nn3nfc8FinalizeEv", "NFC library finalize; no service session to close", void, h_nfc_Fini, void) { if (!atomic_load(&g_nfc_state)) SDK_LOG("[RED] nfc::Finalize: NFC was not initialized on the host"); atomic_store(&g_nfc_state, 0); } /* r187 (04-10) */
HLE_FORCE("_ZN2nn3nfc8GetStateEv", "NFC library state: uninitialized (0) / initialized (1)", int, h_nfc_State, void) { return atomic_load(&g_nfc_state); }
HLE_FORCE("_ZN2nn3nfc12IsNfcEnabledEv", "NFC switched on or off (returns bool): off, see the open note above", unsigned, h_nfc_Enabled, void) { SDK_LOG("[RED] nfc::IsNfcEnabled: no NFC reader on the host, answering off anyway"); return 0; } /* r187 (04-10) */

// ---------- nfp: amiibo ----------
// From Mario 1.2.1 the game initializes nfp at boot (v0 did not use it). The real SDK would connect to the sm: service, which the host lacks → abort, so the whole family is taken over.
// The host has no NFC reader: it reports one NFC device on the currently connected controller (same as hle_hid.c) whose detection never finds a tag -- the same as real hardware with no amiibo at hand:
// the game's "touch an amiibo" screen appears as usual and cancelling leaves it. Operations that need a tag (mount, application area read / write, amiibo settings applets) all return "tag not found".
// The game attaches no activate / deactivate events; it polls GetDeviceState to see whether a tag is there.
#define NFP_RES_TAG_NOT_FOUND (115u | 97u << 9)   // module 115 (nfp), description 97
enum { NFP_STATE_INIT = 0, NFP_STATE_SEARCH = 1 };   // 0 initialized, 1 searching for a tag (2 = tag found, never on the host)
typedef struct { uint32_t id; uint8_t reserved[4]; } NfpDeviceHandle;
#define NFP_DEVICE_ID 0x4e465030u   // 'NFP0'
static _Atomic int g_nfp_state;
// The library state GetState reports: 0 (None) before Initialize and after Finalize, 1 in between, as the SDK's own (no client interface → 0). A fixed 1 made Monster Hunter Rise,
// which never initializes nfp, take down its amiibo events on leaving the merchant: DestroySystemEvent of events it never made aborted (sdk+0x346ed8, GitHub issue #2604)
static _Atomic int g_nfp_lib;
uint32_t hle_hid_connected_npad(void);
static Result nfp_no_tag(const char *what) {
    static _Atomic int logged; if (!atomic_exchange(&logged, 1)) LOG("nfp: %s and other operations that need an amiibo tag → no tag found (the host has no NFC)", what);
    return NFP_RES_TAG_NOT_FOUND;
}
HLE_FORCE("_ZN2nn3nfp10InitializeEv", "amiibo library init; the host has one NFC device that never finds a tag", void, h_nfp_Init, void) { atomic_store(&g_nfp_state, NFP_STATE_INIT); atomic_store(&g_nfp_lib, 1); SDK_LOG("nfp::Initialize: the host has one NFC device and finds no amiibo tag"); }   /* r161 (04-10) */   /* r108: sin heredar SEARCH de una sesión anterior */
HLE_FORCE("_ZN2nn3nfp29AttachAvailabilityChangeEventEPNS_2os15SystemEventTypeE", "NFC availability change event; bound to a kernel event, never signalled", void, h_nfp_AttachAvail, void *ev) { if (ev && !atomic_load(&g_nfp_lib)) SDK_LOG("[RED] nfp::AttachAvailabilityChangeEvent without nfp::Initialize (or after Finalize): bound anyway"); if (ev) hle_bind_system_event(ev, 0); }   /* r178 (04-5): vincular un evento nulo; r218 (04-4): Start/Stop/AttachActivate exigen libreria inicializada y esta via vinculaba tras Finalize en silencio; no consta si el SDK permite adjuntar antes de Initialize, solo se dice */
/* r117 (04-7): el handle no se miraba y Start/Stop tras Finalize (o
 * sin Initialize) resucitaban SEARCH con la libreria cerrada. */
static int nfp_handle_ok(const NfpDeviceHandle *h) { NfpDeviceHandle v; return sdk_get(&v, h, sizeof v) && v.id == NFP_DEVICE_ID; }
HLE_FORCE("_ZN2nn3nfp11ListDevicesEPNS0_12DeviceHandleEPii", "NFC device list: one device", Result, h_nfp_List, NfpDeviceHandle *out, int *n, int max) {
    if (!n) return RES_FAIL;   /* r108: salidas nulas sin guarda */
    int k = 0;
    if (max >= 1) { if (!out) return RES_FAIL; NfpDeviceHandle v = {NFP_DEVICE_ID, {0}}; if (!sdk_put(out, &v, sizeof v)) return RES_FAIL; k = 1; }   /* r117 (04-3) */
    return sdk_put(n, &k, sizeof k) ? RES_OK : RES_FAIL;
}
HLE_FORCE("_ZN2nn3nfp9GetNpadIdEPjRKNS0_12DeviceHandleE", "controller the NFC device is on: the one connected now", Result, h_nfp_NpadId, uint32_t *out, const NfpDeviceHandle *h) { if (!out || !nfp_handle_ok(h)) return RES_FAIL; uint32_t v = hle_hid_connected_npad(); return sdk_put(out, &v, sizeof v) ? RES_OK : RES_FAIL; }   /* r108; r117 (04-3/04-7) */
HLE_FORCE("_ZN2nn3nfp14StartDetectionERKNS0_12DeviceHandleE", "start tag detection (never finds one)", Result, h_nfp_Start, const NfpDeviceHandle *h) { if (!atomic_load(&g_nfp_lib) || !nfp_handle_ok(h)) return RES_FAIL; atomic_store(&g_nfp_state, NFP_STATE_SEARCH); return RES_OK; }   /* r117 (04-7) */
HLE_FORCE("_ZN2nn3nfp13StopDetectionERKNS0_12DeviceHandleE", "stop tag detection", Result, h_nfp_Stop, const NfpDeviceHandle *h) { if (!atomic_load(&g_nfp_lib) || !nfp_handle_ok(h)) return RES_FAIL; atomic_store(&g_nfp_state, NFP_STATE_INIT); return RES_OK; }
HLE_FORCE("_ZN2nn3nfp14GetDeviceStateERKNS0_12DeviceHandleE", "device state: initialized / searching for a tag", int, h_nfp_State, const NfpDeviceHandle *h) { return nfp_handle_ok(h) ? atomic_load(&g_nfp_state) : NFP_STATE_INIT; }
HLE_FORCE("_ZN2nn3nfp10GetTagInfoEPNS0_7TagInfoERKNS0_12DeviceHandleE", "tag info: no tag", Result, h_nfp_TagInfo, void *out, const NfpDeviceHandle *h) { (void)out; (void)h; return nfp_no_tag("GetTagInfo"); }
HLE_FORCE("_ZN2nn3nfp12GetModelInfoEPNS0_9ModelInfoERKNS0_12DeviceHandleE", "model info: no tag", Result, h_nfp_ModelInfo, void *out, const NfpDeviceHandle *h) { (void)out; (void)h; return nfp_no_tag("GetModelInfo"); }
HLE_FORCE("_ZN2nn3nfp5MountERKNS0_12DeviceHandleENS0_9ModelTypeENS0_11MountTargetE", "mount tag: no tag", Result, h_nfp_Mount, const NfpDeviceHandle *h, int model, int target) { (void)h; (void)model; (void)target; return nfp_no_tag("Mount"); }
// Another group The Legend of Zelda: Breath of the Wild (SDK 20) uses: tag activate / deactivate events (bound to a kernel event that never fires; without the take-over the SDK's code reads a null pointer at sdk+0x3f2a78), the two-argument Mount,
//   Unmount, reading common / register info (all answered as no tag), the library state (1 = initialized after its Initialize) and Finalize
HLE_FORCE("_ZN2nn3nfp19AttachActivateEventEPNS_2os15SystemEventTypeERKNS0_12DeviceHandleE", "tag placed event; bound to a kernel event, never signalled", Result, h_nfp_AttachAct, void *ev, const NfpDeviceHandle *h) {
    /* r178 (04-5): exito sin evento, sin handle valido y sin
     * libreria inicializada; Start/StopDetection si lo exigen. */
    if (!ev || !atomic_load(&g_nfp_lib) || !nfp_handle_ok(h)) return RES_FAIL;
    return hle_bind_system_event(ev, 0) ? RES_OK : RES_FAIL; }   /* r244 (04-1): exito sin vinculo */
HLE_FORCE("_ZN2nn3nfp21AttachDeactivateEventEPNS_2os15SystemEventTypeERKNS0_12DeviceHandleE", "tag removed event; bound to a kernel event, never signalled", Result, h_nfp_AttachDeact, void *ev, const NfpDeviceHandle *h) {
    if (!ev || !atomic_load(&g_nfp_lib) || !nfp_handle_ok(h)) return RES_FAIL;   /* r178 (04-5): idem */
    return hle_bind_system_event(ev, 0) ? RES_OK : RES_FAIL; }   /* r244 (04-1): idem */
HLE_FORCE("_ZN2nn3nfp5MountERKNS0_12DeviceHandleENS0_9ModelTypeE", "mount tag (two arguments): no tag", Result, h_nfp_Mount2, const NfpDeviceHandle *h, int model) { (void)h; (void)model; return nfp_no_tag("Mount"); }
HLE_FORCE("_ZN2nn3nfp7UnmountERKNS0_12DeviceHandleE", "unmount tag: no tag", Result, h_nfp_Unmount, const NfpDeviceHandle *h) { (void)h; return nfp_no_tag("Unmount"); }
HLE_FORCE("_ZN2nn3nfp13GetCommonInfoEPNS0_10CommonInfoERKNS0_12DeviceHandleE", "common info: no tag", Result, h_nfp_CommonInfo, void *out, const NfpDeviceHandle *h) { (void)out; (void)h; return nfp_no_tag("GetCommonInfo"); }
HLE_FORCE("_ZN2nn3nfp15GetRegisterInfoEPNS0_12RegisterInfoERKNS0_12DeviceHandleE", "register info: no tag", Result, h_nfp_RegInfo, void *out, const NfpDeviceHandle *h) { (void)out; (void)h; return nfp_no_tag("GetRegisterInfo"); }
HLE_FORCE("_ZN2nn3nfp8GetStateEv", "amiibo library state: none (0) / initialized (1), as Initialize and Finalize left it", int, h_nfp_LibState, void) { return atomic_load(&g_nfp_lib); }
HLE_FORCE("_ZN2nn3nfp8FinalizeEv", "amiibo library finalize; the host has no session", void, h_nfp_Fini, void) { atomic_store(&g_nfp_lib, 0); atomic_store(&g_nfp_state, NFP_STATE_INIT); }   /* r108: finalizar buscando dejaba SEARCH heredado */
HLE_FORCE("_ZN2nn3nfp5FlushERKNS0_12DeviceHandleE", "flush tag: no tag", Result, h_nfp_Flush, const NfpDeviceHandle *h) { (void)h; return nfp_no_tag("Flush"); }
HLE_FORCE("_ZN2nn3nfp19OpenApplicationAreaERKNS0_12DeviceHandleEj", "open application area: no tag", Result, h_nfp_OpenArea, const NfpDeviceHandle *h, uint32_t id) { (void)h; (void)id; return nfp_no_tag("OpenApplicationArea"); }
HLE_FORCE("_ZN2nn3nfp18GetApplicationAreaEPvPmRKNS0_12DeviceHandleEm", "read application area: no tag", Result, h_nfp_GetArea, void *buf, uint64_t *n, const NfpDeviceHandle *h, uint64_t sz) { (void)buf; (void)h; (void)sz; if (n) { uint64_t z = 0; if (!sdk_put(n, &z, sizeof z)) SDK_LOG("[RED] nfp::GetApplicationArea: the size out is not writable"); } return nfp_no_tag("GetApplicationArea");   /* r161 (04-3) */ }
HLE_FORCE("_ZN2nn3nfp18SetApplicationAreaERKNS0_12DeviceHandleEPKvm", "write application area: no tag", Result, h_nfp_SetArea, const NfpDeviceHandle *h, const void *buf, uint64_t sz) { (void)h; (void)buf; (void)sz; return nfp_no_tag("SetApplicationArea"); }
HLE_FORCE("_ZN2nn3nfp21CreateApplicationAreaERKNS0_12DeviceHandleERKNS0_25ApplicationAreaCreateInfoE", "create application area: no tag", Result, h_nfp_CreateArea, const NfpDeviceHandle *h, const void *info) { (void)h; (void)info; return nfp_no_tag("CreateApplicationArea"); }
HLE_FORCE("_ZN2nn3nfp23RecreateApplicationAreaERKNS0_12DeviceHandleERKNS0_25ApplicationAreaCreateInfoE", "recreate application area: no tag", Result, h_nfp_RecreateArea, const NfpDeviceHandle *h, const void *info) { (void)h; (void)info; return nfp_no_tag("RecreateApplicationArea"); }
HLE_FORCE("_ZN2nn3nfp13StartRestorerEPNS0_12DeviceHandleERKNS0_24AmiiboSettingsStartParamERKNS0_7TagInfoE", "amiibo restorer applet: no tag", Result, h_nfp_Restorer, NfpDeviceHandle *h, const void *p, const void *tag) { (void)h; (void)p; (void)tag; return nfp_no_tag("StartRestorer"); }
HLE_FORCE("_ZN2nn3nfp19StartGameDataEraserEPNS0_12DeviceHandleERKNS0_24AmiiboSettingsStartParamERKNS0_7TagInfoE", "amiibo game data eraser applet: no tag", Result, h_nfp_Eraser, NfpDeviceHandle *h, const void *p, const void *tag) { (void)h; (void)p; (void)tag; return nfp_no_tag("StartGameDataEraser"); }
HLE_FORCE("_ZN2nn3nfp29StartNicknameAndOwnerSettingsEPNS0_12DeviceHandleEPbPNS0_12RegisterInfoERKNS0_24AmiiboSettingsStartParamERKNS0_7TagInfoE", "amiibo nickname and owner settings applet: no tag", Result, h_nfp_Nick, NfpDeviceHandle *h, uint8_t *changed, void *reg, const void *p, const void *tag) { (void)h; (void)reg; (void)p; (void)tag; if (changed) { uint8_t z = 0; if (!sdk_put(changed, &z, 1)) SDK_LOG("[RED] nfp::StartNicknameAndOwnerSettings: the changed out is not writable"); } return nfp_no_tag("StartNicknameAndOwnerSettings"); }   /* r161 (04-3) */
HLE_FORCE("_ZN2nn3nfp29StartNicknameAndOwnerSettingsEPNS0_12DeviceHandleEPbPNS0_12RegisterInfoERKNS0_24AmiiboSettingsStartParamERKNS0_7TagInfoERKS4_", "amiibo nickname and owner settings applet (with the old register info): no tag", Result, h_nfp_Nick2, NfpDeviceHandle *h, uint8_t *changed, void *reg, const void *p, const void *tag, const void *old) { (void)h; (void)reg; (void)p; (void)tag; (void)old; if (changed) { uint8_t z = 0; if (!sdk_put(changed, &z, 1)) SDK_LOG("[RED] nfp::StartNicknameAndOwnerSettings: the changed out is not writable"); } return nfp_no_tag("StartNicknameAndOwnerSettings"); }   /* r161 (04-3) */

// ---------- vi: vsync event ----------
// The game passes a SystemEventType; after binding, a host thread fires it at 60 Hz (DM_VSYNC_HZ can change it). While the display link presents, the event follows its ticks, as a
// Switch's follows its display: Super Mario Galaxy 2 runs the Wii's VI retrace (and with it each emulated frame) on this event, and on a clock of the host's own the frames drifted
// against the screen's vsyncs, two in some display-link ticks and none in others (iPhone: about one tick in seven, a stutter the frame-rate counter showed as 50 to 60).
// One thread per binding lifetime: repeated requests must not double its rate.
// A destroyed binding retires its worker even if another service reuses the same
// guest storage and handle number before the next tick (MacNativeGames dab728a).
void dm_host_helper_qos(plat_qos_t q);   // hle_thread.c
typedef struct vsync_event { void *ev; uint64_t binding; struct vsync_event *next; } vsync_event_t;
static pthread_mutex_t g_vs_mu = PTHREAD_MUTEX_INITIALIZER;
static vsync_event_t *g_vs_events;
static int vsync_tick(vsync_event_t *v) {   // 0: the event is gone and this thread has left the table
    if (hle_signal_system_event_binding(v->binding)) return 1;
    pthread_mutex_lock(&g_vs_mu);
    vsync_event_t **p = &g_vs_events; while (*p && *p != v) p = &(*p)->next;
    if (*p) *p = v->next;
    pthread_mutex_unlock(&g_vs_mu);
    LOG("vi: vsync event %p destroyed by the game, its thread ends", v->ev);
    return 0;
}
/* r144 (04-3): DM_VSYNC_HZ con espacios/CRLF de env.txt caia a 60 en
 * silencio en cada hilo; recorte y aviso una sola vez. */
static double vsync_hz(int *set) {
    const char *e = getenv("DM_VSYNC_HZ");
    if (set) *set = 0;
    if (!e) return 60.0;
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;
    if (!*e) return 60.0;
    if (set) *set = 1;
    /* r301 (02-1): sin coma decimal (r21): «59,94» caia a 60 en
     * rojo, cuando el resto de lectores float la aceptan si no
     * hay punto. Copia acotada y una pasada, como DM_MIC_GAIN. */
    char buf[257];
    int bn = 0; while (bn <= 256 && e[bn]) bn++;
    if (bn > 256) { e = "largo"; bn = 5; }
    { int cm = -1, punto = 0;
      for (int i = 0; i < bn; i++) { buf[i] = e[i]; if (buf[i] == '.') punto = 1; else if (buf[i] == ',' && cm < 0) cm = i; }
      buf[bn] = 0;
      if (!punto && cm >= 0) buf[cm] = '.'; }
    e = buf;
    /* r270 (04-3): gemelo de r267 (04-5): «0x3c» era 60 Hz en hex. */
    const char *hx = e; if (*hx == '-' || *hx == '+') hx++;
    char *fin = NULL; double v = hx[0] == '0' && (hx[1] == 'x' || hx[1] == 'X') ? 0 : strtod(e, &fin);
    if (hx[0] == '0' && (hx[1] == 'x' || hx[1] == 'X')) fin = (char *)e;
    while (fin && (*fin == ' ' || *fin == '\t' || *fin == '\r' || *fin == '\n')) fin++;
    if (fin && fin != e && !*fin && v >= 15 && v <= 240) return v;
    static _Atomic int said;
    if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
        LOG("[RED] vi: DM_VSYNC_HZ: want 15..240; the vsync event fires at 60 Hz");
    return 60.0;
}
static void *vsync_thread(void *arg) {
    vsync_event_t *v = arg;
    dm_host_helper_qos(PLAT_QOS_USER_INTERACTIVE);   // the game paces frames on this event
    int hz_set = 0; double hz = vsync_hz(&hz_set);   /* r144 (04-3) */
    uint64_t period = (uint64_t)(1e9 / hz), next = now_ns() + period;
    for (;;) {
        uint64_t t = now_ns(); if (next > t) { struct timespec ts = {(time_t)((next - t) / 1000000000ull), (long)((next - t) % 1000000000ull)}; while (nanosleep(&ts, &ts) && errno == EINTR) {} }   /* r201 (04-6): una senal adelantaba el tick de vsync */
        if (!vsync_tick(v)) break;
        // DM_VK_PACE_PANEL: without DM_VSYNC_HZ the event ticks in the panel's measured refreshes like the acquire pacer (vka_present.c), so a game that
        // waits for both does not see them drift against each other (0.28 % apart on a 59.83 Hz panel: one tick every six seconds)
        { uint64_t vka_panel_tick(uint64_t) __attribute__((weak)); if (!hz_set && &vka_panel_tick) period = vka_panel_tick((uint64_t)(1e9 / hz)); }   /* r138 (04-8); r144 (04-3) */
        next += period; if (now_ns() > next + 4 * period) next = now_ns() + period;   // do not try to catch up when far behind
    }
    free(v); return NULL;
}
// Image memory needed for an indirect layer (an applet's picture handed to the game to draw, such as the inline keyboard): on hardware it asks the vi service. Computed as linear RGBA8, 4 KB aligned (Super Mario 3D World + Bowser's Fury's inline keyboard asks for 1280x720)
HLE_FORCE("_ZN2nn2vi33GetIndirectImageMemoryRequirementEPmS1_ii", "indirect layer image memory: RGBA8 linear, 4 KB aligned", Result, h_vi_IndirectReq, size_t *size, size_t *align, int w, int h) {
    if (!size || !align || w <= 0 || h <= 0) return RES_FAIL;   /* r108: salidas nulas; r117 (04-3): dimensiones invalidas daban RES_OK con tamano 0 */
    /* r108: w=h=2^31-1 envolvía el producto a un tamaño pequeño que el
     * juego reservaba para una imagen enorme. Saturado: imposible. */
    size_t bytes;
    if (__builtin_mul_overflow((size_t)(w > 0 ? w : 0), (size_t)(h > 0 ? h : 0), &bytes) ||
        __builtin_mul_overflow(bytes, (size_t)4, &bytes) ||
        __builtin_add_overflow(bytes, (size_t)0xfff, &bytes))
        bytes = SIZE_MAX;
    size_t sz = bytes & ~(size_t)0xfff, al = 0x1000;
    return (sdk_put(size, &sz, sizeof sz) & sdk_put(align, &al, sizeof al)) ? RES_OK : RES_FAIL;   /* r165 (04-10): && cortocircuitaba align si size no aterrizaba */   /* r117 (04-3) */
}
HLE_FORCE("_ZN2nn2vi20GetDisplayVsyncEventEPNS_2os15SystemEventTypeEPNS0_7DisplayE", "vsync event: a host thread signals it at 60 Hz", Result, h_vi_VsyncEvent, void *ev, void *disp) {
    (void)disp; if (!ev) return RES_FAIL;   /* r113: ev nulo creaba un hilo senalando el binding 0 para siempre */
    hle_bind_system_event(ev, 1);
    uint64_t binding = hle_system_event_binding(ev);
    if (!binding) return RES_FAIL;   /* r113 */
    pthread_mutex_lock(&g_vs_mu);
    /* r144 (04-3): un hilo host por binding distinto sin tope: el guest
     * pedia vsync sobre miles de SystemEventType y agotaba hilos/memoria
     * (y calloc/pthread_create fallidos eran die()). Tope holgado de
     * eventos vivos; al llegar, RES_FAIL sin crear hilo. */
    int running = 0, live = 0;
    for (vsync_event_t *v = g_vs_events; v; v = v->next) { live++; running |= v->binding == binding; }
    if (!running && live >= 64) {
        pthread_mutex_unlock(&g_vs_mu);
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
            LOG("[RED] vi: more than 64 vsync events live: no thread for %p", ev);
        return RES_FAIL;
    }
    if (!running) {
        vsync_event_t *v = calloc(1, sizeof *v);
        if (!v) { pthread_mutex_unlock(&g_vs_mu); return RES_FAIL; }
        v->ev = ev; v->binding = binding; v->next = g_vs_events; g_vs_events = v;
        pthread_t th;
        if (pthread_create(&th, NULL, vsync_thread, v)) {
            g_vs_events = v->next; free(v);
            pthread_mutex_unlock(&g_vs_mu);
            return RES_FAIL;
        }
        pthread_detach(th);
    }
    pthread_mutex_unlock(&g_vs_mu);
    LOG("vi::GetDisplayVsyncEvent: %p signalled by the host at %g Hz%s", ev, vsync_hz(NULL), running ? " (its thread already runs)" : ""); return RES_OK;   /* r138 (04-8); r144 (04-3) */
}

// ---------- diag ----------
// #976, identical consecutive game log lines collapse into a repeat count (flushed at the next other line or every 10 s)
// The text after LogMetaData (NN_LOG) goes straight into the host log, collapsing identical consecutive lines; an abort prints the call site and exits with a failure
static pthread_mutex_t g_diag_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_diag_last[512];
static size_t g_diag_last_n;
static uint64_t g_diag_rep;
static uint64_t g_diag_last_flush_ns;
// Only the game's own lines are compared: host [dm] lines printed between two identical game lines do not break a run.
static void diag_flush_locked(void) {
    if (g_diag_rep) LOG("[game] (last message repeated %llu times)", (unsigned long long)g_diag_rep);
    g_diag_rep = 0;
}
// The pending count is printed before the log ends: at an nn::diag abort, a crash (crash.c on_crash, try_only: the handler never blocks), the graceful exit and exit()
void diag_flush_repeats(int try_only) {
    if (try_only ? pthread_mutex_trylock(&g_diag_mu) != 0 : pthread_mutex_lock(&g_diag_mu) != 0) return;
    diag_flush_locked();
    pthread_mutex_unlock(&g_diag_mu);
}
static void diag_flush_atexit(void) { diag_flush_repeats(1); }   // exit() with other threads still running: never wait for the lock

HLE_FORCE("_ZN2nn4diag6detail7PutImplERKNS0_11LogMetaDataEPKcm", "game log → host log", void, h_diag_Put, const void *meta, const char *s, size_t n) {
    (void)meta;
    if (!s || !n) return;
    /* r40: n is the guest's word for the length: s[n-1] with a lying n read
     * host memory (and (int)n below turned a huge n into a negative %.*s
     * precision, which prints to the next NUL). Copy a bounded prefix
     * through the mapped-page reader (unmapped pages read as zeros) and
     * work on that; a log line longer than the buffer is cut, not trusted. */
    char buf[4096] = {0};
    if (n > sizeof buf - 1) n = sizeof buf - 1;
    dm_guest_read_mapped(buf, (uintptr_t)s, n);
    /* r144 (04-4): ESC/controles guest iban crudos al log (forja de
     * lineas [dm]/terminal). Se conserva el multilinea legitimo
     * (\n/\t); el resto de controles y DEL a '?'. */
    for (size_t i = 0; i < n; i++) { unsigned char ch = (unsigned char)buf[i]; if ((ch < 0x20 && ch != '\n' && ch != '\t') || ch == 0x7f) buf[i] = '?'; }
    s = buf;
    while (n && (s[n - 1] == '\n' || s[n - 1] == '\0')) n--;
    if (!n) return;
    pthread_mutex_lock(&g_diag_mu);
    uint64_t now = now_ns();
    if (n <= sizeof(g_diag_last) && n == g_diag_last_n && memcmp(g_diag_last, s, n) == 0) {
        static int at_exit;
        if (!at_exit) { at_exit = !atexit(diag_flush_atexit); if (!at_exit) SDK_LOG("[RED] diag: cannot register the exit flush; a repeat count may be lost"); }   /* r200 (04-10): reintentar en la siguiente repetida */
        g_diag_rep++;
        if (now >= g_diag_last_flush_ns && now - g_diag_last_flush_ns >= 10000000000ULL) {
            diag_flush_locked();
            g_diag_last_flush_ns = now;
        }
    } else {
        diag_flush_locked();
        if (n <= sizeof(g_diag_last)) {
            memcpy(g_diag_last, s, n);
            g_diag_last_n = n;
        } else {
            g_diag_last_n = 0;
        }
        g_diag_last_flush_ns = now;
        LOG("[game] %.*s", (int)n, s);
    }
    pthread_mutex_unlock(&g_diag_mu);
}

// Abort: report the call site (module + offset) and the guest backtrace, then exit
static void diag_abort(uint32_t res, void *lr) {
    module_t *m = module_of(lr);
    diag_flush_repeats(0);   // #976, the repeated line's count before the abort's lines
    LOG("game called nn::diag abort: Result %#x, call site %s+%#llx", res, m ? m->name : "?", m ? (unsigned long long)((uint8_t *)lr - m->base) : (unsigned long long)(uintptr_t)lr);
    dm_backtrace((uint64_t)__builtin_frame_address(1));
    die("game aborted");
}
HLE_FORCE("_ZN2nn4diag6detail9AbortImplEv", "game aborted", void, h_diag_Abort0, void) { diag_abort(0, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn4diag6detail9AbortImplEPKNS_6ResultE", "game aborted (with Result)", void, h_diag_AbortR, const uint32_t *r) { uint32_t v = 0; (void)sdk_get(&v, r, sizeof v); diag_abort(v, __builtin_return_address(0)); }   /* r117 (04-3): Result guest en sitio, como VAbortImpl ya copiaba */
HLE_FORCE("_ZN2nn4diag12GetBacktraceEPmi", "backtrace; the host provides none (0 frames)", int, h_diag_Bt, uint64_t *out, int n) { (void)out; (void)n; SDK_LOG("[RED] diag::GetBacktrace: the host provides no backtrace, answering 0 frames anyway"); return 0; } /* r187 (04-10) */
// An assert, a C++ exception that nothing caught (std::terminate) or an SDK check reached VAbortImpl: print where it came from and the message's FORMAT, which
// names the failure on its own ("libc++abi: terminating due to uncaught exception of type ...", Well Dweller's first boot). The arguments the format would fill
// are not expanded: the host cannot read a __va_list the guest built (its register save area holds the guest's general-purpose registers, and the pointers in
// it are the ones libc++abi passed by value, so the host's vsnprintf prints rubbish where %s is).
/* r108: fn/expr/file/fmt son punteros guest: pasarlos como %s leía
 * memoria sin mapear o del host entero en el log, justo en la vía de
 * abort. Copia acotada por la lectura mapeada de PutImpl (páginas sin
 * mapear como ceros) y res por plat_mem_read. */
static void diag_guest_str(char *dst, size_t cap, const char *s) {
    if (!s) { snprintf(dst, cap, "?"); return; }
    memset(dst, 0, cap);
    dm_guest_read_mapped(dst, (uintptr_t)s, cap - 1);
    dst[cap - 1] = 0;
    for (size_t i = 0; dst[i]; i++) if ((unsigned char)dst[i] < 0x20 || (unsigned char)dst[i] == 0x7f) dst[i] = '?';   /* r144 (04-4) */
    if (!dst[0]) snprintf(dst, cap, "?");
}
HLE_FORCE("_ZN2nn4diag6detail10VAbortImplEPKcS3_S3_iPKNS_6ResultEPKNS_2os17UserExceptionInfoES3_RSt9__va_list", "SDK abort message", void, h_diag_VAbort,
          const char *fn, const char *expr, const char *file, int line, const void *res, const void *info, const char *fmt, void *ap) {
    (void)info; (void)ap;
    char sfn[256], sexpr[512], sfile[512], sfmt[512];
    diag_guest_str(sfn, sizeof sfn, fn);
    diag_guest_str(sexpr, sizeof sexpr, expr);
    diag_guest_str(sfile, sizeof sfile, file);
    diag_guest_str(sfmt, sizeof sfmt, fmt);
    LOG("[diag] abort at %s: %s (%s:%d) message format %s", sfn, sexpr, sfile, line, sfmt);
    uint32_t rv = 0;
    if (res && plat_mem_read((uint64_t)(uintptr_t)res, &rv, sizeof rv)) rv = 0;
    diag_abort(rv, __builtin_return_address(0));   // VAbortImpl never returns to its caller
}
HLE_FORCE("_ZN2nn4diag13GetSymbolNameEPcmm", "symbol name; the host provides none (empty string)", uint64_t, h_diag_SymName, char *buf, size_t n, uint64_t addr) { (void)addr; if (buf && n) { char z = 0; if (!sdk_put(buf, &z, 1)) SDK_LOG("[RED] diag::GetSymbolName: the buffer is not writable"); } return 0; }   /* r161 (04-3) */   /* r117 (04-3) */

// ---------- settings: language enum <-> language code ----------
// On the real device MakeLanguageCode asks the settings service; the table is public and fixed (nn::settings::Language order, then Polish and Thai: the list SDK 21 holds itself has 18 codes and ends pt-BR, pl, th, at sdk+0xc62b5c in Ocarina of Time). LanguageCode = char[8]
static const char *const k_lang_code[] = {"ja", "en-US", "fr", "de", "it", "es", "zh-CN", "ko", "nl", "pt", "ru", "zh-TW", "en-GB", "fr-CA", "es-419", "zh-Hans", "zh-Hant", "pt-BR", "pl", "th"};
// The real operators compare bytes with MakeLanguageCode(lang). Older games (Super Mario Odyssey, SDK 7.3.2) compare
// GetDesiredLanguage's code for Chinese only with Language::Chinese (6) and Taiwanese (11), so the system must hand
// them zh-CN / zh-TW, while DM_LANG carries zh-Hans / zh-Hant (the NSP script's spelling for the control data's
// Simplified and Traditional Chinese). Which spelling the system picks for a title is not known: both spellings of
// one script match here instead, in both operator directions. Do not rewrite GetDesiredLanguage or collapse Make /
// the available list: newer games use the distinct entries and their indices (SimplifiedChinese 15 / TraditionalChinese 16).
static unsigned language_code_matches(int32_t lang, const char *code) {
    char c[8];
    if (!sdk_get(c, code, sizeof c) || (unsigned)lang >= sizeof k_lang_code / sizeof *k_lang_code) return 0;   /* r113; r117 (04-3): LanguageCode guest en sitio */
    /* r178 (04-10): strncmp paraba en el NUL y un codigo con
     * basura tras el ("ja\0XXXXX") casaba; Make rellena a cero y
     * el operador real compara los 8 bytes. */
    { char want[8] = {0}; strncpy(want, k_lang_code[lang], sizeof want); if (!memcmp(want, c, 8)) return 1; }
    switch (lang) {
        case 6:  return !memcmp(c, "zh-Hans\0", 8);
        case 15: return !memcmp(c, "zh-CN\0\0\0", 8);
        case 11: return !memcmp(c, "zh-Hant\0", 8);
        case 16: return !memcmp(c, "zh-TW\0\0\0", 8);
        default: return 0;
    }
}
static unsigned lang_eq(const int32_t *lang, const char *code) { int32_t v; return sdk_get(&v, lang, sizeof v) ? language_code_matches(v, code) : 0; }   /* r117 (04-3) */
HLE_FORCE("_ZN2nn8settingseqERKNS0_8LanguageERKNS0_12LanguageCodeE", "language enum vs. language code comparison (returns bool)", unsigned, h_set_LangEq, const int32_t *lang, const char *code) {
    return lang_eq(lang, code);   /* r113; r117 (04-3) */
}
// The reversed comparison and making a code from the enum (Super Mario 3D World + Bowser's Fury, SDK 10: its first comparison in nnMain connected to the settings service)
HLE_FORCE("_ZN2nn8settingseqERKNS0_12LanguageCodeERKNS0_8LanguageE", "language code vs. language enum comparison (returns bool)", unsigned, h_set_LangEq2, const char *code, const int32_t *lang) {
    return lang_eq(lang, code);   /* r113; r117 (04-3) */
}
HLE_FORCE("_ZN2nn8settings12LanguageCode4MakeENS0_8LanguageE", "language enum → language code (8 bytes returned by value)", uint64_t, h_set_LangMake, int lang) {
    char code[8] = {0};
    if ((unsigned)lang < sizeof k_lang_code / sizeof *k_lang_code) strncpy(code, k_lang_code[lang], sizeof code);
    else SDK_LOG("[RED] settings LanguageCode::Make(%d): not a known language, answering the empty code", lang);   /* r206 (04-4): codigo vacio mudo */
    uint64_t v; memcpy(&v, code, 8); return v;
}
// Every language code the system offers, in nn::settings::Language order, as the settings service lists them; returns how many were written (Paper Mario: The Thousand-Year Door, SDK 15:
// nnMain asks for 32 and takes the index of GetDesiredLanguage's code in the list as its language, main+0x327888; the SDK's own version aborted in sm::Initialize)
HLE_FORCE("_ZN2nn8settings25GetAvailableLanguageCodesEPNS0_12LanguageCodeEi", "available language codes (the fixed system table)", int, h_set_AvailLang, char *out, int count) {
    int n = 0;
    if (!out) return 0;   /* r113: memset sobre out nulo */
    for (; n < count && n < (int)(sizeof k_lang_code / sizeof *k_lang_code); n++) {   /* r117 (04-3): array guest en sitio */
        if ((uint64_t)(uintptr_t)out > UINT64_MAX - 8u * (unsigned)n - 8) break;   /* r178 (04-1): out+8n envolvia */
        char code[8] = {0}; strncpy(code, k_lang_code[n], sizeof code);
        if (!sdk_put(out + 8 * n, code, sizeof code)) break;
    }
    return n;
}
// How many codes that list holds (Catherine: Full Body, SDK 8.2.1: nnMain compares LanguageCode::Make(0 … count − 1) with GetDesiredLanguage's code and keeps the matching index,
// main+0x117590; the SDK's own version aborted in sm::Initialize)
HLE_FORCE("_ZN2nn8settings29GetAvailableLanguageCodeCountEv", "number of available language codes (the fixed system table)", int, h_set_AvailLangN, void) {
    return (int)(sizeof k_lang_code / sizeof *k_lang_code);
}
