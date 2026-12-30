// Services whose client a game links into its own main (nn::sf::hipc), and sessions the SDK gets from another service (the Switch 2's camera, below): Animal Crossing: New Horizons 3.0.3 carries the clients of olsc:u (cloud save data backup settings,
// main+0x404bc6c) and npns (push notifications). The SDK's client code connects through sm (an abort in sm::Initialize under InitializeHipcServiceResolution, from main+0x5b8198) and talks
// HIPC through svcSendSyncRequest; the host has neither. It hands out sessions of its own instead and answers each request in the message buffer, for the services listed in sf_served:
// success, the output data zeroed, no objects or handles. For olsc that reads as "backup off for every user", so the game leaves the settings alone (main+0x2809c8c asks per user and
// switches backup off where it is on). Any other service name is refused with a red line, as sm refuses a service that is not registered.
// The SDK's own client functions are taken over where they reach the kernel (their calls inside sdk go through its PLT): the session manager's CreateNewSession runs natively on
// DuplicateSession, and ConvertToDomainImpl on QueryPointerBufferSize and ConvertSessionToDomain. DM_SF_TRACE=1 dumps every request.
// Message layout (Atmosphère / libnx): HIPC header {u16 type, counts of X / A / B / W descriptors; u32 data words, receive list, special header flag}, the special header and descriptors,
// then the data words, whose CMIF part starts 16-byte aligned to the buffer: in a domain session the domain header {u8 type, u8 objects, u16 size, u32 object, u32, u32 token} first,
// then {"SFCI", version, command, token} and the arguments. The response is the same with {u32 objects, 3 × u32} and {"SFCO", version, result, token}
#include "hle.h"
#include <pthread.h>
#include <stdatomic.h>   /* r155 (04-7) */
/* r155 (04-7): los rechazos de sesion/mensaje logueaban por llamada
 * guest sin acotar (Close/Send con handle forjado en bucle). Primeras
 * 8 por sitio; el log de primera vez por objeto/comando queda. */
#define SF_LOG(...) do { static _Atomic int n_; if (atomic_load_explicit(&n_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&n_, 1, memory_order_relaxed) < 8 /* r164 (04-9): contador de log sin carga previa, envolvia y reabría el log */) LOG(__VA_ARGS__); } while (0)

#define SF_H0 0xd0000u   // session handles: outside the kernel handle table (0x1000 + slot, 4096 slots, hle_thread.c)
#define SF_MAX 64
// A service's own answer to a command: its result, and a kernel handle to copy to the client in *copy (0: none). NULL: success, zeroed output (olsc:u)
typedef Result (*sf_answer)(unsigned cmd, uint32_t *copy);
/* r102 (04-4): refs/closing close the ABA race between Close and a
 * concurrent Send/Duplicate/Convert on the same handle. Before, sf_slot
 * read used without the lock and Close freed the slot while another
 * thread was still dispatching through g_sf[i].serve/name: the slot
 * could be reused by a different service and the in-flight request was
 * served by it (or saw serve=NULL on a just-created session, because
 * serve was published after the handle). Now every operation takes a
 * reference under g_sf_mu and works on a snapshot; Close marks the
 * slot closing (new operations on the handle fail), waits for the
 * in-flight references to drain, and only then runs SF_CLOSE and frees
 * the slot for reuse. g_sf_mu is never held while serve/answer runs:
 * audren's serve takes its own lock and calls back into sf_new_object /
 * sf_new_session (g_sf_mu), so holding it would deadlock. */
static struct { char name[16]; int used, domain, closing; unsigned refs; uint64_t seen; sf_answer answer; sf_serve serve; unsigned next_obj; unsigned gen; } g_sf[SF_MAX];   /* r220 (04-6): gen, ver sf_handle */   // seen is a 64-bit set of the objects / commands logged; serve, next_obj: services that read their requests (hle.h sf_req)
static pthread_mutex_t g_sf_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_sf_cv = PTHREAD_COND_INITIALIZER;   // broadcast when a reference drops (Close waits on it)
typedef struct { char name[16]; int domain; sf_answer answer; sf_serve serve; unsigned next_obj; uint64_t seen; } sf_snap;   /* r115 (04-2): el duplicado hereda next_obj/seen */
static const char *const sf_served[] = {"olsc:u", "caps:su", "caps:u", "caps:a", "caps:c", "caps:sc", "caps:ss", "bt", "btm:u"};   // offline Bluetooth
// services that read their requests and answer with data (hle.h sf_req), each only when its condition holds (the audio renderer service: an SDK with no renderer of its own)
Result dm_audren_serve(sf_req *r); int dm_audren_served(void);   // hle_audren_svc.c
static struct { const char *name; sf_serve serve; int (*when)(void); } const sf_serving[] = {{"audren:u", dm_audren_serve, dm_audren_served}};

/* r220 (04-6): el handle era SF_H0 + slot: cerrada la sesion y
 * reusado el slot por otro servicio, el handle viejo aliasaba la
 * sesion nueva (Send/Close/Duplicate sobre ella). Generacion de
 * 10 bits sobre el slot, dentro del mismo rango 0xdxxxx:
 * SF_H0 | gen << 6 | slot, gen 1..1023 por apertura del slot. */
