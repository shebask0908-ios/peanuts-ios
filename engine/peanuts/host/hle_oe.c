// nn::oe (application operating environment): on the real device the console state is queried through the am/oe services; the host gives fixed state directly.
// oe::Initialize is in hle_sdkinit.c, not here.
// Environment switches: DM_OPMODE=0 handheld / 1 console (default: the profile's op_mode, console unless set; console corresponds to the console-mode render profile); DM_LANG=language code (default en-US; a BCP-47 style tag such as fr-FR is mapped to the console's code, dm_lang_code; the iOS app sets it from the IPA's DMLanguage, main.m).
#include "hle.h"
#include <ctype.h>
#include <math.h>   /* r37: isfinite (DM_OE_SCRIPT) */
#include <unistd.h>
#include <errno.h>   /* r166 (04-6) */
#include <fcntl.h>   /* r144 (04-8): O_NONBLOCK del launch param */
#include <sys/stat.h>

// The operation mode is runtime state (the front end can change it: iOS overheat downgrade switches to handheld): the single source is here, taken once from DM_OPMODE at startup, the environment variable is not read again afterwards
#include <stdatomic.h>
#include <stdio.h>    // sscanf (DM_LAUNCH_PARAM)
#include <string.h>
size_t strnlen(const char *, size_t);   /* r225 (04-3) */
#include <unistd.h>   // sleep (ExecuteProgram waits for the front end to end the process)
/* r160 (04-4/04-5): outs/evento oe mudos o log por llamada guest. */
#define OE_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)
static _Atomic int g_opmode = -1;
int dm_opmode(void) {
    int m = g_opmode;
    // r87: atoi of a long DM_OPMODE is undefined, and any value it did parse (-5, 2, 999) was stored and handed
    // to the game as its OperationMode, whose domain is 0 handheld / 1 console. Only exactly "0"/"1" count;
    // anything else, and a profile value outside 0/1, falls back the r21 way (empty is the profile, not handheld)
    if (m < 0) { const char *e = getenv("DM_OPMODE");
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r225 (04-3): recorte/strlen escaneaban un env enorme por un 0/1; invalido = perfil, como la basura */
        /* r144 (04-8): " 0\r\n" de env.txt caia al perfil en vez de handheld. */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en-1] == ' ' || e[en-1] == '\t' || e[en-1] == '\r' || e[en-1] == '\n')) en--;
        int v = en == 1 && e[0] == '0' ? 0 : en == 1 && e[0] == '1' ? 1 : DM_GAME_OPMODE == 0 ? 0 : 1;
        int exp = -1; atomic_compare_exchange_strong(&g_opmode, &exp, v); m = g_opmode; }
    return m;
}
// ---------- System notification queue (AppletMessage): front end state changes → fetched by the game every frame with TryPopNotificationMessage ----------
// Message numbers the host sends: 15 focus change, 30 operation mode change, 31 performance mode change, 300 graphics scale change (Switch 2 SDKs: the games' notification
// handlers take 300 to oe::GetCurrentGraphicsScale, as 30 to GetOperationMode and 31 to GetPerformanceMode: Mario Kart World 1.8.0 main+0x29957b8, Ocarina of Time
// main+0x3bc038c, Splatoon Raiders main+0x3e91528)
enum { MSG_FOCUS = 15, MSG_OPMODE = 30, MSG_PERFMODE = 31, MSG_GFXSCALE = 300 };
#define MQ 32
static pthread_mutex_t g_mq_lock = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t g_mq_cond = PTHREAD_COND_INITIALIZER;   // cond: wakes the blocking PopNotificationMessage
static uint32_t g_mq[MQ]; static int g_mqh, g_mqn;
static _Atomic int g_ntf_opmode, g_ntf_perfmode, g_ntf_gfxscale;          // only pushed after the game turns it on with Set*NotificationEnabled
// Notification event (Hades main+0x3ed18c polls it every frame and pops one message each time it fires): the SDK's version returns the event oe::Initialize would have
// created, and the host's oe::Initialize is a no-op, so TryWaitSystemEvent asserted on it. A host-owned auto-clear SystemEvent instead, which follows the queue as the am service's
// does: signalled while a notification is queued, cleared when the last one is popped. Monster Hunter Rise's MessageSuperviseThread (main+0x6bc8fc4) waits on it with WaitAny,
// which does not clear it, then pops until the queue is empty; when the event was only ever signalled, the first focus change on iOS left it set and the thread spun on a core
// (995 ms/s, 5-6 W on an iPhone). The count is read and the event set or cleared under g_mq_lock, so a push racing a pop cannot leave it cleared over a queued notification
// (lock order g_mq_lock → G → g_se_lock; nothing takes g_mq_lock while holding G)
static uint8_t g_mq_ev[0x80] __attribute__((aligned(16)));
static _Atomic int g_mq_ev_on;
static void mq_ev_sync(void) {
    if (!atomic_load(&g_mq_ev_on)) return;
    pthread_mutex_lock(&g_mq_lock);
    if (g_mqn) hle_signal_system_event(g_mq_ev); else hle_clear_system_event(g_mq_ev);
    pthread_mutex_unlock(&g_mq_lock);
}
static void mq_push_(uint32_t m);
static void mq_push(uint32_t m) { mq_push_(m); mq_ev_sync(); }
static void mq_push_(uint32_t m) {
    pthread_mutex_lock(&g_mq_lock);
    // 15/30/31/300 are invalidation notifications meaning "query the current state", not events carrying historical values.
    // While one of the same type has not been taken yet, the first queue position is kept: a consumer loop only reads the latest state, repeated notifications write back the same thing, and with the same size there is no further resize.
    // Only these four state notifications are merged; future per-occurrence events (such as Resume/Exit) must not use this rule.
    // Legitimate producers only send these four, so at most four items are pending, and any number of focus losses/restores no longer hits the 32-slot limit; after a pop, new changes are enqueued as usual.
    if (m == MSG_FOCUS || m == MSG_OPMODE || m == MSG_PERFMODE || m == MSG_GFXSCALE)
        for (int i = 0; i < g_mqn; i++)
            if (g_mq[(g_mqh + i) % MQ] == m) { pthread_mutex_unlock(&g_mq_lock); return; }
    /* r148 (04-9): con los productores actuales (4 tipos fusionados)
     * la cola no pasa de 4: el die era invariante ante un productor
     * futuro sin fusionar o un bug del front. Llena: se descarta la
     * nueva con linea roja acotada (15/30/31/300 ya pendientes
     * dicen "consulta el estado actual"). */
    if (g_mqn == MQ) {
        static _Atomic unsigned said;
        if (atomic_load_explicit(&said, memory_order_relaxed) < 4 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 4)   /* r170 (04-1) */
            LOG("[RED] oe notification queue full: message %u dropped", m);
        pthread_mutex_unlock(&g_mq_lock); return;
    }
    g_mq[(g_mqh + g_mqn++) % MQ] = m;
    pthread_cond_broadcast(&g_mq_cond);
    pthread_mutex_unlock(&g_mq_lock);
}
static void oe_state_set(int m, int scale);   // with the graphics scale, below
// Called by the front end (overheat downgrade etc.): change the state and push 30 / 31 (and 300 when the scale follows the mode) according to the switches the game has turned on
void dm_set_opmode(int m) { oe_state_set(m, -2); }
// FocusState: 1 InFocus, 2 OutOfFocus, 3 Background. The front end calls dm_focus_set (iOS lifecycle / Mac window losing focus)
static _Atomic int g_focus = 1; static _Atomic uint64_t g_focus_in_ns;   // the front end's state; time of its most recent entry into InFocus
// Focus handling mode the game set (-1: none). The SDK's oe::SetFocusHandlingMode (SDK 18 sdk+0x3c5770) turns it into am's SetFocusHandlingMode(notify, ?, suspend) and
// SetOutOfFocusSuspendingEnabled: 0 → (0, 0, 1), 1 → (1, 1, 0), 2 → (1, 0, 1), 3 → (0, 0, 1) + out-of-focus suspending. Only 1 and 2 ask for focus notifications; under 0 and 3
// the system suspends the game out of focus and it never sees message 15 (the host's suspend is the guest clock freeze and the graphics gate). Super Mario Galaxy 2 sets 3, and
// its Wii layer's pause on focus 2 (main+0x663ba0) never finished: the main loop waits for the GX thread to pause (main+0x5ce870), which waits for work the paused CPU never sends
static _Atomic int g_focus_mode = -1;
static int focus_notifies(void) { int m = atomic_load(&g_focus_mode); return m != 0 && m != 3; }   // no mode set: notify, as before
// Library applets the game has open (dm_applet_enter / dm_applet_leave, DM_APPLET in hle.h). On Horizon an applet the application starts takes its focus: am sends message 15
// with OutOfFocus when it opens (libnx: AppletFocusState_OutOfFocus, "LibraryApplet open") and 15 with InFocus when it closes, and the application's Show call returns once it
// has closed. The host's stand-ins answer on the caller's thread, so the game sees that pair around the call. Mario Kart 8 Deluxe applies the controller applet's answer only
// after the InFocus notification (its notification thread main+0x8ea560 sets the flag main+0x87b5d0 takes each frame); with none its 2P character select never took input
// (GitHub issue #550). The game sees the front end's state, or 2 while an applet is open over an application in focus; a change of what it sees is one notification 15
static int g_applets; static _Atomic int g_seen = 1; static pthread_mutex_t g_seen_lock = PTHREAD_MUTEX_INITIALIZER;
static void focus_sync(int applets) {   // applets: +1 an applet opens, -1 one closes, 0 the front end's state changed
    pthread_mutex_lock(&g_seen_lock);
    g_applets += applets;
    if (g_applets < 0) {   /* r148 (04-9): invariante del front, no abort */
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
            LOG("[RED] dm_applet_leave without dm_applet_enter: clamped to 0");
        g_applets = 0;
    }
    int w = atomic_load(&g_focus), s = w == 1 && g_applets ? 2 : w, changed = atomic_exchange(&g_seen, s) != s;
    pthread_mutex_unlock(&g_seen_lock);
    if (!changed) return;   // pushed outside the lock: 15 only says "query the state again", so pushes from two threads need no order
    LOG("oe focus state → %d%s", s, applets > 0 ? " (library applet open)" : applets < 0 ? " (library applet closed)" : "");
    if (focus_notifies()) mq_push(MSG_FOCUS);
}
void dm_applet_enter(const char *name) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("oe library applet: %s", name ? name : "(unnamed)"); focus_sync(1); }   /* r156 (04-3): log por apertura guest (tienda en bucle) y %s de un nulo */
void dm_applet_leave(void) { focus_sync(-1); }
int dm_focus_now(void) { return atomic_load(&g_focus); }   // the front end's state, not an applet's: the display link follows the window
uint64_t dm_focus_in_since(void) { return atomic_load(&g_focus_in_ns); }   // graphics layer display link watchdog: stalls are only computed while active, counted from activation (nvn_mtl.m, the removed Apple host)
void dm_focus_set(int st) {
    if (st < 1 || st > 3) {   /* r148 (04-9): estado del front fuera de rango, se ignora */
        static _Atomic unsigned said;
        if (atomic_load_explicit(&said, memory_order_relaxed) < 4 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 4)   /* r170 (04-1) */
            LOG("[RED] dm_focus_set: invalid state %d ignored", st);
        return;
    }
    if (st == 1) atomic_store(&g_focus_in_ns, now_ns());
    if (atomic_exchange(&g_focus, st) == st) return;
    focus_sync(0);
}
static int opmode(void) { return dm_opmode(); }

