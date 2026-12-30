// nn::account: the real device manages users via the acc:u0 service; the host keeps the users the front end gives it.
// Users: DM_USERS=<uid>:<name>,<uid>:<name>,... (uid: 32 hex digits, the Uid's two words; name: UTF-8, percent-encoded, at most 32 bytes) and DM_USER=<uid>, the user the game
// starts with (the console's preselected user). Without DM_USERS there is one user, the fixed k_uid named Player, as before. k_uid's save is the application's
// save directory (DM_SAVE), the one every earlier run kept; another user's is DM_SAVE_user_<uid> (dm_account_save_dir), so each user has a save of its own as on the console
// (Super Mario Bros. Wonder keeps a save file per user and adds one through the user selector, which with one user could offer nobody).
// The user selector (ShowUserSelector) asks the front end (front_user_select: the Android launcher's picker); without one it takes the preselected user, as before.
// Online accounts (network service account / Nintendo Account authorization / tokens) are out of scope and uniformly return RES_FAIL; the async context's completion event fires immediately.
#include "hle.h"
#include "front.h"
#include <fcntl.h>   /* r144 (04-10) */
#include <sys/stat.h>
#include <unistd.h>
#include <stdatomic.h>   /* r162 (04-8): ACC_LOG */
size_t strnlen(const char *, size_t);   /* r199 (04-8): declaracion propia, como r198 */
#define ACC_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r162 (04-8): aviso/log por llamada guest acotado a 8 por sitio */

typedef struct { uint64_t v[2]; } Uid;                 // nn::account::Uid, 16 bytes
typedef struct { uint64_t v[3]; } UserHandle;          // nn::account::UserHandle, 24 bytes
_Static_assert(sizeof(Uid) == 16, "Uid");
static const Uid k_uid = {{0x78626c0000000001ull, 0x53574e4154495645ull}};   // Non-zero means valid
// nxnative 84e63860 (issue #239)
// The handle's third word is the SDK's session object; the host has no sessions and writes this marker, which helps reading a dump but which nothing checks:
// games also pass handles they built themselves (see GetUserId)

#define HANDLE_MAGIC 0x55534552484e444cull                                    // "USERHNDL"
#define USERS_MAX 8                                                           // the console's limit
#define RES_ACC_CANCELLED ((Result)(124 | (1 << 9)))                          // account module 124, description 1: the user selector was cancelled (2124-0001)

typedef struct { Uid uid; char name[33]; } user_t;
static user_t g_users[USERS_MAX]; static int g_nusers, g_def;
static pthread_once_t g_users_once = PTHREAD_ONCE_INIT;