static uint32_t sf_handle(unsigned i) { return SF_H0 | (g_sf[i].gen & 0x3ffu) << 6 | i; }   // caller holds g_sf_mu
static int sf_decode(uint32_t h, unsigned *gen) {   // slot or -1
    if ((h >> 16) != (SF_H0 >> 16)) return -1;
    unsigned i = h & (SF_MAX - 1);
    if (gen) *gen = h >> 6 & 0x3ffu;
    return (int)i;
}
static int sf_slot(uint32_t h) {   // slot of a live session, or -1; no reference taken (fresh handles only)
    unsigned gen; int i = sf_decode(h, &gen);
    if (i < 0) return -1;
    pthread_mutex_lock(&g_sf_mu);
    int ok = g_sf[i].used && !g_sf[i].closing && g_sf[i].gen == gen;
    pthread_mutex_unlock(&g_sf_mu);
    return ok ? i : -1;
}
// Take a reference on the session behind h and snapshot its fields, or -1
// if the handle is not a live host session (never was, already closed, or
// closing). The slot cannot be reused until sf_release.
static int sf_acquire(uint32_t h, sf_snap *snap) {
    unsigned gen; int i = sf_decode(h, &gen);
    if (i < 0) return -1;
    pthread_mutex_lock(&g_sf_mu);
    if (!g_sf[i].used || g_sf[i].closing || g_sf[i].gen != gen) { pthread_mutex_unlock(&g_sf_mu); return -1; }   /* r220 (04-6) */
    g_sf[i].refs++;
    if (snap) { memcpy(snap->name, g_sf[i].name, sizeof snap->name); snap->domain = g_sf[i].domain; snap->answer = g_sf[i].answer; snap->serve = g_sf[i].serve; snap->next_obj = g_sf[i].next_obj; snap->seen = g_sf[i].seen; }
    pthread_mutex_unlock(&g_sf_mu);
    return (int)i;
}
static void sf_release(int i) {
    pthread_mutex_lock(&g_sf_mu);
    if (g_sf[i].refs) g_sf[i].refs--;
    pthread_cond_broadcast(&g_sf_cv);
    pthread_mutex_unlock(&g_sf_mu);
}
static uint32_t sf_new(const char *name, int domain, sf_answer answer, sf_serve serve, unsigned next_obj, uint64_t seen) {   /* r115 (04-2) */
    if (!name) return 0;   /* r96: strlcpy(NULL) tumbaba el host */
    pthread_mutex_lock(&g_sf_mu);
    /* r222 (04-4): la gen de 10 bits envolvia a 1 tras 1023
     * sesiones en el mismo slot y el handle viejo aliasaba la
     * sesion nueva (Send/Close/Duplicate sobre ella), el ABA que
     * r220 cerro solo hasta envolver. Slot retirado al llegar a la
     * gen maxima, como la camara r116; quedan los demas slots. */
    unsigned i = 0; while (i < SF_MAX && (g_sf[i].used || g_sf[i].gen >= 0x3ffu)) i++;
    /* r54: saturación cara al guest = error, no die (r20): conectar
     * o duplicar sesiones en bucle mataba el host a la 65ª. 0 =
     * sin sesión; cada llamador responde su fallo. */
    if (i == SF_MAX) { pthread_mutex_unlock(&g_sf_mu); SF_LOG("[RED] sf: more than %d host service sessions: %s refused", SF_MAX, name); return 0; }
    // serve is set before the handle is published (r102): no window in
    // which a Send on the new handle sees serve=NULL and answers zeroed.
    strlcpy(g_sf[i].name, name, sizeof g_sf[i].name); g_sf[i].used = 1; g_sf[i].domain = domain; g_sf[i].closing = 0; g_sf[i].refs = 0; g_sf[i].seen = seen; g_sf[i].answer = answer;
    g_sf[i].serve = serve; g_sf[i].next_obj = next_obj < 2 ? 2 : next_obj;   /* r115 (04-2): un clon domain no reentrega el id 2 que el original ya dio */
    g_sf[i].gen++;   /* r220 (04-6); r222 (04-4): el barrido ya retiro los slots en la gen maxima */
    uint32_t h = sf_handle(i);
    pthread_mutex_unlock(&g_sf_mu);
    return h;
}
// sessions of services that read their requests (hle.h)
uint32_t sf_new_session(const char *name, sf_serve serve) { return sf_new(name, 0, NULL, serve, 2, 0); }
unsigned sf_new_object(int slot) {
    if (slot < 0 || slot >= SF_MAX) return 0;
    /* r129 (04-9): next_obj envolvia a 0/1 (reservados: 1 es la
     * propia sesion domain) tras 2^32 objetos. Saltarlos siempre. */
    pthread_mutex_lock(&g_sf_mu);
    unsigned o = 0;
    if (g_sf[slot].used && !g_sf[slot].closing) {
        if (g_sf[slot].next_obj < 2) g_sf[slot].next_obj = 2;
        o = g_sf[slot].next_obj++;
        if (g_sf[slot].next_obj < 2) g_sf[slot].next_obj = 2;
    }
    pthread_mutex_unlock(&g_sf_mu); return o;
}
/* r129 (04-1): los outs guest se escribian en sitio (*out = ...):
 * un out corto/solo-lectura/al borde de pagina tumbaba el host en
 * vez de responder RES_FAIL. Entrega acotada; si la sesion recien
 * creada no se puede entregar, se abandona (nunca se entrego, no
 * hay SF_CLOSE que correr) para no filtrar el slot. */