// Screenshot / video recording switches: the host has no system screenshot service, no-op
// Star Fox (SDK 21): the game marks the sections where it shows the player's own photographs (GameChat's camera pictures on screen); the system keeps those out of captures. No captures here
HLE_FORCE("_ZN2nn2oe32BeginPresentPhotographedContentsEv", "photographed contents on screen: noted nowhere (no capture service)", void, h_oe_PhotoBegin, void) { OE_LOG("[RED] oe::BeginPresentPhotographedContents: the host has no capture service to keep photographed contents out of"); }   /* r186 (04-1): familia muda */
HLE_FORCE("_ZN2nn2oe30EndPresentPhotographedContentsEv", "photographed contents off screen", void, h_oe_PhotoEnd, void) { OE_LOG("[RED] oe::EndPresentPhotographedContents: the host has no capture service"); }   /* r186 (04-1) */
HLE_FORCE_BIG("_ZN2nn2oe41ExitApplicationAndGoBackToInStoreDemoMenuEv", "the in-store demo's exit: the host runs no demo menu, the call is logged and ignored", void, h_oe_DemoExit, void) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] oe: ExitApplicationAndGoBackToInStoreDemoMenu called: ignored (no in-store demo menu)");
}
HLE_FORCE("_ZN2nn2oe17FinishStartupLogoEv", "dismiss the system boot screen (through the am application proxy); the host has no boot screen", void, h_oe_FinishLogo, void) { OE_LOG("[RED] oe::FinishStartupLogo: the host has no system boot screen to dismiss"); }   /* r186 (04-1) */   // Metroid Dread calls it at main+0xadfed0
// am retains the requested inactivity extension even when auto-sleep is disabled.
// SDK 12.3.9 maps the normal setter to mode 1, Unsafe to mode 2, and false to 0.
// Xenoblade Chronicles 3 reads it after the opening movie (sdk+0x3391f0).
static _Atomic int g_inactivity_mode;
HLE_FORCE("_ZN2nn2oe44SetUserInactivityDetectionTimeExtendedUnsafeEb", "inactivity extension mode 2 or 0; the host never turns the screen off", void, h_oe_InactivityExt, unsigned on) { g_inactivity_mode = (on & 0xff) != 0 ? 2 : 0; }   /* r178 (04-7): &1 leia false un bool 2 */
HLE_FORCE("_ZN2nn2oe38SetUserInactivityDetectionTimeExtendedEb", "inactivity extension mode 1 or 0; the host never turns the screen off", void, h_oe_InactivityExtSafe, unsigned on) { g_inactivity_mode = (on & 0xff) != 0; }   /* r178 (04-7): idem */
HLE_FORCE("_ZN2nn2oe43GetUserInactivityDetectionTimeExtensionModeEv", "inactivity extension mode requested by the application", int, h_oe_InactivityMode, void) { return g_inactivity_mode; }
HLE_FORCE("_ZN2nn2oe15EnableRecordingEv", "video recording switch; the host has no system recording", void, h_oe_EnableRec, void) { OE_LOG("[RED] oe::EnableRecording: the host has no system recording to enable"); }   /* r185 (04-1): interruptores mudos; apagar ya se cumple (no hay captura) */
// Applet resource user ID (ARUID, the number am assigns to this process): the host has no am, and the SDK's own getter returns 0. SDK 20's OpenAudioRenderer (the CPU rendering + manual execution path, sdk+0x221730)
//   aborts when it gets 0 (The Legend of Zelda: Breath of the Wild 1.9.0); SDK 16 did not check. Report a fixed non-zero ID, used only as an identifier
HLE_FORCE("_ZN2nn6applet23GetAppletResourceUserIdEv", "applet resource user ID; the host returns a fixed non-zero value", uint64_t, h_applet_Aruid, void) { return 0x80; }
// Launch parameter (returns bool): present only when another program of the application started this one with oe::ExecuteProgram. The launcher hands it over as
// a file, DM_LAUNCH_PARAM=<file> (its exact bytes, 1 to 4096, NUL bytes kept); unset, empty or "none" is no parameter. Popped once, as on the console.
// Assassin's Creed: The Ezio Collection: the collection menu (program 0) starts each game with "/launcher:off /gamesoundlanguage:en ...", and a game with none shows the menu
HLE_FORCE_BIG("_ZN2nn2oe21TryPopLaunchParameterEPmPvm", "launch parameter: the bytes oe::ExecuteProgram handed over (DM_LAUNCH_PARAM), once", unsigned, h_oe_PopLaunchParam, size_t *out, uint8_t *buf, size_t n) {   // on the big host stack: file I/O and a log line
    /* r117 (04-4): *out/buf guest en sitio; con buf no escribible el
     * memcpy tumbaba el host tras consumir el parametro (r108 solo
     * cubrio el que no cabe). Copia acotada y, si falla, se deshace
     * el consumo para el reintento. */
    static _Atomic int popped;
    if (out) { size_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)out, &z, sizeof z)) return 0; }
    const char *f = getenv("DM_LAUNCH_PARAM");
    /* r141 (04-2): recorte de env.txt (" none " abria un fichero
     * llamado asi, la ruta con espacios abria otra) y la ruta se
     * ecoaba cruda en tres lineas. Copia recortada con cota. */
    char fbuf[1024]; int f_long = 0;
    if (f) { while (*f == ' ' || *f == '\t' || *f == '\r' || *f == '\n') f++;   /* r144 (04-8): CRLF inicial */
        size_t fn = strlen(f);
        while (fn && (f[fn - 1] == ' ' || f[fn - 1] == '\t' || f[fn - 1] == '\r' || f[fn - 1] == '\n')) fn--;
        if (fn >= sizeof fbuf) f_long = 1;
        else { memcpy(fbuf, f, fn); fbuf[fn] = 0; f = fbuf; } }
    if (!f || (!f_long && (!*f || !strcmp(f, "none"))) || !buf || !n) return 0;
    if (atomic_load(&popped)) return 0;
    if (f_long) { if (!atomic_exchange(&popped, 1)) LOG("[RED] oe::TryPopLaunchParameter: DM_LAUNCH_PARAM path too long: no parameter"); return 0; }
    /* r144 (04-8): fopen sobre un FIFO plantado colgaba el pop; solo
     * archivo regular, apertura no bloqueante y lectura por fd. */
    int fd = open(f, O_RDONLY | O_NONBLOCK); struct stat fst;
    if (fd < 0 || fstat(fd, &fst) || !S_ISREG(fst.st_mode)) { if (fd >= 0) close(fd); if (!atomic_exchange(&popped, 1)) LOG("[RED] oe::TryPopLaunchParameter: cannot open DM_LAUNCH_PARAM: no parameter"); return 0; }
    uint8_t tmp[4096];
    size_t got = 0; int io_err = 0, more = 0;
    /* r166 (04-6): EINTR se tomaba por error de lectura y el
     * parametro se consumia como ilegible (popped=1). Reintentar,
     * como account/hooks/loader. */
    while (got < sizeof tmp) { ssize_t rd = read(fd, tmp + got, sizeof tmp - got); if (rd < 0 && errno == EINTR) continue; if (rd < 0) { io_err = 1; break; } if (!rd) break; got += (size_t)rd; }
    if (!io_err && got == sizeof tmp) { char extra; ssize_t r2; do { r2 = read(fd, &extra, 1); } while (r2 < 0 && errno == EINTR); more = r2 > 0; io_err = r2 < 0; }
    close(fd);
    if (!got || io_err || more) { if (!atomic_exchange(&popped, 1)) LOG("[RED] oe::TryPopLaunchParameter: DM_LAUNCH_PARAM is empty, unreadable or longer than %zu bytes: no parameter", sizeof tmp); return 0; }
    /* r108: con buffer pequeño el pop se consumía antes de leer y el
     * parámetro se perdía para siempre. No se consume si no cabe: se
     * devuelve el tamaño en *out y un reintento con buffer mayor lo
     * recibe. Solo al entregar se marca popped (una carrera entre dos
     * hilos la gana uno). */
    if (got > n) {
        if (out && plat_mem_write((uint64_t)(uintptr_t)out, &got, sizeof got)) OE_LOG("[RED] oe::TryPopLaunchParameter: the size out is not writable");   /* r160 (04-4): el guest no sabia el tamano que pedir */
        static _Atomic int dicho;
        if (!atomic_exchange(&dicho, 1)) LOG("[RED] oe::TryPopLaunchParameter: parameter of %zu bytes does not fit the %zu-byte buffer: not popped", got, n);
        return 0;
    }
    if (atomic_exchange(&popped, 1)) return 0;
    if (plat_mem_write((uint64_t)(uintptr_t)buf, tmp, got) ||
        (out && plat_mem_write((uint64_t)(uintptr_t)out, &got, sizeof got))) {
        atomic_store(&popped, 0);   /* r117 (04-4): no entregado, no consumido */
        LOG("[RED] oe::TryPopLaunchParameter: buffer is not writable: not popped");
        return 0;
    }
    LOG("oe::TryPopLaunchParameter: %zu bytes", got);
    return 1;
}
// Tears of the Kingdom (SDK 20.5.22): the index of the program that launched this one in a multi-program application. The SDK asks the applet proxy, which the host never opens
// (null read in applet::GetPreviousProgramIndex right after the window setup); -1 = launched from the home menu
// DM_PREV_PROGRAM, the index of the program whose oe::ExecuteProgram (or ExitProcess, hle_svc.c) started this one (the launcher sets it: GameActivity)
/* r141 (04-3): recorte de env.txt para los lectores de abajo. */
static const char *oe_env_trim(const char *e, size_t *n) {
    if (!e) { *n = 0; return NULL; }
    if (strnlen(e, 257) > 256) { *n = 5; return "largo"; }   /* r225 (04-3): idem, valores cortos (indice/escala/idioma) */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r144 (04-8) */
    size_t len = strlen(e);
    while (len && (e[len - 1] == ' ' || e[len - 1] == '\t' || e[len - 1] == '\r' || e[len - 1] == '\n')) len--;
    *n = len; return e;
}
HLE_FORCE("_ZN2nn2oe23GetPreviousProgramIndexEv", "previous program index: DM_PREV_PROGRAM (the program that started this one), else launched from HOME, -1", int, h_oe_PrevProgram, void) {
    size_t en; const char *e = oe_env_trim(getenv("DM_PREV_PROGRAM"), &en);   /* r121 (04-9): atoi enorme UB, "2junk" valia 2, negativo != -1 salia como indice */
    if (!en) return -1;
    long v = 0;
    for (size_t i = 0; i < en; i++) { if (e[i] < '0' || e[i] > '9') return -1; v = v * 10 + (e[i] - '0'); if (v > 100000) return -1; }
    return (int)v; }