static int uid_eq(const Uid *a, const Uid *b) { return a->v[0] == b->v[0] && a->v[1] == b->v[1]; }
static int hexv(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; }
static int uid_parse(const char *s, Uid *out) {   // 32 hex digits → the Uid (v[0] first); 1 when valid and not zero
    /* r92: DM_USER corto se leía pasado su NUL (32 chars a ciegas) */
    if (!s || !out || strlen(s) < 32) return 0;
    /* r112: DM_USER con basura tras los 32 hex se aceptaba (DM_USERS
     * lleva ":nombre" detras y es la otra llamada). Exacto aqui no:
     * lo exige el llamante de DM_USER con uid_parse_exact. */
    uint64_t w[2] = {0, 0};
    for (int i = 0; i < 32; i++) { int h = hexv(s[i]); if (h < 0) return 0; w[i / 16] = w[i / 16] << 4 | (uint64_t)h; }
    out->v[0] = w[0]; out->v[1] = w[1];
    return (w[0] | w[1]) != 0;
}
static int uid_parse_exact(const char *s, Uid *out) { return s && strlen(s) == 32 && uid_parse(s, out); }   /* r112 */
static int name_utf8_ok(const char *s, size_t n) {   /* r112 */
    for (size_t i = 0; i < n;) {
        unsigned char c = (unsigned char)s[i];
        size_t k = c < 0x80 ? 1 : c >= 0xc2 && c < 0xe0 ? 2 : c >= 0xe0 && c < 0xf0 ? 3 : c >= 0xf0 && c < 0xf5 ? 4 : 0;
        if (!k || i + k > n) return 0;
        uint32_t v = k == 1 ? c : c & (0x7f >> k);
        for (size_t j = 1; j < k; j++) { unsigned char cc = (unsigned char)s[i + j]; if ((cc & 0xc0) != 0x80) return 0; v = v << 6 | (cc & 63); }
        if ((k == 2 && v < 0x80) || (k == 3 && v < 0x800) || (k == 4 && (v < 0x10000 || v > 0x10ffff)) || (v >= 0xd800 && v < 0xe000)) return 0;
        i += k;
    }
    return 1;
}
static void uid_hex(const Uid *u, char out[33]) { snprintf(out, 33, "%016llx%016llx", (unsigned long long)u->v[0], (unsigned long long)u->v[1]); }
static void users_load(void) {
    const char *e = getenv("DM_USERS");
    /* r199 (04-8): sin cota, un DM_USERS enorme se escaneaba entero
     * entrada a entrada (strchr/strlen y el percent-decode de un
     * nombre de MiB que se truncaba a 32) y cada entrada invalida
     * logueaba una linea: millones de lineas al arrancar. 8 usuarios
     * de nombre de 32 bytes percent-encoded caben en 8192 con
     * margen de recorte; pasado eso, ninguno de la lista y en rojo,
     * como una entrada mal formada. DM_USER idem: 32 hex o nada. */
    if (e && strnlen(e, 8192 + 257) > 8192 + 256) { LOG("[RED] account: DM_USERS is too long: the default user starts"); e = NULL; }
    /* r129 (04-7): mas de USERS_MAX entradas se ignoraban en silencio
     * (el bucle paraba) y un nombre truncado a 32 bytes tampoco se
     * decia: el front-end creia dados de alta usuarios que no estan. */
    for (const char *p = e; p && *p; ) {
        if (g_nusers >= USERS_MAX) { LOG("[RED] account: DM_USERS has more than %d users: the rest are left out", USERS_MAX); break; }
        const char *end = strchr(p, ','); size_t len = end ? (size_t)(end - p) : strlen(p);
        const char *next = end ? end + 1 : p + len;
        /* r141 (04-1): recorte de env.txt por entrada; "uid:Nombre,
         * uid2:Nombre2" rechazaba la segunda y el CRLF final quedaba
         * pegado al ultimo nombre. Un espacio que sea del nombre va
         * percent-encoded (%20), como la coma y los dos puntos. */
        while (len && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) { p++; len--; }   /* r152 (04-6) */
        while (len && (p[len - 1] == ' ' || p[len - 1] == '\t' || p[len - 1] == '\r' || p[len - 1] == '\n')) len--;
        if (!len) { p = next; continue; }
        user_t u; memset(&u, 0, sizeof u);
        if (len >= 33 && p[32] == ':' && uid_parse(p, &u.uid)) {   /* r178 (04-2): len==33 (nombre vacio) se rechazaba y el "Player N" de abajo nunca llegaba */
            size_t o = 0; int bad_name = 0, truncated = 0;
            for (size_t i = 33; i < len; i++) {   // the name, percent-decoded (so a comma or a colon in it cannot end the entry)
                char ch;
                if (p[i] == '%') {
                    /* r178 (04-2): un % mal formado (%zz, %2 al
                     * final) quedaba literal en el nickname en vez
                     * de dejar fuera la entrada como el resto de
                     * nombres mal formados. */
                    if (i + 2 >= len || hexv(p[i + 1]) < 0 || hexv(p[i + 2]) < 0) { bad_name = 1; ch = '%'; }
                    else { ch = (char)(hexv(p[i + 1]) << 4 | hexv(p[i + 2])); i += 2; }
                } else ch = p[i];
                if ((unsigned char)ch < 0x20 || (unsigned char)ch == 0x7f) bad_name = 1;   /* r112: %00 embebia un NUL; r141 (04-1): %01/%1b salian como nickname con controles */
                if (o < 32) u.name[o++] = ch; else truncated = 1;
            }
            /* r112: truncar a 32 bytes partia un UTF-8 y el nickname
             * salia invalido; se cae la secuencia parcial. Un nombre
             * no truncado que no es UTF-8 se deja fuera como el resto
             * de entradas mal formadas. */
            if (truncated) { LOG("[RED] account: a DM_USERS name is longer than 32 bytes: truncated"); while (o && !name_utf8_ok(u.name, o)) o--; }   /* r129 (04-7) */
            else if (!name_utf8_ok(u.name, o)) bad_name = 1;
            u.name[o] = 0;
            if (bad_name) { LOG("[RED] account: a DM_USERS entry has a name that is not UTF-8: left out"); p = next; continue; }
            int dup = 0; for (int k = 0; k < g_nusers; k++) dup |= uid_eq(&g_users[k].uid, &u.uid);
            if (!dup) g_users[g_nusers++] = u; else LOG("[RED] account: DM_USERS names a user twice: the second is left out");   /* r19: sin uid/nombre en el log */
        } else LOG("[RED] account: a DM_USERS entry of %zu bytes is not <32 hex digits>:<name>: left out", len);   /* r19 */
        p = next;
    }
    if (!g_nusers) {   // one local user, as before
        g_users[0].uid = k_uid; strncpy(g_users[0].name, "Player", 32); g_nusers = 1;
    }
    for (int k = 0; k < g_nusers; k++) if (!g_users[k].name[0]) snprintf(g_users[k].name, sizeof g_users[k].name, "Player %d", k + 1);
    const char *d = getenv("DM_USER"); Uid du;
    /* r141 (04-1): recorte de env.txt; " <uid> " era invalido y
     * arrancaba el primer usuario. */
    char dbuf[33] = {0};
    if (d && strnlen(d, 257) > 256) { LOG("[RED] account: DM_USER is not 32 hex digits: the first user starts"); d = ""; }   /* r199 (04-8) */
    if (d) { while (*d == ' ' || *d == '\t' || *d == '\r' || *d == '\n') d++;   /* r152 (04-6) */
        size_t dn = strlen(d);
        while (dn && (d[dn - 1] == ' ' || d[dn - 1] == '\t' || d[dn - 1] == '\r' || d[dn - 1] == '\n')) dn--;
        if (dn == 32) { memcpy(dbuf, d, 32); d = dbuf; } else if (!dn) d = ""; }
    if (d && *d && !uid_parse_exact(d, &du)) LOG("[RED] account: DM_USER is not 32 hex digits: the first user starts");   /* r129 (04-7): invalido en silencio */
    if (d && *d && uid_parse_exact(d, &du)) {   /* r112 */
        for (int k = 0; k < g_nusers; k++) if (uid_eq(&g_users[k].uid, &du)) g_def = k;
        if (!uid_eq(&g_users[g_def].uid, &du)) LOG("[RED] account: DM_USER is none of the %d users: the first starts", g_nusers);   /* r19: sin el uid */
    }
    if (g_nusers > 1 || e) {
        LOG("account: %d user(s), the game starts with user %d", g_nusers, g_def + 1);   /* r19: sin nombre ni uid del jugador en el log */
    }
}
static void users(void) { pthread_once(&g_users_once, users_load); }
static int user_index(const Uid *u) { users(); if (!u) return -1; for (int k = 0; k < g_nusers; k++) if (uid_eq(&g_users[k].uid, u)) return k; return -1; }

// A user's save directory under the application's save directory base (DM_SAVE, no trailing slash): base itself for k_uid (the save every earlier run kept) and for no user
// (the device save's caller), base_user_<uid> for every other user. 1 when it is base. hle_fs.c MountSaveData / EnsureSaveData / IsSaveDataExisting
int dm_account_save_dir(const void *uid, const char *base, char *out, size_t cap) {
    if (!out || !cap) return 0;   /* r92: snprintf a NULL / %s de base NULL */
    if (!base) base = "";
    /* r131 (04-3): uid viene guest de fs (MountSaveData/Ensure/
     * IsExisting) y se leia en sitio (uid_eq/uid_hex): foto acotada;
     * ilegible = -1 como ruta que no cabe, nunca el save de otro.
     * El llamante host (dm_account_start_save_dir) se lee igual. */
    Uid uh; const Uid *u = NULL;
    if (uid) { if (plat_mem_read((uint64_t)(uintptr_t)uid, &uh, sizeof uh)) { out[0] = 0; return -1; } u = &uh; }
    /* r125 (04-7): snprintf truncaba en silencio y el save iba a un
     * directorio distinto (de otro usuario o inventado). Si no cabe
     * entero, out queda vacio y el llamante no debe usarlo: se
     * devuelve 1 (como base) solo con la ruta completa; truncada,
     * -1. */
    if (!u || uid_eq(u, &k_uid) || !(u->v[0] | u->v[1])) {
        if (snprintf(out, cap, "%s", base) >= (int)cap) { out[0] = 0; return -1; }
        return 1;
    }
    char h[33]; uid_hex(u, h);
    if (snprintf(out, cap, "%s_user_%s", base, h) >= (int)cap) { out[0] = 0; return -1; }
    return 0;
}
// the save directory of the user the game starts with (DM_USER, else the first), as dm_account_save_dir names it: what the companion runtime reads as the
// game's save (engine/peanuts/peanuts.c rt_start), which read the first user's whoever played
int dm_account_start_save_dir(const char *base, char *out, size_t cap) { users(); return dm_account_save_dir(&g_users[g_def].uid, base, out, cap); }
// the Uid of the user the game starts with (DM_USER, else the first), 16 bytes into out; 1. hle_friends.c's play history key overload with no Uid
int dm_account_start_uid(void *out) { if (!out) return 0; users(); memcpy(out, &g_users[g_def].uid, sizeof(Uid)); return 1; }   /* r92 */
// How many users the console has (DM_USERS, else the one fixed user): hle_fs.c frees a save's mount name on Unmount only when there is more than one
int dm_account_users(void) { users(); return g_nusers; }

