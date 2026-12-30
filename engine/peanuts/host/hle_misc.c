// Miscellaneous service layer: add-on content / shop / error applet / profanity filter / server name resolution / parental controls / software keyboard.
// On the real device each goes through IPC or a system applet; the host gives results as single-player offline. Pure-computation SDK parts (hash, util, software Opus) are not taken over, the original implementation is used directly.
#include "hle.h"
#include "hle_coop.h"
#include <dirent.h>
#include <errno.h>   /* r124 (04-6) */
#include <string.h>
#include <pthread.h>
#include <stdatomic.h>
/* r156 (04-2): logs de tienda/error por llamada guest sin acotar */
#define MISC_LOG(...) do { static _Atomic int said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8 /* r164 (04-6): contador de log sin carga previa, envolvia y reabría el log */) LOG(__VA_ARGS__); } while (0)

// ---------- aoc add-on content (the DLC NSPs in the player's folder) / ec shop (excluded) ----------
// Owned add-on content indices (ascending), fixed at the first query:
//   numeric subdirectories of DM_AOC_DIR: each is one DLC's RomFS, which the packing script extracts only from DLC NSPs really in the player's folder (title ID = base + 0x1000 + index),
//   or <index>.img (a RomFS image) or <index>.nup (a .nup holding that add-on, or a link to one: hle_fs.c aoc_dir).
//     Engage: F001 → 1 (E0), F002 → 2 (H0); the content itself is in the 2.0.0 update's RomFS and each DLC package holds one empty marker file; the game calls MountAddOnContent for each index ListAddOnContent returns (hle_fs.c).
//   No DM_AOC_DIR: none (on a Switch 2 Mario 1.2.1 uses it to tell whether the upgrade pack is owned, and the user has no Mario add-on content files).
//   Each must open (hle_fs.c dm_aoc_usable): one that cannot be read is left out with a [RED] line, and the game runs without it.
//   DM_AOC_OWNED=0: always none (test switch, for runs without the DLC).
// Room for every index the scan accepts (1..2000): Super Smash Bros. Ultimate has 99 DLC, and a cap below the folder count dropped whichever readdir returned last (fighters among them).
static int g_aoc[2000], g_naoc = -1;
int dm_aoc_usable(int index);   // hle_fs.c: the index's DM_AOC_DIR entry is there and opens (a [RED] line when it does not)
static int aoc_int_cmp(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }
static void aoc_load_once(void) {
    g_naoc = 0;
    /* r144 (04-7): DM_AOC_OWNED/DM_AOC_DIR sin recorte: " 0 " de env.txt
     * no apagaba y la ruta con CRLF no abria. Copias recortadas con cota. */
    char eb[32], dirb[1024];
    const char *e = NULL, *dir = NULL;
    { const char *x = getenv("DM_AOC_OWNED");
      if (x) { while (*x == ' ' || *x == '\t' || *x == '\r' || *x == '\n') x++;
          size_t n = strlen(x); while (n && (x[n-1] == ' ' || x[n-1] == '\t' || x[n-1] == '\r' || x[n-1] == '\n')) n--;
          if (n < sizeof eb) { memcpy(eb, x, n); eb[n] = 0; e = eb; } else e = "?"; } }
    { const char *x = getenv("DM_AOC_DIR");
      if (x) { while (*x == ' ' || *x == '\t' || *x == '\r' || *x == '\n') x++;
          size_t n = strlen(x); while (n && (x[n-1] == ' ' || x[n-1] == '\t' || x[n-1] == '\r' || x[n-1] == '\n')) n--;
          if (n && n < sizeof dirb) { memcpy(dirb, x, n); dirb[n] = 0; dir = dirb; }
          else if (n >= sizeof dirb) LOG("[RED] aoc: DM_AOC_DIR is too long (%zu bytes); reporting 0 add-on contents", n); } }   /* r179 (04-6): una ruta larga caia a "sin DM_AOC_DIR" en silencio, indistinguible de no puesto */
    const char *why = "no DM_AOC_DIR";
    /* r120 (04-8): solo "0" exacto apagaba: "false"/"0junk"/"" 
     * escaneaban y reportaban DLC que el test queria fuera. */
    if (e && (!*e || !strcmp(e, "0") || !strcmp(e, "false") || !strcmp(e, "off"))) why = "DM_AOC_OWNED off";
    else if (e && strcmp(e, "1") && strcmp(e, "true") && strcmp(e, "on")) {
        /* r124 (04-6): DM_AOC_OWNED basura escaneaba y reportaba DLC
         * en silencio. Bool exacto; basura en rojo y ninguno. */
        LOG("[RED] aoc: DM_AOC_OWNED is not a boolean (want 1/true/on or 0/false/off); reporting none");
        why = "DM_AOC_OWNED invalid";
    }
    else if (dir && *dir) {
        why = "DM_AOC_DIR"; DIR *d = opendir(dir); struct dirent *ent;   /* r124 (04-6): la ruta entera en el log forjaba lineas */
        if (!d) LOG("[RED] aoc: DM_AOC_DIR cannot be opened (%s); reporting 0 add-on contents", strerror(errno));   /* r124 (04-6): indistinguible de carpeta vacia */
        // r87: duplicates (1, 1.img, 1.nup, 1.nsp for one DLC) counted against the 2000 room, so a folder
        // holding several forms of many DLCs filled it with repeats and whichever unique indices readdir
        // returned after that were dropped -- the exact loss the room was sized to prevent. One slot per index
        static unsigned char seen[2001];
        for (;;) {   /* r167 (04-7): un error de readdir se leia como fin y la lista de DLC parcial se reportaba como completa en silencio; se dice en rojo (la parcial se sigue reportando: inventar "ninguno" seria otro comportamiento) */
            if (!d) break;
            errno = 0; ent = readdir(d);
            if (!ent) { if (errno) LOG("[RED] aoc: reading DM_AOC_DIR failed (%s); the add-on list may be partial", strerror(errno)); break; }
            char *end; long i = strtol(ent->d_name, &end, 10);
            if (ent->d_name[0] >= '1' && ent->d_name[0] <= '9' && (!*end || !strcmp(end, ".img") || !strcmp(end, ".nup") || !strcmp(end, ".nsp")) && i >= 1 && i <= 2000 && !seen[i]) { seen[i] = 1; g_aoc[g_naoc++] = (int)i; }
        }
        if (d) closedir(d);
        qsort(g_aoc, g_naoc, sizeof *g_aoc, aoc_int_cmp);
        int unique = 0; for (int i = 0; i < g_naoc; i++) if (!i || g_aoc[i] != g_aoc[i - 1]) g_aoc[unique++] = g_aoc[i];
        g_naoc = unique;   // a legacy directory and its replacement image (or .nup link) report the same DLC once
        // Only add-on content that can be read is owned: one that cannot (a .nup without that add-on, a cut-off image, a link to nothing) is a [RED] line from
        // dm_aoc_usable and the game runs as without it, which on hardware it would; reported as owned, the game mounts it and the run stopped there (Forgejo #30)
        int usable = 0; for (int i = 0; i < g_naoc; i++) if (dm_aoc_usable(g_aoc[i])) g_aoc[usable++] = g_aoc[i];
        g_naoc = usable;
    }
    static char list[2000 * 5 + 1]; size_t llen = 0; list[0] = 0;   /* r148 (04-7): strlen por entrada, O(n^2) acotado a 2000 */
    for (int i = 0; i < g_naoc; i++) { int w = snprintf(list + llen, sizeof list - llen, "%s%d", i ? "," : "", g_aoc[i]); if (w > 0) llen += (size_t)w < sizeof list - llen ? (size_t)w : sizeof list - llen - 1; }
    LOG("aoc: reporting %d add-on contents {%s} (%s)", g_naoc, list, why);
}
static void aoc_load(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, aoc_load_once); }   // two first queries at once must not both scan into g_aoc
// On the big host stack: the first query lists DM_AOC_DIR and logs, a few KB, and Digimon Story Cyber Sleuth asks from a thread with little stack left (SIGBUS in __vfprintf
// under aoc_load, a store right below a page of the guest thread's stack)
HLE_FORCE_BIG("_ZN2nn3aoc17CountAddOnContentEv", "add-on content count: length of the owned index list (DM_AOC_DIR)", int, h_aoc_Count, void) { aoc_load(); return g_naoc; }
// ListAddOnContent(out, start index, max count): writes out from the owned index list starting at the start index, returns the number written
HLE_FORCE_BIG("_ZN2nn3aoc16ListAddOnContentEPiii", "add-on content list: the owned index list", int, h_aoc_List, int *out, int off, int n) {
    int w = 0; aoc_load(); if (!out || off < 0 || n <= 0) return 0;   /* r116 (04-6): off negativo listaba desde 0 como si fuera valido */
    /* r116 (04-6): copia acotada por elemento, contando solo lo escrito;
     * en sitio, un out corto o al borde de pagina escribia fuera. */
    for (int i = off; i < g_naoc && w < n; i++) {
        uint64_t oa = (uint64_t)(uintptr_t)out + (uint64_t)w * sizeof g_aoc[i];   /* r179 (04-5): out+w envolvia cerca de UINT64_MAX y la escritura siguiente aterrizaba en memoria baja ajena */
        if (oa < (uint64_t)(uintptr_t)out || plat_mem_write(oa, &g_aoc[i], sizeof g_aoc[i])) break;
        w++;
    }
    return w;
}
// The event object is created on demand by the nn::os side table (not signaled), the game waiting on it only times out / gets not-signaled
HLE_FORCE("_ZN2nn3aoc31GetAddOnContentListChangedEventEPNS_2os11SystemEventE", "add-on content change event, out of scope; bound to a kernel event, never signalled (the game polls it with TryWait and aborts if it is uninitialized)", void, h_aoc_GetEv, void *ev) { if (ev) hle_bind_system_event(ev, 0); }   /* r160 (04-6): vincular un evento nulo llegaba a CreateSystemEvent(NULL) en el SDK guest */
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopAddOnContentListEv", "shop applet, out of scope; cut: no-op", void, h_ec_ShowShop, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopAddOnContentList (cut)"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
// Super Kirby Clash and Star Fox wait on the purchased-item notification after account selection / boot. The guest SDK's initializer
// uses an AOC service session which the offline host does not open. There are no purchases to enqueue.
// r116 (04-10): un evento por ciclo initialize/finalize, re-vinculado limpio
// al re-inicializar. Antes era uno global para todos y Finalize no lo
// soltaba: un watcher que limpiaba/destruia "su" evento dejaba sin evento
// valido a los demas, y tras finalize+initialize seguia el objeto tocado.
void hle_destroy_system_event(void *ev);   // hle_thread.c
typedef struct ec_ev { int busy, refs; _Alignas(16) uint8_t ev[0x80]; struct ec_ev *next; } ec_ev_t;
static ec_ev_t *g_ec_cur, *g_ec_pool;   // nodes recycled on Finalize, never freed (bounded by cycles alive at once)
static int g_ec_live;   /* r218 (04-2): hay un ciclo Initialize sin Finalize (g_ec_mu) */
static pthread_mutex_t g_ec_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_ec_cv = PTHREAD_COND_INITIALIZER;
// The current cycle's node, claimed clean on first use; returned with a reference held (ec_ev_unref drops it)
static ec_ev_t *ec_ev_claim(void) {
    pthread_mutex_lock(&g_ec_mu);
    if (!g_ec_cur) {
        ec_ev_t *node = NULL;
        for (ec_ev_t *n = g_ec_pool; n; n = n->next) if (!n->busy) { node = n; break; }
        if (!node) { node = calloc(1, sizeof *node); if (node) { node->next = g_ec_pool; g_ec_pool = node; } }
        if (node) { memset(node->ev, 0, sizeof node->ev); g_ec_cur = node; }
    }
    ec_ev_t *node = g_ec_cur;
    if (node) node->refs++;
    pthread_mutex_unlock(&g_ec_mu);
    return node;
}
static void ec_ev_unref(ec_ev_t *node) {
    if (!node) return;
    pthread_mutex_lock(&g_ec_mu);
    if (--node->refs == 0) pthread_cond_broadcast(&g_ec_cv);
    pthread_mutex_unlock(&g_ec_mu);
}
static void ec_ev_init(void) { pthread_mutex_lock(&g_ec_mu); g_ec_live = 1; pthread_mutex_unlock(&g_ec_mu); ec_ev_unref(ec_ev_claim()); }
static void ec_ev_fini(void) {
    pthread_mutex_lock(&g_ec_mu);
    g_ec_live = 0;
    ec_ev_t *node = g_ec_cur; g_ec_cur = NULL;
    if (node) node->busy = 1;
    while (node && node->refs > 0) pthread_cond_wait(&g_ec_cv, &g_ec_mu);   // usos en vuelo (vincular) antes de destruir
    pthread_mutex_unlock(&g_ec_mu);
    if (node && hle_system_event_binding(node->ev)) hle_destroy_system_event(node->ev);
    if (node) { memset(node->ev, 0, sizeof node->ev); pthread_mutex_lock(&g_ec_mu); node->busy = 0; pthread_mutex_unlock(&g_ec_mu); }
}
HLE_FORCE("_ZN2nn2ec24InitializePurchasedEventEv", "offline purchased-item queue is empty", void, h_ec_InitPurchased, void) { ec_ev_init(); }
HLE_FORCE("_ZN2nn2ec27InitializeAllPurchasedEventEv", "offline purchased-item queue is empty for every application", void, h_ec_InitAllPurchased, void) { ec_ev_init(); }
HLE_FORCE("_ZN2nn2ec27InitializeAllPurchasedEventERKNS_13ApplicationIdE", "offline purchased-item queue is empty for this application", void, h_ec_InitAppPurchased, const void *app) { (void)app; ec_ev_init(); }
HLE_FORCE("_ZN2nn2ec33InitializePermanentPurchasedEventEv", "offline purchased-item queue is empty (permanent)", void, h_ec_InitPermPurchased, void) { ec_ev_init(); }
HLE_FORCE("_ZN2nn2ec22FinalizePurchasedEventEv", "offline purchased-item queue has no service session to close; its event goes with it (r116)", void, h_ec_FinalizePurchased, void) { ec_ev_fini(); }
HLE_FORCE("_ZN2nn2ec17GetPurchasedEventEv", "borrow the offline queue's unsignalled event", void *, h_ec_GetPurchased, void) {
    /* r218 (04-2): Get sin Initialize o tras Finalize creaba un
     * ciclo nuevo en silencio (ec_ev_claim reclama si no hay nodo),
     * y las cuatro variantes Initialize comparten ese unico ciclo:
     * un Finalize lo cierra para todas. No consta si el original
     * permite Get sin Initialize, asi que el evento se sigue
     * entregando; solo se dice en rojo. */
    pthread_mutex_lock(&g_ec_mu); int live = g_ec_live; pthread_mutex_unlock(&g_ec_mu);
    if (!live) MISC_LOG("[RED] ec::GetPurchasedEvent without Initialize (or after Finalize): an event cycle is created anyway");
    ec_ev_t *node = ec_ev_claim();
    if (!node) { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] ec::GetPurchasedEvent: no event (out of memory)"); static _Alignas(16) uint8_t fallback[0x80]; hle_bind_system_event(fallback, 0); return fallback; }   /* r120 (04-8): said plano con carrera */
    hle_bind_system_event(node->ev, 0);
    void *ev = node->ev;
    ec_ev_unref(node);
    return ev;
}
HLE_FORCE("_ZN2nn2ec20PopPurchasedItemInfoEPNS0_17PurchasedItemInfoE", "no offline purchases to pop", unsigned, h_ec_PopPurchased, void *out) { (void)out; MISC_LOG("[RED] ec::PopPurchasedItemInfo: no offline purchases on the host, the out is left untouched"); return 0; } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec20PopPurchasedItemInfoEPNS0_17PurchasedItemInfoERKNS_7account3UidE", "no user offline purchases to pop", unsigned, h_ec_PopPurchasedUid, void *out, const void *uid) { (void)out; (void)uid; MISC_LOG("[RED] ec::PopPurchasedItemInfo: no offline purchases on the host, the out is left untouched"); return 0; } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec20PopPurchasedItemInfoEPNS0_27PurchasedItemInfoForPrivateE", "no private offline purchases to pop", unsigned, h_ec_PopPurchasedPrivate, void *out) { (void)out; MISC_LOG("[RED] ec::PopPurchasedItemInfo: no offline purchases on the host, the out is left untouched"); return 0; } /* r187 (04-3) */
// The other shop entry points (Engage's title menu item "DLC" calls ShowShopAddOnContentList(ApplicationId, UserHandle)): the original starts the shop applet through applet::CreateLibraryApplet,
// the host has no applet proxy (oe initialization is a no-op), and the SDK reads through the null proxy and crashes (sdk+0x38660). All return void: as if the player closed the shop at once, the game goes back to its menu.
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopAddOnContentListENS_13ApplicationIdE", "shop applet, out of scope; cut: no-op", void, h_ec_AocList1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopAddOnContentList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopAddOnContentListENS_13ApplicationIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_AocList2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopAddOnContentList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopAddOnContentListERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_AocList3, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopAddOnContentList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec30ShowShopApplicationInformationENS_13ApplicationIdE", "shop applet, out of scope; cut: no-op", void, h_ec_AppInfo1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopApplicationInformation (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec30ShowShopApplicationInformationENS_13ApplicationIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_AppInfo2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopApplicationInformation (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListENS_13ApplicationIdE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListENS_13ApplicationIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListENS_13ApplicationIdERKNS0_8CourseIdE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub3, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListENS_13ApplicationIdERKNS0_8CourseIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub4, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec26ShowShopConsumableItemListENS_13ApplicationIdE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsList1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec26ShowShopConsumableItemListENS_13ApplicationIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsList2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec28ShowShopConsumableItemDetailENS_13ApplicationIdERKNS0_12ConsumableIdENS0_5NsUidE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsDet1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemDetail (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec28ShowShopConsumableItemDetailENS_13ApplicationIdERKNS0_12ConsumableIdENS0_5NsUidERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsDet2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemDetail (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec22ShowShopEnterCodeSceneEv", "shop applet, out of scope; cut: no-op", void, h_ec_Code1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopEnterCodeScene (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec22ShowShopEnterCodeSceneERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Code2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopEnterCodeScene (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec22ShowShopProductDetailsENS0_5NsUidE", "shop applet, out of scope; cut: no-op", void, h_ec_Prod1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopProductDetails (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec22ShowShopProductDetailsENS0_5NsUidERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Prod2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopProductDetails (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec19ShowShopProductListEPKNS0_5NsUidEiPKc", "shop applet, out of scope; cut: no-op", void, h_ec_ProdList1, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopProductList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec19ShowShopProductListEPKNS0_5NsUidEiPKcRKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_ProdList2, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopProductList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
// The overloads without an ApplicationId (the calling application's own pages; The Great Ace Attorney Chronicles, SDK 10, imports these beside the ones above)
HLE_FORCE_BIG("_ZN2nn2ec30ShowShopApplicationInformationEv", "shop applet, out of scope; cut: no-op", void, h_ec_AppInfo3, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopApplicationInformation (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec30ShowShopApplicationInformationERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_AppInfo4, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopApplicationInformation (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListEv", "shop applet, out of scope; cut: no-op", void, h_ec_Sub5, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub6, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListERKNS0_8CourseIdE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub7, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec24ShowShopSubscriptionListERKNS0_8CourseIdERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_Sub8, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec26ShowShopConsumableItemListEv", "shop applet, out of scope; cut: no-op", void, h_ec_ConsList3, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec26ShowShopConsumableItemListERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsList4, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemList (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec28ShowShopConsumableItemDetailERKNS0_12ConsumableIdENS0_5NsUidE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsDet3, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemDetail (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec28ShowShopConsumableItemDetailERKNS0_12ConsumableIdENS0_5NsUidERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_ConsDet4, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopConsumableItemDetail (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
HLE_FORCE_BIG("_ZN2nn2ec27ShowShopSubscriptionDetailsERKNS0_8CourseIdENS0_5NsUidERKNS_7account10UserHandleE", "shop applet, out of scope; cut: no-op", void, h_ec_SubDet, void) { DM_APPLET("shop"); MISC_LOG("ec::ShowShopSubscriptionDetails (cut): the host has no shop"); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
// The shop service accessor (Unreal's online subsystem, DRAGON QUEST XI S: FOnlineSubsystemSwitch::Init calls InitializeForShopServiceAccessors, whose SDK version connects to the ec service:
// an abort in sm::Initialize at the start of nnMain). The library init succeeds with nothing to set up; an accessor never initializes, so no request is ever sent. The accessor and its async
// response are stubbed whole: the SDK's destructor calls Finalize and aborts unless it succeeds. A response is complete at once and holds nothing
HLE_FORCE("_ZN2nn2ec33InitializeForShopServiceAccessorsEPvm", "shop service accessors' library init (ec service); offline, nothing to set up", Result, h_ec_InitSsa, void *mem, size_t n) { if (mem && n) MISC_LOG("[RED] ec::InitializeForShopServiceAccessors: offline, no shop session is set up"); return mem && n ? RES_OK : RES_FAIL; }   /* r186 (04-6): exito mudo sin tienda */   /* r159 (04-4): exito sin memoria de trabajo */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessorC1Ev", "shop service accessor: no session (cut)", void, h_ec_SsaCtor, void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor constructor: no shop session (cut)%s", self ? "" : " (no object)"); } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessorD1Ev", "shop service accessor: no session to close (cut)", void, h_ec_SsaDtor, void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor destructor: no session to close (cut)%s", self ? "" : " (no object)"); } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor10InitializeERKNS0_11ShopServiceE", "shop service accessor: the shop is unavailable offline (cut)", Result, h_ec_SsaInit, void *self, const void *svc) { (void)self; (void)svc; MISC_LOG("[RED] ec::ShopServiceAccessor::Initialize: the shop is unavailable offline"); return RES_FAIL; }   /* r186 (04-6) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor7RequestEPNS1_13AsyncResponseERKNS_7account3UidENS0_11ShopService6MethodEPKcRKNS1_8PostDataENS_8TimeSpanE", "shop request: never sent (cut)",
          Result, h_ec_SsaRequest, void *self, void *resp, const void *uid, int method, const char *path, const void *post, int64_t timeout) {
    (void)self; (void)resp; (void)uid; (void)method; (void)path; (void)post; (void)timeout; MISC_LOG("[RED] ec::ShopServiceAccessor::Request: no shop request is sent offline"); return RES_FAIL;   /* r186 (04-6) */
}
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponseC1Ev", "shop async response: no request (cut)", void, h_ec_ArCtor, void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor::AsyncResponse constructor: no request (cut)%s", self ? "" : " (no object)"); } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponseD1Ev", "shop async response: nothing to detach (cut)", void, h_ec_ArDtor, void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor::AsyncResponse destructor: nothing to detach (cut)%s", self ? "" : " (no object)"); } /* r187 (04-3) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponse7TryWaitEv", "shop async response: complete at once (cut)", unsigned, h_ec_ArTryWait, void *self) { return self ? 1 : 0; }   /* r160 (04-7): completa sin objeto, como friends antes de r159 */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponse7GetSizeEPm", "shop async response: no data (cut)", Result, h_ec_ArGetSize, void *self, size_t *n) { if (self && n) { size_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)n, &z, sizeof z)) MISC_LOG("[RED] ec AsyncResponse::GetSize: the size out is not writable"); } return RES_FAIL; }   /* r160 (04-7): out mudo / sin objeto */   /* r117 (04-8): out guest en sitio */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponse3GetEPvm", "shop async response: no data (cut)", Result, h_ec_ArGet, void *self, void *buf, size_t n) { (void)self; (void)buf; (void)n; MISC_LOG("[RED] ec::ShopServiceAccessor::AsyncResponse::Get: no shop data, the buffer is left untouched"); return RES_FAIL; }   /* r186 (04-6) */
// DRAGON QUEST VII Reimagined (Unreal Engine 4.27) also imports these three: the library's finalize (its SDK version closes the ec session the init never opened) and two response calls
HLE_FORCE("_ZN2nn2ec31FinalizeForShopServiceAccessorsEv", "shop service accessors' library finalize: nothing was set up", void, h_ec_FinSsa, void) { MISC_LOG("[RED] ec::FinalizeForShopServiceAccessors: nothing was set up offline"); }   /* r186 (04-6) */
HLE_FORCE("_ZN2nn2ec19ShopServiceAccessor13AsyncResponse6CancelEv", "shop async response: nothing to cancel (cut)", void, h_ec_ArCancel, void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor::AsyncResponse::Cancel: nothing to cancel (cut)%s", self ? "" : " (no object)"); } /* r187 (04-3) */
HLE_FORCE("_ZNK2nn2ec19ShopServiceAccessor13AsyncResponse12GetErrorCodeEv", "shop async response: no error code (cut)", uint64_t, h_ec_ArErr, const void *self) { (void)self; MISC_LOG("[RED] ec::ShopServiceAccessor::AsyncResponse::GetErrorCode: no request on the host, answering no error anyway%s", self ? "" : " (no object)"); return 0; } /* r187 (04-3) */
// The "add-on content lost" error screen is an applet too: logged only
HLE_FORCE_BIG("_ZN2nn3aoc25ShowAddOnContentLostErrorEPKii", "add-on content lost error applet; the host only logs it", void, h_aoc_LostErr, const int *idx, int n) { DM_APPLET("error"); (void)idx; MISC_LOG("aoc::ShowAddOnContentLostError (%d entries) (cut)", n); }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)

// ---------- err error applet: printed by the host ----------
// on the host's big stack, as the other nn::err stand-ins (hle_offline.c): games call it from small thread stacks
HLE_FORCE_BIG("_ZN2nn3err9ShowErrorENS_6ResultE", "error display applet; the host prints the module / description number", void, h_err_ShowError, Result r) { DM_APPLET("error");
    MISC_LOG("err::ShowError Result=%#x (module %u, description %u)", r, r & 0x1ff, (r >> 9) & 0x1fff);
}

// ---------- ngc profanity filter: the word list is in a system data save (mounted via IPC); single-player has no text visible to others, always judged as no profanity ----------
// The class is polymorphic, and games call it through its vtable too: Monster Hunter Rise checks the hunter's name with slot 8, MaskProfanityWordsInText(int *, char16_t *, uint32_t)
// (main+0x6bca160). The constructor used to do nothing, the object kept what the heap held there, and that call jumped into the heap. It now gets a host vtable: each slot of the SDK's
// (_ZTVN2nn3ngc15ProfanityFilterE) is matched by address with the class's methods and given the host's version (no word list: nothing is profanity, nothing is masked); others return 0
static Result ngc_v_zero(void) { return RES_OK; }
static void ngc_v_none(void *self) { (void)self; }
/* r117 (04-2): masks/masked guest en sitio (el array que r116 dejo
 * sin tocar): un masks corto respecto a n o al borde de pagina
 * escribia fuera con RES_OK. Ceros acotados por trozos; si no cabe
 * en lo mapeado, RES_FAIL. */
static Result ngc_v_check(void *self, uint32_t *masks, uint32_t pat, const void **words, uint64_t n) {
    (void)pat;
    /* r177 (04-5): self nulo tenia exito y los punteros a palabra no
     * se validaban; la gemela de hle_offline exige objeto (r135) y
     * primer byte legible de cada palabra (r158). */
    if (!self || n > 100000 || (n && !masks)) return RES_FAIL;   /* r109 */
    /* r156 (04-1): la copia de hle_offline se corrigio en r155 (04-5)
     * y esta (vtable + directa) seguia dando exito sin leer words:
     * un array corto/sin mapear recibia "sin profanidad". Leer los
     * punteros por trozos antes de escribir la salida. */
    { const void *tmp[128]; for (uint64_t i = 0; i < n;) { uint64_t k = n - i > 128 ? 128 : n - i;
        uint64_t wa = (uint64_t)(uintptr_t)words + i * sizeof *words;   /* r177 (04-5): sin envolver a memoria baja */
        if (!words || wa < (uint64_t)(uintptr_t)words || plat_mem_read(wa, tmp, (size_t)k * sizeof *words)) return RES_FAIL;
        for (uint64_t j = 0; j < k; j++) { uint8_t c; if (!tmp[j] || plat_mem_read((uint64_t)(uintptr_t)tmp[j], &c, 1)) return RES_FAIL; }   /* r177 (04-5) */
        i += k; } }
    static const uint32_t zeros[1024];
    for (uint64_t i = 0; i < n;) {
        uint64_t k = n - i > 1024 ? 1024 : n - i;
        uint64_t ma = (uint64_t)(uintptr_t)masks + i * sizeof *masks;   /* r177 (04-5) */
        if (ma < (uint64_t)(uintptr_t)masks || plat_mem_write(ma, zeros, (size_t)k * sizeof *masks)) return RES_FAIL;
        i += k;
    }
    return RES_OK;
}
static Result ngc_v_mask(void *self, int *masked, void *text, uint32_t region) { (void)region; int z = 0;
    if (!self) return RES_FAIL;   /* r177 (04-5): enmascarar sin objeto tenia exito */
    /* r156 (04-1): masked nulo o text nulo/ilegible tenia exito como
     * si se hubiera enmascarado (la via China ya exige texto). Solo
     * el primer byte: el tamano del texto no consta, no se inventa. */
    uint8_t b; if (!masked || !text || plat_mem_read((uint64_t)(uintptr_t)text, &b, 1)) return RES_FAIL;
    return !plat_mem_write((uint64_t)(uintptr_t)masked, &z, sizeof z) ? RES_OK : RES_FAIL; }   /* r117 (04-2) */
static void *ngc_vtable_build(void) {
    enum { NV = 40 }; static void *vt[NV + 2]; static int built;
    if (built) return built > 0 ? &vt[2] : NULL;
    void **sdk = guest_sym("_ZTVN2nn3ngc15ProfanityFilterE");
    if (!sdk) { built = -1; LOG("[RED] ProfanityFilter: the SDK has no vtable symbol; objects keep none"); return NULL; }
    /* r113: la tabla guest se leia en sitio (sdk[0..41]): un simbolo
     * al final de una pagina tumbaba el host en el constructor.
     * Copia protegida entera o ninguna vtable. */
    void *slots[NV + 2];
    if (plat_mem_read((uint64_t)(uintptr_t)sdk, slots, sizeof slots)) { built = -1; LOG("[RED] ProfanityFilter: the SDK vtable is not readable whole; objects keep none"); return NULL; }
    static const struct { const char *name; void *fn; } M[] = {
        {"_ZN2nn3ngc15ProfanityFilterD1Ev", (void *)ngc_v_none}, {"_ZN2nn3ngc15ProfanityFilterD0Ev", (void *)ngc_v_none}, {"_ZN2nn3ngc15ProfanityFilter8FinalizeEv", (void *)ngc_v_none},
        {"_ZN2nn3ngc15ProfanityFilter19CheckProfanityWordsEPjjPPKcm", (void *)ngc_v_check}, {"_ZN2nn3ngc15ProfanityFilter19CheckProfanityWordsEPjjPPKDsm", (void *)ngc_v_check},
        {"_ZN2nn3ngc15ProfanityFilter19CheckProfanityWordsEPjjPPKtm", (void *)ngc_v_check},
        {"_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPcj", (void *)ngc_v_mask}, {"_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPDsj", (void *)ngc_v_mask},
        {"_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPtj", (void *)ngc_v_mask},
    };
    void *addr[sizeof M / sizeof *M]; for (unsigned k = 0; k < sizeof M / sizeof *M; k++) addr[k] = guest_sym(M[k].name);
    module_t *mod = module_of(sdk); int n = 0, named = 0;
    vt[0] = slots[0]; vt[1] = slots[1];   // offset to top, type info
    // A slot holds SDK code, or the host's version where the loader bound the slot by name to a forced take-over (Initialize, GetContentVersion, CheckProfanityWords): those stay.
    // The table ends at the first value that is neither (Monster Hunter Rise's SDK: 9 slots, then a 1)
    for (; n < NV && (uintptr_t)slots[2 + n] >= 0x10000; n++) {
        if (module_of(slots[2 + n]) != mod) { if (module_of(slots[2 + n])) break; vt[2 + n] = slots[2 + n]; continue; }   // another guest module: not this class's table
        vt[2 + n] = (void *)ngc_v_zero;
        for (unsigned k = 0; k < sizeof M / sizeof *M; k++) if (addr[k] && slots[2 + n] == addr[k]) { vt[2 + n] = M[k].fn; named++; break; }
    }
    built = 1; LOG("ngc: ProfanityFilter host vtable of %d slots (%d matched to the class's methods)", n, named);
    return &vt[2];
}
static void *g_ngc_vt; static pthread_once_t g_ngc_once = PTHREAD_ONCE_INIT;
static void ngc_vtable_once(void) { g_ngc_vt = ngc_vtable_build(); }
static void *ngc_vtable(void) { pthread_once(&g_ngc_once, ngc_vtable_once); return g_ngc_vt; }   // two constructors at once must not both build it
HLE_FORCE("_ZN2nn3ngc15ProfanityFilterC1Ev", "profanity filter, the word list is in a system save; the host builds none and gives the object a host vtable", void, h_ngc_Ctor, void *self) {
    void *vt = ngc_vtable(); if (vt && self && plat_mem_write((uint64_t)(uintptr_t)self, &vt, sizeof vt)) LOG("[RED] ngc: ProfanityFilter object is not writable: no host vtable");   /* r117 (04-2) */
}
HLE_FORCE("_ZN2nn3ngc15ProfanityFilterD1Ev", "profanity filter", void, h_ngc_Dtor, void *self) { (void)self; MISC_LOG("[RED] ngc::ProfanityFilter destructor: no word list was mounted on the host%s", self ? "" : " (no object)"); } /* r187 (04-4) */
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter10InitializeEPvm", "profanity filter init; the host has no word list", Result, h_ngc_Init, void *self, void *work, uint64_t sz) { return self && work && sz ? RES_OK : RES_FAIL; }   /* r159 (04-3): exito sin objeto ni memoria de trabajo */
// the SDK asks the ngc service for the version of the word list (system data; SDK 18.3.5 sdk+0x39c3b8, through the service object's vtable +0x20). A Switch always has a word list,
// so the version is never 0, and games read 0 as "no filter": STORY OF SEASONS: Grand Bazaar refused every name the player typed (main+0x2bd13bc: version 0 → the name check
// reports a failure, "That name cannot be used", issue 292). The host's empty word list is version 1
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter17GetContentVersionEv", "word list version; the host's empty list is version 1 (0 reads as no filter)", uint32_t, h_ngc_Ver, void *self) { return self ? 1 : 0; }   /* r179 (04-9): sin objeto devolvia la version 1 como un filtro vivo (Check/Mask ya exigen self, r177 04-5) */
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter19CheckProfanityWordsEPjjPPKcm", "profanity check; never a hit", Result, h_ngc_Check, void *self, uint32_t *masks, uint32_t pat, const char **words, uint64_t n) {
    return ngc_v_check(self, masks, pat, (const void **)words, n);   /* r117 (04-2): misma copia acotada que la vtable */
}
// Called by name as well as through the vtable (The Great Ace Attorney Chronicles, SDK 10, imports these three): the SDK's versions read the word list the host never mounted
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPcj", "profanity masking (UTF-8); nothing is masked", Result, h_ngc_Mask8, void *self, int *masked, char *text, uint32_t region) { return ngc_v_mask(self, masked, text, region); }
// The UTF-16 forms by name: Dark Souls Remastered (SDK 4) masks the character name with the unsigned short one right after the name entry; the SDK's version allocated from a heap the host never set up
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPtj", "profanity masking (UTF-16); nothing is masked", Result, h_ngc_Mask16, void *self, int *masked, uint16_t *text, uint32_t region) { return ngc_v_mask(self, masked, text, region); }
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter24MaskProfanityWordsInTextEPiPDsj", "profanity masking (char16_t); nothing is masked", Result, h_ngc_Mask16c, void *self, int *masked, uint16_t *text, uint32_t region) { return ngc_v_mask(self, masked, text, region); }
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter11SetMaskModeENS1_8MaskModeE", "profanity mask mode; nothing is masked whatever the mode", void, h_ngc_MaskMode, void *self, int mode) { (void)mode; if (!self) MISC_LOG("[RED] ngc: SetMaskMode without an object: dropped"); }   /* r179 (04-9) */
HLE_FORCE("_ZN2nn3ngc15ProfanityFilter8FinalizeEv", "profanity filter shutdown; the host mounted no word list", void, h_ngc_Fini, void *self) { (void)self; MISC_LOG("[RED] ngc::ProfanityFilter::Finalize: no word list was mounted on the host%s", self ? "" : " (no object)"); } /* r187 (04-4) */

// ---------- nsd server name resolution / pctl free communication: networking, out of scope ----------
HLE_FORCE("_ZN2nn3nsd7ResolveEPNS0_4FqdnERKS1_", "server name resolution, networking out of scope; cut", Result, h_nsd_Resolve, void *out, const void *in) { (void)out; (void)in; MISC_LOG("[RED] nsd::Resolve: no server name resolution on the host, the out is left untouched"); return RES_FAIL; } /* r187 (04-4) */
HLE_FORCE("_ZN2nn3nsd9ResolveExEPNS0_4FqdnERKS1_", "server name resolution, networking out of scope; cut", Result, h_nsd_ResolveEx, void *out, const void *in) { (void)out; (void)in; MISC_LOG("[RED] nsd::Resolve: no server name resolution on the host, the out is left untouched"); return RES_FAIL; } /* r187 (04-4) */
// bool arguments only look at the low 8 bits; returns bool
// The permission query answers as TryBegin / IsFreeCommunicationAvailable do: the SDK's version calls the pctl service (pctl::detail::ipc::GetService), which the host never opens (DRAGON QUEST XI S imports it; from PR #38)
// With a co-op node (DM_COOP set, hle_coop.c): communication with others is allowed, as on a console without parental controls, or a game does not open its local-wireless
// menu at all; without one: never, as before
static unsigned pctl_coop_on(void) { return dm_coop_node() != NULL; }
HLE_FORCE("_ZN2nn4pctl32CheckFreeCommunicationPermissionEb", "parental controls · permission to communicate with others, networking out of scope; never, no system UI", unsigned, h_pctl_CheckFree, unsigned show_ui) { (void)show_ui; return pctl_coop_on(); }
HLE_FORCE("_ZN2nn4pctl25TryBeginFreeCommunicationEb", "parental controls · communication with others, networking out of scope; never allowed", unsigned, h_pctl_TryBegin, unsigned show_ui) { (void)show_ui; return pctl_coop_on(); }
// Parental control of the 3D (VR goggles) mode, Super Mario Odyssey: no restriction, nothing to configure
static _Atomic int g_stereo_restriction;   // r104: the restriction the game set this session, so Set/Get agree (it was discarded and Get always answered 0)
HLE_FORCE("_ZN2nn4pctl26GetStereoVisionRestrictionEv", "parental controls · 3D view restriction; what Set stored (r104)", unsigned, h_pctl_GetStereo, void) { return (unsigned)atomic_load(&g_stereo_restriction); }
HLE_FORCE("_ZN2nn4pctl26SetStereoVisionRestrictionEb", "parental controls · 3D view restriction; kept for the getter (r104)", void, h_pctl_SetStereo, unsigned on) { atomic_store(&g_stereo_restriction, (int)((on & 0xff) != 0));   /* r177 (04-9): bool = byte bajo entero */ }
HLE_FORCE("_ZN2nn4pctl42ConfirmStereoVisionRestrictionConfigurableEv", "parental controls · whether the 3D view restriction can be changed; yes", Result, h_pctl_ConfStereo, void) { MISC_LOG("[RED] pctl::ConfirmStereoVisionRestrictionConfigurable: no parental-controls service on the host, reporting configurable anyway"); return RES_OK; } /* r187 (04-4) */
HLE_FORCE("_ZN2nn4pctl53RequestStereoVisionRestrictionConfigurationPermissionEv", "parental controls · permission to change the 3D restriction; granted at once", Result, h_pctl_ReqStereo, void) { MISC_LOG("[RED] pctl::RequestStereoVisionRestrictionConfigurationPermission: no parental-controls service on the host, reporting granted anyway"); return RES_OK; } /* r187 (04-4) */
HLE_FORCE("_ZN2nn4pctl20EndFreeCommunicationEv", "parental controls · communication with others", void, h_pctl_End, void) { MISC_LOG("[RED] pctl::EndFreeCommunication: no free communication was begun on the host"); } /* r187 (04-4) */
// Engage asks on entering a battle map (no UI); without this the SDK connects to the pctl service through sm, which the host does not have, and aborts
HLE_FORCE("_ZN2nn4pctl28IsFreeCommunicationAvailableEv", "parental controls · whether communication with others is available, networking out of scope; never", unsigned, h_pctl_IsFree, void) { return pctl_coop_on(); }
// The Legend of Zelda: Breath of the Wild: checks the parental-control permission for stereoscopic 3D before turning on the options' Labo VR mode (returns bool; the argument = whether to
// show UI, the game passes 0). The host has no VR display (pl::BeginVrMode refuses, hle_sdk16.c): not permitted, so the game clears its VR flag and stays 2D (as MacNativeGames found on 1.6.0 and 1.9.0)
HLE_FORCE("_ZN2nn4pctl33CheckAgcPermissionUnderMinimumAgeERKNS_7account3UidE", "parental controls · a user's permission under the minimum age (SDK 22), networking out of scope; never", unsigned, h_pctl_CheckAgc, const void *uid) { (void)uid; MISC_LOG("[RED] pctl::CheckAgcPermissionUnderMinimumAge: no parental-controls service on the host, answering never anyway%s", uid ? "" : " (no uid)"); return 0; } /* r187 (04-4) */
HLE_FORCE("_ZN2nn4pctl27CheckStereoVisionPermissionEb", "parental controls · stereoscopic 3D permission; the host has no VR display, not permitted", unsigned, h_pctl_Stereo, unsigned show_ui) { (void)show_ui; MISC_LOG("[RED] pctl::CheckStereoVisionPermission: no VR display on the host, not permitted"); return 0; } /* r187 (04-4) */

// swkbd software keyboard: see hle_swkbd.c

// ---------- streamplay: GameShare / GameChat streaming (Switch 2 SDKs) ----------
// Donkey Kong Bananza initializes it at boot (main+0x5471c0) through the stpl:u service, which the host does not serve. The host streams to nobody: the library is ready, no session is open
// and no guest is connected, so every guest pad, sensor, vibration and mouse query has nothing to report. Opening a session (OpenSessionWithMatchmakeSupport, StartStreaming) is a player
// action and stays unhooked: it would reach the service, open
HLE_FORCE("_ZN2nn10streamplay21GetRequiredMemorySizeENS0_14StreamPlayTypeENS0_13StreamingModeEi", "streamplay work memory (stpl:u): one page, the host keeps no state in it",
          uint32_t, h_stpl_MemSize, int type, int mode, int n) { (void)type; (void)mode; return n < 0 ? 0 : 0x1000; }   /* r179 (04-7): un conteo negativo anunciaba la misma pagina que uno valido */
HLE_FORCE("_ZN2nn10streamplay10InitializeENS0_14StreamPlayTypeENS0_13StreamingModeEPvm", "streamplay (stpl:u): ready, no session", Result, h_stpl_Init, int type, int mode, void *work, size_t size) {
    (void)type; (void)mode; return work && size >= 0x1000 ? RES_OK : RES_FAIL; }   /* r159 (04-5); r179 (04-7): menos de lo que GetRequiredMemorySize anuncia (una pagina) tambien tenia exito */
HLE_FORCE("_ZN2nn10streamplay8FinalizeEv", "streamplay (stpl:u): nothing to release", void, h_stpl_Fini, void) { MISC_LOG("[RED] streamplay::Finalize: no guest displays on the host, nothing released"); } /* r187 (04-5) */
// Guest displays are per guest: CreateIndividualDisplays only starts vi2 and the guest device resources for them. Pokemon Pokopia creates one at boot (main+0x11321b8), before any session, and
// keeps the window handle for the session it may open (main+0x1133660); with no guest there is no display, and the handle stays unused
HLE_FORCE("_ZN2nn10streamplay24CreateIndividualDisplaysEi", "guest displays: none (no guest)", void, h_stpl_CreateDisplays, int n) { if (n != 0) MISC_LOG("[RED] streamplay::CreateIndividualDisplays %d: no guest, no displays created", n); }   /* r185 (04-5): crear displays mudo, tambien con n negativo */
HLE_FORCE("_ZN2nn10streamplay25DestroyIndividualDisplaysEv", "guest displays: none (no guest)", void, h_stpl_DestroyDisplays, void) { MISC_LOG("[RED] streamplay::DestroyIndividualDisplays: no guest displays on the host"); } /* r187 (04-5) */
HLE_FORCE("_ZN2nn10streamplay21GetNativeWindowHandleENS0_7GuestIdE", "guest window: none (no guest)", void *, h_stpl_NativeWindow, int guest) { (void)guest; MISC_LOG("[RED] streamplay::GetNativeWindowHandle: no guest window on the host, answering NULL anyway"); return NULL; } /* r187 (04-5) */
// The connection state change event: a host-owned SystemEvent, bound on first use and never signaled (the state never changes)
static uint8_t g_stpl_ev[0x80] __attribute__((aligned(16)));
static _Atomic int g_stpl_ev_on;   /* r245 (04-1): el pthread_once dejaba el evento sin vincular para el proceso si el primer intento fallaba */
HLE_FORCE("_ZN2nn10streamplay30GetConnectionStateChangedEventEv", "streamplay connection state event: bound, never signaled", void *, h_stpl_ConnEv, void) {
    if (!atomic_load(&g_stpl_ev_on) && hle_bind_system_event(g_stpl_ev, 0)) atomic_store(&g_stpl_ev_on, 1);
    return g_stpl_ev; }   /* r113: re-vincular en cada llamada (y en carrera) el evento que otro hilo ya espera; como el de compras */
HLE_FORCE("_ZN2nn10streamplay18GetConnectionStateEPNS0_15ConnectionStateE", "streamplay connection state: not connected (0)", void, h_stpl_ConnState, uint32_t *s) { if (s) { uint32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)s, &z, sizeof z)) MISC_LOG("[RED] streamplay GetConnectionState: the out is not writable"); } }   /* r159 (04-6): entrega muda, el guest leia su estado rancio */   /* r117 (04-8) */
static _Atomic uint32_t g_stpl_styles, g_stpl_hold;
HLE_FORCE("_ZN2nn10streamplay29SetSupportedGuestNpadStyleSetENS_4util10BitFlagSetILi32ENS_3hid12NpadStyleTagEEE", "guest pad styles: kept for the getter", void, h_stpl_SetStyles, uint32_t s) { g_stpl_styles = s; }
HLE_FORCE("_ZN2nn10streamplay29GetSupportedGuestNpadStyleSetEv", "guest pad styles: what the game set", uint32_t, h_stpl_GetStyles, void) { return g_stpl_styles; }
HLE_FORCE("_ZN2nn10streamplay23SetGuestNpadJoyHoldTypeENS_3hid15NpadJoyHoldTypeE", "guest Joy-Con hold type: kept for the getter", void, h_stpl_SetHold, uint32_t t) { g_stpl_hold = t; }
HLE_FORCE("_ZN2nn10streamplay23GetGuestNpadJoyHoldTypeEv", "guest Joy-Con hold type: what the game set", uint32_t, h_stpl_GetHold, void) { return g_stpl_hold; }
HLE_FORCE("_ZN2nn10streamplay25SetSupportedHidFeatureSetENS_4util10BitFlagSetILi32ENS0_13HidFeatureTagEEE", "guest hid features: no guest", void, h_stpl_HidFeat, uint32_t s) { if (s) MISC_LOG("[RED] streamplay::SetSupportedHidFeatureSet %#x: no guest, features not kept", s); }   /* r185 (04-5): a diferencia de styles/hold vecinos, no se guardaba ni se decia */
HLE_FORCE("_ZN2nn10streamplay19GetGuestPadStyleSetERKNS0_10GuestPadIdE", "guest pad style: none (no guest)", uint32_t, h_stpl_PadStyle, const void *id) { (void)id; MISC_LOG("[RED] streamplay::GetGuestPadStyleSet: no guest pad on the host, answering none anyway"); return 0; } /* r187 (04-5) */
#define STPL_PAD(mangled, cname) HLE_FORCE(mangled, "guest pad states: none (no guest)", int, cname, void *out, int n, const void *id) { (void)out; (void)n; (void)id; MISC_LOG("[RED] streamplay guest pad states: no guest pad on the host, answering none anyway"); return 0; } /* r187 (04-5) */
STPL_PAD("_ZN2nn10streamplay17GetGuestPadStatesEPNS0_13GuestPadStateINS_3hid16NpadFullKeyStateEEEiRKNS0_10GuestPadIdE", h_stpl_PadFull)
STPL_PAD("_ZN2nn10streamplay17GetGuestPadStatesEPNS0_13GuestPadStateINS_3hid17NpadHandheldStateEEEiRKNS0_10GuestPadIdE", h_stpl_PadHandheld)
STPL_PAD("_ZN2nn10streamplay17GetGuestPadStatesEPNS0_13GuestPadStateINS_3hid16NpadJoyDualStateEEEiRKNS0_10GuestPadIdE", h_stpl_PadDual)
STPL_PAD("_ZN2nn10streamplay17GetGuestPadStatesEPNS0_13GuestPadStateINS_3hid17NpadJoyRightStateEEEiRKNS0_10GuestPadIdE", h_stpl_PadRight)
STPL_PAD("_ZN2nn10streamplay17GetGuestPadStatesEPNS0_13GuestPadStateINS_3hid16NpadJoyLeftStateEEEiRKNS0_10GuestPadIdE", h_stpl_PadLeft)
HLE_FORCE("_ZN2nn10streamplay28GetGuestSixAxisSensorHandlesEPNS0_24GuestSixAxisSensorHandleEiRKNS0_10GuestPadIdENS_4util10BitFlagSetILi32ENS_3hid12NpadStyleTagEEE", "guest six-axis sensors: none (no guest)",
          int, h_stpl_SixHandles, void *h, int n, const void *id, uint32_t style) { (void)h; (void)n; (void)id; (void)style; return 0; }