// oe::ExecuteProgram: the host starts once per process and runs one program, so another program (or the same one again) needs a new process. A launcher that can
// start one registers a callback (nxlaunch.c on Android). It is asked on a plain host thread after audio and graphics are stopped; accepted, the process exits as
// dm_host_shutdown does and the next program reads the parameter with TryPopLaunchParameter; refused, the game carries on. No callback (Mac, iOS): logged only
typedef int (*oe_exec_fn)(void *ctx, int index, const void *param, size_t size);   // nonzero: the launcher took the switch
static _Atomic(oe_exec_fn) g_exec_cb;
static _Atomic(void *) g_exec_ctx;
/* r204 (04-4): cb y ctx se publicaban/leian por separado: un
 * registro concurrente emparejaba el cb nuevo con el ctx viejo
 * (o al reves) y el launcher recibia un contexto ajeno. La pareja
 * se guarda y se lee bajo un mismo mutex. */
static pthread_mutex_t g_exec_reg_mu = PTHREAD_MUTEX_INITIALIZER;
__attribute__((visibility("default"))) void nxhost_exec_program_callback(oe_exec_fn fn, void *ctx) { pthread_mutex_lock(&g_exec_reg_mu); atomic_store(&g_exec_ctx, ctx); atomic_store(&g_exec_cb, fn); pthread_mutex_unlock(&g_exec_reg_mu); }
__attribute__((weak)) void diag_flush_repeats(int force);   // weak: the unit test builds this file alone
__attribute__((weak)) void hlecount_flush(void);
__attribute__((weak)) void dm_rec_finish(void);
__attribute__((weak)) void dm_cheats_exit(void);
__attribute__((weak)) void plat_after_ns(uint64_t ns, void (*fn)(void *), void *arg);
static void oe_exec_late(void *unused) { (void)unused; LOG("[RED] oe::ExecuteProgram: the exit did not finish in 1.5 s, exiting at once"); _exit(0); }
// The call in progress: 0 none, 1 the launcher is asked, 2 it took the switch (the process is ending). A second caller waits for the answer
static pthread_mutex_t g_exec_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_exec_cv = PTHREAD_COND_INITIALIZER;
static int g_exec_state;
static void oe_exec_answer(int taken) { pthread_mutex_lock(&g_exec_mu); g_exec_state = taken ? 2 : 0; pthread_cond_broadcast(&g_exec_cv); pthread_mutex_unlock(&g_exec_mu); }
// state: 0 asking, 1 accepted, 2 refused
typedef struct { oe_exec_fn cb; void *ctx; int index; size_t n; pthread_mutex_t mu; pthread_cond_t cv; int state; uint8_t buf[4096]; } oe_exec_req_t;
static void *oe_exec_thread(void *arg) {
    oe_exec_req_t *r = arg;
    if (diag_flush_repeats) diag_flush_repeats(1);
    if (hlecount_flush) hlecount_flush();
    dm_audio_suspend_for(1, 1);   /* r205 (04-3): motivo propio, no el del fondo */
    dm_gfx_suspend(1);
    int ok = r->cb(r->ctx, r->index, r->n ? r->buf : NULL, r->n);
    if (!ok) { LOG("[RED] oe::ExecuteProgram(%d): the launcher refused the switch; the game carries on", r->index); dm_gfx_suspend(0); dm_audio_suspend_for(1, 0); }   /* r205 (04-3): solo su motivo; el fondo sigue suspendido */
    else if (plat_after_ns) plat_after_ns(1500000000ull, oe_exec_late, NULL);
    pthread_mutex_lock(&r->mu); r->state = ok ? 1 : 2; pthread_cond_signal(&r->cv); pthread_mutex_unlock(&r->mu);
    if (!ok) return NULL;   // the calling game thread frees r
    if (dm_rec_finish) dm_rec_finish();
    if (dm_cheats_exit) dm_cheats_exit();   // a clean exit: no safe mode for the cheats at the next start
    _exit(0);
}
// On the console it never returns. A save commit is atomic (hle_fs.c: a clone, then a rename), so the exit cannot leave half a save
HLE_FORCE_BIG("_ZN2nn2oe14ExecuteProgramEiPKvm", "launch another program of the application: a new process through the launcher, else logged", void, h_oe_ExecProgram, int index, const void *param, size_t n) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    pthread_mutex_lock(&g_exec_reg_mu); oe_exec_fn cb = atomic_load(&g_exec_cb); void *cb_ctx = atomic_load(&g_exec_ctx); pthread_mutex_unlock(&g_exec_reg_mu);   /* r204 (04-4) */
    if (!cb) { (void)param; LOG("[RED] oe::ExecuteProgram(%d, %zu bytes of parameters): the host runs only this program; the game carries on", index, n); return; }
    if (index < 0 || index > 15) { LOG("[RED] oe::ExecuteProgram(%d, %zu bytes): not a program index; the game carries on", index, n); return; }
    /* r108: n > 4096 se entregaba truncado al launcher y el programa
     * siguiente arrancaba con el parámetro cortado. Se rechaza sin
     * entregar nada, como el resto de negativas; y la copia es por
     * plat_mem_read, no memcpy sobre el puntero guest (sin mapear o
     * cruzando a una guarda tumbaba el host en la vía de salida). */
    if (n > 4096 || (n && !param)) { LOG("[RED] oe::ExecuteProgram(%d, %zu bytes): parameter over 4096 bytes or missing; the game carries on", index, n); return; }
    uint8_t param_tmp[4096];
    if (n && plat_mem_read((uint64_t)(uintptr_t)param, param_tmp, n)) { LOG("[RED] oe::ExecuteProgram(%d, %zu bytes): parameter is not readable; the game carries on", index, n); return; }
    pthread_mutex_lock(&g_exec_mu);
    if (g_exec_state) {   // a second caller while the launcher is asked: it waits for the answer; taken, the process is about to end; refused, the game carries on
        while (g_exec_state == 1) pthread_cond_wait(&g_exec_cv, &g_exec_mu);
        int taken = g_exec_state == 2;
        pthread_mutex_unlock(&g_exec_mu);
        if (taken) for (;;) pause();
        LOG("[RED] oe::ExecuteProgram(%d, %zu bytes): came while another call was asked, which the launcher refused; the game carries on", index, n);
        return;
    }
    g_exec_state = 1;
    pthread_mutex_unlock(&g_exec_mu);
    size_t copy_n = n;
    LOG("oe::ExecuteProgram(%d, %zu bytes): handing off to the launcher", index, copy_n);
    oe_exec_req_t *r = calloc(1, sizeof *r);
    if (!r) { LOG("[RED] oe::ExecuteProgram(%d): out of memory; the game carries on", index); oe_exec_answer(0); return; }
    r->cb = cb; r->ctx = cb_ctx; r->index = index; r->n = copy_n;   /* r204 (04-4) */
    pthread_mutex_init(&r->mu, NULL); pthread_cond_init(&r->cv, NULL);
    if (copy_n) memcpy(r->buf, param_tmp, copy_n);   /* r108: copia ya protegida */
    pthread_t th;
    if (pthread_create(&th, NULL, oe_exec_thread, r) == 0) pthread_detach(th);
    else oe_exec_thread(r);   // on this thread: it returns only when refused
    pthread_mutex_lock(&r->mu);
    while (!r->state) pthread_cond_wait(&r->cv, &r->mu);
    int state = r->state;
    pthread_mutex_unlock(&r->mu);
    oe_exec_answer(state == 1);
    if (state == 1) for (;;) pause();   // accepted: the exit is on its way
    pthread_cond_destroy(&r->cv); pthread_mutex_destroy(&r->mu); free(r);
}
// hle_svc.c ExitProcess of program N > 0 (SONIC X SHADOW GENERATIONS: Sonic Generations' "Return to Game Select"): program 0 started again through the
// launcher, as oe::ExecuteProgram(0) with no parameter. It does not return when the launcher takes it; 0 when there is no launcher or it refused
int dm_program_return(int index);
int dm_program_return(int index) {
    if (!atomic_load(&g_exec_cb)) return 0;
    LOG("ExitProcess: program %d starts again through the launcher", index);   /* r125 (04-9): DM_PROGRAM_ID entero al log */
    h_oe_ExecProgram(index, NULL, 0);
    return 0;
}
// the console's crash report after an application error, switched through am's proxy (never created here: the SDK's own code read a null pointer at the start of a game that calls it)
HLE_FORCE("_ZN2nn2oe17EnableCrashReportEv", "system crash report switch; the host writes its own log", void, h_oe_EnableCrashReport, void) { OE_LOG("[RED] oe::EnableCrashReport: no system crash report on the host (its own log only)"); }   /* r186 (04-2) */
HLE_FORCE("_ZN2nn2oe18DisableCrashReportEv", "system crash report switch; the host writes its own log", void, h_oe_DisableCrashReport, void) { OE_LOG("[RED] oe::DisableCrashReport: the host keeps writing its own log"); }   /* r186 (04-2) */
HLE_FORCE("_ZN2nn2oe16DisableRecordingEv", "video recording switch; the host has no system recording", void, h_oe_DisableRec, void) {}
// Silence the game's sound in system video captures (through am; FINAL FANTASY RESONANCE imports both): the host records nothing
HLE_FORCE("_ZN2nn2oe13MuteRecordingEv", "mute the sound of system video recording; the host has no system recording", void, h_oe_MuteRec, void) {}
HLE_FORCE("_ZN2nn2oe15UnmuteRecordingEv", "unmute the sound of system video recording; the host has no system recording", void, h_oe_UnmuteRec, void) { OE_LOG("[RED] oe::UnmuteRecording: the host has no system recording"); }   /* r185 (04-1) */
HLE_FORCE("_ZN2nn2oe16EnableScreenShotEv", "screenshot switch; the host has no system screenshot", void, h_oe_EnableShot, void) { OE_LOG("[RED] oe::EnableScreenShot: the host has no system screenshot to enable"); }   /* r185 (04-1) */
HLE_FORCE("_ZN2nn2oe17DisableScreenShotEv", "screenshot switch; the host has no system screenshot", void, h_oe_DisableShot, void) {}
// Super Mario Odyssey: HOME button blocking around its own menus, screenshot orientation, and the auto-sleep query (all through am)
HLE_FORCE("_ZN2nn2oe23BeginBlockingHomeButtonEv", "temporarily block the HOME button (through am); the host has no HOME button", void, h_oe_BlockHome, void) { OE_LOG("[RED] oe::BeginBlockingHomeButton: the host has no HOME button to block"); }   /* r186 (04-3) */
HLE_FORCE("_ZN2nn2oe21EndBlockingHomeButtonEv", "restore the HOME button (through am)", void, h_oe_UnblockHome, void) { OE_LOG("[RED] oe::EndBlockingHomeButton: the host has no HOME button"); }   /* r186 (04-3) */
HLE_FORCE("_ZN2nn2oe29SetScreenShotImageOrientationENS_5album16ImageOrientationE", "screenshot orientation (through am); the host has no system screenshot", void, h_oe_ShotOrient, int o) { (void)o; OE_LOG("[RED] oe::SetScreenShotImageOrientation: the host has no system screenshot, orientation not kept"); }   /* r185 (04-1) */
// DRAGON QUEST XI S: auto-sleep disabled sections (through am). The host never sleeps the device; the query reports whether a section is open, as the applet does
static _Atomic int g_nosleep;
HLE_FORCE("_ZN2nn2oe29BeginAutoSleepDisabledSectionEv", "open an auto-sleep disabled section (through am); the host never auto-sleeps, counted for the query", void, h_oe_NoSleepBegin, void) {
    /* r182 (04-3): ++ sin cota sobre int con signo era UB tras ~2^31
     * secciones sin cerrar. Saturar con CAS como el End acota abajo. */
    int cur = atomic_load(&g_nosleep);
    while (cur < 0x3fffffff && !atomic_compare_exchange_weak(&g_nosleep, &cur, cur + 1)) {}
}
HLE_FORCE("_ZN2nn2oe27EndAutoSleepDisabledSectionEv", "close an auto-sleep disabled section (through am)", void, h_oe_NoSleepEnd, void) {
    /* r108: if+-- sin CAS: dos cierres a la vez con el contador a 1 lo
     * dejaban en -1 y la siguiente sección abierta leía «ninguna». */
    int cur = atomic_load(&g_nosleep);
    while (cur > 0 && !atomic_compare_exchange_weak(&g_nosleep, &cur, cur - 1)) {}
}
HLE_FORCE("_ZN2nn2oe19IsAutoSleepDisabledEv", "whether an auto-sleep disabled section is open", unsigned, h_oe_NoSleepQ, void) { return g_nosleep > 0; }
HLE_FORCE("_ZN2nn2oe37IsUserInactivityDetectionTimeExtendedEv", "whether the application requested an inactivity extension", unsigned, h_oe_InactivityExtQ, void) { return g_inactivity_mode != 0; }
// Super Smash Bros. Ultimate (build 21450C647B8C5940): the Sound Test scene (Vault > Sounds) switches the handheld screen's backlight for "listen with the screen off" and sets how the TV's power follows
// the console, all through am. With oe::Initialize taken over there is no applet proxy: the SDK's own SwitchLcdBacklightOn read through 0 at sdk+0x32daa0 as the scene was built. The host never turns the screen off
HLE_FORCE("_ZN2nn2oe20SwitchLcdBacklightOnEv", "handheld screen backlight on (through am); the host never turns the screen off", void, h_oe_LcdOn, void) {}
HLE_FORCE("_ZN2nn2oe21SwitchLcdBacklightOffEv", "handheld screen backlight off (through am); the host never turns the screen off", void, h_oe_LcdOff, void) { OE_LOG("[RED] oe::SwitchLcdBacklightOff: the host never turns the screen off"); }   /* r186 (04-3): apagar mudo; encender ya se cumple */
HLE_FORCE("_ZN2nn2oe27SetTvPowerStateMatchingModeENS0_24TvPowerStateMatchingModeE", "whether the TV's power follows the console's (through am); the host has no TV link", void, h_oe_TvPowerMatch, int mode) { (void)mode; OE_LOG("[RED] oe::SetTvPowerStateMatchingMode: the host has no TV link, mode not kept"); }   /* r186 (04-3) */
HLE_FORCE_BIG("_ZN2nn2oe28RequestToRelaunchApplicationEv", "the game asks the system to start it again (through am): the host has no relaunch, the call is logged and ignored", void, h_oe_Relaunch, void) {
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] oe: RequestToRelaunchApplication called: ignored (the host does not start the game again)");
}
// Hyrule Warriors: Age of Calamity (SDK 9.6.0, main+0x8d1238): the copyright frame buffer, an overlay the system draws only into screenshots and recordings. The SDK hands the buffer to am as transfer memory
// (svcCreateTransferMemory, then a null applet proxy). The host has no system capture, so it keeps nothing
HLE_FORCE("_ZN2nn2oe30InitializeCopyrightFrameBufferEPvm", "copyright overlay buffer (for screenshots / recording, through am); the host has no system screenshot", void, h_oe_CopyrightInit, void *buf, size_t n) { OE_LOG("[RED] oe::InitializeCopyrightFrameBuffer: the host has no system capture, the overlay buffer is not kept%s", buf && n ? "" : " (no buffer)"); }   /* r185 (04-2): familia muda, tambien sin buffer */
HLE_FORCE("_ZN2nn2oe17SetCopyrightImageEPKvmiiiiNS0_16WindowOriginModeE", "copyright overlay image; the host has no system screenshot", void, h_oe_CopyrightImage, const void *p, size_t n, int x, int y, int w, int h, int origin) { (void)x; (void)y; (void)w; (void)h; (void)origin; OE_LOG("[RED] oe::SetCopyrightImage: the host has no system capture, the overlay image is not kept%s", p && n ? "" : " (no image)"); }   /* r185 (04-2) */
HLE_FORCE("_ZN2nn2oe22SetCopyrightVisibilityEb", "copyright overlay visibility; the host has no system screenshot", void, h_oe_CopyrightVisible, int on) { if (on & 0xff) OE_LOG("[RED] oe::SetCopyrightVisibility on: the host has no system capture to show it in"); }   /* r185 (04-2): mostrar mudo; ocultar ya se cumple */