static int sf_put32(uint32_t *out, uint32_t v) { return out && !plat_mem_write((uint64_t)(uintptr_t)out, &v, sizeof v); }
static int sf_put16(uint16_t *out, uint16_t v) { return out && !plat_mem_write((uint64_t)(uintptr_t)out, &v, sizeof v); }
static void sf_abandon(uint32_t h) {
    unsigned gen; int di = sf_decode(h, &gen); if (di < 0) return; unsigned i = (unsigned)di;   /* r220 (04-6) */
    /* r204 (04-2): con referencias en vuelo (un Send sobre el handle
     * predecible antes de entregarlo) el abandono no hacia nada y
     * el slot quedaba usado para siempre, sin SF_CLOSE. Cierre
     * como CloseClientSessionHandle: marcar, esperar y servir. */
    sf_snap snap;
    pthread_mutex_lock(&g_sf_mu);
    if (!g_sf[i].used || g_sf[i].closing || g_sf[i].gen != gen) { pthread_mutex_unlock(&g_sf_mu); return; }   /* r220 (04-6) */
    g_sf[i].closing = 1; g_sf[i].refs++;
    memcpy(snap.name, g_sf[i].name, sizeof snap.name); snap.domain = g_sf[i].domain; snap.answer = g_sf[i].answer; snap.serve = g_sf[i].serve;
    while (g_sf[i].refs > 1) pthread_cond_wait(&g_sf_cv, &g_sf_mu);
    pthread_mutex_unlock(&g_sf_mu);
    if (snap.serve) { sf_req r = {.name = snap.name, .slot = (int)i, .domain = snap.domain, .obj = 0, .cmd = SF_CLOSE}; snap.serve(&r); }
    pthread_mutex_lock(&g_sf_mu); g_sf[i].used = 0; g_sf[i].closing = 0; g_sf[i].refs = 0; g_sf[i].serve = NULL; g_sf[i].answer = NULL; pthread_cond_broadcast(&g_sf_cv); pthread_mutex_unlock(&g_sf_mu);
}
int sf_session_slot(uint32_t h) { return sf_slot(h); }
void sf_abandon_session(uint32_t h) { if (h) sf_abandon(h); }   /* r235 (04-3) */
/* r235 (04-2): un child de dominio creado por serve y no entregado
 * (respuesta de error, child que no cabe o respuesta que no aterriza
 * en el guest) quedaba vivo sin que nadie conociera su id: en audren
 * un renderer con su hilo tick por peticion con el buffer corto,
 * hasta agotar los slots. Se cierra como un cierre de dominio. */
static void sf_close_child(const sf_snap *snap, int slot, uint32_t child) {
    if (!child || !snap->serve) return;
    sf_req r = {.name = snap->name, .slot = slot, .domain = 1, .obj = child, .cmd = SF_CLOSE};
    snap->serve(&r);
}


// Scarlet and Violet 4.0.0 initialize BLE during boot. Model a console with no nearby or connected devices.
// Command and reply layouts checked against nx2android v0.4.0's hle_sf.c and its Scarlet bring-up.
static Result bluetooth_answer(const char *name, int domain, unsigned object, unsigned cmd,
                               uint32_t *copy, uint32_t *move, uint32_t *child, uint32_t *value) {
    if (!strcmp(name, "bt")) {
        if (cmd != 9) return RES_FAIL;
        *copy = hle_new_event(NULL);
        return *copy ? RES_OK : RES_FAIL;   /* r20: saturación de handles */
    }
    if (!strcmp(name, "btm:u") && (!domain || object == 1)) {
        if (cmd != 0) return RES_FAIL;   // IBtmUser::GetCore
        if (domain) *child = 2;
        else { *move = sf_new("btm:core", 0, NULL, NULL, 2, 0); if (!*move) return RES_FAIL; }
        return RES_OK;
    }
    if (strcmp(name, "btm:core") && (strcmp(name, "btm:u") || object != 2)) return RES_FAIL;
    switch (cmd) {
    case 0: case 17: case 21: case 26: case 33:
        *copy = hle_new_event(NULL);
        if (!*copy) return RES_FAIL;   /* r20: no decir adquirido sin handle */
        *value = 1;   // the SDK checks that it acquired the event
        return RES_OK;
    case 1: case 2: case 3: case 4: case 5: case 6: case 7: case 8: case 9: case 10:
    case 20: case 25: case 27: case 28: case 29: case 30: case 31: case 32: case 36: case 37:
        return RES_OK;   // scans and registrations succeed, enumeration is empty
    default:
        return RES_FAIL;   // connection, pairing or configuration of an absent device
    }
}


// A host session the host hands out itself, not through sm: answered like the served services
uint32_t dm_sf_host_session(const char *name) { uint32_t h = sf_new(name, 0, NULL, NULL, 2, 0); LOG("sf: %s → host session %#x (every request succeeds with zeroed output)", name, h); return h; }

