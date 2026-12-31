// Networking (out of scope: online play/friends/store/cloud saves): all hooked up as "network unavailable", the game takes the offline branch.
// Cuts: nifm reports no network; socket only hooks up Initialize (returns success, creates no session), the rest of socket/ssl/friends are hooked up as failures when they come into use.
#include "hle.h"
#include "hle_coop.h"
#include <stdatomic.h>
#include <errno.h>
#include <pthread.h>
#include <time.h>

/* r94: guest out-pointers in this file were written in place: one at a
 * page end (or read-only) crashed the host instead of failing the call.
 * Copy out through plat_mem_write; 1 when the whole value landed. */
#define NET_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r162 (04-6/04-7): aviso/log por llamada guest acotado a 8 por sitio */
static int sk_out(void *dst, const void *src, size_t n) { return dst && !plat_mem_write((uint64_t)(uintptr_t)dst, src, n); }
/* r131 (04-6): los buffers/sockaddr/opts guest pasaban tal cual al
 * modulo vendor coop (recvfrom/sendto/bind/connect/sockopt/ioctl en
 * hle_net y hle_offline): el modulo los leia/escribia en sitio y un
 * puntero corto/desmapeado tumbaba el host. Staging host acotado;
 * ilegible = -EFAULT del vendor, sin tocar el socket. Cotas solo
 * ante tamanos abusivos (datagrama maximo 65507). */
#define COOP_STAGE_MAX (1u << 20)
int dm_coop_send_guest(int s, const void *b, unsigned long n, int f, const void *a, unsigned al) {
    if (n > COOP_STAGE_MAX || al > 256) return -14;
    uint8_t *hb = malloc(n ? n : 1); uint8_t ha[256];
    if (!hb) return -14;
    if ((n && plat_mem_read((uint64_t)(uintptr_t)b, hb, n)) || (al && plat_mem_read((uint64_t)(uintptr_t)a, ha, al))) { free(hb); return -14; }
    int r = coop_vnet_sendto(dm_coop_node(), s, hb, n, f, al ? ha : NULL, al);
    free(hb); return r;
}
int dm_coop_recv_guest(int s, void *b, unsigned long n, int f, void *a, unsigned *al) {
    /* r263 (04-2): b nulo con n>0 consumia el datagrama en el
     * staging y luego la entrega fallaba EFAULT: el mensaje se
     * perdia en vez de fallar sin tocar el socket, como send. */
    if (n && !b) return -14;
    unsigned long cap = n > COOP_STAGE_MAX ? COOP_STAGE_MAX : n;
    unsigned hal = 0; uint8_t ha[256];
    if (al && plat_mem_read((uint64_t)(uintptr_t)al, &hal, sizeof hal)) return -14;
    if (hal > sizeof ha) hal = sizeof ha;
    uint8_t *hb = malloc(cap ? cap : 1);
    if (!hb) return -14;
    unsigned hal2 = hal;
    int r = coop_vnet_recvfrom(dm_coop_node(), s, hb, cap, f, a ? ha : NULL, al ? &hal2 : NULL);
    /* r268 (04-2): con MSG_TRUNC el modulo devuelve el largo
     * entero del datagrama, mayor que cap si el buffer guest
     * era corto: entregar r bytes leia hb mas alla del malloc
     * y volcaba heap del host al guest. Se entrega lo copiado
     * (min(r, cap)) y se devuelve r, como BSD. */
    if (r > 0 && plat_mem_write((uint64_t)(uintptr_t)b, hb, (size_t)r < cap ? (size_t)r : cap)) r = -14;
    if (r >= 0 && a && hal2 && plat_mem_write((uint64_t)(uintptr_t)a, ha, hal2 < hal ? hal2 : hal)) r = -14;
    if (r >= 0 && al && plat_mem_write((uint64_t)(uintptr_t)al, &hal2, sizeof hal2)) r = -14;
    free(hb); return r;
}
int dm_coop_sa_in_guest(int s, const void *a, unsigned n, int connect_) {
    if (n > 256) return -14;
    uint8_t ha[256];
    if (n && plat_mem_read((uint64_t)(uintptr_t)a, ha, n)) return -14;
    return connect_ ? coop_vnet_connect(dm_coop_node(), s, ha, n) : coop_vnet_bind(dm_coop_node(), s, ha, n);
}
int dm_coop_sa_out_guest(int s, void *a, unsigned *n, int peer) {
    unsigned hn = 0; uint8_t ha[256];
    if (n && plat_mem_read((uint64_t)(uintptr_t)n, &hn, sizeof hn)) return -14;
    if (hn && !a) return -14;   /* r265 (04-4): gemelo del getopt de r263 (04-2): exito con el largo y sin entregar la direccion */
    if (hn > sizeof ha) hn = sizeof ha;
    unsigned hn2 = hn;
    int r = peer ? coop_vnet_getpeername(dm_coop_node(), s, ha, &hn2) : coop_vnet_getsockname(dm_coop_node(), s, ha, &hn2);
    if (r >= 0 && a && hn2 && plat_mem_write((uint64_t)(uintptr_t)a, ha, hn2 < hn ? hn2 : hn)) return -14;
    if (r >= 0 && n && plat_mem_write((uint64_t)(uintptr_t)n, &hn2, sizeof hn2)) return -14;
    return r;
}
int dm_coop_setopt_guest(int s, int l, int o, const void *v, unsigned n) {
    if (n > 65536) return -14;
    uint8_t *hv = malloc(n ? n : 1);
    if (!hv) return -14;
    if (n && plat_mem_read((uint64_t)(uintptr_t)v, hv, n)) { free(hv); return -14; }
    int r = coop_vnet_setsockopt(dm_coop_node(), s, l, o, hv, n);
    free(hv); return r;
}
int dm_coop_getopt_guest(int s, int l, int o, void *v, unsigned *n) {
    unsigned hn = 0;
    if (n && plat_mem_read((uint64_t)(uintptr_t)n, &hn, sizeof hn)) return -14;
    if (hn && !v) return -14;   /* r263 (04-2): exito con el largo y sin entregar el dato */
    if (hn > 65536) hn = 65536;
    uint8_t *hv = malloc(hn ? hn : 1);
    if (!hv) return -14;
    unsigned hn2 = hn;
    int r = coop_vnet_getsockopt(dm_coop_node(), s, l, o, hv, &hn2);
    if (r >= 0 && v && hn2 && plat_mem_write((uint64_t)(uintptr_t)v, hv, hn2 < hn ? hn2 : hn)) r = -14;
    if (r >= 0 && n && plat_mem_write((uint64_t)(uintptr_t)n, &hn2, sizeof hn2)) r = -14;
    free(hv); return r;
}
int dm_coop_ioctl_guest(int s, uint32_t req, void *d) {
    uint32_t hd = 0;
    if (d && plat_mem_read((uint64_t)(uintptr_t)d, &hd, sizeof hd)) return -14;
    int r = coop_vnet_ioctl(dm_coop_node(), s, req, d ? &hd : NULL);
    if (r >= 0 && d && plat_mem_write((uint64_t)(uintptr_t)d, &hd, sizeof hd)) return -14;
    return r;
}


/* r127 (04-9): Initialize aceptaba cfg nulo y la interna cualquier n con
 * RES_OK. cfg debe existir y ser legible; n es un tamano/cuenta del
 * servicio: negativo o cero no inicializa nada. */