// OperationMode: 0 Handheld, 1 Console; PerformanceMode: 0 Normal, 1 Boost (one-to-one with the operation mode)
HLE_FORCE("_ZN2nn2oe16GetOperationModeEv", "operation mode query; a fixed value from DM_OPMODE", int, h_oe_GetOpMode, void) { return opmode(); }
// Profile perf_mode boost: Boost whatever the operation mode, a combination a Switch 1 never reports, so a profile choice and not a default. Rhythm Heaven Groove keeps one flag per mode
//   (main+0xa764 / main+0xa784): console means a TV, which gets a latency calibration (main+0x20d0, scene script main+0x4c0820), and Boost alone picks its 1920x1080 draw size
//   (table main+0xada6d0, else 1280x720). Handheld with Boost: no TV calibration on a phone, full-size drawing
HLE_FORCE("_ZN2nn2oe18GetPerformanceModeEv", "performance mode query; same as the operation mode (profile perf_mode boost: Boost)", int, h_oe_GetPerfMode, void) {
    return DM_GAME_PERF_BOOST ? 1 : opmode();
}
// SDK 11 calls of Monster Hunter Rise: the CPU overclock query reads an apm session the host never opened (null read in sdk+0x35258 at the start of nnMain, main+0x6bc8650);
// the default display resolution is the TV's (1080p docked) or the panel's (720p handheld) and only changes with the operation mode
// Taiko Risshiden V DX (SDK 12.3.3) turns it on in nnMain (main+0x2e1e4c): the setter goes through the same apm session (null read at sdk+0x362b8). The host does not scale clocks;
// the query reports what was set, as apm does
static _Atomic unsigned char g_cpu_oc;   /* r122 (04-9): estado plano entre hilos HLE */
HLE_FORCE("_ZN2nn2oe21IsCpuOverclockEnabledEv", "CPU overclock state (through apm): what SetCpuOverclockEnabled set, off at start", unsigned, h_oe_CpuOc, void) { return atomic_load(&g_cpu_oc); }
HLE_FORCE("_ZN2nn2oe22SetCpuOverclockEnabledEb", "CPU overclock switch (through apm); the host does not scale clocks", void, h_oe_SetCpuOc, unsigned on) { atomic_store(&g_cpu_oc, (unsigned char)((on & 0xff) != 0)); }   /* r178 (04-7): el getter devolvia el byte crudo (2), no un bool */
// Switch 2 SDKs: the graphics scale, which the SDK takes from am's IGraphicsScalingParametersFunctions (a session the host never opened: null read in
// oe::GetGraphicsScalingParameters). The SDK maps the parameter's first word 10 / 20 / 30 to scale 0 / 1 / 2. Donkey Kong Bananza keeps it as a quality tier: a byte of its graphics
// settings (+0x1c7, main+0x549348, next to the handheld flag it takes from the operation mode at +0x1c4), and an index into {3, 12, 16} (main+0x1d1a604) whose value less 3 (0, 9, 13)
// goes to a renderer parameter (main+0x549614). Which tier the console reports in which mode is not measured: the host answers 0 handheld and 1 console, following the operation mode.
// Mario Kart World sizes its 3D scenes by it (its display state takes it at main+0x8728f4 in 1.8.0): handheld scale 0 draws 1920x1080, console scale 1 2048x1152 of its 3840x2160
// window, scale 2 smaller still, and its final composite stretches the scene to the window. DM_GRAPHICS_SCALE=0, 1 or 2 answers that scale in every mode (the launcher's lower
// resolution on a phone GPU); GetGraphicsScalingParameters answers the matching 10 / 20 / 30, so the SDK's two queries agree
// The setting is runtime state like the operation mode: the launcher's in-game panel changes it while the game runs (nxhost_graphics_mode_set, below)
static _Atomic int g_gfx_scale = -1;   // -1 not read yet, 0-2 DM_GRAPHICS_SCALE (or the panel's), 3 following the operation mode
static int gfx_setting(void) {
    int v = g_gfx_scale;
    if (v < 0) {
        size_t en; const char *e = oe_env_trim(getenv("DM_GRAPHICS_SCALE"), &en);   /* r141 (04-3): recorte y sin ecoar el valor crudo */
        if (en == 1 && *e >= '0' && *e <= '2') { v = *e - '0'; LOG("oe: graphics scale %d in every operation mode (DM_GRAPHICS_SCALE)", v); }
        else { if (en) LOG("[RED] DM_GRAPHICS_SCALE: must be 0, 1 or 2; the scale follows the operation mode"); v = 3; }
        int exp = -1; atomic_compare_exchange_strong(&g_gfx_scale, &exp, v); v = g_gfx_scale;
    }
    return v;
}
static int gfx_scale_of(int setting, int mode) { return setting < 3 ? setting : mode == 1; }
static int gfx_scale(void) { return gfx_scale_of(gfx_setting(), opmode()); }
HLE_FORCE("_ZN2nn2oe23GetCurrentGraphicsScaleEv", "graphics scale (Switch 2, through am): 0 handheld, 1 console (DM_GRAPHICS_SCALE or the in-game panel: 0-2 in every mode)", int, h_oe_GfxScale, void) { return gfx_scale(); }
HLE_FORCE("_ZN2nn2oe28GetGraphicsScalingParametersEv", "graphics scaling parameters (Switch 2, through am): 10 / 20 / 30 for graphics scale 0 / 1 / 2", unsigned, h_oe_GfxScaleParams, void) { return 10u * (gfx_scale() + 1); }
HLE_FORCE("_ZN2nn2oe42SetGraphicsScaleChangedNotificationEnabledEb", "graphics scale change notification switch (Switch 2, through am): message 300",
          void, h_oe_GfxScaleNotify, unsigned on) { g_ntf_gfxscale = on & 0xff; }
