// Networking and peripheral system services (out of scope: online play, local wireless, friends, telemetry, SSL) as seen through newer SDKs: all made "unavailable", the game takes its offline branch.
// Only entry points that go to a service are hooked; library functions that only read and write the game's own buffers (prepo Add / Array / Struct, err ErrorResultVariant, friends getters, socket byte-order conversion) keep running in the SDK.
// Return convention as in hle_friends.c: Result returns RES_FAIL ("saved / submitted" kinds return RES_OK so the game does not retry); bool returns false; events get a bound SystemEvent that never fires.
#include "hle.h"
#include "hle_coop.h"
#include <stdatomic.h>   /* r128 (04-10): once de los Shutdown co-op */

static _Alignas(16) uint8_t g_ev_ldn[0x100];
/* r116 (04-1): outs guest con copia acotada, como friends en r93: escribir
 * en sitio sobre un puntero al borde de pagina o de solo lectura tumbaba
 * el host en la via que debia responder "no disponible". El fallo de la
 * copia se ignora y el retorno de error no cambia. */
/* r124 (04-2): los helpers devolvian void e ignoraban el fallo: los
 * llamantes que prometen RES_OK con el out escrito mentian si el out
 * era nulo o no cabia. Ahora devuelven si aterrizo. */
static int off_put(void *dst, const void *src, size_t n) { return dst && !plat_mem_write((uint64_t)(uintptr_t)dst, src, n); }
static int off_i32(int *dst, int v) { return off_put(dst, &v, sizeof v); }
static int off_u32(uint32_t *dst, uint32_t v) { return off_put(dst, &v, sizeof v); }
static int off_u64(uint64_t *dst, uint64_t v) { return off_put(dst, &v, sizeof v); }
static int off_ptr(void **dst) { void *z = NULL; return off_put(dst, &z, sizeof z); }
static int off_u8(uint8_t *dst, uint8_t v) { return off_put(dst, &v, sizeof v); }
/* r177 (04-4): los bucles por trozos sumaban el offset al puntero
 * guest (words+i, out+3*i): cerca de UINT64_MAX la suma envolvia a
 * memoria baja valida y la copia acotada leia/escribia otro objeto.
 * Direccion entera con envoltura comprobada; 0 = no cabe. */
static uint64_t off_chunk(const void *base, uint64_t off, uint64_t bytes) {
    uint64_t b = (uint64_t)(uintptr_t)base;
    return off > UINT64_MAX - b || bytes > UINT64_MAX - b - off ? 0 : b + off;
}
/* r155 (04-4): err/web/album logueaban por llamada guest sin acotar
 * (un bucle de ShowError/SaveScreenshot inundaba el log en el big
 * stack). Primeras 8 por sitio, como el resto de vias guest. */
#define OFF_LOG(...) do { static _Atomic int n_; if (atomic_load_explicit(&n_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&n_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r163 (04-9): fetch_add int sin tope, UB al envolver */

// ---------- prepo: telemetry reports. Saving / submitting all report success; nothing is sent ----------
HLE_FORCE("_ZN2nn5prepo10PlayReport4SaveERKNS_7account3UidE", "telemetry report save (user); nothing is sent, reports success", Result, h_prepo_SaveU, void *self, const void *uid) { return self && uid ? RES_OK : RES_FAIL; }   /* r126 (04-5): exito sin report/uid */
HLE_FORCE("_ZN2nn5prepo10PlayReport4SaveEv", "telemetry report save; nothing is sent, reports success", Result, h_prepo_Save, void *self) { return self ? RES_OK : RES_FAIL; }   /* r126 (04-5) */
// Send returns a nontrivial AsyncContext in the caller's x8 storage. The SDK's Result constructor creates a completed context with no IPC object.
static void prepo_complete_send(void *out) __attribute__((used));
static void prepo_complete_send(void *out) {
    void (*init)(void *, Result) = guest_sym("_ZN2nn5prepo12AsyncContextC1ENS_6ResultE");
    /* r155 (04-3): sin el constructor era die() en una llamada guest
     * (Send): un SDK sin ese simbolo tumbaba el host en vez de dejar
     * el contexto sin construir, como el resto de la via offline
     * degrada. Una linea roja y se sigue. */
    if (!init) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] prepo: missing AsyncContext(Result) constructor; the send context is left unconstructed"); return; }
    init(out, RES_OK);
}
static void h_prepo_SendU(void) __attribute__((naked));
HLE_FORCE("_ZN2nn5prepo10PlayReport4SendERKNS_7account3UidE", "telemetry send (user); completes offline without a service session", void, h_prepo_SendU, void) {
    __asm__("mov x0, x8\n\tb " PLAT_ASM_SYM(prepo_complete_send));
}
HLE_FORCE("_ZN2nn5prepo10InitializeEv", "telemetry init: the original connects to the prepo service (through sm), the host has no service process; no-op (Engage calls it explicitly)", Result, h_prepo_Init, void) { OFF_LOG("[RED] prepo::Initialize: no telemetry service on the host, reporting success"); return RES_OK; }   /* r183 (04-6): exito mudo sin sesion */
// Add the session ID / connection status to a report: on hardware these first connect to the prepo service for the session (Super Mario 3D World + Bowser's Fury calls them entering the save select); the host adds nothing and reports success
HLE_FORCE("_ZN2nn5prepo12AddSessionIdEPNS0_10PlayReportEPKc", "telemetry session ID: no service connection, nothing added, reports success", Result, h_prepo_AddSess, void *rep, const char *key) { return rep && key ? RES_OK : RES_FAIL; }   /* r126 (04-5) */
HLE_FORCE("_ZN2nn5prepo27AddInternetConnectionStatusEPNS0_10PlayReportEPKcS4_S4_", "telemetry internet connection status: no service connection, nothing added, reports success", Result, h_prepo_AddNet, void *rep, const char *a, const char *b, const char *c) { return rep && a && b && c ? RES_OK : RES_FAIL; }   /* r126 (04-5) */
HLE_FORCE("_ZN2nn5prepo28RequestImmediateTransmissionEv", "telemetry immediate upload; nothing is sent, reports success", Result, h_prepo_Tx, void) { OFF_LOG("[RED] prepo::RequestImmediateTransmission: nothing is sent on the host, reporting success"); return RES_OK; }   /* r183 (04-6) */