HLE_FORCE("_ZN2nn10streamplay27GetGuestSixAxisSensorStatesEPNS0_23GuestSixAxisSensorStateEiRKNS0_24GuestSixAxisSensorHandleE", "guest six-axis states: none (no guest)",
          int, h_stpl_SixStates, void *out, int n, const void *h) { (void)out; (void)n; (void)h; return 0; }
HLE_FORCE("_ZN2nn10streamplay30GetGuestVibrationDeviceHandlesEPNS0_26GuestVibrationDeviceHandleEiRKNS0_10GuestPadIdENS_4util10BitFlagSetILi32ENS_3hid12NpadStyleTagEEE", "guest vibration devices: none (no guest)",
          int, h_stpl_VibHandles, void *h, int n, const void *id, uint32_t style) { (void)h; (void)n; (void)id; (void)style; return 0; }
HLE_FORCE("_ZN2nn10streamplay27GetGuestVibrationDeviceInfoEPNS_3hid19VibrationDeviceInfoERKNS0_26GuestVibrationDeviceHandleE", "guest vibration device info: none (no guest)",
          void, h_stpl_VibInfo, uint64_t *info, const void *h) { (void)h; if (info) { uint64_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)info, &z, sizeof z)) MISC_LOG("[RED] streamplay GetGuestVibrationDeviceInfo: the out is not writable"); } }   /* r159 (04-6) */   /* r117 (04-8) */