// Default display resolution change events the game asked for (GetDefaultDisplayResolutionChangeEvent): signalled when an operation mode change changes the resolution
#define DEFRES_EV 4
static void *g_defres_ev[DEFRES_EV]; static int g_defres_n; static pthread_mutex_t g_defres_mu = PTHREAD_MUTEX_INITIALIZER;   // r103: registro/señal sin lock
// Operation mode and graphics scale changes, as the console makes them (docking, the system's graphics settings): the whole new state first, then one notification per query
// whose answer changed (30 and 31 for the mode, 300 for the scale), each only when the game turned it on, so a game that re-queries on the first one already sees all of it.
// m -1 keeps the mode; scale -2 keeps the setting, 3 follows the mode, 0-2 holds that scale in every mode.
__attribute__((weak)) void dm_hid_opmode_changed(void) {}   // hle_hid.c; the weak default is for builds without it (the unit tests that include this file)
static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;   // two producers (the panel, an overheat downgrade) do not interleave their read and store
static void oe_state_set(int m, int scale) {
    pthread_mutex_lock(&g_state_lock);
    int om = opmode(), os = gfx_setting(), nm = m < 0 ? om : m == 1 ? 1 : 0, ns = scale == -2 ? os : scale < 0 || scale > 2 ? 3 : scale;   // r87: a panel/script mode outside 0/1 reached the game as-is
    int scale_changed = gfx_scale_of(ns, nm) != gfx_scale_of(os, om);
    g_opmode = nm; g_gfx_scale = ns;
    pthread_mutex_unlock(&g_state_lock);
    if (nm != om) LOG("oe operation mode %d → %d", om, nm);
    if (ns != os) LOG("oe: graphics scale setting %d → %d (3: following the operation mode), the game's scale %d", os, ns, gfx_scale_of(ns, nm));
    if (nm != om) {
        if (g_ntf_opmode) mq_push(MSG_OPMODE);
        if (g_ntf_perfmode && !DM_GAME_PERF_BOOST) mq_push(MSG_PERFMODE);   // the performance mode follows the operation mode (profile perf_mode boost: always Boost, it does not change)
        void *evs[DEFRES_EV]; pthread_mutex_lock(&g_defres_mu); int n = g_defres_n; memcpy(evs, g_defres_ev, sizeof evs); pthread_mutex_unlock(&g_defres_mu); for (int i = 0; i < n; i++) hle_signal_system_event(evs[i]);
        dm_hid_opmode_changed();   // player 1's controller moves between No1 and Handheld with the mode: the style events fire, as on the console
    }
    if (scale_changed && g_ntf_gfxscale) mq_push(MSG_GFXSCALE);
}
// The launcher's in-game panel (Game resolution while the game runs, Native.graphicsModeSet): the graphics scale and operation mode of the choice's graphics_scale row
// (Profile.resolutionLive), set together with one round of notifications. scale -1 follows the mode and m -1 is the profile's op_mode: both -1 is what a start without the lines
// gives (Original without a row)
__attribute__((visibility("default"))) void nxhost_graphics_mode_set(int scale, int m) {
    LOG("main: Game resolution from the launcher's in-game panel: graphics scale %d, operation mode %d (-1: the game's own)", scale, m);
    oe_state_set(m < 0 ? DM_GAME_OPMODE : m, scale < 0 ? 3 : scale);
}
// The frame length the game aims at (Switch 2 SDKs): oe::SetGraphicsTargetFrameRate maps up to 59 fps to mode 1, up to 119 to mode 2 and above to mode 3, SetGraphicsTargetFrameRateAuto
// to mode 0, and both call this, which locks the gs graphics server's context and sends it the mode. The host has no graphics server (nv::InitializeGraphics), so the context is null and
// the lock crashed: Hyrule Warriors: Age of Imprisonment sets 60 / its present interval at boot (main+0x1e5d244). The host paces by the window's present interval, so the mode is only noted
HLE_FORCE_BIG("_ZN2nn2gs3sdk26SetGraphicsFrameLengthModeENS1_23GraphicsFrameLengthModeE", "target frame length (Switch 2, gs): noted; the host paces by the present interval",   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
          void, h_gs_FrameLength, int mode) {
    /* r182 (04-4): un modo fuera de 0..3 se guardaba en last y se
     * logueaba como valido, consumiendo el cambio. Fuera de dominio:
     * rojo acotado y last intacto. */
    if (mode < 0 || mode > 3) { OE_LOG("[RED] gs: graphics frame length mode %d is outside 0..3: dropped", mode); return; }
    static _Atomic int last = -1; if (atomic_exchange(&last, mode) != mode) LOG("gs: graphics frame length mode %d (0 auto, 1 30 fps, 2 60 fps, 3 120 fps)", mode);   /* r122 (04-9) */
}
HLE_FORCE("_ZN2nn2oe27GetDefaultDisplayResolutionEPiS1_", "default display resolution: 1920x1080 docked, 1280x720 handheld", void, h_oe_DefRes, int *w, int *h) {
    int con = opmode() == 1, vw = con ? 1920 : 1280, vh = con ? 1080 : 720;
    /* r182 (04-9): un out nulo se saltaba en silencio (el no
     * escribible ya se decia desde r160). Mismo log acotado. */
    if (!w) OE_LOG("[RED] oe::GetDefaultDisplayResolution: the width out is null");
    else if (plat_mem_write((uint64_t)(uintptr_t)w, &vw, sizeof vw)) OE_LOG("[RED] oe::GetDefaultDisplayResolution: the width out is not writable");   /* r122 (04-9): outs guest en sitio; r160 (04-4): outs mudos */
    if (!h) OE_LOG("[RED] oe::GetDefaultDisplayResolution: the height out is null");
    else if (plat_mem_write((uint64_t)(uintptr_t)h, &vh, sizeof vh)) OE_LOG("[RED] oe::GetDefaultDisplayResolution: the height out is not writable");
}
HLE_FORCE_BIG("_ZN2nn2oe38GetDefaultDisplayResolutionChangeEventEPNS_2os11SystemEventE", "default display resolution change event: signalled when the operation mode changes",   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
          void, h_oe_DefResEv, void *ev) {
    if (!ev) return;   /* r160 (04-5): evento nulo ocupaba un slot de 4 y se senalaba despues */
    if (!hle_bind_system_event(ev, 1)) return;   /* r245 (04-1): sin vinculo no ocupa slot ni se senala en falso */   // Horizon's event is EventClearMode_AutoClear: TryWaitSystemEvent consumes the signal without a separate ClearSystemEvent
    pthread_mutex_lock(&g_defres_mu);
    for (int i = 0; i < g_defres_n; i++) if (g_defres_ev[i] == ev) { pthread_mutex_unlock(&g_defres_mu); return; }
    if (g_defres_n < DEFRES_EV) g_defres_ev[g_defres_n++] = ev;
    else OE_LOG("[RED] oe: more than %d default display resolution change events; the later ones are not signalled", DEFRES_EV);   /* r160 (04-5): log por llamada guest */
    pthread_mutex_unlock(&g_defres_mu);
}
HLE_FORCE("_ZN2nn2oe40SendServerMaintenanceOverlayNotificationENS_4time9PosixTimeES2_", "server maintenance overlay (through am); the host has no system overlay", void, h_oe_MaintOverlay, int64_t a, int64_t b) { (void)a; (void)b; OE_LOG("[RED] oe::SendServerMaintenanceOverlayNotification: the host has no system overlay, the notice is not shown"); }   /* r186 (04-1) */
// apm performance configurations: Normal 0x00010000 (CPU 1020 / GPU 384 / EMC 1600 MHz, the handheld default), Boost 0x00010001 (GPU 768 MHz, the docked default)
HLE_FORCE("_ZN2nn2oe27GetPerformanceConfigurationENS0_15PerformanceModeE", "query the CPU/GPU clock config (through apm); reports the default for the mode", int, h_oe_GetPerfCfg, int mode) { if (mode != 0 && mode != 1) OE_LOG("[RED] oe::GetPerformanceConfiguration mode %d: not a known mode, answering Normal anyway", mode);   /* r206 (04-5): modo inventado caia a Normal mudo */ return mode == 1 ? 0x00010001 : 0x00010000; }
HLE_FORCE("_ZN2nn2oe24SetAlbumImageOrientationENS_5album16ImageOrientationE", "screenshot orientation (through am); the host has no system screenshot", void, h_oe_AlbumOrient, int o) { (void)o; OE_LOG("[RED] oe::SetAlbumImageOrientation: the host has no system screenshot, orientation not kept"); }   /* r185 (04-3) */
// The Great Ace Attorney Chronicles (SDK 10), first thing in nnMain (main+0x6b188c): the SDK's version asks am through the applet proxy the host never made (null read at sdk+0x338070)
HLE_FORCE("_ZN2nn2oe34DisableAlbumImageTakenNotificationEv", "screenshot-taken notifications (through am); the host takes no system screenshots", void, h_oe_AlbumNotifyOff, void) {}
// Enable uses the same am application proxy (SDK 13.3.5 sdk+0x36ec50); the host produces no system-album notifications.
// Xenoblade Chronicles 3 (SDK 12.3.9) enables this at main+0x127fac4;
// the SDK otherwise dereferences the absent am SelfController at sdk+0x33b0f0.
// As with Disable, there is no producer: the host has no Horizon album captures.
HLE_FORCE("_ZN2nn2oe33EnableAlbumImageTakenNotificationEv", "screenshot-taken notifications (through am); the host takes no system screenshots", void, h_oe_AlbumNotifyOn, void) { OE_LOG("[RED] oe::EnableAlbumImageTakenNotification: the host takes no system screenshots, no notification will come"); }   /* r185 (04-3): activar mudo; desactivar ya se cumple */
HLE_FORCE("_ZN2nn2oe24IsInStoreDemoModeEnabledEv", "retail store demo mode (through am); never", unsigned, h_oe_StoreDemo, void) { OE_LOG("[RED] oe::IsInStoreDemoModeEnabled: no store demo mode on the host, answering never anyway"); return 0; } /* r187 (04-10) */
HLE_FORCE_BIG("_ZN2nn2oe27SetPerformanceConfigurationENS0_15PerformanceModeEi", "set the CPU/GPU clock config; the host does not scale clocks", void, h_oe_SetPerfCfg, int mode, int cfg) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("oe::SetPerformanceConfiguration mode=%d cfg=%#x (ignored)", mode, cfg); }   /* r156 (04-4): log por llamada */
}