// The front end's user picker (front.h): without one (the Mac, iOS, the unit tests) -2, and the host takes the preselected user
__attribute__((weak)) int front_user_select(const char *const *names, const int *offered, int n, int def) { (void)names; (void)offered; (void)n; (void)def; return -2; }

HLE_FORCE("_ZN2nn7account10InitializeEv", "connects to the acc:u0 account service; the host keeps the front end's users (DM_USERS)", void, h_acc_Init, void) { users(); }

/* r117 (04-1): outs e ins guest en sitio en todo el servicio (listas,
 * handles, nickname, settings del selector, imagen): un puntero al
 * borde de pagina o de solo lectura tumbaba el host en la via que
 * debia responder. Copia acotada como friends (r93); con exito, si el
 * resultado no se puede escribir es RES_FAIL (r116 04-8). */
static int acc_put(void *dst, const void *src, size_t len) { return dst && !plat_mem_write((uint64_t)(uintptr_t)dst, src, len); }
static int acc_get(void *dst, const void *src, size_t len) { return src && !plat_mem_read((uint64_t)(uintptr_t)src, dst, len); }
static int acc_i32(int *dst, int v) { return acc_put(dst, &v, sizeof v); }
static int acc_u64(uint64_t *dst, uint64_t v) { return acc_put(dst, &v, sizeof v); }
static int acc_handle(UserHandle *h, const Uid *uid) { UserHandle v = {{uid->v[0], uid->v[1], HANDLE_MAGIC}}; return acc_put(h, &v, sizeof v); }

static int list_users(Uid *out, int max) { users(); int k = 0;
    /* r178 (04-1): out+k envolvia cerca del fin del espacio guest
     * y el uid siguiente aterrizaba en memoria baja ajena. */
    for (; out && k < max && k < g_nusers; k++) { if ((uint64_t)(uintptr_t)out > UINT64_MAX - (uint64_t)k * sizeof(Uid) - sizeof(Uid)) break; if (!acc_put(out + k, &g_users[k].uid, sizeof(Uid))) break; }
    return k; }
HLE_FORCE("_ZN2nn7account13ListOpenUsersEPiPNS0_3UidEi", "list of open users; the preselected user", Result, h_acc_ListOpen, int *n, Uid *out, int max) {
    users(); if (!n || max < 0) return RES_FAIL;   /* r92; r180 (04-9): max negativo tenia exito con cuenta 0, como un rango valido vacio */
    int k = max > 0 && out && acc_put(out, &g_users[g_def].uid, sizeof(Uid)) ? 1 : 0;
    return acc_i32(n, k) ? RES_OK : RES_FAIL;   /* r117 (04-1) */
}
HLE_FORCE("_ZN2nn7account12ListAllUsersEPiPNS0_3UidEi", "list of all users (DM_USERS; Super Mario 3D World + Bowser's Fury)", Result, h_acc_ListAll, int *n, Uid *out, int max) {
    if (!n || max < 0) return RES_FAIL; return acc_i32(n, list_users(out, max)) ? RES_OK : RES_FAIL;   /* r92; r117 (04-1); r180 (04-9) */
}
// UserSelectionSettings: the users not to offer (8 Uids at 0: a game lists the users that already have a save, for instance) and isSkipEnabled at 0x80 (with one user to
// offer, the console takes it without showing the selector)
HLE_FORCE_BIG("_ZN2nn7account16ShowUserSelectorEPNS0_3UidERKNS0_21UserSelectionSettingsE", "user selection applet; the front end's picker (DM_USERS), else the preselected user", Result, h_acc_ShowSel, Uid *out, const void *settings) { DM_APPLET("user selector");   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
    users();
    if (!out) return RES_FAIL;   /* r92; r117 (04-1): antes del picker, no despues de elegir */
    uint8_t sbuf[0x81] = {0};
    if (settings && !acc_get(sbuf, settings, sizeof sbuf)) return RES_FAIL;   /* r117 (04-1): settings guest en sitio */
    const Uid *inv = (const Uid *)sbuf; const uint8_t *s = sbuf;
    int offered[USERS_MAX], nof = 0, last = -1;
    for (int k = 0; k < g_nusers; k++) {
        offered[k] = 1;
        for (int j = 0; settings && j < 8; j++) if ((inv[j].v[0] | inv[j].v[1]) && uid_eq(&inv[j], &g_users[k].uid)) offered[k] = 0;
        if (offered[k]) { nof++; last = k; }
    }
    if (!nof) { ACC_LOG("account: user selector: every user is on the game's list of users not to offer: cancelled"); return RES_ACC_CANCELLED; }
    int pick;
    if (g_nusers == 1 || (nof == 1 && settings && s[0x80])) pick = last;   // one user (as before), or one to offer with skipping allowed
    else {
        const char *names[USERS_MAX]; for (int k = 0; k < g_nusers; k++) names[k] = g_users[k].name;
        pick = front_user_select(names, offered, g_nusers, g_def);
        if (pick == -2) pick = offered[g_def] ? g_def : last;   // no picker: the preselected user, else one the game offers
        if (pick < 0 || pick >= g_nusers || !offered[pick]) { ACC_LOG("account: user selector cancelled");   /* r162 (04-8): logs del selector por llamada guest sin acotar */ return RES_ACC_CANCELLED; }
    }
    ACC_LOG("account: user selector: user %d (%d of %d offered)", pick + 1, nof, g_nusers);   /* r19: sin el nombre; r162 (04-8) */
    return acc_put(out, &g_users[pick].uid, sizeof(Uid)) ? RES_OK : RES_FAIL;   /* r117 (04-1) */
}
// Take the users the system opened on the application's behalf (Mario 1.2.1 asks this first and falls back to TryOpenPreselectedUser on 0; the game only reads the count, not the return value):
// the host has no such users and returns 0, so the game opens the preselected user itself, as in v0
HLE_FORCE("_ZN2nn7account12PopOpenUsersEPiPNS0_10UserHandleEi", "users opened by the system: none (the game falls back to the preselected user)", void, h_acc_PopOpen, int *n, UserHandle *out, int max) { (void)out;
    /* r184 (04-8): sin n, con n no escribible o con max negativo la
     * cuenta quedaba rancia muda, a diferencia de ListUsers vecino
     * que valida n/max y devuelve error. */
    if (!n || max < 0 || !acc_i32(n, 0)) ACC_LOG("[RED] account::PopOpenUsers: the count out is not writable or max is negative, the guest keeps its previous count"); }   /* r92; r117 (04-1) */