HLE_FORCE("_ZN2nn6socket10InitializeERKNS0_6ConfigE", "connects to the bsd socket service; offline, creates no session (cut)", Result, h_socket_Initialize, const void *cfg) {
    uint64_t w; return cfg && !plat_mem_read((uint64_t)(uintptr_t)cfg, &w, sizeof w) ? RES_OK : RES_FAIL;
}
// SDK 21 (Star Fox) inlines nn::socket::Initialize(const Config &) into the game, and the service connection is this call
HLE_FORCE("_ZN2nn6socket8internal10InitializeEi", "connects to the bsd socket service; offline, creates no session (cut)", Result, h_socket_InitializeInternal, int n) { return n > 0 ? RES_OK : RES_FAIL; }
HLE_FORCE("_ZN2nn4nifm10InitializeEv", "connects to the nifm network management service; offline (cut)", Result, h_nifm_Initialize, void) { NET_LOG("[RED] nifm::Initialize: offline on the host, no network management session"); return RES_OK; }   /* r186 (04-9): exito mudo offline */
// The request is asynchronous on Horizon: SubmitNetworkRequest only hands it to the nifm service, and IsNetworkRequestOnHold stays true until the service has evaluated it, so a query
// right after the submission finds it on hold. Pikmin 4 (Unreal Engine 4.26, main+0x203f3b0) relies on that: it starts its BCAT thread, whose Run (main+0x203f510) sets its status
// to 2, submits, waits while on hold and sets 6 (done, offline), and only then stores status 1 itself; answered at once, a thread that ran first finished before that store, the 1 stayed,
// and the boot state machine (main+0x1f2f764, state 7) waited for the status forever at the black loading screen (about 1 boot in 6, 3 in 4 with four at once). Pikmin 4 sleeps 10 ms
// between its queries, so a request that is on hold at the first query is all it needs.
// Each query is an IPC to the nifm service on Horizon, which evaluates the request as it serves them (offline, a rejection), so the request is on hold for the first query after
// the submission and settled at the next. The hold used to be 50 ms of host time: Hades' NetworkPollThread (main+0x27aaa0) polls with SleepThread(0) and cancels after 2,000
// queries, 2,000 IPCs on the Switch but 0.1 ms here, so it cancelled and submitted again forever (1.17 billion queries a minute, a host core). Its stamp, now_ns() | 1, also read
// as settled at once whenever the next query came within the same 42 ns clock tick (30% of Hades' submissions)
static _Atomic int g_nifm_hold;   // queries the pending request still answers "on hold" (0 = none, or settled)
HLE_FORCE("_ZN2nn4nifm20SubmitNetworkRequestEv", "offline: the request is on hold for the first query, then settles as unavailable", void, h_nifm_Submit, void) { atomic_store(&g_nifm_hold, 1); }
HLE_FORCE("_ZN2nn4nifm20CancelNetworkRequestEv", "offline: drops the pending request", void, h_nifm_Cancel, void) { atomic_store(&g_nifm_hold, 0); }
HLE_FORCE("_ZN2nn4nifm22IsNetworkRequestOnHoldEv", "offline: on hold for the first query after the submission", int, h_nifm_OnHold, void) {
    int h = atomic_load(&g_nifm_hold);
    while (h > 0 && !atomic_compare_exchange_weak(&g_nifm_hold, &h, h - 1)) {}
    return h > 0;
}
// in local network mode (SetLocalNetworkMode) with a co-op node the request settles as available, as a console's local communication
// request does without an access point (a game that asks nifm before its local play; Mario Kart 8 Deluxe does not); offline, and outside local
// mode, unavailable as before, so no game takes this for an internet connection
static _Atomic int g_nifm_local;
void dm_nifm_local_mode(int on) { atomic_store(&g_nifm_local, on); }
HLE_FORCE("_ZN2nn4nifm18IsNetworkAvailableEv", "offline: unavailable; in local network mode with a co-op node (DM_COOP), available", int, h_nifm_Available, void) {
    int r = atomic_load(&g_nifm_local) && dm_coop_node() != NULL; if (r) dm_coop_trace(__func__, r); return r; }

// Returns bool (`and w0, w0, #1`, Metroid Dread's sdk+0x336210): whether the system's network screen resolved the error
HLE_FORCE("_ZN2nn4nifm31HandleNetworkRequestErrorResultEv", "offline: not resolved, shows no system network screen", unsigned, h_nifm_HandleErr, void) { NET_LOG("[RED] nifm::HandleNetworkRequestErrorResult: no system network screen on the host, the error is not resolved"); return 0; } /* r187 (04-8) */
HLE_FORCE("_ZN2nn4nifm26GetCurrentPrimaryIpAddressEPNS_6socket6InAddrE", "offline: no IP", Result, h_nifm_GetIp, uint32_t *a) { uint32_t z = 0; if (!sk_out(a, &z, sizeof z)) NET_LOG("[RED] nifm GetCurrentPrimaryIpAddress: the zero address out is not writable: the guest keeps its previous address"); return RES_FAIL; }   /* r94; r162 (04-6): out de fallo mudo */
HLE_FORCE("_ZN2nn4nifm22GetCurrentProxySettingEPNS0_12ProxySettingE", "offline: no proxy setting", Result, h_nifm_GetProxy, void *p) { (void)p; NET_LOG("[RED] nifm::GetCurrentProxySetting: offline, no proxy setting, the out is left untouched"); return RES_FAIL; }   /* r186 (04-9) */
// The C wrappers forward to the C++ SSL lifecycle on Horizon. Keep the same count
// offline: Sonic X Shadow Generations drains old references before it initializes.
enum { SSL_NOT_INITIALIZED = 0xca7b, SSL_ALREADY_INITIALIZED = 0x1927b };
static _Atomic unsigned g_ssl_refs;
static Result ssl_init(void) {
    /* r182 (04-2): fetch_add sin cota envolvia a 0 tras 2^32 inits y
     * la siguiente respondia RES_OK como la primera. Saturar en el
     * tope con CAS, respondiendo ALREADY sin envolver. */
    unsigned refs = atomic_load(&g_ssl_refs);
    while (refs < ~0u) {
        if (atomic_compare_exchange_weak(&g_ssl_refs, &refs, refs + 1))
            return refs ? SSL_ALREADY_INITIALIZED : RES_OK;
    }
    return SSL_ALREADY_INITIALIZED;
}
static Result ssl_fini(void) {
    unsigned refs = atomic_load(&g_ssl_refs);
    while (refs) {
        if (atomic_compare_exchange_weak(&g_ssl_refs, &refs, refs - 1)) return RES_OK;
    }
    return SSL_NOT_INITIALIZED;
}
HLE_FORCE("nnsslInitialize", "tracks the service's initialization count without a connection (cut)", Result, h_ssl_Initialize, void) { return ssl_init(); }
HLE_FORCE("nnsslFinalize", "releases one initialization reference, if any (cut)", Result, h_ssl_Finalize, void) { return ssl_fini(); }

// ---------- socket: offline, all calls that contact the service return -1 in BSD convention, error code ENETDOWN ----------
// Not cut: Inet* / nnsocketInet* byte order and address text conversion (pure computation).
// Horizon's bsd service numbers its errors as Linux does, not as FreeBSD (libnx convert_errno.c: "Nintendo actually used the Linux errno
// definitions for their FreeBSD build"; yuzu's sockets Errno, Ryujinx's LinuxError). Mario Kart 8 Deluxe's Pia (main+0xb4a404) reads GetLastErrno after a nonblocking RecvFrom and
// waits again on 4, 11, 12 and 16; FreeBSD's EAGAIN, 35, is Linux's EDEADLK, which ended its local session (error 2618-0006), and FreeBSD's ENETDOWN, 50, is Linux's ENOCSI
// the Linux numbers only with a co-op node (DM_COOP); without one every game keeps FreeBSD's ENETDOWN 50 and EAGAIN 35 as before, until a separate
// regression-tested change moves offline too. dm_coop_node_made never makes the node (and is safe under g_efd_mu)
#define SK_ENETDOWN 100
#define SK_ENETDOWN_OFF 50
#define SK_EAGAIN_OFF 35
static int sk_enetdown(void) { return dm_coop_node_made() ? SK_ENETDOWN : SK_ENETDOWN_OFF; }
static __thread int t_skerr = SK_ENETDOWN_OFF;
static int sk_fail(void) { t_skerr = sk_enetdown(); return -1; }