HLE_FORCE("_ZN2nn10streamplay18GetGuestJcmsHandleERKNS0_10GuestPadIdERKNS_3hid8JcmsTypeE", "guest Joy-Con mouse handle: none (no guest)", uint32_t, h_stpl_JcmsHandle, const void *id, const void *type) { (void)id; (void)type; MISC_LOG("[RED] streamplay::GetGuestJcmsHandle: no guest Joy-Con mouse on the host, answering none anyway"); return 0; } /* r187 (04-5) */
HLE_FORCE("_ZN2nn10streamplay18GetGuestJcmsStatesEPNS0_14GuestJcmsStateEiRKNS0_15GuestJcmsHandleE", "guest Joy-Con mouse states: none (no guest)",
          int, h_stpl_JcmsStates, void *out, int n, const void *h) { (void)out; (void)n; (void)h; return 0; }

// ---------- chat: GameChat (Switch 2 SDKs) ----------
// Hyrule Warriors: Age of Imprisonment initializes it at boot (main+0x14480b8); the SDK's Initialize connects to the chat:u service, which the host does not serve, and aborts (Result 0xe15).
// The host has no GameChat: the library is ready and no chat is running, so the game's screen sharing has nobody to share with. The SDK's other calls go through the service object that
// Initialize would have made, so each one a game imports needs a hook here
HLE_FORCE("_ZN2nn4chat10InitializeEv", "GameChat (chat:u): ready, no chat", void, h_chat_Init, void) { MISC_LOG("[RED] chat::Initialize: no GameChat service on the host, no chat is running"); }   /* r186 (04-7): residual chat r183/r185 */
HLE_FORCE("_ZN2nn4chat10IsChattingEv", "GameChat: not chatting", unsigned, h_chat_IsChatting, void) { MISC_LOG("[RED] chat::IsChatting: no GameChat on the host, answering not chatting anyway"); return 0; } /* r187 (04-5) */
HLE_FORCE("_ZN2nn4chat20SetScreenSharingModeENS0_17ScreenSharingModeE", "GameChat screen sharing mode: no chat to share with", void, h_chat_ShareMode, int mode) { (void)mode; MISC_LOG("[RED] chat::SetScreenSharingMode: no chat to share with, mode not kept"); }   /* r185 (04-4): residual de los applets chat de r183, setters mudos */
// Mario Kart World 1.8.0 also attaches the room-info change event at boot (the SDK reads the service object Initialize would have made: a null read at sdk+0x6bc148) and sets its
// sharing key: no room ever changes (the event is bound, never signalled), and a key has nobody to share with (0: success, for a void or a Result return alike)
HLE_FORCE("_ZN2nn4chat28AttachToRoomInfoChangedEventEPNS_2os11SystemEventE", "GameChat room info change event: bound, never signalled (no chat)", uint32_t, h_chat_RoomEv, void *ev) { if (!ev) return RES_FAIL; return hle_bind_system_event(ev, 0) ? RES_OK : RES_FAIL; }   /* r159 (04-7): exito sin evento que vincular; r244 (04-1): o sin vinculo */
HLE_FORCE("_ZN2nn4chat13SetSharingKeyERKNS0_10SharingKeyE", "GameChat sharing key: no chat to share with", uint32_t, h_chat_SetKey, const void *k) { return k ? 0 : RES_FAIL; }   /* r159 (04-7): exito sin clave */
HLE_FORCE("_ZN2nn4chat15ClearSharingKeyEv", "GameChat sharing key cleared: no chat", uint32_t, h_chat_ClearKey, void) { MISC_LOG("[RED] chat::ClearSharingKey: no GameChat sharing key on the host, reporting success anyway"); return 0; } /* r187 (04-5) */
// The room: none. RoomInfo's header (Mario Kart World 1.8.0 reads +0x28 the owner, +0x30 a flag, +0x38 the member count, +0x40 the members, 16 bytes each; its callers' frames
// leave it at most 0xf0 bytes) is zeroed, so no member is listed
HLE_FORCE("_ZN2nn4chat11GetRoomInfoEPNS0_8RoomInfoE", "GameChat room: none (no members)", uint32_t, h_chat_RoomInfo, void *info) { static const uint8_t z[0x40]; return info && !plat_mem_write((uint64_t)(uintptr_t)info, z, sizeof z) ? 0 : RES_FAIL; }   /* r117 (04-8) memset en sitio; r124 (04-7): info nulo devolvia exito sin escribir */
// The chat applets (start a chat, the camera sharing guide, the camera settings) have no chat to start: they close at once
HLE_FORCE("_ZN2nn4chat13ShowChatStartERKNS_7account3UidE", "GameChat start applet: no chat, closes at once", uint32_t, h_chat_ShowStart, const void *uid) { (void)uid; MISC_LOG("[RED] chat::ShowChatStart: no chat applet shown, reporting it closed"); return 0; }   /* r183 (04-5): applets chat mudos con exito */
HLE_FORCE("_ZN2nn4chat22ShowCameraSharingGuideEv", "GameChat camera sharing guide: no chat, closes at once", uint32_t, h_chat_ShowGuide, void) { MISC_LOG("[RED] chat::ShowCameraSharingGuide: no guide shown, reporting it closed"); return 0; }   /* r183 (04-5) */
HLE_FORCE("_ZN2nn4chat36ShowLocalCameraConfigurationVersion0ENS0_25CameraImageProcessingModeE", "GameChat camera settings applet: no camera, closes at once", uint32_t, h_chat_ShowCamCfg, int mode) { (void)mode; MISC_LOG("[RED] chat::ShowLocalCameraConfigurationVersion0: no camera settings shown, reporting them closed"); return 0; }   /* r183 (04-5) */
HLE_FORCE("_ZN2nn4chat46BeginFullScreenWithLocalCameraAvailableSectionEb", "GameChat full-screen camera section: no camera", void, h_chat_FsBegin, unsigned on) { (void)on; MISC_LOG("[RED] chat::BeginFullScreenWithLocalCameraAvailableSection: no local camera on the host"); }   /* r183 (04-5) */
HLE_FORCE("_ZN2nn4chat44EndFullScreenWithLocalCameraAvailableSectionEv", "GameChat full-screen camera section: no camera", void, h_chat_FsEnd, void) { MISC_LOG("[RED] chat::EndFullScreenWithLocalCameraAvailableSection: no local camera section was begun"); }   /* r183 (04-5) */
typedef struct { uint64_t a, b; } chat_uid_t;   // nn::account::Uid, returned in two registers
HLE_FORCE("_ZN2nn4chat14GetChattingUidEv", "GameChat: the chatting user; nobody (a zero Uid)", chat_uid_t, h_chat_ChattingUid, void) { return (chat_uid_t){0, 0}; }
HLE_FORCE("_ZN2nn4chat28ShowLocalCameraConfigurationENS0_25CameraImageProcessingModeE", "GameChat camera configuration applet: not shown", Result, h_chat_ShowCamCfg2, int mode) { (void)mode; MISC_LOG("[RED] chat::ShowLocalCameraConfiguration: no camera settings shown, reporting success"); return RES_OK; }   /* r183 (04-5) */
HLE_FORCE("_ZN2nn4chat44GetCameraImageProcessingModeForVirtualCameraEv", "GameChat camera image processing mode: the default", int, h_chat_CamMode, void) { MISC_LOG("[RED] chat::GetCameraImageProcessingModeForVirtualCamera: no virtual camera on the host, answering the default anyway"); return 0; } /* r187 (04-5) */
HLE_FORCE("_ZN2nn4chat22GetRealtimeAudioLevelsEPNS0_10AudioLevelEiPKNS_7account23NetworkServiceAccountIdEi", "GameChat members' audio levels: no members, none written", int, h_chat_AudioLevels,
          void *levels, int n, const void *ids, int nids) { (void)levels; (void)n; (void)ids; (void)nids; return 0; }