// The Switch 2's camera (a USB camera, for GameChat's video). nn::camera::sdk::CreateCameraContext asks the graphics system's user session (gsv) for a session to the camera service and
// gives it to the caller as a UniqueNativeHandle (a 32-bit handle; SDK 22.2.0 sdk+0x2c42c0 writes it), with 0x3af3 when the SDK has no gsv session, which the host never opens. The game then
// talks to the camera through that session with the SDK's HIPC client. The host has no camera, so the session answers as a console with none: by Mario Kart World 1.8.0 (pull request #1116,
// not checked here: the build is not on this Mac) the game opens the camera with command 3 and takes 0xdc4 as "no camera" (any other error aborts), then asks for the camera's event with
// command 21 (a copied handle it attaches to a SystemEvent; an error aborts). So 0xdc4 for every command, and an event that never fires for 21
// Star Fox (SDK 21.4.4, its own camera module subsdk3): nn::camera::Initialize sends command 3 with the device name "Default" and takes success or 0xdc4 (any other result aborts, subsdk3+0x1ef4).
// With 0xdc4 it returns that to the game, which reads it as "This platform does not support the camera function." (vwebcam.switch2.cpp:997) and then dereferences a null on a path a console
// never takes (main+0xba54e4c): a Switch 2 supports the camera whether or not one is plugged in. So command 3 succeeds here, and so does 4 from Finalize (the module aborts on any failure there,
// subsdk3+0x200c); QueryDeviceConnection's 29 and any other command answer 0x7c4, which the module and the game read as "No camera device detected.", and the first unknown command logs its number.
// Mario Kart World 1.8.0 is the game that took 0xdc4 for "no camera" above; that build is not on this Mac, so it has not been run with these answers
static Result camera_answer(unsigned cmd, uint32_t *copy) {
    if (cmd == 3 || cmd == 4) return RES_OK;
    if (cmd == 21) { *copy = hle_new_event(NULL); return *copy ? RES_OK : RES_FAIL; }   /* r20 */
    if (cmd != 29) { static _Atomic int once; if (!atomic_exchange_explicit(&once, 1, memory_order_relaxed)) LOG("sf: camera command %u answered 0x7c4 (no camera device)", cmd); }   /* r159 (04-9): once plano entre hilos de sesion */
    return 0x7c4u;
}
// The camera module takes the applet's camera resource before it opens a device (nn::applet::BeginUsingCameraResource read a null service object at sdk+0x1dfeb4): the host runs the only
// application, so the resource is always this game's. The context's end: the SDK's DestroyCameraContext asks the gsv session the host never opened and fails, which aborts Finalize
// (subsdk3+0x2010); the module closes the context's handle itself, so there is nothing left to do here
static _Atomic int g_cam_res_depth;   /* r183 (04-8): balance begin/end del recurso de camara */
HLE_FORCE("_ZN2nn6camera3sdk20DestroyCameraContextEv", "camera context destroyed: nothing to release on the host", Result, h_cam_ContextEnd, void) { SF_LOG("[RED] camera::DestroyCameraContext: no camera context was created on the host, reporting success"); return RES_OK; }   /* r183 (04-8) */
HLE_FORCE("_ZN2nn6applet24BeginUsingCameraResourceEv", "applet camera resource: always available to this game", Result, h_applet_CamBegin, void) { int cur = atomic_load_explicit(&g_cam_res_depth, memory_order_relaxed); while (cur < 0x3fffffff && !atomic_compare_exchange_weak_explicit(&g_cam_res_depth, &cur, cur + 1, memory_order_relaxed, memory_order_relaxed)) {} int d = cur < 0x3fffffff ? cur + 1 : cur; if (d > 1) SF_LOG("[RED] applet::BeginUsingCameraResource nested %d deep: the host keeps no camera resource to hold", d); return RES_OK; }   /* r183 (04-8); r190 (04-7): fetch_add sin saturar desbordaba el int tras 2^31 begins sin end */
HLE_FORCE("_ZN2nn6applet22EndUsingCameraResourceEv", "applet camera resource released", Result, h_applet_CamEnd, void) { int cur = atomic_load_explicit(&g_cam_res_depth, memory_order_relaxed); for (;;) { if (cur <= 0) { SF_LOG("[RED] applet::EndUsingCameraResource without a matching Begin: nothing to release, reporting success"); break; } if (atomic_compare_exchange_weak_explicit(&g_cam_res_depth, &cur, cur - 1, memory_order_relaxed, memory_order_relaxed)) break; } return RES_OK; }   /* r183 (04-8) */
HLE_FORCE("_ZN2nn6camera3sdk19CreateCameraContextEPNS_5gsdrv18UniqueNativeHandleE", "camera context (a camera service session through gsv) → a host session with no camera", Result, h_cam_Context,
          uint32_t *out) {
    if (!out) return RES_FAIL;   /* r96: salida guest nula desreferenciada */
    uint32_t h = sf_new("camera", 0, camera_answer, NULL, 2, 0);
    if (!h) return RES_FAIL;
    if (!sf_put32(out, h)) { sf_abandon(h); return RES_FAIL; }   /* r129 (04-1) */
    LOG("sf: camera context → host session %#x (no camera)", h); return RES_OK;
}