int dm_sk_geterr(void) { return t_skerr; }   // hle_coop.c: the co-op module's socket error code
#define SKF(m, cname, ...) HLE_FORCE(m, "bsd socket service (cut): returns -1/ENETDOWN", int, cname, __VA_ARGS__)
// Poll / Select with nothing to wait on: the host creates no socket, so a game's descriptors are all -1, or it passes none. POSIX and Horizon's bsd service ignore negative
// descriptors and wait out the timeout, returning 0. Failing at once made Dark Souls Remastered's network thread ("NexusRevolution Socket", main+0x92c7c4) spin a core at 100%
// on Poll(fds, 0, 33 ms), 11,000 calls a second. An endless wait on nothing never returns on hardware; here it returns 0 after 100 ms: a thread in a host hook pauses for a garbage
// collector (IL2CPP's, hle_thread.c) only once the hook returns, and the caller can still see a shutdown
void dm_guest_sleep_ns(int64_t ns);
// the waits of Poll and Select are native waits of the game's thread (hle_thread.c dm_thread_native_wait), as an HLE's condition wait and
// the pacing sleep (nvn_present.c sleep_until_ns) are: the thread cannot come back to game code from one while a stop of all threads holds (dm_guest_stop_all), so the stop
// need not catch it in game code. Unbracketed, a thread that polls in a loop is in game code for microseconds between 100 ms waits, and the stop's signal, sent every
// 100 us for at most 25 ms, never found it there: FINAL FANTASY RESONANCE's Unreal HttpManagerThread (Poll of its wakeup eventfd, 100 ms, from boot on) made all 40 tries
// of a companion's load plan time out, so its guest helper was never installed. Eventfd waits leave the bracket without g_efd_mu (efd_wait), so a thread paused there cannot hold it.
static void sk_sleep_ns(int64_t ns) { dm_thread_native_wait(1); dm_guest_sleep_ns(ns); dm_thread_native_wait(0); }

static int sk_idle(int64_t ms) { sk_sleep_ns((ms < 0 ? 100 : ms) * 1000000); return 0; }   // sk_sleep_ns

// ---------- eventfd: a local counter, not networking, so it is served offline as well ----------
// nn::socket::EventFd is Linux's eventfd on the bsd service: a 64-bit counter that write adds to and read takes (all of it, or 1 with the semaphore flag), readable while
// it is not zero. On a console it works with no network. gRPC (in Nintendo's online library, NPLN) wakes its poller through one: The Legend of Zelda: Ocarina of Time
// (0400486024DEC000) starts that library at boot, its poll engine's initializer (main+0x21f1280) found no wakeup fd while every socket call failed, no engine started and
// gRPC aborted (main+0x21f0c7c). Descriptors 512..575: below select's 1024, and the host makes no other descriptor. Flags as Horizon numbers them (gRPC passes 6:
// nonblocking + close-on-exec); fcntl's O_NONBLOCK, F_GETFL and F_SETFL are FreeBSD's. A failed read or write also sets the C library's errno, which gRPC reads
// (Linux numbers: EAGAIN 11, EINTR 4), beside the socket error code
enum { EFD_BASE = 512, EFD_MAX = 64, EFD_SEMAPHORE = 1, EFD_NONBLOCK = 4, SK_O_NONBLOCK = 4, SK_F_GETFD = 1, SK_F_SETFD = 2, SK_F_GETFL = 3, SK_F_SETFL = 4 };
enum { SK_EBADF = 9, SK_EAGAIN = 11, SK_EINVAL = 22, LIBC_EBADF = 9, LIBC_EAGAIN = 11, LIBC_EINVAL = 22 };   // SK_EAGAIN Linux's (SK_ENETDOWN)
enum { SK_POLLIN = 1, SK_POLLOUT = 4, SK_POLLNVAL = 0x20, SK_POLLRDNORM = 0x40, SK_POLLWRNORM = 0x100 };   // the guest's poll events are Linux's (pn_net.c's header): WRNORM is 0x100, not FreeBSD's POLLOUT alias, so a Poll for POLLOUT | POLLWRNORM (0x104) is answered with both bits and a WRNORM-only Poll is ready at all
static struct { int used, nonblock, sem; uint64_t count; uint32_t gen; } g_efd[EFD_MAX];   /* r111: gen distingue una reapertura del mismo descriptor */
static pthread_mutex_t g_efd_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_efd_cv;   // broadcast on every change of a counter; r127 (04-5): monotónica, ver efd_cv_init
__attribute__((constructor)) static void efd_cv_init(void) { plat_cond_init_mono(&g_efd_cv); }
static int efd_slot(int fd) { int i = fd - EFD_BASE; return i >= 0 && i < EFD_MAX && g_efd[i].used ? i : -1; }   // caller holds g_efd_mu
static int efd_err(int sk, int libc) {   // -1 with the socket error code and the guest's errno
    /* r120 (04-10): loc pelado con carrera en el primer fallo de dos
     * hilos, y *loc() sin comprobar que devolviera un sitio. */
    static _Atomic(int *(*)(void)) loc; t_skerr = sk;
    int *(*f)(void) = atomic_load_explicit(&loc, memory_order_acquire);
    if (!f) { f = guest_sym("__errno_location"); if (f) { int *(*expect)(void) = NULL; if (!atomic_compare_exchange_strong_explicit(&loc, &expect, f, memory_order_acq_rel, memory_order_acquire)) f = expect; } }
    /* r127 (04-4): *at=libc en sitio con solo comprobar no-nulo: un
     * retorno desalineado, de solo lectura o fuera de pagina tumbaba el
     * host justo al reportar el error. Escritura acotada; si no
     * aterriza, solo queda el codigo de socket. */
    if (f) { int *at = f(); if (!at || ((uintptr_t)at & 3) || plat_mem_write((uint64_t)(uintptr_t)at, &libc, sizeof libc)) { static _Atomic int said; if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] net: the guest errno slot is null, unaligned or not writable: errno not set"); } }   /* r161 (04-8) */
    return -1;
}
void dm_sk_seterr(int e) { efd_err(e, e); }   // a failed co-op socket call sets the C library's errno too, as the eventfds do (Linux numbers both)
static int efd_wait(int64_t ms) {   // waits for a change of any counter, at most ms (< 0: 100 ms, as an endless wait, sk_idle); 0 when the time is up. Caller holds g_efd_mu
    /* r127 (04-5): CLOCK_REALTIME para la condvar mientras el deadline de
     * poll es monotónico: un ajuste de hora acortaba o alargaba la
     * espera. Condvar monotónica como fontll. */
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t ns = ts.tv_nsec + (ms < 0 || ms > 100 ? 100 : ms) * 1000000;
    ts.tv_sec += ns / 1000000000; ts.tv_nsec = ns % 1000000000;
    dm_thread_native_wait(1);   // a native wait (sk_sleep_ns above)
    int r = plat_cond_timedwait_mono(&g_efd_cv, &g_efd_mu, &ts);
    // leave the native wait without holding g_efd_mu so a pause wait cannot block other eventfd callers
    pthread_mutex_unlock(&g_efd_mu);
    dm_thread_native_wait(0);
    pthread_mutex_lock(&g_efd_mu);

    return r != ETIMEDOUT;
}
static int efd_close(int fd) {   // 1 when fd was an eventfd (now closed)
    /* r111: cerrar no despertaba a nadie: un Poll sin timeout sobre
     * el eventfd quedaba en el bucle para siempre (revents 0, left
     * -1) y un Read/Write bloqueado tardaba su slice de 100 ms o
     * tomaba el contador de una reapertura del mismo descriptor.
     * Broadcast y gen nueva al cerrar y al abrir. */
    pthread_mutex_lock(&g_efd_mu); int i = efd_slot(fd);
    if (i >= 0) { g_efd[i].used = 0; g_efd[i].gen++; pthread_cond_broadcast(&g_efd_cv); }
    pthread_mutex_unlock(&g_efd_mu);
    return i >= 0;
}
static int efd_fcntl(int fd, int cmd, long arg, int *out) {   // 1 when fd was an eventfd (*out: the result)
    /* r128 (04-6): la rama de comando invalido llamaba a efd_err con
     * g_efd_mu tomado, y efd_err llama al __errno_location guest: si
     * ese codigo tocaba un eventfd/Poll/HLE con g_efd_mu, deadlock, y
     * un guest lento bloqueaba todos los eventfds. El error se aplica
     * fuera del lock, como al salir de Read/Write. */
    int bad_cmd = 0;
    pthread_mutex_lock(&g_efd_mu); int i = efd_slot(fd);
    if (i >= 0) {
        if (cmd == SK_F_GETFL) *out = g_efd[i].nonblock ? SK_O_NONBLOCK : 0;
        else if (cmd == SK_F_SETFL) { g_efd[i].nonblock = (arg & SK_O_NONBLOCK) != 0; *out = 0; }
        else if (cmd == SK_F_GETFD || cmd == SK_F_SETFD) *out = 0;   // close-on-exec: no exec here
        else bad_cmd = 1;
    }
    pthread_mutex_unlock(&g_efd_mu);
    if (bad_cmd) *out = efd_err(SK_EINVAL, LIBC_EINVAL);
    return i >= 0;
}
HLE_FORCE("_ZN2nn6socket7EventFdEmNS0_12EventFdFlagsE", "eventfd: a local counter (no network needed)", int, h_sk_EventFd, uint64_t v, int f) {
    /* r190 (04-3): crear con UINT64_MAX dejaba un contador que ninguna
     * escritura valida produce (write lo rechaza, el maximo es
     * UINT64_MAX-1): lectura de UINT64_MAX y poll nunca escribible. */
    if (v == UINT64_MAX) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] eventfd: initial value UINT64_MAX refused (EINVAL)"); return efd_err(SK_EINVAL, LIBC_EINVAL); }
    pthread_mutex_lock(&g_efd_mu); int i = 0;
    while (i < EFD_MAX && g_efd[i].used) i++;
    if (i < EFD_MAX) { g_efd[i].used = 1; g_efd[i].count = v; g_efd[i].nonblock = (f & EFD_NONBLOCK) != 0; g_efd[i].sem = (f & EFD_SEMAPHORE) != 0; g_efd[i].gen++; }   /* r111 */
    pthread_mutex_unlock(&g_efd_mu);
    if (i == EFD_MAX) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-9): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] eventfd: more than %d open", EFD_MAX); return efd_err(24, 24); }   /* EMFILE; r156 (04-7): log por llamada con la tabla llena */
    { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("eventfd: served by the host (first: descriptor %d, flags %#x)", EFD_BASE + i, f); }
    return EFD_BASE + i;
}
HLE_FORCE("_ZN2nn6socket11EventFdReadEiPm", "eventfd: takes the counter (or 1 with the semaphore flag)", int, h_sk_EventFdRead, int fd, uint64_t *v) {
    pthread_mutex_lock(&g_efd_mu); int i = efd_slot(fd); uint32_t gen = i >= 0 ? g_efd[i].gen : 0;   /* r111 */
    while ((i = efd_slot(fd)) >= 0 && g_efd[i].gen == gen && !g_efd[i].count && !g_efd[i].nonblock) efd_wait(-1);
    if (i >= 0 && g_efd[i].gen != gen) i = -1;   /* r111: cerrado (y quiza reabierto) mientras esperaba */
    int r = i < 0 ? -2 : !g_efd[i].count ? -1 : 0;
    uint64_t take = 0;
    if (!r) { take = g_efd[i].sem ? 1 : g_efd[i].count;
        if (!v) r = -3;   // r103: v NULL consumía el contador
        else { g_efd[i].count -= take; pthread_cond_broadcast(&g_efd_cv); } }
    pthread_mutex_unlock(&g_efd_mu);
    /* r128 (04-6): la copia guest (sk_out) salia con g_efd_mu tomado.
     * Se reserva el contador bajo el lock, se entrega fuera y si no
     * aterriza se devuelve (r94: un puntero malo no pierde la cuenta;
     * si el fd se cerro entretanto, la cuenta muere con el). */
    if (!r && !sk_out(v, &take, sizeof take)) {
        pthread_mutex_lock(&g_efd_mu);
        int j = efd_slot(fd);
        if (j >= 0 && g_efd[j].gen == gen) { g_efd[j].count += take; pthread_cond_broadcast(&g_efd_cv); }
        pthread_mutex_unlock(&g_efd_mu);
        r = -3;
    }
    return r == -3 ? efd_err(14, 14) : r == -2 ? efd_err(SK_EBADF, LIBC_EBADF) : r ? efd_err(dm_coop_node_made() ? SK_EAGAIN : SK_EAGAIN_OFF, LIBC_EAGAIN) : 0;   // 35 without a co-op node, the C errno 11 either way
}
HLE_FORCE("_ZN2nn6socket12EventFdWriteEim", "eventfd: adds to the counter", int, h_sk_EventFdWrite, int fd, uint64_t v) {
    pthread_mutex_lock(&g_efd_mu); int i;
    if (v == UINT64_MAX) { pthread_mutex_unlock(&g_efd_mu); return efd_err(SK_EINVAL, LIBC_EINVAL); }
    i = efd_slot(fd); uint32_t gen = i >= 0 ? g_efd[i].gen : 0;   /* r111 */
    while ((i = efd_slot(fd)) >= 0 && g_efd[i].gen == gen && g_efd[i].count > UINT64_MAX - 1 - v && !g_efd[i].nonblock) efd_wait(-1);
    if (i >= 0 && g_efd[i].gen != gen) i = -1;   /* r111 */
    int r = i < 0 ? -2 : g_efd[i].count > UINT64_MAX - 1 - v ? -1 : 0;
    if (!r) { g_efd[i].count += v; pthread_cond_broadcast(&g_efd_cv); }
    pthread_mutex_unlock(&g_efd_mu);
    return r == -2 ? efd_err(SK_EBADF, LIBC_EBADF) : r ? efd_err(dm_coop_node_made() ? SK_EAGAIN : SK_EAGAIN_OFF, LIBC_EAGAIN) : 0;   // 35 without a co-op node, the C errno 11 either way
}