// Scripted state changes (verify lifecycle / overheat downgrade / a graphics scale change without a window): DM_OE_SCRIPT="focus=3@10,focus=1@20,opmode=0@30,gscale=2@40" (second N;
// gscale=-1 follows the operation mode again); bg=1 / bg=0 run the whole background round trip (see script_bg)
// Time counts from the game's first notification fetch. Coexists with front end calls.
#include <unistd.h>
// bg=1 / bg=0: the whole "to background / back to foreground" sequence, in the same order as the scene lifecycle in front_ios.m (resign active -> enter background; enter foreground -> become active), minus the audio session reset iOS does on returning.
// Used to reproduce "after going to the background and back" problems on the Mac (audio take-over and resume, guest clock freeze, graphics suspend); to imitate the process being suspended as well, send dmhost SIGSTOP / SIGCONT between the two items
static void script_bg(int on) {
    /* r300 (04-1): sin nivel propio, «bg=1@10,bg=1@20,bg=0@30»
     * sumaba dos veces al contador de dm_gfx_suspend (varios
     * duenos, nvn_present.c) y el unico bg=0 dejaba la puerta
     * grafica cerrada para siempre; y un bg=0 sin bg=1 previo
     * restaba el suspend del fondo real y abria la puerta en
     * fondo. Gemelo del fallo que el front ya guarda con su
     * focus_bg: solo la transicion de este guion toca la
     * secuencia. Audio/freeze/foco ya eran por nivel/motivo. */
    static _Atomic int nivel;
    if (atomic_exchange(&nivel, on) == on) return;
    if (on) { dm_focus_set(2); dm_focus_set(3); dm_audio_suspend(1); guest_clock_freeze_for(1, 1); dm_gfx_suspend(1); }
    else { dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); dm_audio_suspend(0); dm_focus_set(2); dm_focus_set(1); }
}
static char *oe_trim(char *t) {   /* r145 (04-6): espacios/CRLF de env.txt alrededor de entrada/clave/valor/segundos */
    while (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n') t++;
    size_t n = strlen(t);
    while (n && (t[n - 1] == ' ' || t[n - 1] == '\t' || t[n - 1] == '\r' || t[n - 1] == '\n')) t[--n] = 0;
    return t;
}
static void *oe_script(void *arg) {
    char *buf = arg; uint64_t t0 = now_ns();
    /* r122 (04-9): sscanf %d con enorme era UB, basura tras los
     * segundos valia, valores fuera de rango llegaban a dm_focus_set
     * (die tras la espera) o se normalizaban en silencio, y las
     * comas dobles se colapsaban. Exacto por clave antes de esperar.
     * r145 (04-6): entrada invalida de env.txt era die() en este
     * hilo ecoando el token crudo (ESC forjaba el log); ahora se
     * abandona el guion con linea roja sin eco y el juego sigue. */
    for (char *tok = buf;;) {
        char *comma = strchr(tok, ','); if (comma) *comma = 0;
        tok = oe_trim(tok);
        if (!*tok && !comma) break;   // solo-espacios = no puesto
        char *eq = strchr(tok, '='), *at_sign = eq ? strchr(eq + 1, '@') : NULL;
        if (!*tok || !eq || !at_sign) goto bad;
        *eq = 0; *at_sign = 0;
        const char *key = oe_trim(tok), *vs = oe_trim(eq + 1), *ss = oe_trim(at_sign + 1);
        int lo, hi;
        if (!strcmp(key, "focus")) { lo = 1; hi = 3; }
        else if (!strcmp(key, "opmode") || !strcmp(key, "bg")) { lo = 0; hi = 1; }
        else if (!strcmp(key, "gscale")) { lo = -1; hi = 2; }
        else goto bad;
        const char *p = vs; int neg = *p == '-'; if (neg) p++;
        if (!*p) goto bad;
        long mag = 0;
        for (; *p >= '0' && *p <= '9'; p++) { mag = mag * 10 + (*p - '0'); if (mag > 1000) goto bad; }
        int v = neg ? -(int)mag : (int)mag;
        if (*p || v < lo || v > hi) goto bad;
        if (!((*ss >= '0' && *ss <= '9') || (*ss == '.' && ss[1] >= '0' && ss[1] <= '9')) || strchr(ss, 'x') || strchr(ss, 'X'))
            goto bad;
        char *end = NULL; errno = 0;
        double at = strtod(ss, &end);
        if (errno || !end || *end || !isfinite(at) || at < 0 || at > 604800) goto bad;   /* r37: NaN/negativo/enorme a uint64 era UB */
        uint64_t due = t0 + (uint64_t)(at * 1e9);
        for (uint64_t now; (now = now_ns()) < due; ) { uint64_t left_us = (due - now) / 1000; usleep(left_us > 500000 ? 500000 : (useconds_t)(left_us ? left_us : 1)); }   /* r37: useconds_t truncaba esperas > ~4294 s y aplicaba antes de tiempo */
        if (!strcmp(key, "focus")) dm_focus_set(v);
        else if (!strcmp(key, "opmode")) dm_set_opmode(v);
        else if (!strcmp(key, "gscale")) oe_state_set(-1, v < 0 ? 3 : v);   // 0-2, or -1: follow the operation mode again
        else script_bg(v);
        if (!comma) break;
        tok = comma + 1;
    }
    free(buf);
    return NULL;
bad:
    LOG("[RED] DM_OE_SCRIPT: entry should be key=value@seconds (focus/opmode/gscale/bg, 0..604800); script abandoned");
    free(buf);
    return NULL;
}
static void oe_script_start(void) {
    const char *e = getenv("DM_OE_SCRIPT"); if (!e) return;
    /* r199 (04-9): strdup y el recorte de cada entrada escaneaban
     * un env enorme entero, y las entradas no tenian cota. Un guion
     * de diagnostico cabe en 8192; pasado eso, abandonado en rojo
     * como una entrada invalida. */
    size_t strnlen(const char *, size_t);
    if (strnlen(e, 8192 + 257) > 8192 + 256) { LOG("[RED] DM_OE_SCRIPT: too long; script abandoned"); return; }
    char *copy = strdup(e); if (!copy) { LOG("[RED] DM_OE_SCRIPT: no memory; script abandoned"); return; }   /* r145 (04-6): diagnostico sin memoria/hilo = sin guion, no die(); r264 (04-3): pero no en silencio, el guion pedido no corria y nada lo decia */
    pthread_t th; int oe_err = pthread_create(&th, NULL, oe_script, copy); if (oe_err) { LOG("[RED] DM_OE_SCRIPT: cannot start its thread (error %d); script abandoned", oe_err); free(copy); return; }
    pthread_detach(th);
}
static pthread_once_t g_oe_once = PTHREAD_ONCE_INIT;

HLE_FORCE("_ZN2nn2oe20GetCurrentFocusStateEv", "foreground / background state; the front end's dm_focus_set, out of focus while a library applet is open", int, h_oe_GetFocus, void) { return atomic_load(&g_seen); }
HLE_FORCE_BIG("_ZN2nn2oe20SetFocusHandlingModeENS0_17FocusHandlingModeE", "focus handling mode; 1 and 2 get focus notifications, 0 and 3 none (see g_focus_mode)", void, h_oe_SetFocusMode, int m) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    /* r156 (04-4): modo fuera de 0..3 se guardaba y focus_notifies lo trataba como notificar; y log por llamada */ if (m < 0 || m > 3) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] oe::SetFocusHandlingMode %d: not a mode (0..3), ignored", m); return; } atomic_store(&g_focus_mode, m); { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("oe::SetFocusHandlingMode %d (%s)", m, focus_notifies() ? "focus notifications" : "suspended out of focus, no focus notifications"); }
}