// Hand the open users to the next program of a multi-program application (Octopath Traveler 0 imports it with oe::ExecuteProgram): the host runs one program, so there is nothing to hand over
HLE_FORCE("_ZN2nn7account13PushOpenUsersEv", "hand the open users to the next program: the host runs only this one", void, h_acc_PushOpen, void) { ACC_LOG("[RED] account::PushOpenUsers: the host runs one program, open users are not handed over"); }   /* r184 (04-8): mudo total */
HLE_FORCE("_ZN2nn7account22TryOpenPreselectedUserEPNS0_10UserHandleE", "user preselected at launch: DM_USER (returns bool)", unsigned, h_acc_TryOpenPre, UserHandle *h) {
    if (!h) return 0;   /* r92 */
    users(); return acc_handle(h, &g_users[g_def].uid);   /* r117 (04-1) */
}
// The aborting form (Super Mario Odyssey, SDK 7): without the hook the SDK's IPC call fails and aborts with no message. In SDK 6 the same symbol returns a Result, and Fire Emblem: Three Houses
// skips its save mount when it is non-zero (main+0x53b7e0); returning void left the handle pointer in w0, so the game never mounted "save" and its loading screen waited forever for save:/system.
// It returns 0 now, which SDK 7+ callers ignore
HLE_FORCE("_ZN2nn7account19OpenPreselectedUserEPNS0_10UserHandleE", "user preselected at launch: DM_USER (returns a Result in SDK 6, later versions abort on failure)", Result, h_acc_OpenPre, UserHandle *h) {
    if (!h) return RES_FAIL;   /* r92 */
    users(); return acc_handle(h, &g_users[g_def].uid) ? RES_OK : RES_FAIL;   /* r117 (04-1) */
}
HLE_FORCE("_ZN2nn7account17GetLastOpenedUserEPNS0_3UidE", "last opened user: the preselected user (Super Mario Odyssey)", Result, h_acc_LastOpened, Uid *out) { if (!out) return RES_FAIL; users(); return acc_put(out, &g_users[g_def].uid, sizeof(Uid)) ? RES_OK : RES_FAIL; }   /* r92; r117 (04-1) */
HLE_FORCE("_ZN2nn7account8OpenUserEPNS0_10UserHandleERKNS0_3UidE", "open user; the handle holds the Uid itself", Result, h_acc_OpenUser, UserHandle *h, const Uid *uid) {
    Uid u; if (!h || !acc_get(&u, uid, sizeof u) || user_index(&u) < 0) return RES_FAIL;   // r103: Uid fantasma abría handle válido; r117 (04-1)
    return acc_handle(h, &u) ? RES_OK : RES_FAIL;
}
HLE_FORCE("_ZN2nn7account9GetUserIdEPNS0_3UidERKNS0_10UserHandleE", "gets the Uid from the handle", Result, h_acc_GetUserId, Uid *out, const UserHandle *h) {
    // nxnative 84e63860 (issue #239), the host's marker check removed
    // The SDK's accessor copies the Uid, the handle's first 16 bytes, and returns 0; it never reads the third word (FC 27: nn::account::GetUserId sdk+0x1c0040 calls
    // detail::GetUserId sdk+0x1bede0, ldp x8, x1, [x0]). EA SPORTS FC 27 passes a handle it built and never filled for a second controller's player (third word 0x2)

    Uid u; if (!out || !acc_get(&u, h, sizeof u)) return RES_FAIL;   /* r92; r117 (04-1) */
    return acc_put(out, &u, sizeof u) ? RES_OK : RES_FAIL;
}
// nn::account::Nickname = struct { char name[33]; }, UTF-8
HLE_FORCE("_ZN2nn7account11GetNicknameEPNS0_8NicknameERKNS0_3UidE", "user nickname: the user's name in DM_USERS (Player for the one default user)", Result, h_acc_GetNick, char *nick, const Uid *uid) {
    Uid u; if (!nick || !acc_get(&u, uid, sizeof u)) return RES_FAIL;   /* r92; r117 (04-1) */
    int k = user_index(&u);
    if (k < 0) return RES_FAIL;   // r103: apodo de otro jugador para un Uid desconocido
    char name[33] = {0}; strncpy(name, g_users[k].name, 32);
    return acc_put(nick, name, sizeof name) ? RES_OK : RES_FAIL;
}

// ---------- Online accounts: cut ----------
HLE_FORCE("_ZN2nn7account36EnsureNetworkServiceAccountAvailableERKNS0_10UserHandleE", "network service account, out of scope; cut: always unavailable", Result, h_acc_EnsureNsa, const UserHandle *h) { (void)h; ACC_LOG("[RED] account::EnsureNetworkServiceAccountAvailable: no network service account on the host"); return RES_FAIL; }   /* r186 (04-5): familia NSA muda */
HLE_FORCE("_ZN2nn7account26GetNetworkServiceAccountIdEPNS0_23NetworkServiceAccountIdERKNS0_10UserHandleE", "network service account, out of scope; cut", Result, h_acc_GetNsaId, void *id, const UserHandle *h) { (void)id; (void)h; ACC_LOG("[RED] account::GetNetworkServiceAccountId: no network service account, the id out is left untouched"); return RES_FAIL; }   /* r186 (04-5) */
HLE_FORCE("_ZN2nn7account37LoadNetworkServiceAccountIdTokenCacheEPmPcmRKNS0_10UserHandleE", "network service account token, out of scope; cut", Result, h_acc_LoadTok, uint64_t *n, char *buf, uint64_t sz, const UserHandle *h) {
    (void)buf; (void)sz; (void)h; if (n) (void)acc_u64(n, 0); return RES_FAIL;   /* r117 (04-1) */
}
HLE_FORCE("_ZN2nn7account40ShowLicenseRequirementsForNetworkServiceERKNS0_10UserHandleE", "online membership notice applet, out of scope; cut", Result, h_acc_ShowLic, const UserHandle *h) { (void)h; ACC_LOG("[RED] account::ShowLicenseRequirementsForNetworkService: no membership notice is shown on the host"); return RES_FAIL; }   /* r186 (04-5) */
// The Nintendo Account's cached profile (birthday, country): no Nintendo Account is linked on the host, so loading fails and the game skips its getters (Big Brain Academy: Brain vs. Brain, main+0xab8bc)
HLE_FORCE("_ZN2nn7account29LoadCachedNintendoAccountInfoEPNS0_25CachedNintendoAccountInfoERKNS0_10UserHandleEPvm", "cached Nintendo Account info: none linked, fails", Result, h_acc_LoadNaInfo,
          void *info, const UserHandle *h, void *buf, uint64_t sz) { (void)info; (void)h; (void)buf; (void)sz; ACC_LOG("[RED] account::LoadCachedNintendoAccountInfo: no Nintendo Account linked on the host, the out is left untouched"); return RES_FAIL; } /* r187 (04-1) */

