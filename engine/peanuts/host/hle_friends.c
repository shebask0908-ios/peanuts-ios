// nn::friends (friends / presence / invitations, out of scope): every interface that connects to the friends service is cut to "unavailable".
// Not cut: the getters of Friend / Profile / FriendPresence and the constructors of Friend / Profile / UserPresence (they only read and write the game's own objects and do not go through the service).
// Return convention: Result returns RES_FAIL; bool returns false; event pointers get a SystemEvent that is bound to a kernel event and never fires.
#include "hle.h"
#include "hle_coop.h"   // the play history key while a co-op node exists

// Notification event that never fires (GetSystemEvent-style calls return a pointer; bound on the guest thread on first use).
// r104: one event per NotificationQueue instance, as on a console: a single shared
// object meant destroying/clearing one queue's event broke every other queue.
// The invitation event below is global in the original and stays global.
#include <pthread.h>
#include <stdatomic.h>   /* r118 (04-7) */
#define FR_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r186 (04-4): log acotado por sitio */
static _Alignas(16) uint8_t g_ev_invite[0x100];
/* r118 (04-7): el fallback de GetSystemEvent devolvia el evento de
 * invitaciones: destruir/limpiar "el evento de la cola" rompia las
 * invitaciones y a las demas colas en fallback (el aislamiento por
 * cola de r104). Evento de emergencia propio, no compartido. */
static _Alignas(16) uint8_t g_ev_nq_fallback[0x100];
static void *quiet_event(uint8_t *ev) { hle_bind_system_event(ev, 0); return ev; }
void hle_destroy_system_event(void *ev);   // hle_thread.c
typedef struct fr_nq { void *self; int busy; int refs; _Alignas(16) uint8_t ev[0x100]; struct fr_nq *next; } fr_nq_t;   /* r109: busy mientras release destruye el evento fuera del lock; r116 (04-2): refs, usos en vuelo (vincular) que release espera */
static fr_nq_t *g_fr_nq;   // nodes are recycled on the queue's destructor, never freed (bounded by queues alive at once)
static pthread_mutex_t g_fr_nq_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_fr_nq_cv = PTHREAD_COND_INITIALIZER;   /* r116 (04-2) */
// The node for self, claimed on first use (constructor or GetSystemEvent); NULL only if self is NULL or out of memory.
// r116 (04-2): returned with a reference held; fr_nq_unref drops it. Without
// it, GetSystemEvent bound node->ev after dropping the lock while a
// concurrent destructor destroyed and memset that same event.
static fr_nq_t *fr_nq_slot(void *self) {
    if (!self) return NULL;
    pthread_mutex_lock(&g_fr_nq_mu);
    fr_nq_t *free_node = NULL;
    /* r155 (04-1): con el tope de r150 la lista llega a 1024 nodos y
     * cada constructor/get/release la escaneaba entera bajo el mutex:
     * k colas vivas pagaban O(k) por operacion y O(k^2) al crearlas.
     * Mover al frente el nodo encontrado (la cola que se usa queda la
     * primera; el orden de la lista no se ve fuera). */
    for (fr_nq_t *n = g_fr_nq, *prev = NULL; n; prev = n, n = n->next) {
        if (n->self == self) { n->refs++; if (prev) { prev->next = n->next; n->next = g_fr_nq; g_fr_nq = n; } pthread_mutex_unlock(&g_fr_nq_mu); return n; }
        if (!n->self && !n->busy && !free_node) free_node = n;   /* r109 */
    }
    /* r150 (04-10): nodos nunca liberados y escaneo lineal por
     * constructor/get/release: colas en direcciones distintas sin
     * destructor crecian sin tope (memoria y O(k^2)). Tope holgado;
     * pasado el tope, el evento de emergencia de r118. */
    static int n_nodes;
    if (!free_node && n_nodes < 1024) {
        free_node = calloc(1, sizeof *free_node);
        if (free_node) { free_node->next = g_fr_nq; g_fr_nq = free_node; n_nodes++; }
    }
    if (free_node) { free_node->self = self; free_node->refs = 1; memset(free_node->ev, 0, sizeof free_node->ev); }
    pthread_mutex_unlock(&g_fr_nq_mu);
    return free_node;
}
static void fr_nq_unref(fr_nq_t *node) {
    if (!node) return;
    pthread_mutex_lock(&g_fr_nq_mu);
    if (--node->refs == 0) pthread_cond_broadcast(&g_fr_nq_cv);
    pthread_mutex_unlock(&g_fr_nq_mu);
}
// A queue going away (destructor, or a constructor reusing an address whose queue
// never destructed): its event is destroyed if still bound (the queue owns it, as
// on a console) and the node goes back for another queue
static void fr_nq_release(void *self) {
    if (!self) return;   /* r157 (04-1): release(NULL) casaba con un nodo libre (self NULL) y destruia su evento; dos a la vez, doble destroy */
    pthread_mutex_lock(&g_fr_nq_mu);
    fr_nq_t *node = NULL;
    for (fr_nq_t *n = g_fr_nq; n; n = n->next) if (n->self == self) { node = n; n->self = NULL; n->busy = 1; break; }
    /* r116 (04-2): esperar a los usos en vuelo antes de destruir */
    while (node && node->refs > 0) pthread_cond_wait(&g_fr_nq_cv, &g_fr_nq_mu);
    pthread_mutex_unlock(&g_fr_nq_mu);
    /* r109: sin busy, otro hilo reclamaba el nodo al soltar el lock y
     * este memset/destroy caia sobre el evento de la cola nueva. */
    if (node && hle_system_event_binding(node->ev)) hle_destroy_system_event(node->ev);
    if (node) { memset(node->ev, 0, sizeof node->ev); pthread_mutex_lock(&g_fr_nq_mu); node->busy = 0; pthread_mutex_unlock(&g_fr_nq_mu); }
}