// Notification: returns bool (w0), the host has no system notifications
HLE_FORCE_BIG("_ZN2nn2oe25TryPopNotificationMessageEPj", "system notification queue; front end state changes are queued", unsigned, h_oe_TryPopMsg, uint32_t *msg) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    if (!msg) return 0;   // r87: *msg written (and logged) unchecked when a message was queued
    pthread_once(&g_oe_once, oe_script_start);
    /* r117 (04-5): *msg guest en sitio bajo el lock: un msg no
     * escribible perdia el mensaje y tumbaba el host. Copia acotada
     * bajo el mismo lock y solo se consume si llego. */
    uint32_t v = 0; int ok = 0;
    pthread_mutex_lock(&g_mq_lock);
    if (g_mqn > 0 && !plat_mem_write((uint64_t)(uintptr_t)msg, &g_mq[g_mqh], sizeof v)) {
        v = g_mq[g_mqh]; g_mqh = (g_mqh + 1) % MQ; g_mqn--; ok = 1;
    }
    pthread_mutex_unlock(&g_mq_lock);
    if (ok) LOG("oe notification popped by the game: %u", v);   // state changes are rare, printing each one does not flood the log
    mq_ev_sync();   // signalled again while notifications remain, cleared when the queue is empty (also a signal left behind by a pop that found it empty)
    return ok;
}
// The blocking form (Link's Awakening pops on a thread of its own, main+0xfa1ff8): the SDK's version waits on the system event oe::Initialize would have created,
// and the host's oe::Initialize is a no-op, so it aborted on an uninitialized event. Wait for the host queue instead, then take the message the Try path's way
HLE_FORCE_BIG("_ZN2nn2oe22PopNotificationMessageEv", "system notification queue (blocking); waits on the host queue", uint32_t, h_oe_PopMsg, void) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    pthread_once(&g_oe_once, oe_script_start);   // DM_OE_SCRIPT also for games that only pop this way (Mario Kart 8 Deluxe): the wait below reaches the Try path only once a notification is queued
    uint32_t m = 0;
    for (;;) {
        pthread_mutex_lock(&g_mq_lock);
        while (!g_mqn) {
            dm_thread_native_wait(1);
            pthread_cond_wait(&g_mq_cond, &g_mq_lock);
            // leave the native wait without holding g_mq_lock so a thread paused while waiting parks for resume without blocking notifications
            pthread_mutex_unlock(&g_mq_lock);
            dm_thread_native_wait(0);
            pthread_mutex_lock(&g_mq_lock);

        }
        pthread_mutex_unlock(&g_mq_lock);
        if (h_oe_TryPopMsg(&m)) return m;   // another thread may have taken it in between: wait again
    }
}
HLE_FORCE("_ZN2nn2oe27GetNotificationMessageEventEv", "notification event: the host's auto-clear SystemEvent, signalled while the queue holds notifications", void *, h_oe_GetMsgEv, void) {
    pthread_once(&g_oe_once, oe_script_start);   // DM_OE_SCRIPT also for games that wait on the event and pop only once it fires (Monster Hunter Rise)
    if (!atomic_load(&g_mq_ev_on) && hle_bind_system_event(g_mq_ev, 1)) { atomic_store(&g_mq_ev_on, 1); mq_ev_sync(); }   // bound on the game's thread (it runs SDK code); r245 (04-1): sin vinculo no se marca, la siguiente llamada reintenta
    return g_mq_ev;
}
// bool arguments: Switch callers do not extend them, declared as unsigned and only the low 8 bits are looked at
HLE_FORCE("_ZN2nn2oe28SetResumeNotificationEnabledEb", "resume notification switch; the host expresses resume as focus notification 15", void, h_oe_SetResumeNtf, unsigned on) { if (!(on & 0xff)) OE_LOG("[RED] oe::SetResumeNotificationEnabled off: ignored by the host (resume still arrives as focus notification 15)"); }   /* r185 (04-10, sospecha): apagar se ignoraba en silencio; no consta que focus 15 sea la notificacion de resume, no cambia el comportamiento */
HLE_FORCE("_ZN2nn2oe42SetOperationModeChangedNotificationEnabledEb", "operation mode change notification switch", void, h_oe_SetOpModeNtf, unsigned on) { g_ntf_opmode = on & 0xff; }
HLE_FORCE("_ZN2nn2oe44SetPerformanceModeChangedNotificationEnabledEb", "performance mode change notification switch", void, h_oe_SetPerfModeNtf, unsigned on) { g_ntf_perfmode = on & 0xff; }

// The Horizon language code (nn::settings::LanguageCode, the 18 of nn::settings::Language, Polish and Thai) for a language tag: one of those codes in any letter case, or a BCP-47 style
// tag as a phone or a player writes it (fr-FR, de_DE, es-MX, pt-PT, zh-TW, zh-Hant-HK). A tag the console has no language for gets en-US, and 0 is returned (1 for a
// code it knows). Before, DM_LANG went to the game as typed, and fr-FR, which no game knows, fell back to the game's own first language (Japanese in Mario Kart World)
static int dm_lang_code(const char *tag, char out[8]) {
    char t[32] = {0}; size_t n = 0;
    for (; tag && tag[n] && n < sizeof t - 1; n++) t[n] = tag[n] == '_' ? '-' : (char)tolower((unsigned char)tag[n]);
    char lang[4] = {0}, script[5] = {0}, region[4] = {0};
    const char *p = t; int part = 0;
    while (*p) {   // the subtags: language, then a script (4 letters) and a region (2 letters or 3 digits), each optional
        const char *q = strchr(p, '-'); size_t len = q ? (size_t)(q - p) : strlen(p);
        /* r141 (04-3): un subtag con basura ("en-!!!") se guardaba
         * como region y salia en-GB como si fuera un tag valido. */
        int alnum = len > 0;
        for (size_t i = 0; i < len; i++) if (!((p[i] >= 'a' && p[i] <= 'z') || (p[i] >= '0' && p[i] <= '9'))) alnum = 0;
        if (!alnum) { lang[0] = 0; break; }
        /* r279 (04-1): tras el singleton de extension BCP-47
         * («es-u-nu-latn», «fr-u-ca-gregory» de una linea manual)
         * ya no hay escritura ni region: su valor de dos letras
         * («nu»/«ca») se tomaba por region y mandaba el espanol
         * a Latinoamerica y el frances a Canada, como ya cortan
         * el telefono y su emision en Interruptores (r252/r255). */
        if (part > 0 && len == 1) break;
        int letters = 0, digits = 0;
        for (size_t i = 0; i < len; i++) if (p[i] >= 'a' && p[i] <= 'z') letters++; else digits++;
        if (part == 0) { if (len < 2 || len > 3 || digits) { lang[0] = 0; break; } memcpy(lang, p, len); }
        else if (len == 4 && letters == 4 && !script[0] && !region[0]) memcpy(script, p, 4);
        else if (((len == 2 && letters == 2) || (len == 3 && digits == 3)) && !region[0]) memcpy(region, p, len);
        part++; p += len; if (*p) p++;
    }
    const char *c = NULL;
    int r = !strcmp(region, "");
    if (!strcmp(lang, "ja")) c = "ja";
    else if (!strcmp(lang, "en")) c = r || !strcmp(region, "us") || !strcmp(region, "ca") || !strcmp(region, "ph") ? "en-US" : "en-GB";   // Horizon's two: American and British
    else if (!strcmp(lang, "fr")) c = !strcmp(region, "ca") ? "fr-CA" : "fr";
    else if (!strcmp(lang, "de")) c = "de";
    else if (!strcmp(lang, "it")) c = "it";
    else if (!strcmp(lang, "es")) c = r || !strcmp(region, "es") ? "es" : "es-419";   // Spain's, else Latin America's (es-MX, es-AR, es-US, es-419 ...)
    else if (!strcmp(lang, "nl")) c = "nl";
    else if (!strcmp(lang, "pt")) c = !strcmp(region, "br") ? "pt-BR" : "pt";
    else if (!strcmp(lang, "ru")) c = "ru";
    else if (!strcmp(lang, "ko")) c = "ko";
    else if (!strcmp(lang, "pl")) c = "pl";
    else if (!strcmp(lang, "th")) c = "th";   // Thai: after pl in the same SDK 21 table; Donkey Kong Bananza (1.1) carries THth messages   // Polish: SDK 21's settings table lists it after pt-BR; Ocarina of Time and Donkey Kong Bananza (1.1) carry EUpl messages
    else if (!strcmp(lang, "zh"))   // the script decides, else the region: Traditional for Taiwan, Hong Kong and Macao
        c = !strcmp(script, "hant") || (!script[0] && (!strcmp(region, "tw") || !strcmp(region, "hk") || !strcmp(region, "mo"))) ? "zh-Hant" : "zh-Hans";
    memset(out, 0, 8);
    strncpy(out, c ? c : "en-US", 7);
    return c != NULL;
}