typedef struct { int32_t fd; int16_t events, revents; } sk_pollfd;
static int efd_ready(int i, int ev) {   // the poll events an eventfd has now. Caller holds g_efd_mu
    return (ev & (SK_POLLIN | SK_POLLRDNORM) & (g_efd[i].count ? ~0 : 0)) | (ev & (SK_POLLOUT | SK_POLLWRNORM) & (g_efd[i].count < UINT64_MAX - 1 ? ~0 : 0));
}
// Poll: eventfds are waited on (in slices of at most 100 ms, as an endless wait, sk_idle). A descriptor the host never made (it creates no socket) reports no event: Star Fox's HTTP
// thread polls two with a zero timeout, its wake-up eventfd that failed (-1) and a garbage one, and takes any failure but EINTR as fatal (main+0xbe2efc4). On a console a socket with
// nothing to say reports no event at the timeout, so that is the answer for every such descriptor: nothing ready, the timeout waited out, 0. Failing with ENETDOWN here made the loop abort
// DM_COOP: a poll that has one of the co-op module's virtual sockets in it (descriptors COOP_FD_BASE.. made by coop_vnet_socket) waits in short slices over both kinds: the module's queues for
// the virtual ones (coop_vnet_poll with no wait), the eventfd table for the others. A wait of -1 is the usual 100 ms idle, as sk_idle. The list is passed to the module 64 descriptors at
// a time, so one of any length gets every revents written
static int coop_mixed_poll(coop_node *cn, sk_pollfd *p, uint64_t n, int ms) {
    /* r201 (04-8): left bajaba 2 ms por slice aunque el escaneo de
     * hasta 65536 entradas y el sleep tardaran mas: el timeout se
     * estiraba sin cota. Deadline monotono, como dm_sk_poll. */
    struct timespec ts0; clock_gettime(CLOCK_MONOTONIC, &ts0);
    int64_t deadline = (int64_t)ts0.tv_sec * 1000 + ts0.tv_nsec / 1000000 + (ms < 0 ? 100 : ms);
    int64_t left = ms < 0 ? 100 : ms;
    /* r112: esta via no tenia el snapshot de r111: un eventfd cerrado
     * durante la espera no daba POLLNVAL y uno reabierto en el mismo
     * descriptor se leia como el viejo (ABA). */
    uint64_t was_used = 0; uint32_t was_gen[EFD_MAX];
    pthread_mutex_lock(&g_efd_mu);
    for (int k = 0; k < EFD_MAX; k++) { was_gen[k] = g_efd[k].gen; if (g_efd[k].used) was_used |= 1ull << k; }
    pthread_mutex_unlock(&g_efd_mu);
    for (;;) {
        int ready = 0;
        for (uint64_t base = 0; base < n;) {
            coop_pollfd v[64];
            uint64_t count = n - base < 64 ? n - base : 64;
            for (uint64_t i = 0; i < count; i++) {
                uint64_t at = base + i;
                int virt = p[at].fd >= COOP_FD_BASE && coop_vnet_is(cn, p[at].fd);
                v[i].fd = virt ? p[at].fd : -1;
                v[i].events = p[at].events;
                v[i].revents = 0;
            }
            int poll_result = coop_vnet_poll(cn, v, count, 0);
            if (poll_result < 0) return dm_coop_ret(poll_result);
            pthread_mutex_lock(&g_efd_mu);
            for (uint64_t i = 0; i < count; i++) {
                uint64_t at = base + i;
                if (v[i].fd >= 0) p[at].revents = v[i].revents;
                else {
                    int k = p[at].fd >= 0 ? efd_slot(p[at].fd) : -1;
                    int slot = p[at].fd - EFD_BASE;
                    if (k >= 0 && g_efd[k].gen == was_gen[k]) p[at].revents = (int16_t)efd_ready(k, p[at].events);
                    else p[at].revents = slot >= 0 && slot < EFD_MAX && (was_used >> slot & 1) ? SK_POLLNVAL : 0;   /* r112 */
                }
                ready += p[at].revents != 0;
            }
            pthread_mutex_unlock(&g_efd_mu);
            base += count;
        }
        if (ready || left <= 0) return ready;
        sk_sleep_ns(2000000);   // a native wait (sk_sleep_ns)
        { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); left = deadline - ((int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000); }   /* r201 (04-8) */
    }
}
int dm_sk_poll(void *fds, uint64_t n, int ms) {   // also hle_offline.c's plain pollfd form
    /* r127 (04-5): n>65536 se recortaba en silencio y las entradas tras
     * el corte conservaban su revents anterior. EINVAL, como poll. */
    if (n > 65536) return efd_err(SK_EINVAL, LIBC_EINVAL);
    { coop_node *cn = dm_coop_node(); if (cn) { sk_pollfd *q = fds; for (uint64_t i = 0; i < n; i++) if (q[i].fd >= COOP_FD_BASE && coop_vnet_is(cn, q[i].fd)) return coop_mixed_poll(cn, q, n, ms); } }
    sk_pollfd *p = fds;
    /* r111: que eventfds eran validos al entrar (y su gen): uno que
     * se cierra durante la espera da POLLNVAL y despierta el Poll
     * (efd_close hace broadcast); sin esto, un Poll sin timeout
     * sobre un descriptor cerrado no volvia nunca. Un descriptor
     * que el host nunca hizo sigue sin evento (Star Fox, arriba). */
    uint64_t was_used = 0; uint32_t was_gen[EFD_MAX];
    /* r149 (04-7): hasta 65536 entradas se reescaneaban y reescribian
     * bajo g_efd_mu en cada despertar (duplicados guest del mismo fd
     * multiplicaban el trabajo y otro hilo senalando eventfds
     * provocaba despertares repetidos). Solo hay EFD_MAX eventfds:
     * se agregan conteos por (slot, clase de eventos) en una pasada
     * de entrada, cada despertar mira como mucho 64x16 clases y
     * revents se expande una vez al salir. El conteo ready sigue
     * siendo por entrada duplicada y POLLNVAL/ABA (r111) se
     * conserva por slot. La via coop sigue escaneando por slice:
     * parcial declarado. */
    static const int ev_bit[4] = {SK_POLLIN, SK_POLLRDNORM, SK_POLLOUT, SK_POLLWRNORM};
    unsigned cnt[EFD_MAX][16] = {{0}};
    pthread_mutex_lock(&g_efd_mu);
    for (int k = 0; k < EFD_MAX; k++) { was_gen[k] = g_efd[k].gen; if (g_efd[k].used) was_used |= 1ull << k; }
    int any = 0;
    for (uint64_t i = 0; i < n; i++) {
        int slot = p[i].fd - EFD_BASE;
        if (slot >= 0 && slot < EFD_MAX && (was_used >> slot & 1)) {
            int cls = 0; for (int b = 0; b < 4; b++) if (p[i].events & ev_bit[b]) cls |= 1 << b;
            cnt[slot][cls]++; any = 1;
        } else if (p[i].fd >= 0) {
            static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("socket: Poll of %llu descriptors with one the host never made (fd %d, events %#x; %d ms): nothing ready at the timeout", (unsigned long long)n, p[i].fd, p[i].events, ms);
        }
    }
    if (!any) { pthread_mutex_unlock(&g_efd_mu); for (uint64_t i = 0; i < n; i++) p[i].revents = 0; return sk_idle(ms); }
    int ready;
    /* r112: left bajaba 100 ms por despertar, aunque el broadcast
     * fuera inmediato y ajeno (otro eventfd): despertares repetidos
     * acortaban un timeout largo a casi nada. Deadline monotono. */
    struct timespec ts0; clock_gettime(CLOCK_MONOTONIC, &ts0);
    int64_t deadline = (int64_t)ts0.tv_sec * 1000 + ts0.tv_nsec / 1000000 + (ms > 0 ? ms : 0);
    int in_ready[EFD_MAX], out_ready[EFD_MAX], nval[EFD_MAX];
    for (int64_t left = ms;;) {
        ready = 0;
        for (int k = 0; k < EFD_MAX; k++) {
            int live = (was_used >> k & 1) && g_efd[k].used && g_efd[k].gen == was_gen[k];
            in_ready[k] = live && g_efd[k].count != 0;
            out_ready[k] = live && g_efd[k].count < UINT64_MAX - 1;
            nval[k] = (was_used >> k & 1) && !live;
            for (int cls = 0; cls < 16; cls++) if (cnt[k][cls]) {
                if (nval[k] || ((cls & 3) && in_ready[k]) || ((cls & 12) && out_ready[k])) ready += (int)cnt[k][cls];
            }
        }
        if (ready || !left || !efd_wait(left)) break;   // ready, a zero timeout, or a slice passed with no change
        if (left > 0) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
            left = deadline - ((int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
            if (left < 0) left = 0; }
    }
    for (uint64_t i = 0; i < n; i++) {
        int slot = p[i].fd - EFD_BASE;
        /* Mismo lock que el ultimo escaneo: el estado no cambio entre
         * contar y expandir; efd_ready da los bits exactos por entrada. */
        if (slot >= 0 && slot < EFD_MAX && (was_used >> slot & 1))
            p[i].revents = nval[slot] ? SK_POLLNVAL : (int16_t)efd_ready(slot, p[i].events);
        else p[i].revents = 0;
    }
    pthread_mutex_unlock(&g_efd_mu);
    return ready;
}
int dm_sk_select(int nfds, const uint64_t *r, const uint64_t *w, const uint64_t *e, const int64_t *tv) {   // fd_set: 1024 bits; timeval: {i64 seconds, i64 microseconds}
    uint64_t *sets[3] = {(uint64_t *)r, (uint64_t *)w, (uint64_t *)e}, want[3][16] = {{0}}; int any = 0;
    /* r128 (04-9): nfds>1024 se recortaba en silencio (descriptores
     * >=1024 fuera sin decirlo, bits sin limpiar ni marcar) y
     * tv_usec>=1.000.000 se normalizaba en silencio, mientras Poll
     * con n>65536 ya da EINVAL desde r127. EINVAL como poll. */
    if (nfds < 0 || nfds > 1024 || (tv && (tv[0] < 0 || tv[1] < 0 || tv[1] >= 1000000))) return efd_err(SK_EINVAL, LIBC_EINVAL);   // r103; r128 (04-9)
    coop_node *cn = dm_coop_node();   // made (once) before the eventfd lock is taken
    pthread_mutex_lock(&g_efd_mu);
    for (int k = 0; k < 3; k++) for (int fd = 0; sets[k] && fd < nfds; fd++) if (sets[k][fd >> 6] >> (fd & 63) & 1) {
        if (efd_slot(fd) < 0 && !(cn && fd >= COOP_FD_BASE && coop_vnet_is(cn, fd))) { pthread_mutex_unlock(&g_efd_mu); return sk_fail(); }
        want[k][fd >> 6] |= 1ull << (fd & 63); any = 1;
    }
    pthread_mutex_unlock(&g_efd_mu);
    // clamped before the multiplication (pn_net.c's guest_tv_ms): an unbounded tv_sec overflowed int64, and the (int)
    // cast below wrapped a long timeout negative, which dm_sk_poll reads as its 100 ms idle
    int64_t ms = tv ? (tv[0] > 2000000 ? 2000000 : tv[0] < -1000000 ? -1000000 : tv[0]) * 1000
                    + (tv[1] > 1000000000 ? 1000000000 : tv[1] < -1000000 ? -1000000 : tv[1]) / 1000 : -1;
    if (!any) return sk_idle(ms);
    sk_pollfd p[(EFD_MAX + DM_COOP_FD_MAX) * 3]; unsigned char from[sizeof p / sizeof *p];
    int np = 0, ev[3] = {SK_POLLIN, SK_POLLOUT, 0};
    for (int k = 0; k < 3; k++) for (int fd = 0; fd < nfds; fd++) if (want[k][fd >> 6] >> (fd & 63) & 1 && np < (EFD_MAX + DM_COOP_FD_MAX) * 3) {
        from[np] = (unsigned char)k; p[np++] = (sk_pollfd){fd, (int16_t)ev[k], 0};
    }
    int got = dm_sk_poll(p, (uint64_t)np, (int)ms);
    if (got < 0) return got;
    // A virtual socket can close after validation. Select reports EBADF, not
    // Poll's POLLNVAL; leave all caller sets untouched on this error.
    for (int i = 0; i < np; i++) if (p[i].revents & SK_POLLNVAL) return efd_err(SK_EBADF, LIBC_EBADF);
    for (int k = 0; k < 3; k++) if (sets[k]) for (int fd = 0; fd < nfds; fd++) if (want[k][fd >> 6] >> (fd & 63) & 1) sets[k][fd >> 6] &= ~(1ull << (fd & 63));
    for (int i = 0; i < np; i++) if (p[i].revents) { int k = from[i]; sets[k][p[i].fd >> 6] |= 1ull << (p[i].fd & 63); }
    return got;
}
/* r94: dm_sk_poll/dm_sk_select also serve host arrays (hle_net's own
 * select, pn_net.c's upstream list), so they cannot copy through
 * plat_mem_*. The guest entries below can: the pollfd array, the fd_sets
 * and the timeval are guest memory, and were read/written in place -- an
 * array ending at a page boundary crashed the host mid-wait instead of
 * failing with EFAULT. Copy in, wait on the copy, copy back. */
int dm_sk_poll_guest(void *f, uint64_t n, int ms) {   /* r128 (04-5): tambien las sobrecargas plain de hle_offline */
    if (n > 65536) return efd_err(SK_EINVAL, LIBC_EINVAL);   /* r127 (04-5): antes de malloc/copia */
    if (!n) return dm_sk_poll(NULL, 0, ms);
    if (!f) return efd_err(14, 14);
    sk_pollfd *p = malloc((size_t)n * sizeof *p);
    if (!p) return efd_err(12, 12);   // ENOMEM
    if (plat_mem_read((uint64_t)(uintptr_t)f, p, (size_t)n * sizeof *p)) { free(p); return efd_err(14, 14); }
    int r = dm_sk_poll(p, n, ms);
    if (r >= 0 && plat_mem_write((uint64_t)(uintptr_t)f, p, (size_t)n * sizeof *p)) r = efd_err(14, 14);
    free(p);
    return r;
}
int dm_sk_select_guest(int nfds, void *r, void *w, void *e, void *t) {   /* r128 (04-5) */
    if (nfds > 1024) return efd_err(SK_EINVAL, LIBC_EINVAL);   /* r128 (04-9): antes de copiar un fd_set recortado */
    int words = nfds <= 0 ? 0 : (nfds + 63) / 64;
    uint64_t sets[3][16] = {{0}}; int64_t tv[2] = {0, 0};
    void *guest[3] = {r, w, e};
    for (int k = 0; k < 3; k++) if (guest[k] && words && plat_mem_read((uint64_t)(uintptr_t)guest[k], sets[k], (size_t)words * 8)) return efd_err(14, 14);
    if (t && plat_mem_read((uint64_t)(uintptr_t)t, tv, sizeof tv)) return efd_err(14, 14);
    int got = dm_sk_select(nfds, r ? sets[0] : NULL, w ? sets[1] : NULL, e ? sets[2] : NULL, t ? tv : NULL);
    if (got >= 0) for (int k = 0; k < 3; k++)
        if (guest[k] && words && plat_mem_write((uint64_t)(uintptr_t)guest[k], sets[k], (size_t)words * 8)) return efd_err(14, 14);
    return got;
}
SKF("_ZN2nn6socket6SocketENS0_6FamilyENS0_4TypeENS0_8ProtocolE", h_sk_Socket, int a, int b, int c) { coop_node *cn = dm_coop_node(); if (cn) return dm_coop_ret(coop_vnet_socket(cn, a, b, c)); return sk_fail(); }
SKF("_ZN2nn6socket4BindEiPKNS0_8SockAddrEj", h_sk_Bind, int s, const void *a, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_in_guest(s, a, n, 0)); return sk_fail(); }
SKF("_ZN2nn6socket7ConnectEiPKNS0_8SockAddrEj", h_sk_Connect, int s, const void *a, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_in_guest(s, a, n, 1)); return sk_fail(); }   // a co-op datagram socket's default destination
/* r127 (04-9): con nodo co-op, Bind/Connect/Close delegan pero
 * Listen/Accept fallaban siempre incluso sobre un vfd co-op, sin decir
 * que el modulo no los sirve. Fallo en rojo explicito sobre vfd co-op
 * (el modulo no expone listen/accept: delegar cuando exista). */