HLE_FORCE("_ZN2nn2sf4hipc31InitializeHipcServiceResolutionEv", "service name resolution (connects to sm); the host resolves the names it serves itself", Result, h_sf_InitRes, void) { SF_LOG("[RED] sf::InitializeHipcServiceResolution: no sm on the host, only the services it serves resolve"); return RES_OK; }   /* r186 (04-8): exito mudo sin sm */
HLE_FORCE("_ZN2nn2sf4hipc29FinalizeHipcServiceResolutionEv", "service name resolution (sm)", void, h_sf_FinRes, void) { SF_LOG("[RED] sf::FinalizeHipcServiceResolution: no service resolution was set up on the host"); }   /* r186 (04-8) */
HLE_FORCE_BIG("_ZN2nn2sf4hipc20ConnectToHipcServiceEPNS_3svc6HandleEPKc", "connect to a service through sm → a host session for the services the host serves", Result, h_sf_Connect,   // big stack (LOG)
          uint32_t *out, const char *name) {
    if (!out || !name) return RES_FAIL;   /* r96: strncmp y *out sobre NULL */
    if ((uint64_t)(uintptr_t)name > UINT64_MAX - 14) return 0xe15u;   /* r190 (04-7): name+i envolvia a memoria baja ajena, como r178/r182 */
    /* r109: name es guest y strcmp lo leia sin cota (borde de pagina).
     * Los servicios servidos tienen <=8 chars: copia acotada y un
     * nombre mas largo o ilegible es NotRegistered, como en sm. */
    char nm[16] = {0};
    for (int i = 0; i < 15; i++) {
        if (plat_mem_read((uint64_t)(uintptr_t)name + i, nm + i, 1)) return 0xe15u;
        if (!nm[i]) break;
        if (i == 14) return 0xe15u;   // mas largo que ningun servicio servido
    }
    name = nm;
    /* r100: exact names, not an 8-byte prefix: "audren:u" is exactly 8
     * bytes, so strncmp(name, "audren:u", 8) also served "audren:uXYZ"
     * (and any longer name with that prefix) as the audio renderer,
     * where sm answers NotRegistered. Shorter names were already exact
     * (the NUL took part); strcmp keeps them so. */
    for (size_t k = 0; k < sizeof sf_serving / sizeof *sf_serving; k++)   // services that read their requests
        if (!strcmp(name, sf_serving[k].name) && sf_serving[k].when()) { uint32_t h = sf_new_session(sf_serving[k].name, sf_serving[k].serve); if (!h) return RES_FAIL; if (!sf_put32(out, h)) { sf_abandon(h); return RES_FAIL; } LOG("sf: %s → host session %#x (served by the host)", sf_serving[k].name, h); return RES_OK; }   /* r129 (04-1) */
    for (size_t k = 0; k < sizeof sf_served / sizeof *sf_served; k++)
        if (!strcmp(name, sf_served[k])) { uint32_t h = sf_new(sf_served[k], 0, NULL, NULL, 2, 0); if (!h) return RES_FAIL; if (!sf_put32(out, h)) { sf_abandon(h); return RES_FAIL; } LOG("sf: %s → host session %#x", sf_served[k], h); return RES_OK; }   /* r129 (04-1) */
    SF_LOG("[RED] sf: the game connects to service %.8s itself, which the host does not serve", name);
    return 0xe15u;   // sm ResultNotRegistered
}
HLE_FORCE("_ZN2nn2sf4hipc24CloseClientSessionHandleENS_3svc6HandleE", "close a session (kernel handle) → the host session", void, h_sf_Close, uint32_t h) {
    unsigned gen; int di = sf_decode(h, &gen); unsigned u = di < 0 ? SF_MAX : (unsigned)di;   /* r220 (04-6) */
    sf_snap snap;
    pthread_mutex_lock(&g_sf_mu);
    if (u >= SF_MAX || !g_sf[u].used || g_sf[u].closing || g_sf[u].gen != gen) { pthread_mutex_unlock(&g_sf_mu); SF_LOG("[RED] sf: CloseClientSessionHandle on %#x, not a host session", h); return; }
    // r102: closing first (new Send/Dup on the handle fail from here),
    // then wait for in-flight references: SF_CLOSE must not run under a
    // concurrent request, and the slot must not be reused until both end.
    g_sf[u].closing = 1; g_sf[u].refs++;
    memcpy(snap.name, g_sf[u].name, sizeof snap.name); snap.domain = g_sf[u].domain; snap.answer = g_sf[u].answer; snap.serve = g_sf[u].serve;
    while (g_sf[u].refs > 1) pthread_cond_wait(&g_sf_cv, &g_sf_mu);
    pthread_mutex_unlock(&g_sf_mu);
    if (snap.serve) { sf_req r = {.name = snap.name, .slot = (int)u, .domain = snap.domain, .obj = 0, .cmd = SF_CLOSE}; snap.serve(&r); }   // the service drops the session's objects
    pthread_mutex_lock(&g_sf_mu); g_sf[u].used = 0; g_sf[u].closing = 0; g_sf[u].refs = 0; g_sf[u].serve = NULL; g_sf[u].answer = NULL; pthread_cond_broadcast(&g_sf_cv); pthread_mutex_unlock(&g_sf_mu);
}
// Control requests: the pointer buffer is the server's receive buffer for X descriptors (none: the host reads them in place), the domain conversion makes the session's object 1, a duplicate
// is a new session to the same object
HLE_FORCE("_ZN2nn2sf4hipc6client22QueryPointerBufferSizeEPtNS_3svc6HandleE", "control request: pointer buffer size of a session → 0 for a host session", Result, h_sf_PtrBuf, uint16_t *out, uint32_t h) {
    if (!out) return RES_FAIL;   /* r96 */
    int i = sf_acquire(h, NULL);
    if (i < 0) { SF_LOG("[RED] sf: QueryPointerBufferSize on %#x, not a host session", h); return RES_FAIL; }
    int ok = sf_put16(out, 0); sf_release(i); return ok ? RES_OK : RES_FAIL;   /* r129 (04-1) */
}
HLE_FORCE("_ZN2nn2sf4hipc6client22ConvertSessionToDomainEPNS0_4cmif18CmifDomainObjectIdENS_3svc6HandleE", "control request: convert a session to a domain → the host session's object 1", Result, h_sf_ToDomain,
          uint32_t *out, uint32_t h) {
    if (!out) return RES_FAIL;   /* r96 */
    int i = sf_acquire(h, NULL);
    if (i < 0) { SF_LOG("[RED] sf: ConvertSessionToDomain on %#x, not a host session", h); return RES_FAIL; }
    /* r129 (04-1): entregar el 1 antes de convertir: si el out no
     * aterriza, la sesion queda como estaba y se responde fallo. */
    if (!sf_put32(out, 1)) { sf_release(i); return RES_FAIL; }
    pthread_mutex_lock(&g_sf_mu); g_sf[i].domain = 1; pthread_mutex_unlock(&g_sf_mu);   // r102: bajo lock, con ref tomada
    sf_release(i); return RES_OK;
}
HLE_FORCE("_ZN2nn2sf4hipc6client16DuplicateSessionEPNS_3svc6HandleES4_", "control request: clone a session → a new host session to the same service", Result, h_sf_Dup, uint32_t *out, uint32_t h) {
    if (!out) return RES_FAIL;   /* r96 */
    sf_snap snap;   // r102: snapshot con ref; el duplicado nace con serve ya puesto
    int i = sf_acquire(h, &snap);
    if (i < 0) { SF_LOG("[RED] sf: DuplicateSession on %#x, not a host session", h); return RES_FAIL; }
    uint32_t nh = sf_new(snap.name, snap.domain, snap.answer, snap.serve, snap.next_obj, snap.seen);   /* r115 (04-2); r205 (04-2): se llamaba h como el parametro, redeclaracion: no compilaba */
    sf_release(i);
    if (!nh) return RES_FAIL;
    if (!sf_put32(out, nh)) { sf_abandon(nh); return RES_FAIL; }   /* r129 (04-1) */
    return RES_OK;
}
HLE_FORCE("_ZN2nn2sf4hipc6client18DuplicateSessionExEPNS_3svc6HandleES4_j", "control request: clone a session (with a tag) → a new host session to the same service", Result, h_sf_DupEx,
          uint32_t *out, uint32_t h, unsigned tag) { (void)tag; return h_sf_Dup(out, h); }