// ---------- ldn: local wireless. With a co-op node (DM_COOP set, hle_coop.c) the calls are the portable co-op module's; without, as before: initialization fails, state is always "none" ----------
#define LDN_N coop_node *cn = dm_coop_node()
HLE_FORCE("_ZN2nn3ldn10InitializeEv", "local wireless: the co-op module's (DM_COOP), else cut: initialization fails", Result, h_ldn_Init, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_initialize(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn8FinalizeEv", "local wireless: the co-op module's, else cut", void, h_ldn_Fini, void) { LDN_N; dm_coop_trace(__func__, 0); if (cn) coop_ldn_finalize(cn); dm_coop_set_event(NULL); }
HLE_FORCE("_ZN2nn3ldn8GetStateEv", "local wireless: the co-op module's state, else 0 (none)", int, h_ldn_State, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_state(cn) : (int64_t)(0); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn22AttachStateChangeEventEPNS_2os15SystemEventTypeE", "local wireless state event: bound; signalled by the co-op module's state changes, never otherwise", void, h_ldn_Attach, void *ev) { /* r158 (04-4): Attach(NULL) desvinculaba el evento anterior (dm_coop_set_event(NULL)) sin decirlo: los cambios de estado dejaban de senalarse. Sin evento no se toca el vinculo. */ if (ev && hle_bind_system_event(ev, 0)) dm_coop_set_event(ev);   /* r264 (04-1): sin vinculo, set_event guardaba binding 0 y pisaba el evento anterior bueno: los cambios dejaban de senalarse en silencio */ (void)g_ev_ldn; dm_coop_trace(__func__, 0); }
HLE_FORCE("_ZN2nn3ldn11OpenStationEv", "local wireless: the co-op module's, else cut", Result, h_ldn_OpenSta, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_open_station(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn12CloseStationEv", "local wireless: the co-op module's, else cut", Result, h_ldn_CloseSta, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_close_station(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn15OpenAccessPointEv", "local wireless: the co-op module's, else cut", Result, h_ldn_OpenAp, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_open_ap(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn16CloseAccessPointEv", "local wireless: the co-op module's, else cut", Result, h_ldn_CloseAp, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_close_ap(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn10DisconnectEv", "local wireless: the co-op module's, else cut", Result, h_ldn_Disc, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_disconnect(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn14DestroyNetworkEv", "local wireless: the co-op module's, else cut", Result, h_ldn_Destroy, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_destroy_network(cn) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn4ScanEPNS0_11NetworkInfoEPiiRKNS0_10ScanFilterEi", "local wireless scan: the co-op module's, else cut: 0 found", Result, h_ldn_Scan, void *out, int *n, int max, const void *f, int ch) {
    LDN_N; dm_coop_trace(__func__, cn ? 1 : 0); if (cn) return coop_ldn_scan(cn, out, n, max, f, ch); if (n && !off_i32(n, 0)) OFF_LOG("[RED] ldn::Scan: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-1): count de fallo mudo */
// the private calls (a session the stations know in advance) and the accept filter are Peanuts Co-op's too
HLE_FORCE("_ZN2nn3ldn11ScanPrivateEPNS0_11NetworkInfoEPiiRKNS0_10ScanFilterEi", "local wireless scan: the co-op module's, else cut: 0 found", Result, h_ldn_ScanP, void *out, int *n, int max, const void *f, int ch) {
    LDN_N; dm_coop_trace(__func__, cn ? 1 : 0); if (cn) return coop_ldn_scan(cn, out, n, max, f, ch); if (n && !off_i32(n, 0)) OFF_LOG("[RED] ldn::ScanPrivate: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-1) */

HLE_FORCE("_ZN2nn3ldn13CreateNetworkERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_10UserConfigE", "local wireless: the co-op module's, else cut", Result, h_ldn_Create,
          const void *a, const void *b, const void *c) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_create_network(cn, a, b, c) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
// CreateNetworkPrivate
HLE_FORCE("_ZN2nn3ldn20CreateNetworkPrivateERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_17SecurityParameterERKNS0_10UserConfigEiPKNS0_12AddressEntryE", "local wireless: the co-op module's, else cut",
          Result, h_ldn_CreateP, const void *a, const void *b, const void *c, const void *d, int n, const void *e) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_create_network_private(cn, a, b, c, d, n, e) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }

HLE_FORCE("_ZN2nn3ldn7ConnectERKNS0_11NetworkInfoERKNS0_14SecurityConfigERKNS0_10UserConfigEiNS0_13ConnectOptionE", "local wireless: the co-op module's, else cut", Result, h_ldn_Connect,
          const void *a, const void *b, const void *c, int v, int o) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_connect(cn, a, b, c, v, o) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
// ConnectPrivate
HLE_FORCE("_ZN2nn3ldn14ConnectPrivateERKNS0_13NetworkConfigERKNS0_14SecurityConfigERKNS0_17SecurityParameterERKNS0_10UserConfigEiNS0_13ConnectOptionE", "local wireless: the co-op module's, else cut",
          Result, h_ldn_ConnectP, const void *a, const void *b, const void *c, const void *d, int v, int o) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_connect_private(cn, a, b, c, d, v, o) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }

HLE_FORCE("_ZN2nn3ldn14GetNetworkInfoEPNS0_11NetworkInfoE", "local wireless: the co-op module's, else cut", Result, h_ldn_NetInfo, void *o) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_network_info(cn, o) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn14GetIpv4AddressEPNS0_11Ipv4AddressEPNS0_10SubnetMaskE", "local wireless: the co-op module's, else cut", Result, h_ldn_Ip, uint32_t *a, uint32_t *m) {
    LDN_N; if (cn) return coop_ldn_ipv4(cn, a, m); int ok = !a || off_u32(a, 0); ok = (!m || off_u32(m, 0)) & ok; if (!ok) OFF_LOG("[RED] ldn::GetIpv4Address: an out is not writable: the guest keeps its previous address"); return RES_FAIL; }   /* r163 (04-2): outs de fallo mudos */
HLE_FORCE("_ZN2nn3ldn20GetSecurityParameterEPNS0_17SecurityParameterE", "local wireless: the co-op module's, else cut", Result, h_ldn_SecPrm, void *o) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_security_parameter(cn, o) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn16SetAdvertiseDataEPKvm", "local wireless: the co-op module's, else cut", Result, h_ldn_Adv, const void *d, uint64_t n) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_set_advertise(cn, d, n) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn19GetDisconnectReasonEv", "local wireless: the co-op module's, else 0", int, h_ldn_DiscReason, void) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_disconnect_reason(cn) : (int64_t)(0); dm_coop_trace(__func__, r_); return r_; }
// the accept filter (MacAddress, 6 bytes, comes in one register: its first byte lowest)
HLE_FORCE("_ZN2nn3ldn20AddAcceptFilterEntryENS0_10MacAddressE", "local wireless: the co-op module's accept filter, else cut", Result, h_ldn_Filter, uint64_t mac) {
    LDN_N; uint8_t m[6]; for (int i = 0; i < 6; i++) m[i] = (uint8_t)(mac >> (8 * i));
    int64_t r_ = cn ? (int64_t)coop_ldn_add_accept_filter(cn, m) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }

HLE_FORCE("_ZN2nn3ldn22SetStationAcceptPolicyENS0_12AcceptPolicyE", "local wireless: the co-op module's, else cut", Result, h_ldn_Policy, int p) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_set_accept_policy(cn, p) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn6RejectENS0_11Ipv4AddressE", "local wireless: the co-op module's, else cut", Result, h_ldn_Reject, uint32_t a) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_reject(cn, a) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
HLE_FORCE("_ZN2nn3ldn16GetNetworkConfigEPNS0_13NetworkConfigE", "local wireless: the co-op module's, else cut", Result, h_ldn_NetCfg, void *o) { LDN_N; int64_t r_ = cn ? (int64_t)coop_ldn_network_config(cn, o) : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }
// How the console's radio is shared with its wireless controllers while the LDN runs: nothing to set here. Unhooked it reaches the SDK's own call, whose service object only the SDK's
// Initialize makes (hooked above): a null read (Super Smash Bros. Ultimate calls it right after Initialize)
HLE_FORCE("_ZN2nn3ldn32SetWirelessControllerRestrictionENS0_29WirelessControllerRestrictionE", "local wireless: wireless controllers alongside it; nothing to set, reports success with the co-op module, else cut", Result, h_ldn_WlCtl, int r) {
    LDN_N; (void)r; int64_t r_ = cn ? (int64_t)RES_OK : (int64_t)(RES_FAIL); dm_coop_trace(__func__, r_); return r_; }

// ---------- socket: offline. Initialization succeeds (the network library's global init depends on it), every later operation fails with errno = ENETDOWN ----------
enum { SK_ENETDOWN = 100, SK_ENETDOWN_OFF = 50, SK_EAI_FAIL = 4 };   // Linux's ENETDOWN, as Horizon numbers socket errors (hle_net.c SK_ENETDOWN), only with a co-op node; SK_ENETDOWN_OFF without one   //
// With a co-op node GetLastErrno reads the shared socket error code. Offline keeps the
// legacy thread-error behavior (including eventfds) exactly as before.
static int sk_plain_fail(void) { if (dm_coop_node()) dm_sk_seterr(SK_ENETDOWN); return -1; }
HLE_FORCE("_ZN2nn6socket10InitializeEPvmmi", "connects to the bsd socket service; offline, creates no session (cut)", Result, h_sk_Init4, void *mem, uint64_t sz, uint64_t alloc, int conc) { (void)alloc; (void)conc; if (!mem || !sz) OFF_LOG("[RED] socket::Initialize with no work memory (mem %p, size %llu): no session is created offline, reporting success anyway", mem, (unsigned long long)sz); return RES_OK; }   /* r183 (04-7): exito mudo con memoria nula/cero; el exito offline se conserva */
HLE_FORCE("_ZN2nn6socket8FinalizeEv", "pairs with Initialize (cut)", Result, h_sk_Fini, void) { OFF_LOG("[RED] socket::Finalize: no socket session to finalize offline, reporting success"); return RES_OK; }   /* r183 (04-7) */
HLE_FORCE("_ZN2nn6socket12GetLastErrnoEv", "offline: ENETDOWN", int, h_sk_Errno, void) { return dm_coop_node() ? dm_sk_geterr() : SK_ENETDOWN_OFF; }   // FreeBSD's 50 without a co-op node, as before (hle_net.c SK_ENETDOWN_OFF)
HLE_FORCE("_ZN2nn6socket6SocketEiii", "offline (cut): -1", int, h_sk_Socket3i, int a, int b, int c) { coop_node *cn = dm_coop_node(); if (cn) return dm_coop_ret(coop_vnet_socket(cn, a, b, c)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket8ShutdownEii", "offline (cut)", int, h_sk_Shutdown, int s, int h) {
    if (h < 0 || h > 2) return sk_plain_fail();
    /* r128 (04-10): sobre un vfd co-op devolvia 0 fingiendo exito (el
     * modulo no sirve shutdown y el socket sigue abierto), mientras
     * la sobrecarga de hle_net ya fallaba en rojo desde r127: el
     * juego creia cerrado un socket abierto segun la sobrecarga que
     * importara. Mismo fallo explicito hasta que el modulo lo exponga. */
    if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Shutdown on a co-op socket is not served by the co-op module; the socket stays open there"); }
    return sk_plain_fail();
}
HLE_FORCE("_ZN2nn6socket4BindEiPK8sockaddrj", "offline (cut)", int, h_sk_Bind, int s, const void *a, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_in_guest(s, a, n, 0)); return sk_plain_fail(); }
/* r128 (04-5): las sobrecargas plain pasaban el array guest tal cual
 * a dm_sk_poll/dm_sk_select, que leen/escriben pollfd y fd_sets en
 * sitio (hasta 65536 entradas): un array corto, al borde de pagina o
 * desmapeado durante la espera tumbaba el host en vez de dar EFAULT.
 * Las mismas copias acotadas que las nn::socket de hle_net. */
int dm_sk_poll_guest(void *fds, uint64_t n, int ms);   // hle_net.c
int dm_coop_send_guest(int s, const void *b, unsigned long n, int f, const void *a, unsigned al);   /* r131 (04-6): staging guest en hle_net.c */
int dm_coop_recv_guest(int s, void *b, unsigned long n, int f, void *a, unsigned *al);
int dm_coop_sa_in_guest(int s, const void *a, unsigned n, int connect_);
int dm_coop_sa_out_guest(int s, void *a, unsigned *n, int peer);
int dm_coop_setopt_guest(int s, int l, int o, const void *v, unsigned n);
int dm_coop_getopt_guest(int s, int l, int o, void *v, unsigned *n);
int dm_coop_ioctl_guest(int s, uint32_t req, void *d);
int dm_sk_select_guest(int nfds, void *r, void *w, void *e, void *t);
HLE_FORCE("_ZN2nn6socket4PollEP6pollfdmi", "offline: waits out the timeout when there is nothing to wait on, else fails", int, h_sk_Poll, void *p, uint64_t n, int t) { return dm_sk_poll_guest(p, n, t); }
// SDK 4's Select with plain fd_set / timeval (Dark Souls Remastered)
HLE_FORCE("_ZN2nn6socket6SelectEiP6fd_setS2_S2_P7timeval", "offline: waits out the timeout when there is nothing to wait on, else fails", int, h_sk_Select2, int n, void *r, void *w, void *e, void *t) { return dm_sk_select_guest(n, r, w, e, t); }
HLE_FORCE("_ZN2nn6socket6SendToEiPKvmiPK8sockaddrj", "offline (cut)", long, h_sk_SendTo, int s, const void *b, unsigned long n, int f, const void *a, unsigned al) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, f, a, al)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket6SendToEiPKvmNS0_7MsgFlagEPKNS0_8SockAddrEj", "offline (cut)", long, h_sk_SendTo2, int s, const void *b, unsigned long n, int f, const void *a, unsigned al) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, f, a, al)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket8RecvFromEiPvmiP8sockaddrPj", "offline (cut)", long, h_sk_RecvFrom2, int s, void *b, unsigned long n, int f, void *a, unsigned *al) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, f, a, al)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket11GetAddrInfoEPKcS2_PK8addrinfoPPS3_", "name resolution (cut): EAI_FAIL", int, h_sk_Gai2, const char *h, const char *s, const void *hint, void **res) { (void)h; (void)s; (void)hint; if (res && !off_ptr(res)) OFF_LOG("[RED] socket::GetAddrInfo: the null result out is not writable: the guest keeps its previous result"); return SK_EAI_FAIL; }   /* r163 (04-3): out de fallo mudo */
HLE_FORCE("_ZN2nn6socket12FreeAddrInfoEP8addrinfo", "pairs with GetAddrInfo (cut)", void, h_sk_FreeAi2, void *ai) { (void)ai; if (ai) OFF_LOG("[RED] socket FreeAddrInfo: GetAddrInfo is cut on the host, the address info was not allocated here"); } /* r187 (04-9) */
HLE_FORCE("_ZN2nn6socket11GAIStrErrorENS0_7AiErrnoE", "resolver error text", const char *, h_sk_GaiStr, int e) { (void)e; return "network unavailable"; }
// SDK 11's overloads with plain sockaddr / int arguments (Big Brain Academy: Brain vs. Brain, through Pia)
HLE_FORCE("_ZN2nn6socket7ConnectEiPK8sockaddrj", "offline (cut); a co-op datagram socket's default destination", int, h_sk_Connect2, int s, const void *a, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_in_guest(s, a, n, 1)); return sk_plain_fail(); }
/* r246 (04-2): la sobrecarga plain de Accept fallaba en silencio
 * incluso sobre un vfd co-op, mientras la de SockAddr (hle_net.c
 * r127) y Shutdown plain (r128) avisan en rojo de que el modulo no
 * lo sirve. Mismo aviso; el -1 y su errno no cambian. */
HLE_FORCE("_ZN2nn6socket6AcceptEiP8sockaddrPj", "offline (cut)", int, h_sk_Accept2, int s, void *a, unsigned *n) { (void)a; (void)n; if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Accept on a co-op socket is not served by the co-op module"); } return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket11GetSockNameEiP8sockaddrPj", "offline (cut)", int, h_sk_GetSockName2, int s, void *a, unsigned *n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_sa_out_guest(s, a, n, 0)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket10GetSockOptEiiiPvPj", "offline (cut)", int, h_sk_GetSockOpt2, int s, int l, int o, void *v, unsigned *n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_getopt_guest(s, l, o, v, n)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket10SetSockOptEiiiPKvj", "offline (cut)", int, h_sk_SetSockOpt2, int s, int l, int o, const void *v, unsigned n) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_setopt_guest(s, l, o, v, n)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket5FcntlEiiz", "offline (cut)", int, h_sk_Fcntl2, int s, int c, long a) { if (dm_coop_vfd(s)) return dm_coop_ret(coop_vnet_fcntl(dm_coop_node(), s, c, (int)a)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket4RecvEiPvmi", "offline (cut)", long, h_sk_Recv2, int s, void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_recv_guest(s, b, n, f, NULL, NULL)); return sk_plain_fail(); }
// Ioctl: FIONREAD (the next datagram's size; Unreal Engine's socket layer asks it before it reads) and FIONBIO on a co-op datagram socket
HLE_FORCE("_ZN2nn6socket5IoctlEijPvm", "offline (cut); FIONREAD / FIONBIO on a co-op datagram socket", int, h_sk_Ioctl, int s, uint32_t req, void *d, uint64_t n) {
    (void)n; if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_ioctl_guest(s, req, d)); return sk_plain_fail(); }