HLE_FORCE("_ZN2nn4chat23InitializeVirtualCameraEPNS0_17VirtualCameraTypeE", "GameChat virtual camera: nothing to show it to", Result, h_chat_VcamInit, void *cam) { if (cam) MISC_LOG("[RED] chat::InitializeVirtualCamera: no virtual camera on the host"); return cam ? RES_OK : RES_FAIL; }   /* r186 (04-7) */   /* r124 (04-7): exito con objeto nulo */
HLE_FORCE("_ZN2nn4chat21FinalizeVirtualCameraEPNS0_17VirtualCameraTypeE", "GameChat virtual camera finalized", void, h_chat_VcamFini, void *cam) { (void)cam; MISC_LOG("[RED] chat::FinalizeVirtualCamera: no virtual camera was initialized on the host%s", cam ? "" : " (no camera)"); } /* r187 (04-5) */
HLE_FORCE("_ZN2nn4chat19EnableVirtualCameraEPNS0_17VirtualCameraTypeE", "GameChat virtual camera enabled: nothing to show it to", Result, h_chat_VcamOn, void *cam) { if (cam) MISC_LOG("[RED] chat::EnableVirtualCamera: no virtual camera on the host to enable"); return cam ? RES_OK : RES_FAIL; }   /* r186 (04-7) */   /* r124 (04-7) */
HLE_FORCE("_ZN2nn4chat20DisableVirtualCameraEPNS0_17VirtualCameraTypeE", "GameChat virtual camera disabled", Result, h_chat_VcamOff, void *cam) { return cam ? RES_OK : RES_FAIL; }   /* r124 (04-7) */
HLE_FORCE("_ZN2nn4chat43SetVirtualCameraContainPhotographedContentsEPNS0_17VirtualCameraTypeEb", "GameChat virtual camera flag: kept nowhere", void, h_chat_VcamPhoto, void *cam, unsigned on) { if ((on & 0xff) || !cam) MISC_LOG("[RED] chat::SetVirtualCameraContainPhotographedContents: no virtual camera on the host, flag not kept%s", cam ? "" : " (no camera)"); }   /* r185 (04-4) */
HLE_FORCE("_ZN2nn4chat34GetVirtualCameraNativeWindowHandleEPKNS0_17VirtualCameraTypeE", "GameChat virtual camera window: none", uint64_t, h_chat_VcamWindow, const void *cam) {
    (void)cam; static _Atomic int once; if (!atomic_exchange(&once, 1))   /* r170 (04-2): fetch_add int envolvia y repetia el log */ LOG("chat: GetVirtualCameraNativeWindowHandle: no window (0)"); return 0;
}