// AsyncContext / NintendoAccountAuthorizationRequestContext: object contents are read and written only by the interfaces below; construction writes no memory, the completion event fires immediately, and the result is always failure
HLE_FORCE("_ZN2nn7account12AsyncContextC1Ev", "async context constructor; the host creates no IPC object", void, h_acc_AcCtor, void *self) { (void)self; ACC_LOG("[RED] account::AsyncContext constructor: no IPC object is created on the host%s", self ? "" : " (no object)"); } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account44EnsureNetworkServiceAccountIdTokenCacheAsyncEPNS0_12AsyncContextERKNS0_10UserHandleE", "network service account token, out of scope; cut", Result, h_acc_EnsureTokAsync, void *ctx, const UserHandle *h) { (void)ctx; (void)h; ACC_LOG("[RED] account::EnsureNetworkServiceAccountIdTokenCacheAsync: no token cache on the host"); return RES_FAIL; }   /* r186 (04-5) */
HLE_FORCE("_ZN2nn7account12AsyncContext14GetSystemEventEPNS_2os11SystemEventE", "async completion event; fires immediately", Result, h_acc_AcGetEv, void *self, void *ev) { if (!self || !ev) { ACC_LOG("[RED] account async GetSystemEvent refused (%s): no event handed out", self ? "no event out" : "no object"); return RES_FAIL; } /* r187 (04-1) */ hle_signal_system_event(ev); return RES_OK; }   /* r129 (04-6): gemelo de friends r126: exito sin evento que senalar */
HLE_FORCE("_ZN2nn7account12AsyncContext9GetResultEv", "async result; networking is cut, always fails", Result, h_acc_AcGetRes, void *self) { (void)self; ACC_LOG("[RED] account::AsyncContext::GetResult: networking is cut, the result always fails%s", self ? "" : " (no object)"); return RES_FAIL; } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContextC1Ev", "Nintendo Account authorization, out of scope; the constructor writes no memory", void, h_acc_NaCtor, void *self) { (void)self; ACC_LOG("[RED] account::NintendoAccountAuthorizationRequestContext constructor: no authorization object on the host%s", self ? "" : " (no object)"); } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContextD1Ev", "Nintendo Account authorization, out of scope", void, h_acc_NaDtor, void *self) { (void)self; ACC_LOG("[RED] account::NintendoAccountAuthorizationRequestContext destructor: nothing to close on the host%s", self ? "" : " (no object)"); } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account41CreateNintendoAccountAuthorizationRequestEPNS0_42NintendoAccountAuthorizationRequestContextERKNS0_10UserHandleERKNS0_45NintendoAccountAuthorizationRequestParametersEPvm",
          "Nintendo Account authorization, out of scope; cut", Result, h_acc_NaCreate, void *ctx, const UserHandle *h, const void *prm, void *buf, uint64_t sz) {
    (void)ctx; (void)h; (void)prm; (void)buf; (void)sz; ACC_LOG("[RED] account::CreateNintendoAccountAuthorizationRequest: no Nintendo Account authorization on the host"); return RES_FAIL;   /* r186 (04-5) */
}
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContext14GetSystemEventEPNS_2os11SystemEventE", "authorization completion event; fires immediately", Result, h_acc_NaGetEv, void *self, void *ev) { if (!self || !ev) { ACC_LOG("[RED] account async GetSystemEvent refused (%s): no event handed out", self ? "no event out" : "no object"); return RES_FAIL; } /* r187 (04-1) */ hle_signal_system_event(ev); return RES_OK; }   /* r129 (04-6) */
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContext34GetResultWithInteractionIfRequiredEv", "authorization result; always fails", Result, h_acc_NaGetRes, void *self) { (void)self; ACC_LOG("[RED] account::NintendoAccountAuthorizationRequestContext::GetResultWithInteractionIfRequired: no authorization on the host, always fails%s", self ? "" : " (no object)"); return RES_FAIL; } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContext10GetIdTokenEPmPcm", "authorization token; always fails", Result, h_acc_NaGetTok, void *self, uint64_t *n, char *buf, uint64_t sz) {
    (void)self; (void)buf; (void)sz; if (n) (void)acc_u64(n, 0); return RES_FAIL;   /* r117 (04-1) */
}
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContext20GetAuthorizationCodeEPmPcm", "authorization code; always fails", Result, h_acc_NaGetCode, void *self, uint64_t *n, char *buf, uint64_t sz) {
    (void)self; (void)buf; (void)sz; if (n) (void)acc_u64(n, 0); return RES_FAIL;   /* r117 (04-1) */
}
HLE_FORCE("_ZN2nn7account42NintendoAccountAuthorizationRequestContext8GetStateEPmPcm", "authorization state string; always fails", Result, h_acc_NaGetState, void *self, uint64_t *n, char *buf, uint64_t sz) {
    (void)self; (void)buf; (void)sz; if (n) (void)acc_u64(n, 0); return RES_FAIL;   /* r117 (04-1) */
}

// ---------- Account interfaces used by newer SDKs: user enumeration / existence / profile image, the remaining AsyncContext members ----------
HLE_FORCE("_ZN2nn7account12GetUserCountEPi", "user count (DM_USERS)", Result, h_acc_UserCount, int *n) { if (!n) return RES_FAIL; users(); return acc_i32(n, g_nusers) ? RES_OK : RES_FAIL; }   /* r92; r117 (04-1) */
HLE_FORCE("_ZN2nn7account18ListQualifiedUsersEPiPNS0_3UidEi", "list of qualified users: every user (DM_USERS)", Result, h_acc_ListQual, int *n, Uid *out, int max) {
    if (!n || max < 0) return RES_FAIL; return acc_i32(n, list_users(out, max)) ? RES_OK : RES_FAIL;   /* r92; r117 (04-1); r180 (04-9) */
}
HLE_FORCE("_ZN2nn7account16GetUserExistenceEPbRKNS0_3UidE", "whether a user exists: one of DM_USERS", Result, h_acc_Exists, uint8_t *out, const Uid *uid) {
    Uid u; if (!out || !acc_get(&u, uid, sizeof u)) return RES_FAIL; uint8_t v = user_index(&u) >= 0; return acc_put(out, &v, 1) ? RES_OK : RES_FAIL;   /* r92; r117 (04-1) */
}
HLE_FORCE_BIG("_ZN2nn7account15ShowUserCreatorEv", "user creation applet; users are added in the launcher's settings", Result, h_acc_ShowCreator, void) { DM_APPLET("user creator");
    /* r182 (04-8): RES_OK sin mostrar nada y sin una linea: el guest
     * podia esperar un usuario nuevo que nunca existira. Rojo acotado
     * manteniendo el resultado que el guest tolera. */
    ACC_LOG("[RED] account::ShowUserCreator: the creator was not shown (users are added in the launcher's settings); no new user");
    return RES_OK; }   // big stack (DM_APPLET logs; a game thread's small stack overflowed in AppendMii)