HLE_FORCE("_ZN2nn7friends10InitializeEv", "connects to the friends service (cut)", void, h_fr_Initialize, void) { FR_LOG("[RED] friends::Initialize: the friends service is cut on the host, no session is created"); }   /* r186 (04-4): exito mudo sin servicio */
// AsyncContext: no request is sent; the completion event fires immediately and the result is failure (same as hle_account.c)
HLE_FORCE("_ZN2nn7friends12AsyncContextC1Ev", "async context creates no session (cut)", void, h_fr_AcCtor, void *self) { (void)self; FR_LOG("[RED] friends::AsyncContext constructor: no session is created (cut)%s", self ? "" : " (no object)"); } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends12AsyncContextD1Ev", "async context has no session to close (cut)", void, h_fr_AcDtor, void *self) { (void)self; FR_LOG("[RED] friends::AsyncContext destructor: no session to close (cut)%s", self ? "" : " (no object)"); } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends12AsyncContext14GetSystemEventEPNS_2os11SystemEventE", "completion event fires immediately (cut)", Result, h_fr_AcGetEv, void *self, void *ev) { if (!self || !ev) { FR_LOG("[RED] friends::AsyncContext::GetSystemEvent refused (%s): no event handed out", self ? "no event out" : "no object"); return RES_FAIL; } /* r187 (04-2) */ hle_signal_system_event(ev); return RES_OK; }   /* r159 (04-2): exito sin self, el gemelo de account ya lo exigia (r129) */   /* r126 (04-6): exito sin evento que senalar */
HLE_FORCE("_ZNK2nn7friends12AsyncContext9GetResultEv", "async result always fails (cut)", Result, h_fr_AcResult, const void *self) { (void)self; FR_LOG("[RED] friends::AsyncContext::GetResult: the async result always fails (cut)%s", self ? "" : " (no object)"); return RES_FAIL; } /* r187 (04-2) */
// Lists / profiles / play history
HLE_FORCE("_ZN2nn7friends13GetFriendListEPiPNS0_6FriendEiiRKNS0_12FriendFilterE", "friend list is empty (cut)", Result, h_fr_GetFriendList, int *count, void *out, int off, int n, const void *filt) {
    (void)out; (void)off; (void)n; (void)filt; if (count) { int z = 0; if (plat_mem_write((uint64_t)(uintptr_t)count, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] friends: the count out is not writable"); } }   /* r160 (04-8): count mudo en el camino de fallo, el guest leia su cuenta rancia */   return RES_FAIL;   // r93: *count was a direct guest write
}
// the overload listing friends' account IDs for a user: an empty list and success (the Friend overload above fails; success is what Dying Light ran with, failure not tried). Dying Light (SDK 12.3, Chrome Engine 6) asks for it while
// starting (main+0x1e1ce94); without the hook the SDK connected to friend:u itself, which the host does not serve, and aborted with Result 0xe15
HLE_FORCE("_ZN2nn7friends13GetFriendListEPiPNS_7account23NetworkServiceAccountIdERKNS2_3UidEiiRKNS0_12FriendFilterE", "friend account ID list is empty (cut)",
          Result, h_fr_GetFriendIds, int *count, void *out, const void *uid, int off, int n, const void *filt) {
    (void)filt; int z = 0; uint8_t ub[16]; uint8_t any = 0; int uid_ok = uid && !plat_mem_read((uint64_t)(uintptr_t)uid, ub, sizeof ub); if (uid_ok) for (int i = 0; i < 16; i++) any |= ub[i];
    /* r180 (04-4): el Uid invalido (todo ceros, el que
     * fr_play_history_key rechaza) tenia exito, y off+n podia
     * pasar de INT_MAX como rango valido. */
    return uid_ok && any && off >= 0 && n >= 0 && off <= 2147483647 - n && (n == 0 || out) && count && !plat_mem_write((uint64_t)(uintptr_t)count, &z, sizeof z) ? RES_OK : RES_FAIL;   /* r159 (04-1); r93/r116 (04-8); r137 (04-2) */
}
// the same without a Uid: an empty list and a failure, as the Friend overload. Tomb Raider: Definitive Edition (#1831) asks for it while starting and did not boot without it
HLE_FORCE("_ZN2nn7friends13GetFriendListEPiPNS_7account23NetworkServiceAccountIdEiiRKNS0_12FriendFilterE", "friend account ID list is empty (cut)",
          Result, h_fr_GetFriendListNsa, int *count, void *out, int off, int n, const void *filt) {
    (void)out; (void)off; (void)n; (void)filt; if (count) { int z = 0; if (plat_mem_write((uint64_t)(uintptr_t)count, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] friends: the count out is not writable"); } }   /* r160 (04-8): count mudo en el camino de fallo, el guest leia su cuenta rancia */   return RES_FAIL;   // r93: *count was a direct guest write
}
// Blocked users, SDK 4's overload without a Uid: an empty list and success. Dark Souls Remastered asks after the opening movie and turns a failure into an error for the error applet
// (main+0x8ff9f0). The Uid overload below reports a failure, which DRAGON QUEST XI S takes as it is
HLE_FORCE("_ZN2nn7friends18GetBlockedUserListEPiPNS_7account23NetworkServiceAccountIdEii", "blocked user list is empty (cut)", Result, h_fr_GetBlocked4, int *count, void *out, int off, int n) {
    int z = 0; return off >= 0 && n >= 0 && off <= 2147483647 - n && (n == 0 || out) && count && !plat_mem_write((uint64_t)(uintptr_t)count, &z, sizeof z) ? RES_OK : RES_FAIL;   /* r93/r116 (04-8); r137 (04-2); r180 (04-4): off+n pasado de INT_MAX */
}
HLE_FORCE("_ZN2nn7friends14GetProfileListEPNS0_12AsyncContextEPNS0_7ProfileERKNS_7account3UidEPKNS5_23NetworkServiceAccountIdEi", "profile query fails (cut)",
          Result, h_fr_GetProfileList, void *ctx, void *out, const void *uid, const void *ids, int n) { (void)ctx; (void)out; (void)uid; (void)ids; (void)n; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends16UpdateFriendInfoEPNS0_6FriendERKNS_7account3UidEPKNS3_23NetworkServiceAccountIdEi", "friend info update fails (cut)",
          Result, h_fr_UpdateFriendInfo, void *f, const void *uid, const void *ids, int n) { (void)f; (void)uid; (void)ids; (void)n; return RES_FAIL; }
// local play's play history. Pia's CreateMeshJob (Mario Kart 8 Deluxe 4.0.1, main+0x989cb0) takes each local player's
// PlayHistoryRegistrationKey, and the peers register it with AddPlayHistory; a key that cannot be had ended the session (0x6c65, "data transmission error") right after the
// LDN network came up. On a console the key is made by the friends service from local data, with no network, so while a co-op node exists (DM_COOP) the host makes one and
// AddPlayHistory succeeds (it keeps nothing); without a node both still fail. The key, 0x40 bytes (Ryujinx's FriendService, command 10700): u16 type 0x101, u8 key index,
// u8 (unknown, 0), u8 the bool argument, 11 reserved, the user's 16-byte UUID at 0x10 (a random one per user on a console, kept in the friends save), then an HMAC-SHA256
// of the first 0x20 bytes with a system key chosen by the index, which nothing here checks and which stays zero. The UUID is FNV-1a over the Uid and the player ID
// (DM_UID, coop_env_uid): stable for one user on one device, and different between devices whose first users share the same Uid
static Result fr_play_history_key(uint8_t *k, const uint8_t *uid, int local) {
    uint8_t id[16] = {0}, u[16], key[0x40];
    if (!k || !uid || !dm_coop_node()) return RES_FAIL;
    /* r93: the Uid was read and the 0x40 key written straight through the
     * guest pointers: a Uid or key ending at a page edge (or a bad
     * pointer) faulted the host, and a key in read-only guest memory was
     * written anyway. Copy in, build on the host, copy out; a copy that
     * does not go through whole is the failure the service would give.
     * (The no-Uid overload passes a host buffer: plat_mem_read reads it
     * the same way.) */
    if (plat_mem_read((uint64_t)(uintptr_t)uid, u, sizeof u)) return RES_FAIL;
    uint64_t lane[2] = {0xcbf29ce484222325ull, 0x84222325cbf29ce4ull}, any = 0;   // two FNV-1a lanes (two offset bases) for 16 bytes
    for (int i = 0; i < 16; i++) any |= u[i];
    if (!any) return RES_FAIL;   // the invalid Uid: the service refuses it
    (void)coop_env_uid(id);   // stays zero without DM_UID
    for (int l = 0; l < 2; l++) for (int i = 0; i < 32; i++) { lane[l] ^= i < 16 ? u[i] : id[i - 16]; lane[l] *= 0x100000001b3ull; }
    memset(key, 0, sizeof key); key[0] = 0x01; key[1] = 0x01; key[4] = (uint8_t)((local & 0xff) != 0);   // a bool argument: only its low 8 bits are looked at (r177 04-9: &1 leia un 2 como false)
    memcpy(key + 0x10, lane, 16);
    return plat_mem_write((uint64_t)(uintptr_t)k, key, sizeof key) ? RES_FAIL : RES_OK;   // r93
}
/* r155 (04-2): exito con clave/nombres solo no nulos: una clave
 * ilegible (0x40, el tamano que fr_play_history_key escribe) o un
 * nombre sin mapear registraba igual. Leer la clave entera y el
 * primer byte de cada nombre, acotado. */
static int fr_key_readable(const void *k, const void *a, const void *b) {
    uint8_t buf[0x40], ca, cb;
    if (!k || !a || !b || plat_mem_read((uint64_t)(uintptr_t)k, buf, sizeof buf)
        || plat_mem_read((uint64_t)(uintptr_t)a, &ca, 1) || plat_mem_read((uint64_t)(uintptr_t)b, &cb, 1)) return 0;
    /* r169 (04-3): una clave toda a cero y nombres vacios
     * registraban igual; fr_play_history_key rechaza el Uid
     * invalido y escribe tipo 0x0101 con UUID no nulo. La clave
     * invalida y el nombre vacio no registran. */
    uint8_t any = 0;
    for (int i = 0; i < 0x40; i++) any |= buf[i];
    return any && ca && cb;
}
HLE_FORCE("_ZN2nn7friends14AddPlayHistoryERKNS0_26PlayHistoryRegistrationKeyERKNS0_15InAppScreenNameES6_", "play history: registered nowhere; succeeds while a co-op node exists, else cut",
          Result, h_fr_AddPlayHistory, const void *k, const void *a, const void *b) { return fr_key_readable(k, a, b) && dm_coop_node() ? RES_OK : RES_FAIL; }   /* r136 (04-6): exito sin clave ni nombres */
HLE_FORCE("_ZN2nn7friends29GetPlayHistoryRegistrationKeyEPNS0_26PlayHistoryRegistrationKeyERKNS_7account3UidEb", "play history key: a local one while a co-op node exists, else cut",
          Result, h_fr_GetPHKey, void *k, const void *uid, int local) { return fr_play_history_key(k, uid, local); }

// The overload with no Uid (SDK 12: Hotline Miami Collection calls it at start), for the user the game starts with; unhooked, the SDK connects to friend:u itself
// and aborts (Result 0xe15). hle_account.c dm_account_start_uid; without it (a build with no account HLE) no user, so it is cut
__attribute__((weak)) int dm_account_start_uid(void *out) { (void)out; return 0; }
HLE_FORCE("_ZN2nn7friends29GetPlayHistoryRegistrationKeyEPNS0_26PlayHistoryRegistrationKeyEb", "play history key for the starting user: a local one while a co-op node exists, else cut",
          Result, h_fr_GetPHKey2, void *k, int local) { uint8_t uid[16] = {0}; return dm_account_start_uid(uid) ? fr_play_history_key(k, uid, local) : RES_FAIL; }
// Notification queue
HLE_FORCE("_ZN2nn7friends17NotificationQueueC1Ev", "notification queue creates no session (cut); its own notification event (r104)", void, h_fr_NqCtor, void *self) {
    fr_nq_release(self);   // an address reused without a destructor starts with a clean event
    fr_nq_unref(fr_nq_slot(self));   /* r116 (04-2) */
}
HLE_FORCE("_ZN2nn7friends17NotificationQueueD1Ev", "notification queue has no session to close (cut); its event goes with it (r104)", void, h_fr_NqDtor, void *self) { fr_nq_release(self); }
HLE_FORCE("_ZN2nn7friends17NotificationQueue10InitializeERKNS_7account3UidE", "notification queue init fails (cut)", Result, h_fr_NqInit, void *self, const void *uid) { (void)self; (void)uid; FR_LOG("[RED] friends::NotificationQueue::Initialize: no notification queue on the host (cut)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends17NotificationQueue14GetSystemEventEv", "this queue's own notification event, never fires (cut, r104)", void *, h_fr_NqGetEv, void *self) {
    fr_nq_t *node = fr_nq_slot(self);
    if (!node) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] friends::NotificationQueue::GetSystemEvent: no event for queue %p", self); return quiet_event(g_ev_nq_fallback); }   /* r118 (04-7) */
    void *ev = quiet_event(node->ev);   /* r116 (04-2): vincular con la referencia tomada */
    fr_nq_unref(node);
    return ev;
}
HLE_FORCE("_ZN2nn7friends17NotificationQueue3PopEPNS0_16NotificationInfoE", "notification queue is always empty (cut)", Result, h_fr_NqPop, void *self, void *info) { (void)self; (void)info; FR_LOG("[RED] friends::NotificationQueue::Pop: the queue is always empty, the out is left untouched (cut)"); return RES_FAIL; } /* r187 (04-2) */
// Invitations
HLE_FORCE("_ZN2nn7friends36GetFriendInvitationNotificationEventEv", "invitation notification event never fires (cut)", void *, h_fr_InvEv, void) { return quiet_event(g_ev_invite); }
HLE_FORCE("_ZN2nn7friends38TryPopFriendInvitationNotificationInfoEPNS_7account3UidEPmPvm", "no invitations (cut)", int, h_fr_InvPop, void *uid, uint64_t *sz, void *buf, size_t n) {
    /* r169 (04-4): el false no tocaba *sz: quien lo leyera tras
     * el intento usaba un tamano rancio como si hubiera datos.
     * Cero acotado, como los count de las listas. */
    (void)uid; (void)buf; (void)n;
    if (sz) { uint64_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)sz, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] friends: the invitation size out is not writable"); } }
    return 0;
}
HLE_FORCE("_ZN2nn7friends21StartFriendInvitationERKNS_7account3UidEiRKNS0_35FriendInvitationGameModeDescriptionEPKvm", "invitations unavailable (cut)",
          Result, h_fr_StartInv, const void *uid, int n, const void *d, const void *p, size_t sz) { (void)uid; (void)n; (void)d; (void)p; (void)sz; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends28StartSendingFriendInvitationERKNS_7account3UidEPKNS1_23NetworkServiceAccountIdEiRKNS0_35FriendInvitationGameModeDescriptionEPKvm", "invitations unavailable (cut)",
          Result, h_fr_SendInv, const void *uid, const void *ids, int n, const void *d, const void *p, size_t sz) { (void)uid; (void)ids; (void)n; (void)d; (void)p; (void)sz; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends18ShowUserDetailInfoERKNS_7account3UidERKNS1_23NetworkServiceAccountIdERKNS0_15InAppScreenNameESA_", "friend detail applet (cut)",
          Result, h_fr_ShowDetail, const void *uid, const void *id, const void *a, const void *b) { (void)uid; (void)id; (void)a; (void)b; return RES_FAIL; }
// Friend list applets (Engage's friends menu): the original starts an applet, the host has no applet proxy
HLE_FORCE("_ZN2nn7friends14ShowFriendListERKNS_7account3UidE", "friend list applet (cut)", Result, h_fr_ShowList, const void *uid) { (void)uid; FR_LOG("[RED] friends::ShowFriendList: no friend list applet on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends19ShowBlockedUserListERKNS_7account3UidE", "blocked user list applet (cut)", Result, h_fr_ShowBlocked, const void *uid) { (void)uid; FR_LOG("[RED] friends::ShowBlockedUserList: no blocked user list applet on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends29ShowReceivedFriendRequestListERKNS_7account3UidE", "received friend request applet (cut)", Result, h_fr_ShowRecv, const void *uid) { (void)uid; FR_LOG("[RED] friends::ShowReceivedFriendRequestList: no friend request applet on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends23StartFacedFriendRequestERKNS_7account3UidE", "in-person friend request applet (cut)", Result, h_fr_StartFaced, const void *uid) { (void)uid; FR_LOG("[RED] friends::StartFacedFriendRequest: no in-person friend request applet on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends25StartSendingFriendRequestERKNS_7account3UidERKNS1_23NetworkServiceAccountIdERKNS0_15InAppScreenNameESA_", "send friend request applet (cut)",
          Result, h_fr_StartSend, const void *uid, const void *nsa, const void *mine, const void *theirs) { (void)uid; (void)nsa; (void)mine; (void)theirs; return RES_FAIL; }
HLE_FORCE("_ZN2nn7friends33ShowMethodsOfSendingFriendRequestERKNS_7account3UidE", "send friend request applet (cut)", Result, h_fr_ShowSend, const void *uid) { (void)uid; FR_LOG("[RED] friends::ShowMethodsOfSendingFriendRequest: no send-request applet on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends18GetBlockedUserListEPiPNS_7account23NetworkServiceAccountIdERKNS2_3UidEii", "blocked user list is empty (cut)",
          Result, h_fr_GetBlocked, int *count, void *out, const void *uid, int off, int n) { (void)out; (void)uid; (void)off; (void)n; if (count) { int z = 0; if (plat_mem_write((uint64_t)(uintptr_t)count, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] friends: the count out is not writable"); } }   /* r160 (04-8): count mudo en el camino de fallo, el guest leia su cuenta rancia */   return RES_FAIL; }   // r93: *count was a direct guest write
// Online play sessions (DRAGON QUEST XI S)
HLE_FORCE("_ZN2nn7friends28DeclareOpenOnlinePlaySessionERKNS_7account3UidE", "online play session unavailable (cut)", Result, h_fr_OpenSession, const void *uid) { (void)uid; FR_LOG("[RED] friends::DeclareOpenOnlinePlaySession: no online play session on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends29DeclareCloseOnlinePlaySessionERKNS_7account3UidE", "online play session unavailable (cut)", Result, h_fr_CloseSession, const void *uid) { (void)uid; FR_LOG("[RED] friends::DeclareCloseOnlinePlaySession: no online play session on the host (cut)%s", uid ? "" : " (no uid)"); return RES_FAIL; } /* r187 (04-2) */
// Presence
HLE_FORCE("_ZN2nn7friends12UserPresence10InitializeERKNS_7account3UidE", "presence unavailable (cut)", Result, h_fr_UpInit, void *self, const void *uid) { (void)self; (void)uid; FR_LOG("[RED] friends::UserPresence::Initialize: presence is unavailable on the host (cut)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends12UserPresence14SetDescriptionEPKc", "presence unavailable (cut)", Result, h_fr_UpDesc, void *self, const char *s) { (void)self; (void)s; FR_LOG("[RED] friends::UserPresence::SetDescription: presence is unavailable, the description is not kept (cut)"); return RES_FAIL; } /* r187 (04-2) */
HLE_FORCE("_ZN2nn7friends12UserPresence6CommitEv", "presence unavailable (cut)", Result, h_fr_UpCommit, void *self) { (void)self; FR_LOG("[RED] friends::UserPresence::Commit: presence is unavailable, nothing committed (cut)"); return RES_FAIL; } /* r187 (04-2) */