SKF("_ZN2nn6socket6ListenEii", h_sk_Listen, int s, int n) {
    if (n < 0) return efd_err(SK_EINVAL, LIBC_EINVAL);
    if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Listen on a co-op socket is not served by the co-op module"); }
    return sk_fail();
}
SKF("_ZN2nn6socket6AcceptEiPNS0_8SockAddrEPj", h_sk_Accept, int s, void *a, unsigned *n) {
    if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Accept on a co-op socket is not served by the co-op module"); }
    (void)a; (void)n; return sk_fail();
}
SKF("_ZN2nn6socket5CloseEi", h_sk_Close, int s) { if (dm_coop_vfd(s)) return dm_coop_ret(coop_vnet_close(dm_coop_node(), s)); return efd_close(s) ? 0 : sk_fail(); }
SKF("_ZN2nn6socket11GetPeerNameEiPNS0_8SockAddrEPj", h_sk_GetPeerName, int s, void *a, unsigned *n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_out_guest(s, a, n, 1)); return sk_fail(); }   // its connected peer
SKF("_ZN2nn6socket11GetSockNameEiPNS0_8SockAddrEPj", h_sk_GetSockName, int s, void *a, unsigned *n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_out_guest(s, a, n, 0)); return sk_fail(); }
SKF("_ZN2nn6socket10GetSockOptEiNS0_5LevelENS0_6OptionEPvPj", h_sk_GetSockOpt, int s, int l, int o, void *v, unsigned *n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_getopt_guest(s, l, o, v, n)); return sk_fail(); }
SKF("_ZN2nn6socket10SetSockOptEiNS0_5LevelENS0_6OptionEPKvj", h_sk_SetSockOpt, int s, int l, int o, const void *v, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_setopt_guest(s, l, o, v, n)); return sk_fail(); }
SKF("_ZN2nn6socket5FcntlEiNS0_12FcntlCommandEz", h_sk_Fcntl, int s, int c, long a) { if (dm_coop_vfd(s)) return dm_coop_ret(coop_vnet_fcntl(dm_coop_node(), s, c, (int)a)); int r; return efd_fcntl(s, c, a, &r) ? r : sk_fail(); }
// SDK 21 overloads Star Fox imports: plain sockaddr, the ShutdownMethod enum, Read / Write and a name lookup without options; SetAllocator keeps nothing, as no session is created
SKF("_ZN2nn6socket11GetPeerNameEiP8sockaddrPj", h_sk_GetPeerName21, int s, void *a, unsigned *n) { return h_sk_GetPeerName(s, a, n); }   // as the SockAddr overload
SKF("_ZN2nn6socket8ShutdownEiNS0_14ShutdownMethodE", h_sk_Shutdown21, int s, int how) {
    /* r127 (04-9): devolvia 0 sin delegar ni validar how: el juego creia
     * cerrado un socket que sigue abierto en el modulo. how valido
     * (Receive/Send/Both = 0/1/2) y fallo en rojo sobre vfd co-op. */
    if (how < 0 || how > 2) return efd_err(SK_EINVAL, LIBC_EINVAL);
    if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Shutdown on a co-op socket is not served by the co-op module; the socket stays open there"); }
    return sk_fail();
}
HLE_FORCE("_ZN2nn6socket4ReadEiPvm", "bsd socket service (cut)", long, h_sk_Read, int s, void *b, unsigned long n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, 0, NULL, NULL)); return sk_fail(); }
HLE_FORCE("_ZN2nn6socket5WriteEiPKvm", "bsd socket service (cut)", long, h_sk_Write, int s, const void *b, unsigned long n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, 0, NULL, 0)); return sk_fail(); }
HLE_FORCE("_ZN2nn6socket16GetHostEntByNameEPKc", "name resolution (cut): NULL", void *, h_sk_GetHostEnt21, const char *n) { (void)n; t_skerr = sk_enetdown(); return NULL; }   // sk_enetdown
HLE_FORCE("_ZN2nn6socket12SetAllocatorEPNS_14MemoryResourceE", "socket library allocator; no session is created, ignored", void, h_sk_SetAlloc, void *r) { (void)r; NET_LOG("[RED] socket::SetAllocator: no socket session is created on the host, the allocator is not kept%s", r ? "" : " (no allocator)"); } /* r187 (04-8) */
SKF("_ZN2nn6socket4PollEPNS0_6PollFdEmi", h_sk_Poll, void *f, unsigned long n, int t) { return dm_sk_poll_guest(f, n, t); }   // r94
// The C library's poll (SDK 21's nnmusl, Star Fox): it needs the socket state of the initialization cut above and fails with EFAULT without it, which the game's loop takes as fatal, so it goes
// to the host's Poll too
SKF("poll", h_libc_Poll, void *f, unsigned long n, int t) { return dm_sk_poll_guest(f, n, t); }   // r94
SKF("_ZN2nn6socket6SelectEiPNS0_5FdSetES2_S2_PNS0_7TimeValE", h_sk_Select, int n, void *r, void *w, void *e, void *t) { return dm_sk_select_guest(n, r, w, e, t); }   // r94
SKF("_ZN2nn6socket17ResolverGetOptionEPNS0_14ResolverOptionENS0_17ResolverOptionKeyE", h_sk_ResGet, void *o, int k) { (void)o; (void)k; return sk_fail(); }
SKF("_ZN2nn6socket17ResolverSetOptionERKNS0_14ResolverOptionE", h_sk_ResSet, const void *o) { (void)o; return sk_fail(); }
HLE_FORCE("_ZN2nn6socket4RecvEiPvmNS0_7MsgFlagE", "bsd socket service (cut)", long, h_sk_Recv, int s, void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, f, NULL, NULL)); return sk_fail(); }
HLE_FORCE("_ZN2nn6socket8RecvFromEiPvmNS0_7MsgFlagEPNS0_8SockAddrEPj", "bsd socket service (cut)", long, h_sk_RecvFrom, int s, void *b, unsigned long n, int f, void *a, unsigned *al) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, f, a, al)); return sk_fail(); }
HLE_FORCE("_ZN2nn6socket4SendEiPKvmNS0_7MsgFlagE", "bsd socket service (cut)", long, h_sk_Send, int s, const void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, f, NULL, 0)); return sk_fail(); }
HLE_FORCE("_ZN2nn6socket11GetAddrInfoEPKcS2_PKNS0_8AddrInfoEPPS3_", "name resolution (cut): EAI_FAIL", int, h_sk_GetAddrInfo, const char *h, const char *s, const void *hint, void **res) {
    (void)h; (void)s; (void)hint; void *z = NULL; if (!sk_out(res, &z, sizeof z)) NET_LOG("[RED] socket GetAddrInfo: the null result out is not writable: the guest keeps its previous result"); return 4;   /* EAI_FAIL, r94; r162 (04-6) */
}
HLE_FORCE("_ZN2nn6socket12FreeAddrInfoEPNS0_8AddrInfoE", "pairs with GetAddrInfo (cut)", void, h_sk_FreeAddrInfo, void *ai) { (void)ai; if (ai) NET_LOG("[RED] socket::FreeAddrInfo: GetAddrInfo is cut on the host, the address info was not allocated here"); } /* r187 (04-8) */
HLE_FORCE("_ZN2nn6socket16GetHostEntByNameEPKcPKNS0_14ResolverOptionEm", "name resolution (cut): NULL", void *, h_sk_GetHostEnt, const char *n, const void *o, unsigned long c) { (void)n; (void)o; (void)c; t_skerr = sk_enetdown(); return NULL; }   // sk_enetdown
HLE_FORCE("_ZN2nn6socket12GetLastErrorEv", "socket error code kept by the host", int, h_sk_GetLastError, void) { return t_skerr; }
// C interface
SKF("nnsocketSocket", h_nsk_Socket, int a, int b, int c) { return h_sk_Socket(a, b, c); }
SKF("nnsocketBind", h_nsk_Bind, int s, const void *a, unsigned n) { return h_sk_Bind(s, a, n); }
SKF("nnsocketConnect", h_nsk_Connect, int s, const void *a, unsigned n) { return h_sk_Connect(s, a, n); }   // as nn::socket::Connect
SKF("nnsocketClose", h_nsk_Close, int s) { return h_sk_Close(s); }
SKF("nnsocketGetPeerName", h_nsk_GetPeerName, int s, void *a, unsigned *n) { return h_sk_GetPeerName(s, a, n); }   // as nn::socket::GetPeerName
SKF("nnsocketGetSockName", h_nsk_GetSockName, int s, void *a, unsigned *n) { return h_sk_GetSockName(s, a, n); }
SKF("nnsocketGetSockOpt", h_nsk_GetSockOpt, int s, int l, int o, void *v, unsigned *n) { return h_sk_GetSockOpt(s, l, o, v, n); }
SKF("nnsocketSetSockOpt", h_nsk_SetSockOpt, int s, int l, int o, const void *v, unsigned n) { return h_sk_SetSockOpt(s, l, o, v, n); }
SKF("nnsocketFcntl", h_nsk_Fcntl, int s, int c, long a) { return h_sk_Fcntl(s, c, a); }
SKF("nnsocketPoll", h_nsk_Poll, void *f, unsigned long n, int t) { return dm_sk_poll_guest(f, n, t); }   // r94
SKF("nnsocketResolverGetOption", h_nsk_ResGet, void *o, int k) { (void)o; (void)k; return sk_fail(); }
SKF("nnsocketResolverSetOption", h_nsk_ResSet, const void *o) { (void)o; return sk_fail(); }
HLE_FORCE("nnsocketRecv", "bsd socket service (cut)", long, h_nsk_Recv, int s, void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, f, NULL, NULL)); return sk_fail(); }
HLE_FORCE("nnsocketSend", "bsd socket service (cut)", long, h_nsk_Send, int s, const void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, f, NULL, 0)); return sk_fail(); }
HLE_FORCE("nnsocketGetHostByNameWithOptions", "name resolution (cut): NULL", void *, h_nsk_GetHost, const char *n, const void *o, unsigned long c) { (void)n; (void)o; (void)c; t_skerr = sk_enetdown(); return NULL; }   // sk_enetdown
HLE_FORCE("nnsocketGetLastErrno", "socket error code kept by the host", int, h_nsk_GetErrno, void) { return t_skerr; }
HLE_FORCE("nnsocketSetLastErrno", "socket error code kept by the host", void, h_nsk_SetErrno, int e) { t_skerr = e; }