// the users' profile pictures (Settings › Users, dev.peanuts.users.UserImages): DM_USER_IMAGES=<folder> with <uid>.jpg, the 256 x 256 JPEG the console
// keeps for each user. LoadProfileImage gives a game its bytes (the console's size limit is 128 KiB); a user without one, or with one a game may not decode, gets the
// default picture below
#define USER_IMAGE_MAX (128u << 10)
// The picture of a user without one (no DM_USER_IMAGES, no <uid>.jpg, or one refused: user_image_why): on the console every user has a picture, so a game may load it without
// checking the result and decode it: Burnout Paradise Remastered (SDK 9.3.0, main+0x410b04) calls LoadProfileImage, ignores its Result and runs nn::image::JpegDecoder
// on the buffer, whose Decode then fails its precondition with nothing loaded and aborts after the intro movie (#2046). A 256 x 256 baseline JPEG (SOF0, 4:2:0) of one
// grey, 667 bytes, made with Pillow: Image.new("RGB", (256, 256), (0x9a, 0x9a, 0x9a)).save(f, "JPEG", quality=75, optimize=True)
static const uint8_t k_default_image[] = {
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
    0x00, 0x01, 0x00, 0x00, 0xff, 0xdb, 0x00, 0x43, 0x00, 0x08, 0x06, 0x06, 0x07, 0x06, 0x05, 0x08,
    0x07, 0x07, 0x07, 0x09, 0x09, 0x08, 0x0a, 0x0c, 0x14, 0x0d, 0x0c, 0x0b, 0x0b, 0x0c, 0x19, 0x12,
    0x13, 0x0f, 0x14, 0x1d, 0x1a, 0x1f, 0x1e, 0x1d, 0x1a, 0x1c, 0x1c, 0x20, 0x24, 0x2e, 0x27, 0x20,
    0x22, 0x2c, 0x23, 0x1c, 0x1c, 0x28, 0x37, 0x29, 0x2c, 0x30, 0x31, 0x34, 0x34, 0x34, 0x1f, 0x27,
    0x39, 0x3d, 0x38, 0x32, 0x3c, 0x2e, 0x33, 0x34, 0x32, 0xff, 0xdb, 0x00, 0x43, 0x01, 0x09, 0x09,
    0x09, 0x0c, 0x0b, 0x0c, 0x18, 0x0d, 0x0d, 0x18, 0x32, 0x21, 0x1c, 0x21, 0x32, 0x32, 0x32, 0x32,
    0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32,
    0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32,
    0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0x32, 0xff, 0xc0,
    0x00, 0x11, 0x08, 0x01, 0x00, 0x01, 0x00, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11,
    0x01, 0xff, 0xc4, 0x00, 0x15, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0xff, 0xc4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xc4,
    0x00, 0x14, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0xff, 0xc4, 0x00, 0x14, 0x11, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xda, 0x00, 0x0c, 0x03, 0x01,
    0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00, 0xb4, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0xff, 0xd9,
};
// A picture a game can decode, as the console keeps one: a baseline JPEG (SOF0), 8-bit, 256 x 256, one or three components. A game decodes it with nn::image::JpegDecoder,
// which refuses other kinds (a progressive or arithmetic-coded JPEG, another size) as unsupported, and a game that does not check the result then aborts as with no picture
// at all (#2046), so a file the decoder may refuse is not given: the user gets the default picture. NULL = fine, else what the file is
static const char *user_image_why(const uint8_t *b, size_t n) {
    int sof_ok = 0, comps = 0, have_dqt = 0, have_dht = 0;   /* r111, r112 */
    /* r129 (04-8): el SOS podia nombrar componentes que el SOF no
     * declara y tablas DQT/DHT que no existen: el decoder del juego
     * lo rechazaba igual que el truncado de r111 y un juego que no
     * comprueba el resultado abortaba (#2046). */
    unsigned comp_id[3] = {0, 0, 0}, comp_q[3] = {0, 0, 0};
    unsigned dqt_ids = 0, dht_ids = 0;   // bitmasks: DQT id 0..3, DHT class<<2|id
    for (size_t i = 2; i + 4 <= n;) {
        if (b[i] != 0xff) return "not a readable JPEG";
        uint8_t m = b[i + 1];
        if (m == 0xff) { i++; continue; }                                   // fill byte
        if (m == 0xd8 || m == 0x01 || (m >= 0xd0 && m <= 0xd7)) { i += 2; continue; }   // markers without a length
        if (m == 0xd9) return "a JPEG with no frame header";  // EOI before any SOF
        size_t len = ((size_t)b[i + 2] << 8) | b[i + 3];
        if (len < 2 || i + 2 + len > n) return "not a readable JPEG";
        if (m == 0xda) {   // SOS: the scan follows; without a frame header first it is not decodable
            /* r111: antes se aceptaba en cuanto el SOF era valido,
             * aunque el archivo acabara ahi (sin SOS ni scan ni EOI)
             * o el SOF viniera truncado: el decoder del juego lo
             * rechazaba y un juego que no comprueba el resultado
             * abortaba, justo lo que esta guarda evita (#2046). */
            if (!sof_ok) return "a JPEG with no frame header";
            if (n < 2 || b[n - 2] != 0xff || b[n - 1] != 0xd9) return "a truncated JPEG (no EOI)";
            /* r112: sin DQT/DHT, con un SOS de longitud 2 (sin
             * componentes) o sin un solo byte de scan, el decoder
             * del juego lo rechazaba igual que el truncado de r111. */
            if (!have_dqt || !have_dht) return "a JPEG without quantization or Huffman tables";
            if (len != 6 + 2 * (size_t)comps || b[i + 4] != comps) return "a JPEG with a malformed scan header";
            unsigned scan_seen = 0;   /* r225 (04-1): el SOS podia repetir un componente y omitir otro del SOF (cada entrada casaba por separado) */
            for (int c = 0; c < comps; c++) {
                unsigned cs = b[i + 5 + 2 * c], ts = b[i + 6 + 2 * c];
                if ((ts >> 4) > 3 || (ts & 15) > 3) return "a JPEG with a malformed scan header";
                int k = 0; while (k < comps && comp_id[k] != cs) k++;
                if (k == comps) return "a JPEG whose scan names a component the frame does not declare";   /* r129 (04-8) */
                if (scan_seen & 1u << k) return "a JPEG whose scan repeats a component";   /* r225 (04-1) */
                scan_seen |= 1u << k;
                if (!(dqt_ids & 1u << comp_q[k])) return "a JPEG whose frame names a missing quantization table";
                if (!(dht_ids & 1u << (ts >> 4)) || !(dht_ids & 1u << (4 + (ts & 15)))) return "a JPEG whose scan names a missing Huffman table";
            }
            /* r178 (04-3): la cola del SOS (Ss/Se/AhAl) no se
             * miraba: en baseline es 0/63/0 y otro valor es un
             * scan que el decoder rechaza. */
            if (b[i + 5 + 2 * comps] != 0 || b[i + 6 + 2 * comps] != 63 || b[i + 7 + 2 * comps] != 0) return "a JPEG with a malformed scan header";
            if (i + 2 + len >= n - 2) return "a JPEG with no scan data";
            return NULL;
        }
        if (m >= 0xc0 && m <= 0xcf && m != 0xc4 && m != 0xc8 && m != 0xcc) {   // a frame header (SOFn)
            if (m != 0xc0) return m == 0xc2 ? "a progressive JPEG" : "a JPEG that is not baseline";
            if (sof_ok) return "a JPEG with two frame headers";   /* r111 */
            if (len < 8) return "not a readable JPEG";
            const uint8_t *f = b + i + 4;
            unsigned bits = f[0], h = (unsigned)(f[1] << 8 | f[2]), w = (unsigned)(f[3] << 8 | f[4]), ncomp = f[5];
            if (bits != 8) return "a JPEG of more than 8 bits";
            if (w != 256 || h != 256) return "a JPEG that is not 256 x 256";
            if (ncomp != 1 && ncomp != 3) return "a JPEG with neither one nor three components";
            if (len != 8 + 3 * ncomp) return "a JPEG with a truncated frame header";   /* r111: len=8 con 3 componentes pasaba */
            for (unsigned c = 0; c < ncomp; c++) {   /* r111: factores de muestreo imposibles */
                unsigned sf = f[6 + 3 * c + 1];
                if (!(sf >> 4) || (sf >> 4) > 4 || !(sf & 15) || (sf & 15) > 4) return "a JPEG with impossible sampling factors";
                /* r178 (04-3): ids de componente duplicados en el
                 * SOF pasaban y el SOS casaba siempre con el
                 * primero: el decoder del juego lo rechazaba. */
                for (unsigned d = 0; d < c; d++) if (comp_id[d] == f[6 + 3 * c]) return "a JPEG with a duplicated frame component";
                if (f[6 + 3 * c + 2] > 3) return "a JPEG with an impossible quantization table";   /* r112 */
                comp_id[c] = f[6 + 3 * c]; comp_q[c] = f[6 + 3 * c + 2];   /* r129 (04-8) */
            }
            sof_ok = 1; comps = (int)ncomp;
        }
        /* r117 (04-9): un DQT/DHT de longitud 2 (sin ninguna tabla)
         * contaba como tablas presentes y el decoder del juego lo
         * rechazaba igual que el truncado. Cada tabla del segmento
         * tiene que caber entera: DQT 1+64/128, DHT 1+16+simbolos. */
        if (m == 0xdb) {
            size_t o = 0, seg = len - 2; const uint8_t *d = b + i + 4;
            if (!seg) return "a JPEG with an empty quantization table segment";
            while (o < seg) { unsigned pq = d[o] >> 4; size_t need = pq == 0 ? 65 : pq == 1 ? 129 : 0;
                if (!need || need > seg - o || (d[o] & 15) > 3) return "a JPEG with a malformed quantization table";
                /* r178 (04-3): un valor de cuantizacion cero es
                 * division por cero al decodificar. */
                for (size_t q = 1; q < need; q += pq ? 2 : 1) if (!d[o + q] && (pq == 0 || !d[o + q + 1])) return "a JPEG with a zero quantization value";
                dqt_ids |= 1u << (d[o] & 15);   /* r129 (04-8) */
                o += need; }
            have_dqt = 1;   /* r112 */
        }
        if (m == 0xc4) {
            size_t o = 0, seg = len - 2; const uint8_t *d = b + i + 4;
            if (!seg) return "a JPEG with an empty Huffman table segment";
            while (o < seg) {
                if (seg - o < 17) return "a JPEG with a malformed Huffman table";
                size_t syms = 0; for (int c = 0; c < 16; c++) syms += d[o + 1 + c];
                if (!syms || syms > 256 || 17 + syms > seg - o) return "a JPEG with a malformed Huffman table";
                /* r178 (04-3): longitudes sobresuscritas (Kraft):
                 * mas codigos de los que caben en el arbol. */
                { unsigned kraft = 0; for (int c = 0; c < 16; c++) kraft += (unsigned)d[o + 1 + c] << (15 - c); if (kraft > 65536) return "a JPEG with an oversubscribed Huffman table"; }
                if ((d[o] >> 4) > 1 || (d[o] & 15) > 3) return "a JPEG with a malformed Huffman table";   /* r129 (04-8) */
                dht_ids |= 1u << ((d[o] >> 4) ? 4 + (d[o] & 15) : (d[o] & 15));
                o += 17 + syms;
            }
            have_dht = 1;
        }
        i += 2 + len;
    }
    return sof_ok ? "a truncated JPEG (no scan)" : "a JPEG with no frame header";   /* r111 */
}
static int user_image(const Uid *uid, void *buf, uint64_t cap, uint64_t *n) {
    /* r144 (04-10): DM_USER_IMAGES sin recorte: espacios/CRLF de env.txt
     * hacian fallar la ruta y se servia la foto por defecto. */
    char db[1024]; const char *d = NULL;
    { const char *x = getenv("DM_USER_IMAGES");
      if (x && strnlen(x, 1281) > 1280) x = NULL;   /* r201 (04-4): recorte/strlen escaneaban un env enorme entero en cada LoadProfileImage por una ruta <1024; la foto por defecto, como no puesto */
      if (x) { while (*x == ' ' || *x == '\t' || *x == '\r' || *x == '\n') x++;
          size_t m = strlen(x); while (m && (x[m-1] == ' ' || x[m-1] == '\t' || x[m-1] == '\r' || x[m-1] == '\n')) m--;
          if (m && m < sizeof db) { memcpy(db, x, m); db[m] = 0; d = db; } } }
    Uid u; if (!d || !acc_get(&u, uid, sizeof u) || user_index(&u) < 0) return -1;   /* r117 (04-1) */
    uid = &u;
    char h[33], p[1100]; uid_hex(uid, h);
    /* r117 (04-10): un DM_USER_IMAGES largo truncaba la ruta en
     * silencio y podia abrir otro archivo (el uid cortado). */
    if (snprintf(p, sizeof p, "%s/%s.jpg", d, h) >= (int)sizeof p) { LOG("[RED] account: DM_USER_IMAGES path too long: the default picture"); return -1; }
    /* r144 (04-10): fopen sobre FIFO colgaba; solo regular/no bloqueante,
     * y la ruta cruda se ecoaba en el log. */
    int fd = open(p, O_RDONLY | O_NONBLOCK | O_NOFOLLOW); struct stat fst;   /* r166 (04-8): un symlink plantado en DM_USER_IMAGES servia un JPEG de fuera del directorio al guest */
    if (fd < 0 || fstat(fd, &fst) || !S_ISREG(fst.st_mode)) { if (fd >= 0) close(fd); return -1; }
    uint8_t *b = malloc(USER_IMAGE_MAX + 1);
    size_t got = 0; int io_err = 0;
    if (b) { while (got < USER_IMAGE_MAX + 1) { ssize_t r = read(fd, b + got, USER_IMAGE_MAX + 1 - got); if (r < 0 && errno == EINTR) continue; if (r < 0) { io_err = 1; break; }   /* r157 (04-9): EINTR servia la foto por defecto */ if (!r) break; got += (size_t)r; } }
    close(fd);
    if (!b || io_err || got < 4 || got > USER_IMAGE_MAX || b[0] != 0xff || b[1] != 0xd8) { free(b); LOG("[RED] account: %s.jpg is not a JPEG of at most 128 KiB: the default picture", h); return -1; }
    const char *why = user_image_why(b, got);
    if (why) { free(b); LOG("[RED] account: %s.jpg is %s, which a game's JPEG decoder may refuse: the default picture", h, why); return -1; }
    if (n && !acc_u64(n, got)) { free(b); return -2; }   /* r117 (04-1) */
    if (!buf || cap < got) { free(b); return -2; }   /* r109: truncar y anunciar got con RES_OK hacia leer pasado el buffer */
    if (!acc_put(buf, b, got)) { free(b); return -2; }   /* r117 (04-1): memcpy guest en sitio */
    free(b);
    return 0;
}