HLE_FORCE("_ZN2nn6socket5IoctlEiNS0_12IoctlCommandEPvm", "offline (cut); FIONREAD / FIONBIO on a co-op datagram socket", int, h_sk_IoctlE, int s, uint32_t req, void *d, uint64_t n) {
    (void)n; if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_ioctl_guest(s, req, d)); return sk_plain_fail(); }

HLE_FORCE("_ZN2nn6socket4SendEiPKvmi", "offline (cut)", long, h_sk_Send2, int s, const void *b, unsigned long n, int f) { if (dm_coop_vfd(s)) return dm_coop_ret(dm_coop_send_guest(s, b, n, f, NULL, 0)); return sk_plain_fail(); }

// ---------- irsensor: the Joy-Con IR camera (Big Brain Academy: Brain vs. Brain's input layer makes one per controller). The host has none: every camera is unconnected,
// processors cannot run and report no states. The default-config getters and MakeRect only fill the game's structs and keep running in the SDK ----------
enum { IRS_UNCONNECTED = 2 };   // IrCameraStatus: 0 available, 1 unsupported, 2 unconnected (the game takes 0 as "available", main+0x497fd4)
HLE_FORCE("_ZN2nn8irsensor17GetIrCameraHandleERKj", "IR camera handle of a controller (player number in the low byte)", uint32_t, h_irs_Handle, const uint32_t *npad) { uint32_t v = 0; return npad && !plat_mem_read((uint64_t)(uintptr_t)npad, &v, sizeof v) ? v & 0xff : 0; }   /* r105 nulo; r124 (04-2): en sitio, uno sin mapear tumbaba el host */
HLE_FORCE("_ZN2nn8irsensor10InitializeERKNS0_14IrCameraHandleE", "IR camera (cut): nothing to initialize", void, h_irs_Init, const void *h) { (void)h; OFF_LOG("[RED] irsensor::Initialize: the host has no IR camera (status keeps reporting unconnected)"); }   /* r185 (04-7): init/finalize/stop mudos; status y Run* ya responden honesto */
HLE_FORCE("_ZN2nn8irsensor8FinalizeERKNS0_14IrCameraHandleE", "IR camera (cut)", void, h_irs_Fini, const void *h) { (void)h; OFF_LOG("[RED] irsensor::Finalize: no IR camera was initialized on the host"); }   /* r185 (04-7) */
HLE_FORCE("_ZN2nn8irsensor17GetIrCameraStatusERKNS0_14IrCameraHandleE", "IR camera (cut): unconnected", int, h_irs_Status, const void *h) { (void)h; OFF_LOG("[RED] irsensor::GetIrCameraStatus: no IR camera on the host, answering unconnected anyway"); return IRS_UNCONNECTED; } /* r187 (04-9) */
HLE_FORCE("_ZN2nn8irsensor18StopImageProcessorERKNS0_14IrCameraHandleE", "IR camera (cut)", void, h_irs_Stop, const void *h) { (void)h; OFF_LOG("[RED] irsensor::StopImageProcessor: no image processor is running on the host"); }   /* r185 (04-7) */
HLE_FORCE("_ZN2nn8irsensor18RunMomentProcessorERKNS0_14IrCameraHandleERKNS0_21MomentProcessorConfigE", "IR camera (cut)", Result, h_irs_RunMoment, const void *h, const void *c) { (void)h; (void)c; OFF_LOG("[RED] irsensor::RunMomentProcessor: no IR camera on the host, the processor does not run"); return RES_FAIL; } /* r187 (04-9) */
HLE_FORCE("_ZN2nn8irsensor22RunClusteringProcessorERKNS0_14IrCameraHandleERKNS0_25ClusteringProcessorConfigE", "IR camera (cut)", Result, h_irs_RunCluster, const void *h, const void *c) { (void)h; (void)c; OFF_LOG("[RED] irsensor::RunClusteringProcessor: no IR camera on the host, the processor does not run"); return RES_FAIL; } /* r187 (04-9) */
HLE_FORCE("_ZN2nn8irsensor15RunHandAnalysisERKNS0_14IrCameraHandleERKNS0_18HandAnalysisConfigE", "IR camera (cut)", Result, h_irs_RunHand, const void *h, const void *c) { (void)h; (void)c; OFF_LOG("[RED] irsensor::RunHandAnalysis: no IR camera on the host, the processor does not run"); return RES_FAIL; } /* r187 (04-9) */
/* r246 (04-3): estas tres y album::SaveAndShareScreenshot sin id
 * devolvian RES_FAIL mudas mientras sus hermanas avisan en rojo
 * desde r187: el guest recibia el fallo sin que el log dijera que
 * es la via cortada y no un error suyo. */