// ---------- ssl: offline, Initialize tracks references and a context's Create / Destroy succeed, everything else that contacts the service fails ----------
// A context is a session of the local ssl service, so on Horizon Create works with no network and only a connection needs one; DRAGON QUEST BUILDERS 2 ends its startup when Create fails (main+0x861260).
// Not cut: Context / Connection construction and destruction, Context::GetContextId (only read and write game objects).
#define SSF(m, cname, ...) HLE_FORCE(m, "ssl service (cut): fails", Result, cname, __VA_ARGS__) /* r187 (04-8): cada SSF loguea su fallo abajo */
HLE_FORCE("_ZN2nn3ssl10InitializeEv", "same lifecycle as nnsslInitialize, creates no session (cut)", Result, h_ssl_InitCpp, void) { return ssl_init(); }
HLE_FORCE("_ZN2nn3ssl8FinalizeEv", "pairs with Initialize (cut)", Result, h_ssl_FinCpp, void) { return ssl_fini(); }
/* r182 (04-1): Create/Destroy devolvian RES_OK con objeto nulo y sin
 * ssl::Initialize alguna vez. Sin objeto o sin referencias de
 * inicializacion, RES_FAIL; el caso valido offline (DQB2) no cambia.
 * El dominio de la version no consta: no se inventa. */