HLE_FORCE_BIG("_ZN2nn7account16LoadProfileImageEPmPvmRKNS0_3UidE", "user profile image: the user's picture from the launcher (DM_USER_IMAGES), else a default one; an unknown user fails", Result, h_acc_LoadImage, uint64_t *n, void *buf, uint64_t sz, const Uid *uid) {   // big stack (fopen), the picture
    int ui = user_image(uid, buf, sz, n);
    if (!ui) return RES_OK;   // the user's picture
    if (ui == -2) return RES_FAIL;   /* r109: no cabe: *n ya dice cuanto hace falta, no se sirve la de por defecto truncada */
    Uid u; int known = acc_get(&u, uid, sizeof u) && user_index(&u) >= 0;   /* r117 (04-1): uid guest en sitio */
    if (known) {   // a user of DM_USERS without a picture: the default one
        if (n && !acc_u64(n, sizeof k_default_image)) return RES_FAIL;
        if (!buf || sz < sizeof k_default_image) return RES_FAIL;   /* r109 */
        return acc_put(buf, k_default_image, sizeof k_default_image) ? RES_OK : RES_FAIL;   /* r117 (04-1) */
    }
    (void)buf; (void)sz; if (n) (void)acc_u64(n, 0); return RES_FAIL;   /* r117 (04-1) */
}
// The save-data thumbnail is what the system's data management screen shows next to a save (The Great Ace Attorney Chronicles, SDK 10); the host has no such screen and keeps none
/* r127 (04-8): exitos sin validar uid/imagen: RES_OK con uid/img nulos y
 * n cualquiera. Como LoadProfileImage: uid conocido e img/n coherentes
 * y legibles enteros antes del exito. */