// Camera videos: no camera. Mario Kart World 1.8.0 sets up its local and remote camera storage at boot whatever the chat state (main+0xd32270, main+0xd31b20: 384 x 216, 3 pictures),
// makes a texture of each picture (nn::gs::NativeImageHandle → nvnNativeImage → nvnTextureInitializeFromNativeImage) and aborts if one fails; the SDK's own CalculateLocal-
// CameraVideoBufferSize aborts first (sdk+0x6bf2c8) because Initialize above never counted GameChat initialized. The host keeps each storage's pictures in the game's buffer as
// linear RGBA8 (black), which nvn_texture.c's native images make textures over (dm_chat_camera_image), and no picture ever comes: streaming starts nothing and the sync handle a
// RequestNext*CameraImage gives back never signals (DM_SYNC_NEVER), so the game keeps polling and shows no camera
#define CAM_SLOTS 16
#define CAM_TAG 0x43480000u   // 'CH' << 16: a camera handle (slot << 8 | picture); apart from upstream's decoder native image handles (below 0x10100; that decoder is not on this branch)
typedef struct { const void *type; uint8_t *mem; uint64_t size; uint32_t w, h, n, gen; int dead; } chat_cam;   /* r113: gen en los bits 12..15 del handle (slot < 16); r116 (04-7): dead, slot retirado al envolver la gen */
static chat_cam g_cam[CAM_SLOTS];
static pthread_mutex_t g_cam_mu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t cam_stride(uint32_t w) { return (w * 4 + 255) & ~255u; }
static uint64_t cam_picture(uint32_t w, uint32_t h) { return ((uint64_t)cam_stride(w) * h + 0xfff) & ~(uint64_t)0xfff; }
static uint64_t cam_size(int w, int h, int n) {
    if (w < 32 || w > 1920 || h < 32 || h > 1080 || n < 1 || n > 4) { MISC_LOG("[RED] GameChat camera video %dx%d x%d: outside the SDK's range (32..1920 x 32..1080, 1..4 pictures)", w, h, n); return 0; }   /* r159 (04-8): logs de camara por llamada guest */
    return (uint64_t)n * cam_picture((uint32_t)w, (uint32_t)h);
}
static uint32_t cam_init(const void *type, int w, int h, int n, void *mem, uint64_t size) {
    uint64_t need = cam_size(w, h, n);
    if (!type || !need || !mem || size < need) { MISC_LOG("[RED] GameChat camera video storage %dx%d x%d: buffer %p of %#llx bytes, %#llx needed", w, h, n, mem, (unsigned long long)size, (unsigned long long)need); return RES_FAIL; }   /* r159 (04-8) */
    /* r109: el memset iba antes de saber si habia slot: con la tabla
     * llena se borraba el buffer del guest y se devolvia RES_FAIL. */
    pthread_mutex_lock(&g_cam_mu);
    int k = -1;
    /* r218 (04-1): un slot vacio anterior al del mismo type
     * calificaba primero: re-inicializar el mismo storage creaba un
     * segundo slot para el type (el handle viejo seguia resolviendo
     * al buffer viejo y los duplicados agotaban CAM_SLOTS). Primero
     * el slot existente del type; solo si no hay, uno vacio. */
    for (int pass = 0; pass < 2 && k < 0; pass++)
    for (int i = 0; i < CAM_SLOTS; i++) {
        if (g_cam[i].dead || (pass ? g_cam[i].type : g_cam[i].type != type)) continue;
        /* r116 (04-7): la gen de 4 bits envolvia a los 15 inits y un
         * handle viejo volvia a nombrar el storage nuevo (ABA). Al
         * envolver se retira el slot en vez de repetir generacion. */
        if (g_cam[i].gen >= 0xf) { g_cam[i] = (chat_cam){0}; g_cam[i].gen = 0xf; g_cam[i].dead = 1; continue; }
        k = i; break;
    }
    if (k >= 0) {
        /* r116 (04-7): memset antes de publicar y bajo el lock; tras
         * soltarlo, un Finalize+re-init concurrente dejaba el memset
         * borrando el buffer viejo ya devuelto (o el nuevo a medias).
         * r120 (04-1): pero mem es guest: el memset en sitio tumbaba
         * el host si el buffer cruzaba el final de una pagina. Ceros
         * acotados por trozos; si no cabe entero, no hay storage. */
        static const uint8_t zeros[4096] = {0};
        for (uint64_t at = 0; at < need;) {
            uint64_t chunk = need - at > sizeof zeros ? sizeof zeros : need - at;
            if (plat_mem_write((uint64_t)(uintptr_t)mem + at, zeros, (size_t)chunk)) { k = -2; break; }
            at += chunk;
        }
        if (k == -2) { pthread_mutex_unlock(&g_cam_mu); MISC_LOG("[RED] GameChat camera video storage: buffer %p of %#llx bytes is not writable whole", mem, (unsigned long long)size); return RES_FAIL; }   /* r159 (04-8) */
        g_cam[k] = (chat_cam){type, mem, size, (uint32_t)w, (uint32_t)h, (uint32_t)n, g_cam[k].gen + 1, 0};   /* r113: cada init una generacion nueva */
    }
    pthread_mutex_unlock(&g_cam_mu);
    if (k < 0) { MISC_LOG("[RED] GameChat: more than %d camera video storages", CAM_SLOTS); return RES_FAIL; }   /* r159 (04-8) */
    return 0;
}
static void cam_fini(const void *type) {
    if (!type) return;
    pthread_mutex_lock(&g_cam_mu);
    for (int k = 0; k < CAM_SLOTS; k++) if (g_cam[k].type == type) { uint32_t gen = g_cam[k].gen; int dead = g_cam[k].dead; g_cam[k] = (chat_cam){0}; g_cam[k].gen = gen; g_cam[k].dead = dead; }   /* r113: la gen sobrevive al Finalize; r116 (04-7): y el retiro */
    pthread_mutex_unlock(&g_cam_mu);
}
static uint32_t cam_handle(const void *type, int i) {
    uint32_t r = 0;
    pthread_mutex_lock(&g_cam_mu);
    for (int k = 0; k < CAM_SLOTS; k++) if (g_cam[k].type == type && i >= 0 && (uint32_t)i < g_cam[k].n) r = CAM_TAG | g_cam[k].gen << 12 | (uint32_t)k << 8 | (uint32_t)i;   /* r113 */
    pthread_mutex_unlock(&g_cam_mu);
    if (!r) MISC_LOG("[RED] GameChat camera image handle %d of a storage the host does not hold (%p)", i, type);   /* r159 (04-8) */
    return r;
}
// A camera handle's picture for nvn_texture.c's native images: 1 and its memory, size and layout; 0 for a handle that is not a camera picture
int dm_chat_camera_image(uint32_t handle, uint8_t **mem, uint64_t *size, uint32_t *w, uint32_t *h, uint32_t *stride) {
    if (!mem || !size || !w || !h || !stride) return 0;
    if ((handle & 0xffff0000u) != CAM_TAG) return 0;
    uint32_t k = handle >> 8 & 0xf, gen = handle >> 12 & 0xf, i = handle & 0xff; int ok = 0;   /* r113 */
    pthread_mutex_lock(&g_cam_mu);
    if (k < CAM_SLOTS && g_cam[k].type && g_cam[k].gen == gen && i < g_cam[k].n) {   /* r113 */
        uint64_t pic = cam_picture(g_cam[k].w, g_cam[k].h);
        *mem = g_cam[k].mem + i * pic; *size = pic; *w = g_cam[k].w; *h = g_cam[k].h; *stride = cam_stride(g_cam[k].w); ok = 1;
    }
    pthread_mutex_unlock(&g_cam_mu);
    return ok;
}
/* r120 (04-1): el sync handle guest se escribia en sitio (16 bytes
 * a ciegas). Compuesto en host y entregado acotado. */