HLE_FORCE_BIG("_ZN2nn2sf4hipc15SendSyncRequestENS_3svc6HandleEPvm", "send a request on a session (svcSendSyncRequest) → answered by the host for its sessions", Result, h_sf_Send,   // big stack (LOG)
          uint32_t h, uint32_t *m, uint64_t size) {
    sf_snap snap;   // r102: ref + snapshot durante todo el despacho (ver cabecera)
    int i = sf_acquire(h, &snap);
    if (i < 0 || !m || size < 0x40) {   /* r19: mensaje nulo */ if (i >= 0) sf_release(i); SF_LOG("[RED] sf: SendSyncRequest on %#x (%llu bytes), not a host session", h, (unsigned long long)size); return 0xe401u; }   // kernel ResultInvalidHandle
    Result rc = RES_OK; int close_after = 0;   // r105
    uint32_t copy = 0, move = 0, child = 0;   /* r179 (04-10): declarados arriba para poder soltarlos en done: los goto tempranos saltaban su inicializacion; r235 (04-2): child idem */
    /* r115 (04-1): el parseo y la respuesta se hacian sobre m en sitio
     * confiando en size, el tamano que declara el guest: con m al
     * final de una pagina y size = 0x1000, el memset de la respuesta
     * y las lecturas de descriptores salian de lo mapeado. Copia
     * acotada a un buffer del host (tope el del mensaje HIPC que la
     * respuesta ya usaba, 0x1000), despacho sobre la copia y
     * devolucion con plat_mem_write; ilegible = el mismo error. */
    _Alignas(16) uint8_t host[0x1000];
    uint32_t *guest_m = m;
    size_t cap = size < sizeof host ? (size_t)size : sizeof host;
    if (plat_mem_read((uint64_t)(uintptr_t)m, host, cap)) {
        sf_release(i);
        SF_LOG("[RED] sf: SendSyncRequest on %#x: message of %llu bytes at %p is not readable", h, (unsigned long long)size, (void *)m);
        return 0xe401u;
    }
    m = (uint32_t *)host; size = cap;
    int dirty = 0;   // la copia lleva respuesta que devolver al guest
    uint8_t *base = (uint8_t *)m;
    unsigned type = m[0] & 0xffff, nx = m[0] >> 16 & 15, nabw = (m[0] >> 20 & 15) + (m[0] >> 24 & 15) + (m[0] >> 28 & 15), ndw = m[1] & 0x3ff;
    uint32_t *p = m + 2;
    uint32_t *copies = NULL; unsigned ncopies = 0, nmoves = 0;   // the copied handles, for services that read their requests
    if (m[1] >> 31) { uint32_t sh = *p++; p += (sh & 1 ? 2 : 0); copies = p; ncopies = sh >> 1 & 15; nmoves = sh >> 5 & 15; p += ncopies + nmoves; }   // special header: process ID, copy and move handles
    uint32_t *desc = p;   // X, then A, B, W descriptors
    p += nx * 2 + nabw * 3;
    size_t data = (size_t)((uint8_t *)p - base), cm = (data + 15) & ~(size_t)15;
    int dom = snap.domain && (type == 4 || type == 6);
    size_t hin = cm + (dom ? 16 : 0);
    // Guest hostil (r19): los conteos de descriptores salen de la cabecera del guest; con el máximo
    // (15 X + 45 A/B/W) cm cae ~700 bytes tras un mensaje de 0x40, y dtype/obj se leían de ahí antes
    // de comprobar que la petición cabía: lectura fuera del buffer del mensaje (y de la reserva).
    // Primero cabe todo (cabecera especial, descriptores, CMIF y data words), luego se lee.
    /* r236 (04-1): ndw podia no cubrir ni la cabecera CMIF y aun
     * asi se despachaba el comando leido mas alla de las data
     * words declaradas (dentro del buffer, fuera del mensaje).
     * Los cierres (type 2, dtype 2) no traen CMIF: solo se les
     * exige su propia cabecera dentro de ndw. */
    unsigned dtype = dom && cm < size ? base[cm] : 1;
    if (hin + 16 > size || data + (size_t)ndw * 4 > size ||
        (type != 2 && !(dom && dtype == 2) && data + (size_t)ndw * 4 < hin + 16) ||
        (dom && dtype == 2 && data + (size_t)ndw * 4 < cm + 16)) { SF_LOG("[RED] sf: %s: request of %u data words does not fit %llu bytes", snap.name, ndw, (unsigned long long)size); rc = 0xe401u; goto done; }
    unsigned obj = dom ? *(uint32_t *)(base + cm + 4) : 0;
    uint32_t magic = *(uint32_t *)(base + hin), ver = *(uint32_t *)(base + hin + 4), cmd = *(uint32_t *)(base + hin + 8);
    static _Atomic int trace = -1;   /* r121 (04-9): plano entre hilos SF; atoi enorme UB, "1junk" encendia */
    if (atomic_load(&trace) < 0) { const char *te = getenv("DM_SF_TRACE");
        /* r151 (04-3): "1\r\n" de env.txt no casaba y el trace
         * quedaba apagado en silencio. Recorte como el resto. */
        if (te) { while (*te == ' ' || *te == '\t' || *te == '\r' || *te == '\n') te++; }
        size_t tn = te ? strlen(te) : 0;
        while (tn && (te[tn - 1] == ' ' || te[tn - 1] == '\t' || te[tn - 1] == '\r' || te[tn - 1] == '\n')) tn--;
        atomic_store(&trace, (tn == 1 && te[0] == '1') || (tn == 4 && !strncmp(te, "true", 4)) || (tn == 2 && !strncmp(te, "on", 2))); }
    if (trace) { char hx[3 * 0x80 + 1] = ""; for (unsigned k = 0; k < 0x80 && k < size; k++) snprintf(hx + 3 * k, 4, "%02x ", base[k]); LOG("sf: %s request: %s", snap.name, hx); }
    /* r105: el Close HIPC devolvia el resultado de sesion cerrada pero
     * la sesion seguia viva: un Send posterior sobre el mismo handle se
     * servia como si nada y el servicio nunca recibia SF_CLOSE. Se cierra
     * de verdad al soltar la referencia (done), no dentro de ella. */
    if (type == 2) { rc = 0xf601u; close_after = 1; goto done; }   // HIPC Close: the session ends, and the kernel answers the closed-session result (SDK 21's client sends one for a session it is done with: Star Fox's camera session)
    if (type != 4 && type != 6) { SF_LOG("[RED] sf: %s: HIPC message type %u not served", snap.name, type); rc = 0xe401u; goto done; }
    /* r236 (04-1): un dtype de dominio que no es peticion (1) ni
     * cierre (2) se servia como peticion; el cierre no trae CMIF,
     * asi que su cmd (fuera de ndw) no se juzga. */
    if (dom && dtype != 1 && dtype != 2) { SF_LOG("[RED] sf: %s: domain message type %u not served", snap.name, dtype); rc = 0xe401u; goto done; }
    if (dtype == 2) {   // a domain object closed: nothing to answer
        if (snap.serve) { sf_req r = {.name = snap.name, .slot = i, .domain = 1, .obj = obj, .cmd = SF_CLOSE}; snap.serve(&r); }
        memset(base, 0, 16); dirty = 1; goto done;   /* r115 (04-1) */
    }
    if (cmd > 0xffffu) { SF_LOG("[RED] sf: %s: command %#x past 16 bits not served", snap.name, cmd); rc = 0xe401u; goto done; }   /* r109: cmd se truncaba a 16 bits y 0x10003 aliasaba el comando 3 */
    if (magic != 0x49434653) { SF_LOG("[RED] sf: %s: request without SFCI (%#x)", snap.name, magic); rc = 0xe401u; goto done; }
    unsigned key = (obj & 0xff) << 16 | (cmd & 0xffff);   // log each object / command once
    pthread_mutex_lock(&g_sf_mu); uint64_t bit = 1ull << ((key * 2654435761u) >> 26); int first = !(g_sf[i].seen & bit); g_sf[i].seen |= bit; pthread_mutex_unlock(&g_sf_mu);   // a set, not the last key
    // BLE events, moved IBtmCore sessions and domain replies.
    uint32_t value = 0;   /* r179 (04-10): copy/move arriba; r235 (04-2): child tambien */
    const char *name = snap.name;
    Result res = RES_OK;
    // a service that reads its request (hle.h sf_req): its arguments, buffers and handles in, its data, handle and object out
    /* r129 (04-2): rq era TLS: un serve que reentra en
     * SendSyncRequest en el mismo hilo (callback guest/servicio
     * anidado) pisaba la peticion externa, que luego leia
     * copy/move/child/out de la interna. Local en pila (big stack). */
    /* r143 (04-1): rq sin inicializar en el rechazo por conteos: la
     * respuesta leia rq.nout/rq.out de la pila y copiaba basura del
     * host al guest. A cero desde el principio. */
    sf_req rq; memset(&rq, 0, sizeof rq);
    if (snap.serve) {
        /* r115 (04-3): copias > 8, X > 4 y A/B/C > 4 por tipo se
         * truncaban en silencio y serve recibia otra peticion distinta
         * de la enviada, respondiendo exito. Si no cabe en sf_req, error.
         * r143 (04-1): idem los W, los move handles y unos C que no
         * caben en el mensaje: se ignoraban y serve respondia exito
         * sobre otra peticion. */
        unsigned na0 = m[0] >> 20 & 15, nb0 = m[0] >> 24 & 15, nw0 = m[0] >> 28 & 15;
        unsigned cf0 = m[1] >> 10 & 15, nc0 = cf0 == 2 ? 1 : cf0 > 2 ? cf0 - 2 : 0;
        if (ncopies > 8 || nmoves || nx > 4 || na0 > 4 || nb0 > 4 || nw0 || nc0 > 4 ||
            data + (size_t)ndw * 4 + (size_t)nc0 * 8 > size) {
            static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG(   /* r171 (04-4): once con fetch_add envolvia int */   /* r129 (04-2): contador pelado con carrera */"[RED] sf: %s: request with %u copied handles, %u moved handles, %u X, %u A, %u B, %u W, %u C descriptors does not fit the host request: refused", name, ncopies, nmoves, nx, na0, nb0, nw0, nc0);
            res = RES_FAIL;
        } else {
        rq.name = name; rq.slot = i; rq.domain = dom; rq.obj = obj; rq.cmd = cmd & 0xffff;
        size_t raw = hin + 16, raw_end = data + ndw * 4;
        if (dom) { size_t pay = *(uint16_t *)(base + cm + 2); if (cm + 16 + pay < raw_end) raw_end = cm + 16 + pay; }
        rq.in = base + raw; rq.nin = raw_end > raw ? raw_end - raw : 0;
        for (unsigned k = 0; k < ncopies && k < 8; k++) rq.copy_in[rq.ncopy_in++] = copies[k];
        uint32_t *q = desc;
        for (unsigned k = 0; k < nx; k++, q += 2)
            if (k < 4) rq.x[rq.nx++] = (sf_buf){q[1] | (uint64_t)(q[0] >> 12 & 15) << 32 | (uint64_t)(q[0] >> 6 & 7) << 36, q[0] >> 16};
        unsigned na = m[0] >> 20 & 15, nb = m[0] >> 24 & 15;
        for (unsigned k = 0; k < na + nb; k++, q += 3) {
            sf_buf b = {q[1] | (uint64_t)(q[2] >> 28 & 15) << 32 | (uint64_t)(q[2] >> 2 & 7) << 36, q[0] | (uint64_t)(q[2] >> 24 & 15) << 32};
            if (k < na) { if (rq.na < 4) rq.a[rq.na++] = b; } else if (rq.nb < 4) rq.b[rq.nb++] = b;
        }
        unsigned cf = m[1] >> 10 & 15, nc = cf == 2 ? 1 : cf > 2 ? cf - 2 : 0;   // receive list: after the data words
        uint32_t *c = (uint32_t *)(base + data) + ndw;
        for (unsigned k = 0; k < nc && (uint8_t *)(c + 2) <= base + size; k++, c += 2)
            if (k < 4) rq.c[rq.nc++] = (sf_buf){c[0] | (uint64_t)(c[1] & 0xffff) << 32, c[1] >> 16};
        res = snap.serve(&rq);
        copy = rq.copy; move = rq.move; child = rq.child;
        }
    } else

    if (snap.answer) res = snap.answer(cmd & 0xffff, &copy);
    else if (!strcmp(name, "bt") || !strcmp(name, "btm:u") || !strcmp(name, "btm:core"))
        res = bluetooth_answer(name, dom, obj, cmd, &copy, &move, &child, &value);
    if (first || trace) LOG("sf: %s object %u command %u (%u data words in): result %#x", name, obj, cmd, ndw, res);
    // The response: no descriptors. Without a handle there is no special header, so the data words start at +8; a copied handle takes a special header (its copy count) and the handle,
    // so they start at +0x10. The CMIF part starts at +0x10 either way (16-byte aligned); everything after the headers up to the buffer's end reads as zero
    /* r105: copy y move a la vez se pisaban (move sobrescribia m[2]/m[3]
     * y el copy se perdia). Hoy ningun servicio pone los dos, pero la
     * codificacion HIPC los admite: cabecera especial con ambos conteos,
     * copy primero y move despues, y el CMIF alineado a 16 tras ellos. */
    unsigned nh = (copy != 0) + (move != 0);
    size_t end = size < 0x1000 ? size : 0x1000, dw = nh ? 12 + 4 * nh : 8;
    memset(base, 0, end); dirty = 1;   /* r115 (04-1) */
    m[1] = (uint32_t)((end - dw) / 4 < 0x3ff ? (end - dw) / 4 : 0x3ff);
    if (nh) { m[1] |= 1u << 31; m[2] = (copy ? 1u << 1 : 0) | (move ? 1u << 5 : 0); m[3] = copy ? copy : move; if (copy && move) m[4] = move; }
    size_t out = ((dw + 15) & ~(size_t)15) + (dom ? 16 : 0);
    uint32_t *o = (uint32_t *)(base + out); o[0] = 0x4f434653; o[1] = ver; o[2] = res; o[3] = 0;   // "SFCO"; a domain's out-object count before it stays 0
    // the service's raw output, then its object after it, both within the message buffer (end)
    size_t room = end > out + 16 + 4 ? end - out - 16 - 4 : 0, nout = snap.serve ? (rq.nout < sizeof rq.out ? rq.nout : sizeof rq.out) : 0;
    /* r190 (04-4): la salida cortada seguia con res de exito (el child
     * que no cabe ya responde fallo desde r168): el guest leia una
     * respuesta truncada como entera. */
    if (nout > room) { SF_LOG("[RED] sf: %s command %u: %zu bytes of output do not fit the %llu-byte message; cut to %zu, answered failure", name, cmd & 0xffff, nout, (unsigned long long)size, room); nout = room; if (res == RES_OK) { res = RES_FAIL; o[2] = res; } }
    if (nout) memcpy(o + 4, rq.out, nout);
    size_t after = (nout + 3) / 4;
    /* r168 (04-3): un child que no cabia en el mensaje (o sin
     * dominio) se descartaba en silencio con res de exito: el
     * guest creia que no habia objeto hijo. Como el nout
     * cortado de arriba, se dice; y la respuesta es fallo, no
     * un exito sin el objeto pedido. */
    /* r235 (04-2): con respuesta de error el child no se entrega
     * (el cliente no lo usa): cerrarlo en vez de codificarlo. */
    if (child && res != RES_OK) { sf_close_child(&snap, i, child); child = 0; }
    if (child && dom && out + 16 + 4 * after + 4 <= end) { *(uint32_t *)(base + out - 16) = 1; o[4 + after] = child; }   // r19/r105: la cuenta de objetos va en la cabecera de dominio (out-16), no siempre en m[4]
    else if (child) { SF_LOG("[RED] sf: %s command %u: child object %u does not fit the %llu-byte message%s; answered failure", name, cmd & 0xffff, child, (unsigned long long)size, dom ? "" : " (not a domain session)"); if (res == RES_OK) res = RES_FAIL; o[2] = res; sf_close_child(&snap, i, child); child = 0; }   /* r235 (04-2) */
    if (value) o[4] = value;

done:
    /* r115 (04-1): devolver la respuesta al buffer guest; si no se
     * puede escribir, el mismo error que un mensaje ilegible. */
    if (dirty && plat_mem_write((uint64_t)(uintptr_t)guest_m, host, cap)) {
        SF_LOG("[RED] sf: %s: response of %zu bytes at %p is not writable", snap.name, cap, (void *)guest_m);
        if (rc == RES_OK) rc = 0xe401u;
        /* r179 (04-10): el evento copiado y la sesion movida que la
         * respuesta no entrego quedaban fugados (nadie conoce sus
         * handles): se cierran/abandonan aqui. Parcial: un child de
         * dominio ya emitido quema su id, sin recurso que soltar. */
        if (copy) hle_close_event_handle(copy);
        if (move) sf_abandon(move);
        sf_close_child(&snap, i, child);   /* r235 (04-2): el child tampoco llego */
    }
    sf_release(i);
    if (close_after) h_sf_Close(h);   // r105: fuera de la referencia, para no esperar a si mismo
    return rc;
}