HLE_FORCE("_ZN2nn7account27StoreSaveDataThumbnailImageERKNS0_3UidEPKvm", "save-data thumbnail for the system's data management screen; the host keeps none", Result, h_acc_StoreThumb, const Uid *uid, const void *img, uint64_t n) {
    Uid u;
    if (!acc_get(&u, uid, sizeof u) || user_index(&u) < 0 || !img || !n || n > USER_IMAGE_MAX) return RES_FAIL;
    /* r189 (04-9): se reservaban los n bytes (hasta 128 KiB) solo
     * para comprobar que la imagen guest es legible y se liberaban.
     * Validacion por trozos en pila, sin asignar. */
    uint8_t chunk[4096];
    for (uint64_t done = 0; done < n;) {
        size_t want = n - done > sizeof chunk ? sizeof chunk : (size_t)(n - done);
        if (!acc_get(chunk, (const uint8_t *)img + done, want)) return RES_FAIL;
        done += want;
    }
    return RES_OK;
}
HLE_FORCE("_ZN2nn7account28DeleteSaveDataThumbnailImageERKNS0_3UidE", "save-data thumbnail; the host keeps none", Result, h_acc_DeleteThumb, const Uid *uid) {
    Uid u; return acc_get(&u, uid, sizeof u) && user_index(&u) >= 0 ? RES_OK : RES_FAIL;   /* r127 (04-8) */
}
HLE_FORCE("_ZN2nn7account32IsNetworkServiceAccountAvailableEPbRKNS0_10UserHandleE", "network service account, out of scope; always unavailable", Result, h_acc_NsaAvail, uint8_t *out, const UserHandle *h) { if (!h) return RES_FAIL; uint8_t v = 0; return out && acc_put(out, &v, 1) ? RES_OK : RES_FAIL;   /* r180 (04-9): exito sin out donde entregar la respuesta */ }   /* r92; r117 (04-1); r138 (04-10): exito sin handle */
HLE_FORCE("_ZN2nn7account9CloseUserERKNS0_10UserHandleE", "close user; the handle holds no session", void, h_acc_CloseUser, const UserHandle *h) { (void)h; ACC_LOG("[RED] account::CloseUser: the handle holds no session on the host%s", h ? "" : " (no handle)"); } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account12AsyncContext6CancelEv", "async context cancel; no request", Result, h_acc_AcCancel, void *self) { return self ? RES_OK : RES_FAIL; }   /* r127 (04-8): self nulo no cancela nada */
HLE_FORCE("_ZN2nn7account12AsyncContext7HasDoneEPb", "async context: always done", Result, h_acc_AcHasDone, void *self, uint8_t *done) { if (!self) return RES_FAIL; uint8_t v = 1; return done && acc_put(done, &v, 1) ? RES_OK : RES_FAIL;   /* r180 (04-9) */ }   /* r92; r117 (04-1); r138 (04-10): gemelo del HasDone de offline r137, exito sin self */
HLE_FORCE("_ZN2nn7account12AsyncContextD1Ev", "async context destructor; no session to close", void, h_acc_AcDtor, void *self) { (void)self; ACC_LOG("[RED] account::AsyncContext destructor: no session to close on the host%s", self ? "" : " (no object)"); } /* r187 (04-1) */
HLE_FORCE("_ZN2nn7account12AsyncContextaSEOS1_", "async context move assignment; the object holds no host state", void *, h_acc_AcMove, void *self, void *other) { (void)other; ACC_LOG("[RED] account::AsyncContext move assignment: the object holds no host state, nothing moved%s", self && other ? "" : " (missing object)"); return self; } /* r187 (04-1) */