static int cam_never(void *sync) { uint32_t s[4] = {DM_SYNC_NEVER, 0, 0, 0}; return sync && !plat_mem_write((uint64_t)(uintptr_t)sync, s, sizeof s); }   /* r124 (04-7): exito sin entregar el sync handle */
HLE_FORCE("_ZN2nn4chat35CalculateLocalCameraVideoBufferSizeEiii", "GameChat camera pictures: the host's linear RGBA8 layout", uint64_t, h_chat_LocalSize, int w, int h, int n) { return cam_size(w, h, n); }
HLE_FORCE("_ZN2nn4chat36CalculateRemoteCameraVideoBufferSizeEiii", "GameChat camera pictures: the host's linear RGBA8 layout", uint64_t, h_chat_RemoteSize, int w, int h, int n) { return cam_size(w, h, n); }
HLE_FORCE("_ZN2nn4chat33InitializeLocalCameraVideoStorageEPNS0_20LocalCameraVideoTypeEiiiPvm", "GameChat camera storage: black pictures in the game's buffer (no camera)",
          uint32_t, h_chat_LocalInit, void *t, int w, int h, int n, void *mem, uint64_t size) { return cam_init(t, w, h, n, mem, size); }
HLE_FORCE("_ZN2nn4chat34InitializeRemoteCameraVideoStorageEPNS0_21RemoteCameraVideoTypeEiiiPvm", "GameChat camera storage: black pictures in the game's buffer (no camera)",
          uint32_t, h_chat_RemoteInit, void *t, int w, int h, int n, void *mem, uint64_t size) { return cam_init(t, w, h, n, mem, size); }