HLE_FORCE("_ZN2nn3ssl7Context6CreateENS1_10SslVersionE", "a session of the local ssl service: succeeds offline, connects to nothing (cut)", Result, h_ssl_CtxCreate, void *self, int v) { int ok = self && atomic_load(&g_ssl_refs); NET_LOG("[RED] ssl::Context::Create version %d: %s", v, ok ? "a local context only, it connects to nothing on the host" : "no object or ssl not initialized, refused"); return ok ? RES_OK : RES_FAIL; } /* r187 (04-8) */
HLE_FORCE("_ZN2nn3ssl7Context7DestroyEv", "pairs with Create (cut)", Result, h_ssl_CtxDestroy, void *self) { int ok = self && atomic_load(&g_ssl_refs); if (!ok) NET_LOG("[RED] ssl::Context::Destroy: no object or ssl not initialized, refused"); return ok ? RES_OK : RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl7Context19RegisterInternalPkiEPmNS1_11InternalPkiE", h_ssl_CtxRegPki, void *self, uint64_t *id, int p) { (void)self; (void)id; (void)p; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl7Context9RemovePkiEm", h_ssl_CtxRemovePki, void *self, uint64_t id) { (void)self; (void)id; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl14BuiltInManager28GetBuiltInCertificateBufSizeEPjPNS0_15CaCertificateIdEj", h_ssl_BiBufSize, uint32_t *o, void *ids, unsigned n) { (void)ids; (void)n; uint32_t z = 0; if (!sk_out(o, &z, sizeof z)) NET_LOG("[RED] ssl GetBuiltInCertificateBufSize: the zero size out is not writable: the guest keeps its previous size"); NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */   /* r94; r162 (04-7): outs ssl de fallo mudos (este y los tres siguientes) */
SSF("_ZN2nn3ssl14BuiltInManager22GetBuiltInCertificatesEPPNS1_22BuiltInCertificateInfoEPhjPNS0_15CaCertificateIdEj", h_ssl_BiCerts, void **o, uint8_t *b, unsigned bs, void *ids, unsigned n) { (void)o; (void)b; (void)bs; (void)ids; (void)n; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection6CreateEPNS0_7ContextE", h_ssl_CnCreate, void *self, void *ctx) { (void)self; (void)ctx; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection7DestroyEv", h_ssl_CnDestroy, void *self) { (void)self; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection11DoHandshakeEv", h_ssl_CnHandshake, void *self) { (void)self; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection11SetHostNameEPKcj", h_ssl_CnHost, void *self, const char *h, unsigned n) { (void)self; (void)h; (void)n; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection9SetIoModeENS1_6IoModeE", h_ssl_CnIoMode, void *self, int m) { (void)self; (void)m; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection19SetSessionCacheModeENS1_16SessionCacheModeE", h_ssl_CnCache, void *self, int m) { (void)self; (void)m; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection19SetSocketDescriptorEi", h_ssl_CnSock, void *self, int s) { (void)self; (void)s; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSF("_ZN2nn3ssl10Connection12GetLastErrorEPNS_6ResultE", h_ssl_CnLastErr, void *self, uint32_t *r) { (void)self; uint32_t z = RES_FAIL; if (!sk_out(r, &z, sizeof z)) NET_LOG("[RED] ssl Connection GetLastError: the error out is not writable: the guest keeps its previous error"); NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */   /* r94; r162 (04-7) */
SSF("_ZN2nn3ssl10Connection18GetVerifyCertErrorEPNS_6ResultE", h_ssl_CnVerifyErr, void *self, uint32_t *r) { (void)self; uint32_t z = RES_FAIL; if (!sk_out(r, &z, sizeof z)) NET_LOG("[RED] ssl Connection GetVerifyCertError: the error out is not writable: the guest keeps its previous error"); NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */   /* r94; r162 (04-7) */
SSF("_ZN2nn3ssl10Connection4PeekEPcPij", h_ssl_CnPeek, void *self, char *b, int *o, unsigned n) { (void)self; (void)b; (void)n; int z = 0; if (!sk_out(o, &z, sizeof z)) NET_LOG("[RED] ssl Connection Peek: the zero count out is not writable: the guest keeps its previous count"); NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */   /* r94; r162 (04-7) */
SSF("_ZN2nn3ssl10Connection4PollEPNS1_9PollEventES3_j", h_ssl_CnPoll, void *self, void *o, void *i, unsigned t) { (void)self; (void)o; (void)i; (void)t; NET_LOG("[RED] ssl service call fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
HLE_FORCE("_ZN2nn3ssl10Connection4ReadEPcj", "ssl service (cut): read returns -1", int, h_ssl_CnRead, void *self, char *b, unsigned n) { (void)self; (void)b; (void)n; NET_LOG("[RED] ssl::Connection::Read: no ssl connection on the host, answering -1"); return -1; } /* r187 (04-8) */
HLE_FORCE("_ZN2nn3ssl10Connection5WriteEPKcj", "ssl service (cut): write returns -1", int, h_ssl_CnWrite, void *self, const char *b, unsigned n) { (void)self; (void)b; (void)n; NET_LOG("[RED] ssl::Connection::Write: no ssl connection on the host, answering -1"); return -1; } /* r187 (04-8) */
// C interface: all return nnResult
#define SSC(m, cname) HLE_FORCE(m, "ssl service (cut): fails", Result, cname, void) { NET_LOG("[RED] ssl C call " #cname " fails on the host (cut)"); return RES_FAIL; } /* r187 (04-8) */
SSC("nnsslConnectionCreate", h_nssl_Create) SSC("nnsslConnectionDestroy", h_nssl_Destroy)
SSC("nnsslConnectionDoHandshakeWithCertBuffer", h_nssl_Handshake) SSC("nnsslConnectionGetConnectionId", h_nssl_GetId)
SSC("nnsslConnectionGetNextAlpnProto", h_nssl_GetAlpn) SSC("nnsslConnectionGetVerifyCertError", h_nssl_VerifyErr)
SSC("nnsslConnectionPeek", h_nssl_Peek) SSC("nnsslConnectionPending", h_nssl_Pending) SSC("nnsslConnectionRead", h_nssl_Read)
SSC("nnsslConnectionSetHostName", h_nssl_SetHost) SSC("nnsslConnectionSetIoMode", h_nssl_SetIo)
SSC("nnsslConnectionSetNextAlpnProto", h_nssl_SetAlpn) SSC("nnsslConnectionSetOption", h_nssl_SetOpt)
SSC("nnsslConnectionSetSessionCacheMode", h_nssl_SetCache) SSC("nnsslConnectionSetSocketDescriptor", h_nssl_SetSock)
SSC("nnsslConnectionSetVerifyOption", h_nssl_SetVerify) SSC("nnsslConnectionWrite", h_nssl_Write)
SSC("nnsslContextDestroy", h_nssl_CtxDestroy) SSC("nnsslContextGetContextId", h_nssl_CtxGetId)