HLE_FORCE("_ZN2nn8irsensor25RunImageTransferProcessorERKNS0_14IrCameraHandleERKNS0_28ImageTransferProcessorConfigEPvm", "IR camera (cut)", Result, h_irs_RunImage,
          const void *h, const void *c, void *b, size_t n) { (void)h; (void)c; (void)b; (void)n; OFF_LOG("[RED] irsensor::RunImageTransferProcessor: no IR camera on the host, the processor does not run"); return RES_FAIL; }
HLE_FORCE("_ZN2nn8irsensor25RunImageTransferProcessorERKNS0_14IrCameraHandleERKNS0_30ImageTransferProcessorExConfigEPvm", "IR camera (cut)", Result, h_irs_RunImageEx,
          const void *h, const void *c, void *b, size_t n) { (void)h; (void)c; (void)b; (void)n; OFF_LOG("[RED] irsensor::RunImageTransferProcessor (Ex): no IR camera on the host, the processor does not run"); return RES_FAIL; }
HLE_FORCE("_ZN2nn8irsensor24GetMomentProcessorStatesEPNS0_20MomentProcessorStateEPiiRKNS0_14IrCameraHandleE", "IR camera (cut): 0 states", Result, h_irs_Moment,
          void *s, int *n, int max, const void *h) { (void)s; (void)max; (void)h; if (n && !off_i32(n, 0)) OFF_LOG("[RED] irsensor::GetMomentProcessorStates: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-4): count de fallo mudo */
HLE_FORCE("_ZN2nn8irsensor28GetClusteringProcessorStatesEPNS0_24ClusteringProcessorStateEPiiRKNS0_14IrCameraHandleE", "IR camera (cut): 0 states", Result, h_irs_Cluster,
          void *s, int *n, int max, const void *h) { (void)s; (void)max; (void)h; if (n && !off_i32(n, 0)) OFF_LOG("[RED] irsensor::GetClusteringProcessorStates: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-4) */
HLE_FORCE("_ZN2nn8irsensor25GetHandAnalysisImageStateEPNS0_22HandAnalysisImageStateEPiilRKNS0_14IrCameraHandleE", "IR camera (cut): 0 states", Result, h_irs_HandImage,
          void *s, int *n, int max, int64_t since, const void *h) { (void)s; (void)max; (void)since; (void)h; if (n && !off_i32(n, 0)) OFF_LOG("[RED] irsensor::GetHandAnalysisImageState: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-4) */
HLE_FORCE("_ZN2nn8irsensor30GetHandAnalysisSilhouetteStateEPNS0_27HandAnalysisSilhouetteStateEPiilRKNS0_14IrCameraHandleE", "IR camera (cut): 0 states", Result, h_irs_HandSil,
          void *s, int *n, int max, int64_t since, const void *h) { (void)s; (void)max; (void)since; (void)h; if (n && !off_i32(n, 0)) OFF_LOG("[RED] irsensor::GetHandAnalysisSilhouetteState: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-4) */
HLE_FORCE("_ZN2nn8irsensor30GetImageTransferProcessorStateEPNS0_27ImageTransferProcessorStateEPvmRKNS0_14IrCameraHandleE", "IR camera (cut)", Result, h_irs_ImageState,
          void *s, void *b, size_t n, const void *h) { (void)s; (void)b; (void)n; (void)h; OFF_LOG("[RED] irsensor::GetImageTransferProcessorState: no IR camera on the host, no state"); return RES_FAIL; }   /* r246 (04-3) */

// ---------- ssl: offline, creating a context fails ----------
HLE_FORCE("_ZN2nn3ssl7Context15ImportClientPkiEPmPKcS4_jj", "SSL (cut)", Result, h_ssl_ImpCli, void *self, uint64_t *id, const char *a, const char *b, unsigned x, unsigned y) { (void)self; (void)a; (void)b; (void)x; (void)y; if (id && !off_u64(id, 0)) OFF_LOG("[RED] ssl::Context::ImportClientPki: the zero id out is not writable: the guest keeps its previous id"); return RES_FAIL; }   /* r163 (04-5): outs ssl de fallo mudos */
HLE_FORCE("_ZN2nn3ssl7Context15ImportServerPkiEPmPKcjNS0_17CertificateFormatE", "SSL (cut)", Result, h_ssl_ImpSrv, void *self, uint64_t *id, const char *a, unsigned n, int f) { (void)self; (void)a; (void)n; (void)f; if (id && !off_u64(id, 0)) OFF_LOG("[RED] ssl::Context::ImportServerPki: the zero id out is not writable: the guest keeps its previous id"); return RES_FAIL; }   /* r163 (04-5) */
HLE_FORCE("_ZN2nn3ssl7Context9ImportCrlEPmPKcj", "SSL (cut)", Result, h_ssl_ImpCrl, void *self, uint64_t *id, const char *a, unsigned n) { (void)self; (void)a; (void)n; if (id && !off_u64(id, 0)) OFF_LOG("[RED] ssl::Context::ImportCrl: the zero id out is not writable: the guest keeps its previous id"); return RES_FAIL; }   /* r163 (04-5) */
HLE_FORCE("_ZN2nn3ssl14BuiltInManager22GetBuiltInCertificatesEPPNS0_26BuiltInCertificateInfoBaseEPhjPNS0_15CaCertificateIdEj", "SSL (cut)", Result, h_ssl_Certs,
          void **out, uint8_t *buf, unsigned bn, void *ids, unsigned n) { (void)buf; (void)bn; (void)ids; (void)n; if (out && !off_ptr(out)) OFF_LOG("[RED] ssl::BuiltInManager::GetBuiltInCertificates: the null out is not writable: the guest keeps its previous certificates"); return RES_FAIL; }   /* r163 (04-5) */

// ---------- nifm / nsd: offline ----------
HLE_FORCE("_ZN2nn4nifm19SetLocalNetworkModeEb", "the local network mode switch: kept for IsNetworkAvailable with a co-op node (hle_net.c)", void, h_nifm_LocalMode, unsigned on) { dm_nifm_local_mode((on & 0xff) != 0); }   /* r177 (04-9): bool = byte bajo entero (hle_oe), no solo el bit 0 */
HLE_FORCE("_ZN2nn4nifm27SubmitNetworkRequestAndWaitEv", "offline: the network request is not submitted (returns at once, IsNetworkAvailable is always false)", void, h_nifm_SubmitWait, void) { OFF_LOG("[RED] nifm::SubmitNetworkRequestAndWait: offline, no network request is submitted"); }   /* r186 (04-9) */
HLE_FORCE("_ZN2nn4nifm22GetCurrentIpConfigInfoEP7in_addrS2_S2_S2_S2_", "offline: no IP configuration", Result, h_nifm_IpCfg, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d, uint32_t *e) {
    uint32_t *p[5] = {a, b, c, d, e}; int ok = 1; for (int i = 0; i < 5; i++) ok = (!p[i] || off_u32(p[i], 0)) & ok; if (!ok) OFF_LOG("[RED] nifm::GetCurrentIpConfigInfo: an out is not writable: the guest keeps its previous configuration"); return RES_FAIL;   /* r163 (04-6): outs de fallo mudos */
}
// SDK 10's functions of the same name take socket::InAddr / in_addr, exactly the other way round from the generation above and in hle_net.c (Super Mario 3D World + Bowser's Fury)
HLE_FORCE("_ZN2nn4nifm22GetCurrentIpConfigInfoEPNS_6socket6InAddrES3_S3_S3_S3_", "offline: no IP configuration (SDK 10 overload)", Result, h_nifm_IpCfg10, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d, uint32_t *e) {
    uint32_t *p[5] = {a, b, c, d, e}; int ok = 1; for (int i = 0; i < 5; i++) ok = (!p[i] || off_u32(p[i], 0)) & ok; if (!ok) OFF_LOG("[RED] nifm::GetCurrentIpConfigInfo (SDK 10): an out is not writable: the guest keeps its previous configuration"); return RES_FAIL;   /* r163 (04-6) */
}
HLE_FORCE("_ZN2nn4nifm26GetCurrentPrimaryIpAddressEP7in_addr", "offline: no IP (SDK 10 overload)", Result, h_nifm_GetIp10, uint32_t *a) { if (a && !off_u32(a, 0)) OFF_LOG("[RED] nifm::GetCurrentPrimaryIpAddress: the zero out is not writable: the guest keeps its previous address"); return RES_FAIL; }   /* r163 (04-6) */
// SDK 21 (Star Fox): the IPv4 and IPv6 configurations at once, with their counts
HLE_FORCE("_ZN2nn4nifm18GetCurrentIpConfigEPNS0_10Ipv4ConfigEPiPNS0_10Ipv6ConfigES3_ii", "offline: no IP configuration (SDK 21 overload)", Result, h_nifm_IpCfg21,
          void *v4, int *n4, void *v6, int *n6, int c4, int c6) { (void)v4; (void)v6; (void)c4; (void)c6; int ok = !n4 || off_i32(n4, 0); ok = (!n6 || off_i32(n6, 0)) & ok; if (!ok) OFF_LOG("[RED] nifm::GetCurrentIpConfig: a zero count out is not writable: the guest keeps its previous counts"); return RES_FAIL; }   /* r163 (04-6) */
// EnvironmentIdentifier = char[8]: retail environment "lp1"
HLE_FORCE("_ZN2nn3nsd24GetEnvironmentIdentifierEPNS0_21EnvironmentIdentifierE", "server environment name: retail lp1", void, h_nsd_EnvId, char *out) { char id[8] = {0}; memcpy(id, "lp1", 3); if (out && !off_put(out, id, sizeof id)) OFF_LOG("[RED] nsd::GetEnvironmentIdentifier: the out is not writable: the guest keeps its previous identifier"); }   /* r163 (04-7): out de exito mudo */   /* r116 (04-1) */
// the SDK's application environment query returns the retail enum (Lp = 1) for the same environment.
HLE_FORCE("_ZN2nn3nsd35GetApplicationServerEnvironmentTypeEv", "server environment type: retail lp", uint32_t, h_nsd_EnvType, void) { OFF_LOG("[RED] nsd::GetApplicationServerEnvironmentType: no server environment on the host, answering retail lp anyway"); return 1; } /* r187 (04-9) */

// ---------- friends: newer SDK overloads ----------
HLE_FORCE("_ZN2nn7friends12SetAllocatorEPFPvmEPFvS1_mE", "friends library allocator; no session is created, ignored", void, h_fr_SetAlloc, void *a, void *f) { (void)a; (void)f; OFF_LOG("[RED] friends::SetAllocator: no friends session is created, the allocator is not kept"); }   /* r186 (04-4) */
HLE_FORCE("_ZN2nn7friends13GetFriendListEPiPNS0_6FriendERKNS_7account3UidEiiRKNS0_12FriendFilterE", "friend list is empty (cut)", Result, h_fr_List2,
          int *count, void *out, const void *uid, int off, int n, const void *filt) { (void)out; (void)uid; (void)off; (void)n; (void)filt; if (count && !off_i32(count, 0)) OFF_LOG("[RED] friends::GetFriendList: the zero count out is not writable: the guest keeps its previous count"); return RES_FAIL; }   /* r163 (04-8): count de fallo mudo */
HLE_FORCE("_ZN2nn7friends27CheckFriendListAvailabilityEPbRKNS_7account3UidE", "friend list unavailable (cut)", Result, h_fr_ListAvail, uint8_t *out, const void *uid) { return uid && off_u8(out, 0) ? RES_OK : RES_FAIL; }   /* r137 (04-3): exito sin uid */   /* r124 (04-2) */
HLE_FORCE("_ZN2nn7friends32CheckBlockedUserListAvailabilityEPbRKNS_7account3UidE", "blocked user list unavailable (cut)", Result, h_fr_BlockedAvail, uint8_t *out, const void *uid) { return uid && off_u8(out, 0) ? RES_OK : RES_FAIL; }   /* r137 (04-3) */   /* r124 (04-2) */
HLE_FORCE("_ZN2nn7friends25EnsureFriendListAvailableEPNS0_12AsyncContextERKNS_7account3UidE", "friend list (cut): the request fails at once", Result, h_fr_ListEnsure, void *ctx, const void *uid) { (void)ctx; (void)uid; OFF_LOG("[RED] friends::EnsureFriendListAvailable: no friend list on the host (cut), the request fails at once"); return RES_FAIL; } /* r187 (04-9) */
HLE_FORCE("_ZN2nn7friends12AsyncContext7HasDoneEPb", "async context: always done", Result, h_fr_AcHasDone, void *self, uint8_t *done) { return self && off_u8(done, 1) ? RES_OK : RES_FAIL; }   /* r137 (04-3): exito sin objeto */   /* r124 (04-2) */
// succeeds while a co-op node exists, as the older overload (hle_friends.c, local play's play history)
HLE_FORCE("_ZN2nn7friends14AddPlayHistoryERKNS_7account3UidERKNS0_26PlayHistoryRegistrationKeyERKNS0_15InAppScreenNameESA_", "play history: registered nowhere; succeeds while a co-op node exists, else cut",
          Result, h_fr_PlayHist2, const void *uid, const void *key, const void *a, const void *b) {
    /* r155 (04-2): idem la sobrecarga vieja: uid/clave/nombres
     * legibles acotados, no solo no nulos. */
    /* r177 (04-3): la vieja rechazo clave cero y nombres vacios en
     * r169 y esta seguia aceptando uid/clave todo cero y nombres
     * vacios con co-op. Mismas comprobaciones. */
    uint8_t ub[16], buf[0x40], ca, cb;
    if (!uid || !key || !a || !b || plat_mem_read((uint64_t)(uintptr_t)uid, ub, sizeof ub)
        || plat_mem_read((uint64_t)(uintptr_t)key, buf, sizeof buf)
        || plat_mem_read((uint64_t)(uintptr_t)a, &ca, 1) || plat_mem_read((uint64_t)(uintptr_t)b, &cb, 1)) return RES_FAIL;
    uint8_t any_u = 0, any_k = 0;
    for (int i = 0; i < 16; i++) any_u |= ub[i];
    for (int i = 0; i < 0x40; i++) any_k |= buf[i];
    return any_u && any_k && ca && cb && dm_coop_node() ? RES_OK : RES_FAIL; }   /* r137 (04-1): la sobrecarga nueva no exigia uid/clave/nombres, como r136 en la vieja */

// ---------- ngc: newer SDK overloads (with bool). Always judged as no profanity ----------
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter10InitializeEPvmb", "profanity filter init; the host has no word list", Result, h_ngc_Init3, void *self, void *work, uint64_t sz, unsigned check) { (void)check; return self && work && sz ? RES_OK : RES_FAIL; }   /* r126 (04-5): init sin objeto/work tenia exito */
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter19CheckProfanityWordsEPjjPPKDsm", "profanity check: no profanity in anything", Result, h_ngc_Check16, void *self, uint32_t *out, unsigned mask, const void **words, uint64_t n) {
    (void)mask;
    /* r135 (04-4): exito sin objeto ni palabras que comprobar (self o
     * words nulos con n>0 escribia ceros y RES_OK), contra el patron
     * r126 de no dar exito sin objeto/argumentos. */
    if (!self || (n && !words)) return RES_FAIL;
    /* r90: n sin tope escribia ceros muy pasado el array del juego (o
     * giraba para siempre); el tope del pdm de abajo, y pasado el no se
     * finge exito sobre lo no escrito. */
    if (n > 100000) return RES_FAIL;
    if (n && !out) return RES_FAIL;   // r105: exito sin escribir la salida
    /* r155 (04-5): el array de palabras guest no se leia: uno corto o
     * sin mapear recibia exito y ceros como si se hubiera comprobado.
     * Leer los punteros por trozos antes de escribir la salida. */
    for (uint64_t i = 0; i < n;) { const void *ptrs[128]; uint64_t chunk = n - i > 128 ? 128 : n - i;
        uint64_t wa = off_chunk(words, i * sizeof *words, chunk * sizeof *words);   /* r177 (04-4) */
        if (!wa || plat_mem_read(wa, ptrs, (size_t)chunk * sizeof *words)) return RES_FAIL;
        /* r158 (04-5): los punteros a palabra no se validaban: uno nulo
         * o ilegible recibia ceros y RES_OK como si se hubiera
         * comprobado esa palabra. */
        for (uint64_t k = 0; k < chunk; k++) { uint8_t c; if (!ptrs[k] || plat_mem_read((uint64_t)(uintptr_t)ptrs[k], &c, 1)) return RES_FAIL; }
        i += chunk; }
    /* r124 (04-1): out se escribia en sitio: uno corto o sin mapear
     * tumbaba el host con RES_OK prometido. Ceros acotados por trozos. */
    static const uint32_t zeros[256] = {0};
    for (uint64_t i = 0; i < n;) {
        uint64_t chunk = n - i > 256 ? 256 : n - i;
        uint64_t oa = off_chunk(out, i * sizeof *out, chunk * sizeof *out);   /* r177 (04-4) */
        if (!oa || plat_mem_write(oa, zeros, (size_t)chunk * sizeof *out)) return RES_FAIL;
        i += chunk;
    }
    return RES_OK;
}
// The China-region checks (Cruis'n Blast's name entry after a race) go to the ngct:u service through nn::ngc::t::Match, which the host does not serve
HLE_FORCE("_ZN2nn3ngc47CheckProfanityWordsInTextForPlatformRegionChinaEPbPKc", "China-region profanity check (ngct:u): no profanity", Result, h_ngc_CheckCn, uint8_t *out, const char *text) { return text && off_u8(out, 0) ? RES_OK : RES_FAIL; }   /* r137 (04-3): exito sin texto que comprobar */   /* r124 (04-2) */
HLE_FORCE("_ZN2nn3ngc46MaskProfanityWordsInTextForPlatformRegionChinaEPc", "China-region profanity masking (ngct:u): nothing is masked", Result, h_ngc_MaskCn, char *text) { return text ? RES_OK : RES_FAIL; }   /* r126 (04-5): enmascarar un nulo tenia exito */

// ---------- err: error display applet. Only logged, no UI is shown ----------
// every nn::err stand-in runs on the host's big stack (HLE_FORCE_BIG, hle_bigstack.c). Games call them from any thread, and Mario Kart 8 Deluxe's local
// play shows its errors from a thread with a 4 KiB stack: the log line's fprintf (and DM_APPLET's own lines) ran past it (SIGSEGV). On hardware the call only starts the applet
HLE_FORCE_BIG("_ZN2nn3err9ShowErrorENS0_9ErrorCodeE", "error display applet; the host only logs it", void, h_err_ShowCode, uint64_t code) { DM_APPLET("error"); OFF_LOG("game asks to show an error: %04u-%04u", (unsigned)(code & 0xffffffff), (unsigned)(code >> 32)); }
HLE_FORCE_BIG("_ZN2nn3err9ShowErrorERKNS0_18ErrorResultVariantE", "error display applet; the host only logs it", void, h_err_ShowVar, const void *v) { DM_APPLET("error"); (void)v; OFF_LOG("game asks to show an error (ErrorResultVariant)"); }
HLE_FORCE_BIG("_ZN2nn3err40ShowUnacceptableAddOnContentVersionErrorEv", "add-on content version mismatch error applet; the host only logs it", void, h_err_AocVer, void) { DM_APPLET("error"); OFF_LOG("game asks to show an error: add-on content version mismatch"); }
HLE_FORCE_BIG("_ZN2nn3err39ShowUnacceptableApplicationVersionErrorEv", "game version mismatch error applet; the host only logs it", void, h_err_AppVer, void) { DM_APPLET("error"); OFF_LOG("game asks to show an error: game version mismatch"); }
// Pokémon Legends: Z-A (SDK 19): the application's own error screen (an error code number and two messages in the argument) goes through the error applet as well
HLE_FORCE_BIG("_ZN2nn3err20ShowApplicationErrorERKNS0_19ApplicationErrorArgE", "application error applet; the host only logs it", void, h_err_ShowApp, const void *arg) { DM_APPLET("error"); (void)arg; OFF_LOG("game asks to show an application error (ApplicationErrorArg)"); }
// Pokémon Sword (SDK 7.3.2): the error applet's network service form, after a failed online call
HLE_FORCE_BIG("_ZN2nn3err23ShowNetworkServiceErrorENS0_9ErrorCodeE", "network service error applet; the host only logs it", void, h_err_ShowNet, uint64_t code) { DM_APPLET("error"); OFF_LOG("game asks to show a network service error: %04u-%04u", (unsigned)(code & 0xffffffff), (unsigned)(code >> 32)); }

// ---------- pdm: the system's play log ----------
// Pokémon Sword asks at boot how often this user has launched two other games (main+0xc88074, one ID each call, 0x18 bytes {application ID, play time, launch count} per entry; the result is
// not read, a launch count of at least 1 is): the host keeps no play log, so every one was never played. The SDK's own call opens the pdm service (null read at sdk+0x336ccc)
HLE_FORCE("_ZN2nn3pdm30QueryApplicationPlayStatisticsEPNS0_25ApplicationPlayStatisticsERKNS_7account3UidEPKNS_13ApplicationIdEi", "play statistics of other games: never played (the host keeps no play log)",
          Result, h_pdm_QueryStats, uint64_t *out, const void *uid, const uint64_t *ids, int n) {
    /* r158 (04-6): el uid solo se exigia no nulo: uno ilegible tenia
     * exito con estadisticas de un usuario que no existe. */
    { uint8_t ub[16]; if (!uid || plat_mem_read((uint64_t)(uintptr_t)uid, ub, sizeof ub)) return RES_FAIL; }   /* r137 (04-4): exito sin usuario */
    /* r105: n pasado el tope se clampaba y se devolvia exito sobre lo no
     * escrito (el ngc de arriba devuelve RES_FAIL por eso mismo, r90), y
     * con out/ids nulos o n negativo tambien habia exito sin escribir. */
    if (n < 0 || n > 100000 || (n && (!out || !ids))) return RES_FAIL;
    /* r124 (04-1): ids se leia y out se escribia en sitio. Por trozos
     * acotados; si no cabe entero, RES_FAIL sin fingir el resto. */
    for (int i = 0; i < n;) {
        uint64_t in[128], stage[128 * 3];
        int chunk = n - i > 128 ? 128 : n - i;
        uint64_t ia = off_chunk(ids, (uint64_t)i * sizeof *ids, (uint64_t)chunk * sizeof *ids);   /* r177 (04-4) */
        if (!ia || plat_mem_read(ia, in, (size_t)chunk * sizeof *ids)) return RES_FAIL;
        for (int k = 0; k < chunk; k++) { stage[3 * k] = in[k]; stage[3 * k + 1] = 0; stage[3 * k + 2] = 0; }
        uint64_t oa = off_chunk(out, 3 * (uint64_t)i * sizeof *out, (uint64_t)chunk * 3 * sizeof *out);
        if (!oa || plat_mem_write(oa, stage, (size_t)chunk * 3 * sizeof *out)) return RES_FAIL;
        i += chunk;
    }
    return RES_OK;
}
// the overload without a user, which returns how many entries it wrote. PICROSS S4 to S9 (SDK 13.3.2, Unity 2019.4) ask it at boot for the earlier PICROSS S
// titles (a bonus for their saves) and crashed on the SDK's null pdm session (QueryApplicationPlayStatistics+0xb4, sdk+0x387124 on S4 1.4.2). Every one was never played, as above
HLE_FORCE("_ZN2nn3pdm30QueryApplicationPlayStatisticsEPNS0_25ApplicationPlayStatisticsEPKNS_13ApplicationIdEi", "play statistics of other games, no user: never played",
          int, h_pdm_QueryStatsAny, uint64_t *out, const uint64_t *ids, int n) {
    /* r124 (04-1): idem en sitio; se cuenta solo lo escrito entero. */
    int i = 0; if (n > 100000) n = 100000;
    while (out && ids && i < n) {
        uint64_t in[128], stage[128 * 3];
        int chunk = n - i > 128 ? 128 : n - i;
        uint64_t ia = off_chunk(ids, (uint64_t)i * sizeof *ids, (uint64_t)chunk * sizeof *ids);   /* r177 (04-4) */
        if (!ia || plat_mem_read(ia, in, (size_t)chunk * sizeof *ids)) break;
        for (int k = 0; k < chunk; k++) { stage[3 * k] = in[k]; stage[3 * k + 1] = 0; stage[3 * k + 2] = 0; }
        uint64_t oa = off_chunk(out, 3 * (uint64_t)i * sizeof *out, (uint64_t)chunk * 3 * sizeof *out);
        if (!oa || plat_mem_write(oa, stage, (size_t)chunk * 3 * sizeof *out)) break;
        i += chunk;
    }
    return i;
}

// ---------- web: web page applet (online lobby). Unavailable ----------
HLE_FORCE("_ZN2nn3web13ShowLobbyPageEPNS0_20LobbyPageReturnValueERKNS0_16ShowLobbyPageArgE", "online lobby web applet (cut)", Result, h_web_Lobby, void *rv, const void *arg) { (void)rv; (void)arg; OFF_LOG("web::ShowLobbyPage (cut)"); return RES_FAIL; }
// Tears of the Kingdom imports the general web page applet too (the game constructs the return value itself, so it stays as constructed)
HLE_FORCE("_ZN2nn3web11ShowWebPageEPNS0_18WebPageReturnValueERKNS0_14ShowWebPageArgE", "web page applet (cut)", Result, h_web_Page, void *rv, const void *arg) { (void)rv; (void)arg; OFF_LOG("web::ShowWebPage (cut)"); return RES_FAIL; }
// Octopath Traveler 0 imports the offline HTML page applet too (pages shipped in the game's HTML document NCA, which the host does not extract).
// BioShock Infinite (SDK 9.3.1) shows two offline EULA/privacy pages at boot and loops until ShowOfflineHtmlPage returns RES_OK with OfflineExitReason == 4 (CallbackUrlReached, offset 0 in OfflineHtmlPageReturnValue).
HLE_FORCE("_ZN2nn3web19ShowOfflineHtmlPageEPNS0_26OfflineHtmlPageReturnValueERKNS0_22ShowOfflineHtmlPageArgE", "offline HTML page applet (auto-accepted)", Result, h_web_Offline, void *rv, const void *arg) {
    /* r158 (04-7): sin argumento tambien auto-aceptaba (RES_OK con
     * CallbackUrlReached): una llamada sin la pagina que mostrar
     * parecia aceptada por el usuario. */
    if (!arg) return RES_FAIL;
    uint32_t reason = 4;   // OfflineExitReason::CallbackUrlReached
    if (!off_u32((uint32_t *)rv, reason)) return RES_FAIL;   /* r124 (04-2): rv en sitio y RES_OK sin escribir */
    OFF_LOG("web::ShowOfflineHtmlPage (auto-accepted)");
    return RES_OK;
}

// ---------- C interface (nnsocket* / nnssl*): offline as well. The arguments are all in registers and the host does not look at them ----------
/* r246 (04-2): la familia C ignoraba sus argumentos y devolvia -1
 * sin fijar el codigo de error: nnsocketSocket si delega en co-op
 * (hle_net.c), asi que un vfd co-op llegaba aqui y el guest leia el
 * errno rancio de otra llamada (o 0 tras SetLastErrno) sin linea
 * roja. Argumentos reales, aviso co-op como las demas vias y el
 * codigo ENETDOWN de la via (100 con co-op, 50 sin el, como
 * sk_fail en hle_net.c) por dm_sk_seterr, que tambien fija el
 * errno de la libc guest. */
static int sk_c_fail(int s, const char *what) {
    if (dm_coop_vfd(s)) OFF_LOG("[RED] socket: %s on a co-op socket is not served by the co-op module", what);
    dm_sk_seterr(dm_coop_node() ? SK_ENETDOWN : SK_ENETDOWN_OFF);
    return -1;
}
HLE_FORCE("nnsocketAccept", "offline (cut)", int, h_c_sk_Accept, int s, void *a, unsigned *n) { (void)a; (void)n; return sk_c_fail(s, "Accept"); }
HLE_FORCE("nnsocketListen", "offline (cut)", int, h_c_sk_Listen, int s, int n) { if (n < 0) { dm_sk_seterr(22); return -1; } return sk_c_fail(s, "Listen"); }   /* r246 (04-2): backlog negativo, EINVAL como la via nn::socket */
HLE_FORCE("nnsocketRecvMsg", "offline (cut)", int, h_c_sk_RecvMsg, int s, void *m, int f) { (void)m; (void)f; return sk_c_fail(s, "RecvMsg"); }
HLE_FORCE("nnsocketSendMsg", "offline (cut)", int, h_c_sk_SendMsg, int s, const void *m, int f) { (void)m; (void)f; return sk_c_fail(s, "SendMsg"); }
HLE_FORCE("nnsocketShutdown", "offline (cut); a co-op socket fails in red, as nn::socket::Shutdown", int, h_c_sk_Shutdown, int s, int how) {
    if (how < 0 || how > 2) { dm_sk_seterr(22); return -1; }   /* r246 (04-2): -1 sin codigo, como el resto de la familia C */
    if (dm_coop_vfd(s)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] socket: Shutdown on a co-op socket is not served by the co-op module; the socket stays open there"); }   /* r128 (04-10): idem la sobrecarga plain */
    dm_sk_seterr(dm_coop_node() ? SK_ENETDOWN : SK_ENETDOWN_OFF);   /* r246 (04-2) */
    return -1;
}
HLE_FORCE("nnsocketGetAddrInfoWithOptions", "name resolution with resolver options (cut): EAI_FAIL", int, h_c_sk_GaiOpt, const char *h, const char *s, const void *hint, void **res, const void *o, unsigned long n) { (void)h; (void)s; (void)hint; (void)o; (void)n; if (res && !off_ptr(res)) OFF_LOG("[RED] nnsocketGetAddrInfoWithOptions: the null result out is not writable: the guest keeps its previous result"); return SK_EAI_FAIL; }   /* r163 (04-3) */
HLE_FORCE("nnsocketGetAddrInfo", "name resolution (cut): EAI_FAIL", int, h_c_sk_Gai, const char *h, const char *s, const void *hint, void **res) { (void)h; (void)s; (void)hint; if (res && !off_ptr(res)) OFF_LOG("[RED] nnsocketGetAddrInfo: the null result out is not writable: the guest keeps its previous result"); return SK_EAI_FAIL; }   /* r163 (04-3) */
HLE_FORCE("nnsocketFreeAddrInfo", "pairs with GetAddrInfo (cut)", void, h_c_sk_FreeAi, void *ai) { (void)ai; if (ai) OFF_LOG("[RED] socket FreeAddrInfo: GetAddrInfo is cut on the host, the address info was not allocated here"); } /* r187 (04-9) */
HLE_FORCE("nnsocketGAIStrError", "resolver error text", const char *, h_c_sk_GaiStr, int e) { (void)e; return "network unavailable"; }

// ---------- bcat: news / data delivered from the server (Super Mario Odyssey). Initialize talks to the bcat service (an SDK abort without it); mounting the delivery cache fails,
// which the game treats as "nothing delivered" (main+0x6c9258: a failure skips the read unless the caller asked for an error dialog, which only logs here). Syncing needs the network, which nifm reports unavailable ----------
HLE_FORCE("_ZN2nn4bcat10InitializeEv", "data delivery init (connects to the bcat service); the host has none, no-op", void, h_bcat_Init, void) { OFF_LOG("[RED] bcat::Initialize: the host has no data delivery service (mounting the cache keeps failing)"); }   /* r185 (04-8): init mudo con exito implicito; mount ya falla */
HLE_FORCE("_ZN2nn4bcat25MountDeliveryCacheStorageEv", "mount delivery cache: no delivery data, fails", Result, h_bcat_Mount, void) { OFF_LOG("[RED] bcat::MountDeliveryCacheStorage: no delivery data on the host, mounting fails"); return RES_FAIL; } /* r187 (04-9) */
HLE_FORCE("_ZN2nn4bcat27UnmountDeliveryCacheStorageEv", "unmount delivery cache", void, h_bcat_Unmount, void) { OFF_LOG("[RED] bcat::UnmountDeliveryCacheStorage: no delivery cache was mounted on the host"); }   /* r185 (04-8) */

// ---------- album: the capture album (Monster Hunter Rise saves its own photo-mode pictures there). Initialize connects to the capture service (capsrv, an abort in sm::Initialize at the start of
// nnMain, main+0x6bc5478); the host has no album, so saving fails and showing it does nothing. GetImageWidth / GetImageHeight only compute and keep running in the SDK ----------
HLE_FORCE("_ZN2nn5album10InitializeEv", "capture album init (capsrv); the host has no album, no-op", void, h_album_Init, void) { OFF_LOG("[RED] album::Initialize: the host has no capture album (saving keeps failing)"); }   /* r185 (04-8) */
HLE_FORCE("_ZN2nn5album8FinalizeEv", "capture album", void, h_album_Fini, void) { OFF_LOG("[RED] album::Finalize: no capture album was initialized on the host"); }   /* r185 (04-8) */
HLE_FORCE("_ZN2nn5album14SaveScreenshotEPKvmNS0_9ImageSizeENS0_16ImageOrientationENS0_17AlbumReportOptionE", "save a picture to the album: no album, fails", Result, h_album_Save,
          const void *p, size_t n, int size, int orient, int report) { (void)p; (void)n; (void)size; (void)orient; (void)report; OFF_LOG("album::SaveScreenshot (no album)"); return RES_FAIL; }
// The SDK 7 overload, without an orientation (DRAGON QUEST XI S)
HLE_FORCE("_ZN2nn5album14SaveScreenshotEPKvmNS0_9ImageSizeENS0_17AlbumReportOptionE", "save a picture to the album: no album, fails", Result, h_album_Save7,
          const void *p, size_t n, int size, int report) { (void)p; (void)n; (void)size; (void)report; OFF_LOG("album::SaveScreenshot (no album)"); return RES_FAIL; }
HLE_FORCE("_ZN2nn5album22SaveAndShareScreenshotEPKvmNS0_9ImageSizeENS0_16ImageOrientationENS0_17AlbumReportOptionERKNS_7account3UidEPKc", "save and share a picture: no album, fails", Result, h_album_Share,
          const void *p, size_t n, int size, int orient, int report, const void *uid, const char *text) { (void)p; (void)n; (void)size; (void)orient; (void)report; (void)uid; (void)text; OFF_LOG("[RED] album::SaveAndShareScreenshot: no capture album on the host, nothing saved or shared"); return RES_FAIL; }   /* r246 (04-3) */
// The SDK 20 overload that hands back a share ID, and the URL of the last post (Animal Crossing: New Horizons 3.0.3)
HLE_FORCE("_ZN2nn5album22SaveAndShareScreenshotEPNS0_7ShareIdEPKvmNS0_9ImageSizeENS0_17AlbumReportOptionERKNS_7account3UidEPKc", "save and share a picture: no album, fails", Result, h_album_ShareId,
          void *id, const void *p, size_t n, int size, int report, const void *uid, const char *text) { (void)p; (void)n; (void)size; (void)report; (void)uid; (void)text; OFF_LOG("[RED] album::SaveAndShareScreenshot: no capture album on the host, nothing saved or shared"); /* r187 (04-9) */
    /* r126 (04-5): al fallar no se limpiaba el ShareId: el guest
     * podia leer un ID rancio como si fuera el de este guardado. */
    if (id) { uint64_t z[2] = {0, 0}; if (!off_put(id, z, sizeof z)) OFF_LOG("[RED] album::SaveAndShareScreenshot: the share id out is not writable"); } return RES_FAIL; }   /* r161 (04-9) */
HLE_FORCE("_ZN2nn5album21GetSharePostedLastUrlEPcmRKNS0_7ShareIdE", "URL of the last shared post: nothing was shared, fails", Result, h_album_ShareUrl, char *url, size_t n, const void *id) {
    (void)id; if (n) { char z = 0; if (!off_put(url, &z, 1)) OFF_LOG("[RED] album::GetSharePostedLastUrl: the url out is not writable"); } return RES_FAIL; }   /* r161 (04-9) */   /* r116 (04-1) */
HLE_FORCE("_ZN2nn5album14ShowAlbumFilesEv", "album applet: not shown", Result, h_album_Show, void) { OFF_LOG("[RED] album::ShowAlbumFiles: no capture album applet on the host, nothing shown"); return RES_FAIL; } /* r187 (04-9) */
// Pokémon Legends: Z-A (SDK 19): a screenshot of the current frame, taken by the capture service
HLE_FORCE("_ZN2nn5album21SaveCurrentScreenshotENS0_17AlbumReportOptionE", "screenshot of the current frame (capsrv): no album, fails", Result, h_album_SaveCur, int report) { (void)report; OFF_LOG("album::SaveCurrentScreenshot (no album)"); return RES_FAIL; }