HLE_FORCE("_ZN2nn4chat31FinalizeLocalCameraVideoStorageEPNS0_20LocalCameraVideoTypeE", "GameChat camera storage released", void, h_chat_LocalFini, void *t) { cam_fini(t); }
HLE_FORCE("_ZN2nn4chat32FinalizeRemoteCameraVideoStorageEPNS0_21RemoteCameraVideoTypeE", "GameChat camera storage released", void, h_chat_RemoteFini, void *t) { cam_fini(t); }
HLE_FORCE("_ZN2nn4chat25GetLocalCameraImageHandleEPKNS0_20LocalCameraVideoTypeEi", "GameChat camera picture: a handle the host's nvnNativeImage knows", uint32_t, h_chat_LocalImg, const void *t, int i) { return cam_handle(t, i); }
HLE_FORCE("_ZN2nn4chat26GetRemoteCameraImageHandleEPKNS0_21RemoteCameraVideoTypeEi", "GameChat camera picture: a handle the host's nvnNativeImage knows", uint32_t, h_chat_RemoteImg, const void *t, int i) { return cam_handle(t, i); }
HLE_FORCE("_ZN2nn4chat25StartLocalCameraStreamingEv", "GameChat camera streaming: no camera, nothing streams", uint32_t, h_chat_LocalStart, void) { MISC_LOG("[RED] chat::StartLocalCameraStreaming: no camera on the host, nothing streams"); return 0; }   /* r186 (04-7): exito mudo sin camara */
HLE_FORCE("_ZN2nn4chat24StopLocalCameraStreamingEv", "GameChat camera streaming: no camera", uint32_t, h_chat_LocalStop, void) { return 0; }
HLE_FORCE("_ZN2nn4chat26StartRemoteCameraStreamingERKNS_7account23NetworkServiceAccountIdE", "GameChat camera streaming: nobody to stream from", uint32_t, h_chat_RemoteStart, const void *id) { (void)id; MISC_LOG("[RED] chat::StartRemoteCameraStreaming: nobody to stream from on the host"); return 0; }   /* r186 (04-7) */
HLE_FORCE("_ZN2nn4chat25StopRemoteCameraStreamingERKNS_7account23NetworkServiceAccountIdE", "GameChat camera streaming: nobody to stream from", uint32_t, h_chat_RemoteStop, const void *id) { (void)id; return 0; }
// (out sync handle, storage, picture, a handle to wait for first, passed by value in x3/x4[, the remote's account]): the picture never comes
HLE_FORCE("_ZN2nn4chat27RequestNextLocalCameraImageEPNS_2gs16NativeSyncHandleEPNS0_20LocalCameraVideoTypeEiS2_", "GameChat camera picture: never comes (no camera)",
          uint32_t, h_chat_LocalNext, void *sync, void *t, int i) { return t && cam_handle(t, i) && cam_never(sync) ? 0 : RES_FAIL; }   /* r124 (04-7); r179 (04-8): exito sin storage o con picture fuera de rango, como si la imagen fuera a venir */
HLE_FORCE("_ZN2nn4chat28RequestNextRemoteCameraImageEPNS_2gs16NativeSyncHandleEPNS0_21RemoteCameraVideoTypeEiS2_RKNS_7account23NetworkServiceAccountIdE", "GameChat camera picture: never comes (nobody streams)",
          uint32_t, h_chat_RemoteNext, void *sync, void *t, int i) { return t && cam_handle(t, i) && cam_never(sync) ? 0 : RES_FAIL; }   /* r124 (04-7); r179 (04-8) */