// The language the game is given: DM_LANG through dm_lang_code (en-US when unset), logged once with what it was mapped from
static void dm_lang(char out[8]) {
    size_t en; const char *e = oe_env_trim(getenv("DM_LANG"), &en);   /* r141 (04-3): " es " caia a en-US */
    if (!en) { memset(out, 0, 8); strcpy(out, "en-US"); return; }
    char ebuf[64];
    if (en >= sizeof ebuf) { memset(out, 0, 8); strcpy(out, "en-US");
        static _Atomic int once_long;
        if (!atomic_exchange(&once_long, 1)) LOG("[RED] DM_LANG: no console language for it: en-US");
        return; }
    memcpy(ebuf, e, en); ebuf[en] = 0; e = ebuf;
    int ok = dm_lang_code(e, out);
    static _Atomic int once;   /* r125 (04-9) */
    if (!atomic_exchange(&once, 1)) {
        if (!ok) LOG("[RED] DM_LANG: no console language for it: en-US (the codes: ja, en-US, en-GB, fr, fr-CA, de, it, es, es-419, nl, pt, pt-BR, ru, ko, zh-Hans, zh-Hant, pl, th)");   /* r125 (04-9): el valor entero forjaba lineas */
        else if (strcmp(e, out)) LOG("language: DM_LANG is %s", out);   /* r125 (04-9) */
    }
}
// The same language as 1 + its index in Horizon's language list (nn::settings::Language, the order of set's available language codes; Eden's Settings::Language
// has the same order): what a companion's "msbt:" texts are read in (engine/peanuts/rt/peanuts_rt.h PnRtConfig.language). zh-CN and zh-TW are the list's
// older Chinese entries, which dm_lang_code never gives
int dm_lang_index(void) {
    static const char *const codes[] = {"ja", "en-US", "fr", "de", "it", "es", "zh-CN", "ko", "nl", "pt", "ru", "zh-TW", "en-GB", "fr-CA", "es-419", "zh-Hans", "zh-Hant", "pt-BR", "pl", "th"};
    char c[8]; dm_lang(c);
    for (int i = 0; i < (int)(sizeof codes / sizeof *codes); i++) if (!strcmp(c, codes[i])) return i + 1;
    return 2;
}

// nn::settings::LanguageCode = struct { char string[8]; }, 8 bytes returned by value in x0
HLE_FORCE("_ZN2nn2oe18GetDesiredLanguageEv", "system language query; value from DM_LANG", uint64_t, h_oe_GetLang, void) {
    char code[8];
    dm_lang(code);
    uint64_t v; memcpy(&v, code, 8);
    return v;
}

// The console's region (Animal Crossing: New Horizons 3.0.3): the SDK asks settings::system::GetRegionCode, which reaches set:sys. A region that fits the language the game is given:
// 0 Japan, 1 the Americas, 2 Europe, 4 Hong Kong / Taiwan / Korea (nn::settings::system::RegionCode; 3 Australia and 5 China are left out, no language points at them alone)
/* r240 (r238 01-5): la etiqueta DM_LANG ya trae la region del
 * telefono (en-AU, zh-CN, es-MX: Interruptores escribe la
 * preferencia entera y dm_lang_code la mapea igual); leerla
 * antes de deducirla del codigo, que mandaba Australia a
 * Europa y China a Hong Kong/Taiwan/Corea. Sin region en la
 * etiqueta (codigo de consola pelado) manda la deduccion de
 * siempre. Solo regiones inequivocas; el resto cae a ella. */
static int dm_region_from_tag(void) {   // -1: la etiqueta no dice region conocida
    size_t en; const char *e = oe_env_trim(getenv("DM_LANG"), &en);
    if (!e || en >= 64) return -1;
    /* r241 (01-5): la region se leia aunque dm_lang_code rechazara
     * la etiqueta (DM_LANG=xx-AU o en-!!!-AU de una linea manual:
     * idioma en-US con region Australia, pareja que ningun camino
     * produce). Solo etiqueta de idioma de consola valida. */
    { char ebuf[64], code[8]; memcpy(ebuf, e, en); ebuf[en] = 0;
      if (!dm_lang_code(ebuf, code)) return -1; }
    char t[64]; memcpy(t, e, en); t[en] = 0;
    char region[4] = {0};
    for (char *p = t; *p; p++) {
        if (*p == '_' || *p == '-') {
            char *q = p + 1; size_t len = strcspn(q, "-_");
            if (len == 1) break;   /* r279 (04-1): extension BCP-47, su valor no es region */
            if ((len == 2 || len == 3) && !region[0]) {
                int ok = 1;
                for (size_t i = 0; i < len; i++) { char c = (char)tolower((unsigned char)q[i]); if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) ok = 0; region[i] = c; }
                if (!ok) region[0] = 0;
            }
            p = q + len - 1;
        }
    }
    if (!region[0]) return -1;
    if (!strcmp(region, "jp")) return 0;
    if (!strcmp(region, "au") || !strcmp(region, "nz")) return 3;
    if (!strcmp(region, "cn")) return 5;
    if (!strcmp(region, "kr") || !strcmp(region, "tw") || !strcmp(region, "hk") || !strcmp(region, "mo")) return 4;
    static const char *const americas[] = {"us", "ca", "mx", "br", "ar", "cl", "co", "pe", "ve", "uy", "py", "bo", "ec", "gt", "cu", "do", "hn", "sv", "ni", "cr", "pa", "pr", "419", "bs", "jm", "tt", "bb", "bz", "gy", "sr", "ht", "ag", "lc", "vc", "gd", "dm", "kn", "aw", "cw", "sx", "bq", "gl", "fk", "gf", "mq", "gp", "bl", "mf", "pm", "vi"};   /* r279 (04-2): Caribe/Guyanas/Groenlandia inequivocos; en-JM y fr-HT caian a Europa por la deduccion del idioma */
    for (size_t i = 0; i < sizeof americas / sizeof *americas; i++) if (!strcmp(region, americas[i])) return 1;
    static const char *const europa[] = {"gb", "ie", "es", "fr", "de", "it", "nl", "pt", "ru", "pl", "be", "ch", "at", "se", "no", "dk", "fi", "cz", "sk", "hu", "gr", "tr", "ua", "ro", "bg", "hr", "si", "lt", "lv", "ee", "lu", "mt", "cy", "is", "al", "rs", "ba", "me", "mk", "md", "by", "ge", "am", "az", "kz", "ad", "li", "sm", "va", "mc", "gi", "fo", "gg", "je", "im", "ax", "sj"};   /* r279 (04-2): microestados/dependencias europeas; es-AD y es-MC caian a America */
    for (size_t i = 0; i < sizeof europa / sizeof *europa; i++) if (!strcmp(region, europa[i])) return 2;
    return -1;
}
HLE_FORCE_BIG("_ZN2nn2oe13GetRegionCodeEv", "console region (set:sys); from DM_LANG", int, h_oe_GetRegion, void) {   // on the big host stack, as it logs (Resident Evil 4 crashed going to Home: the log line ran a game thread off its stack)
    char e[8]; dm_lang(e);
    int r = dm_region_from_tag();   /* r240 (r238 01-5) */
    if (r < 0) r = !strncmp(e, "ja", 2) ? 0 : !strncmp(e, "ko", 2) || !strncmp(e, "zh", 2) ? 4 : !strcmp(e, "en-US") || !strcmp(e, "fr-CA") || !strcmp(e, "es-419") || !strcmp(e, "pt-BR") ? 1 : 2;
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("oe::GetRegionCode: %d for language %s", r, e);
    return r;
}

// Whether the console limits the game's own language choice: the SDK asks the am session at vtable +0x238, which the host does not open (oe::Initialize). Hyrule Warriors:
// Age of Imprisonment asks at boot (main+0x1af4504), after picking its language from GetDesiredLanguage. The host's language is DM_LANG alone and limits nothing
HLE_FORCE("_ZN2nn2oe26IsLanguageSelectionLimitedEv", "language selection limit (through am): none", unsigned, h_oe_LangLimited, void) { OE_LOG("[RED] oe::IsLanguageSelectionLimited: no am session on the host, answering no limit anyway"); return 0; } /* r187 (04-10) */

// nn::util::Uuid 16 bytes: a fixed local value (only used to tell devices apart locally, networking is cut)
HLE_FORCE("_ZN2nn2oe17GetPseudoDeviceIdEPNS_4util4UuidE", "pseudo device ID; a fixed host value", void, h_oe_GetDevId, uint8_t *uuid) {
    static const uint8_t k[16] = {0x78, 0x62, 0x6c, 0x00, 0x53, 0x57, 0x4e, 0x41, 0x54, 0x49, 0x56, 0x45, 0x31, 0x30, 0x30, 0x31};
    if (uuid && plat_mem_write((uint64_t)(uintptr_t)uuid, k, 16)) OE_LOG("[RED] oe::GetPseudoDeviceId: the uuid out is not writable");   // r87; r125 (04-9): uuid guest en sitio; r160 (04-4): out mudo
}
