// An offline stand-in for the Epic Online Services SDK (the EOS_* C API a game takes from rom:/nro/EOSSDK-Switch-Shipping.nro). The host never loads the SDK (hle_ro.c,
// nro_collect.py ONLINE_SDKS); the stand-in answers its calls as the SDK does on a console with no network, for every game whose modules include it (hle_eos.c, on unless
// DM_EOS_STANDIN=0). On such a console the SDK is all there: EOS_Platform_Create gives a platform, every EOS_Platform_Get*Interface gives an interface, and the calls fail through
// the interface's own paths. So here:
//   - EOS_Initialize succeeds once (then EOS_AlreadyConfigured); EOS_Platform_Create gives a platform handle after it; EOS_Platform_Release frees it and
//     drops its queued completions; EOS_Shutdown drops them all and leaves the state as at startup, so EOS_Initialize succeeds again after it (r104).
//   - Get*Interface gives a handle of its own per interface and platform (null for a handle that is not a live platform).
//   - An async call (Handle, Options, ClientData, CompletionDelegate) queues its completion and returns; the next EOS_Platform_Tick of the platform the handle belongs to calls the
//     delegate once, as the SDK only calls back from Tick, with an info whose ResultCode is EOS_NoConnection (EOS_Success for a DeleteCache, which is local; EOS_InvalidParameters for a null handle or options, as the
//     SDK does) and whose ClientData is the caller's, every other field zero (no user, no data). A completion queued from inside a delegate runs on the Tick after.
//   - A sync getter gives what it gives with no one logged in: a count 0, a null handle or ID, EOS_LS_NotLoggedIn, EOS_FALSE; a Copy* / Get* that returns a result gives
//     EOS_NotFound and clears its output; a send gives EOS_NoConnection; a local setter succeeds; a Create* of a local object (a search, a modification) succeeds with a handle that
//     its Release frees. An AddNotify* gives a notification ID; nothing notifies offline. Network status is offline.
// Every export of the SDK NRO has its row in eos_exports.h; a name not there (another SDK version) is answered by its name's pattern (eos_guess). The enum values are the SDK's own
// (eos_result.h, eos_types.h). Kept apart from hle_eos.c, which logs and locks, so a test can drive it without the host.
#ifndef DM_EOS_STANDIN_H
#define DM_EOS_STANDIN_H
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    EOS_R_Success = 0, EOS_R_NoConnection = 1, EOS_R_InvalidUser = 3, EOS_R_InvalidParameters = 10, EOS_R_NotConfigured = 14, EOS_R_AlreadyConfigured = 15, EOS_R_NotFound = 18,
    EOS_R_OperationWillRetry = 19, EOS_R_NoChange = 20, EOS_R_LimitExceeded = 22,
};
enum { EOS_NS_Offline = 1 };      // EOS_ENetworkStatus: Disabled 0, Offline 1, Online 2
enum { EOS_AS_Foreground = 3 };   // EOS_EApplicationStatus: the default active state on all platforms

// The families of eos_exports.h
enum { EK_STUB, EK_ZERO, EK_RELEASE, EK_RESULT, EK_CREATE, EK_ASYNC, EK_NOTIFY, EK_GETIF, EK_SPECIAL };
enum { EF_O4 = 1, EF_CD16 = 2, EF_RETOBJ = 4, EF_RETOK = 8 };   // EK_RESULT: the output is 4 bytes, not a pointer; EK_ASYNC: ClientData at +16 (Mods, DeleteSnapshot), returns a handle, returns EOS_Success
typedef struct { const char *name; uint8_t kind, res, out, flags; } eos_export;
#include "eos_exports.h"

#define EOS_MAX_PLATFORM 4
#define EOS_MAX_OBJ 256      // live local objects (searches, modifications, file transfers)
#define EOS_NSLOT 64         // interface handles per platform: the Platform_* rows' places
#define EOS_INFO_SIZE 256    // a callback info: the largest of the SDK's is 13 fields
typedef struct { uint64_t fn, cd; int32_t res; uint8_t cdoff; int8_t plat; const char *name; } eos_op;   // a queued completion; plat: the platform whose Tick calls it (-1: any)
typedef struct {
    int initialized, shutdown;
    uint64_t next_notify;
    unsigned queued, delivered, dropped;   // completions, for the log and the test
    unsigned exhausted;                    // Create* / file transfers refused because every local object is in use (hle_eos.c logs the first)
    eos_op *q; unsigned nq, cap;
    uint8_t live[EOS_MAX_PLATFORM], used[EOS_MAX_OBJ], obj_plat[EOS_MAX_OBJ];   // obj_plat: the platform a local object was made through, plus 1 (0: none known)
    _Alignas(16) uint8_t platform[EOS_MAX_PLATFORM][16];             // the handles: addresses the game only passes back, never read through
    _Alignas(16) uint8_t ifs[EOS_MAX_PLATFORM][EOS_NSLOT][16];
    _Alignas(16) uint8_t obj[EOS_MAX_OBJ][16];
} eos_state;
/* r126 (04-1): EK_RESULT/EK_CREATE escribian en sitio sobre el out
 * guest (memset y asignacion): uno sin mapear, de solo lectura o apuntando a
 * memoria host tumbaba/corrompia el host. La respuesta lleva la
 * escritura pendiente (wr_*) y hle_eos.c la hace acotada con
 * plat_mem_write; si no aterriza, InvalidParameters y el objeto
 * creado (wr_obj) se libera. La cabecera sigue sin depender del host. */
typedef struct { uint64_t value; const char *what; eos_op *run; unsigned nrun; uint64_t wr_addr, wr_val, wr_obj; unsigned wr_len; } eos_answer;   // run: the completions a Tick took, for eos_standin_deliver (outside the lock)

static inline int eos_is_name(const char *name) { return name && !strncmp(name, "EOS_", 4); }

static inline const char *eos_result_name(uint64_t r) {   // every result the stand-in gives
    switch ((uint32_t)r) {
        case EOS_R_Success: return "EOS_Success";
        case EOS_R_NoConnection: return "EOS_NoConnection";
        case EOS_R_InvalidUser: return "EOS_InvalidUser";
        case EOS_R_InvalidParameters: return "EOS_InvalidParameters";
        case EOS_R_NotConfigured: return "EOS_NotConfigured";
        case EOS_R_AlreadyConfigured: return "EOS_AlreadyConfigured";
        case EOS_R_NotFound: return "EOS_NotFound";
        case EOS_R_OperationWillRetry: return "EOS_OperationWillRetry";
        case EOS_R_NoChange: return "EOS_NoChange";
        case EOS_R_LimitExceeded: return "EOS_LimitExceeded";
        default: return "EOS_UnexpectedError";
    }
}

static inline int eos_starts(const char *s, const char *p) { return s && p && !strncmp(s, p, strlen(p)); }   // r33
static inline int eos_ends(const char *s, const char *p) { if (!s || !p) return 0; size_t n = strlen(s), k = strlen(p); return n >= k && !strcmp(s + n - k, p); }

static inline const eos_export *eos_export_find(const char *name) {
    if (!name) return NULL;   // r33
    size_t lo = 0, hi = EOS_NEXPORTS;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2; int c = strcmp(name, eos_exports[mid].name);
        if (!c) return &eos_exports[mid];
        if (c < 0) hi = mid; else lo = mid + 1;
    }
    return NULL;
}

// A name the table does not have (an SDK version with other exports): its family by the name's pattern, with no output to clear and no async family (its delegate's place is unknown)
static inline eos_export eos_guess(const char *name) {
    eos_export e = {name, EK_STUB, EOS_R_Success, 0xff, 0};
    if (!eos_is_name(name)) return e;   // r33: name + 4 read past a short/NULL name
    const char *call = strchr(name + 4, '_');
    if (eos_starts(name, "EOS_Platform_Get") && eos_ends(name, "Interface")) e.kind = EK_GETIF;
    else if (eos_starts(name, "EOS_Platform_Get") && eos_ends(name, "Code")) e.kind = EK_RESULT, e.res = EOS_R_NotFound;
    else if (call && eos_starts(call + 1, "AddNotify")) e.kind = EK_NOTIFY;
    else if (call && eos_starts(call + 1, "RemoveNotify")) e.kind = EK_ZERO;
    else if (eos_ends(name, "_Release")) e.kind = EK_RELEASE;
    else if (call && eos_starts(call + 1, "Copy")) e.kind = EK_RESULT, e.res = EOS_R_NotFound;
    return e;
}

static inline int eos_platform_of(const eos_state *st, uint64_t h) {
    if (!st) return -1;   // r33
    for (int p = 0; p < EOS_MAX_PLATFORM; p++) if (st->live[p] && h == (uint64_t)(uintptr_t)st->platform[p]) return p;
    return -1;
}
// The platform a handle belongs to: a platform, one of its interfaces (live or not), or a local object made through one; -1 for any other handle (null, foreign)
static inline int eos_platform_owning(const eos_state *st, uint64_t h) {
    if (!st) return -1;
    int p = eos_platform_of(st, h);
    if (p >= 0) return p;
    uint64_t lo = (uint64_t)(uintptr_t)st->ifs[0];
    if (h >= lo && h < lo + sizeof st->ifs && !((h - lo) % sizeof st->ifs[0][0])) return (int)((h - lo) / sizeof st->ifs[0]);   /* r193 (04-6): un puntero interior a una interfaz contaba como su plataforma */
    lo = (uint64_t)(uintptr_t)st->obj[0];
    if (h >= lo && h < lo + sizeof st->obj && !((h - lo) % sizeof st->obj[0])) { unsigned i = (unsigned)((h - lo) / sizeof st->obj[0]); return st->used[i] ? st->obj_plat[i] - 1 : -1; }   /* r193 (04-6) */
    return -1;
}
/* r166 (04-9): una interfaz/objeto de una plataforma ya liberada
 * seguia creando objetos y encolando completions que el Tick nunca
 * entregaba (eos_queue las descarta): Create/Async/Notify sobre
 * plataforma muerta deben fallar como sobre handle invalido. */
static inline int eos_platform_live_owning(const eos_state *st, uint64_t h) {
    int p = eos_platform_owning(st, h);
    return p >= 0 && st->live[p] ? p : -1;
}
static inline uint64_t eos_obj_new(eos_state *st, int plat) {   // 0 when all EOS_MAX_OBJ are in use (counted in exhausted)
    if (!st) return 0;   // r33
    if (plat < -1 || plat >= EOS_MAX_PLATFORM) plat = -1;   // plat + 1 wrapped in the uint8_t and named another platform
    for (int i = 0; i < EOS_MAX_OBJ; i++) if (!st->used[i]) { st->used[i] = 1; st->obj_plat[i] = (uint8_t)(plat + 1); return (uint64_t)(uintptr_t)st->obj[i]; }
    if (st->exhausted < UINT32_MAX) st->exhausted++;   /* r173 (04-10): envolvia a 0 y hle_eos volvia a anunciar el primer agotamiento */
    return 0;
}
static inline int eos_obj_free(eos_state *st, uint64_t h) {   // 0 for a handle that is not a live object of the stand-in (null, freed already, or the SDK's own struct)
    if (!st) return 0;
    uint64_t lo = (uint64_t)(uintptr_t)st->obj[0], hi = lo + sizeof st->obj;
    if (h < lo || h >= hi || (h - lo) % sizeof st->obj[0]) return 0;
    unsigned i = (unsigned)((h - lo) / sizeof st->obj[0]);
    if (!st->used[i]) return 0;
    st->used[i] = 0; return 1;
}
static inline int eos_queue(eos_state *st, uint64_t fn, uint64_t cd, int32_t res, uint8_t cdoff, int plat, const char *name) {
    if (!st) return 0;   // r33
    if (plat < -1 || plat >= EOS_MAX_PLATFORM) plat = -1;   // live[plat] read outside the state
    if (plat >= 0 && !st->live[plat]) { if (st->dropped < UINT32_MAX) st->dropped++; return 1; }   // an interface of a released platform: the SDK calls nothing for it   /* r173 (04-10) */
    /* r189 (04-4): la cola crecia sin cota: un guest que encola
     * async sin Tick (o con handle invalido, "any platform") la
     * llevaba a OOM, mientras plataformas/objetos/interfaces si
     * tienen cota. Cota amplia del host (no paridad del SDK):
     * pasado ella la completion se descarta y se cuenta. */
    if (st->nq >= 65536) { if (st->dropped < UINT32_MAX) st->dropped++; return 0; }
    if (st->nq > st->cap) return 0;
    if (st->nq == st->cap) {
        if (st->cap > UINT32_MAX / 2) return 0;   // doubling wrapped to a small queue
        unsigned cap = st->cap ? st->cap * 2 : 32; eos_op *q = realloc(st->q, (size_t)cap * sizeof *q);
        if (!q) return 0;
        st->q = q; st->cap = cap;
    }
    st->q[st->nq++] = (eos_op){fn, cd, res, cdoff, (int8_t)plat, name}; if (st->queued < UINT32_MAX) st->queued++;   /* r173 (04-10) */
    return 1;
}
// Drop the queued completions of platform p (p < 0: all of them), none called
static inline void eos_drop(eos_state *st, int p) {
    if (!st || !st->q) { if (st) st->nq = 0; return; }   // r33
    if (st->nq > st->cap) st->nq = st->cap;   /* r196 (04-10): nq corrupto >cap leia la cola fuera de la asignacion (queue/tick ya lo guardan) */
    unsigned keep = 0;
    for (unsigned i = 0; i < st->nq; i++) if (p >= 0 && st->q[i].plat != p) st->q[keep++] = st->q[i];
    st->dropped = st->nq - keep > UINT32_MAX - st->dropped ? UINT32_MAX : st->dropped + (st->nq - keep); st->nq = keep;   /* r173 (04-10) */
}

// The answer to one call of `name` with the guest's argument registers x0-x7 (args). An output pointer the caller gives is written (cleared, or a new handle)
static inline eos_answer eos_standin_answer(const char *name, const uint64_t *args, eos_state *st) {
    if (!name || !args || !st) return (eos_answer){EOS_R_InvalidParameters, "EOS_InvalidParameters (no name, args or state)", NULL, 0};   // r33
    const eos_export *row = eos_export_find(name); eos_export guess;
    if (!row) { guess = eos_guess(name); row = &guess; }
    switch (row->kind) {
    case EK_SPECIAL:
        if (!strcmp(name, "EOS_Initialize")) {   // no network needed; a second call is EOS_AlreadyConfigured, as in the SDK
            if (st->initialized) return (eos_answer){EOS_R_AlreadyConfigured, "EOS_AlreadyConfigured (initialized already)", NULL, 0};
            st->initialized = 1; return (eos_answer){EOS_R_Success, "EOS_Success (initialized offline)", NULL, 0};
        }
        if (!strcmp(name, "EOS_Shutdown")) {
            if (!st->initialized || st->shutdown) return (eos_answer){EOS_R_NotConfigured, "EOS_NotConfigured (not initialized)", NULL, 0};
            eos_drop(st, -1);   // nothing is called back after the SDK shut down
            // r104: back to the just-started state (platforms, local objects and
            // notification IDs of the old session are gone), so a later
            // EOS_Initialize succeeds and EOS_Platform_Create gives a handle
            // again, as in the real SDK; the completion counters stay cumulative
            st->initialized = 0; st->shutdown = 0; st->next_notify = 0;
            memset(st->live, 0, sizeof st->live);
            memset(st->used, 0, sizeof st->used);
            memset(st->obj_plat, 0, sizeof st->obj_plat);
            return (eos_answer){EOS_R_Success, "EOS_Success", NULL, 0};
        }
        if (!strcmp(name, "EOS_Platform_Create")) {   // the SDK gives no platform before EOS_Initialize, after EOS_Shutdown or without options
            if (!st->initialized || st->shutdown || !args[0]) return (eos_answer){0, "null (not initialized, or no options)", NULL, 0};
            for (int p = 0; p < EOS_MAX_PLATFORM; p++)
                if (!st->live[p]) { st->live[p] = 1; return (eos_answer){(uint64_t)(uintptr_t)st->platform[p], "a platform handle, offline", NULL, 0}; }
            return (eos_answer){0, "null (no platform free)", NULL, 0};
        }
        if (!strcmp(name, "EOS_Platform_Release")) {   // the platform's queued completions go with it: the SDK calls nothing after the release
            int p = eos_platform_of(st, args[0]);
            if (p < 0) return (eos_answer){0, "nothing to release", NULL, 0};
            st->live[p] = 0;
            int any = 0; for (int i = 0; i < EOS_MAX_PLATFORM; i++) any |= st->live[i];
            eos_drop(st, any ? p : -1);   // the last platform takes those of no platform (a null handle's) with it
            return (eos_answer){0, "the platform released", NULL, 0};
        }
        if (!strcmp(name, "EOS_Platform_Tick")) {   // this platform's completions queued before this Tick (and those of no platform), one call each; those they queue wait for the next
            int p = eos_platform_of(st, args[0]);
            if (p < 0 || !st->nq || !st->q || st->nq > st->cap) return (eos_answer){0, "nothing to complete", NULL, 0};   // r33
            eos_op *run = malloc(st->nq * sizeof *run);
            if (!run) return (eos_answer){0, "the completions could not be taken (no memory): left for the next Tick", NULL, 0};
            unsigned nrun = 0, keep = 0;
            for (unsigned i = 0; i < st->nq; i++) if (st->q[i].plat == p || st->q[i].plat < 0) run[nrun++] = st->q[i]; else st->q[keep++] = st->q[i];
            st->nq = keep; st->delivered = nrun > UINT32_MAX - st->delivered ? UINT32_MAX : st->delivered + nrun;   /* r173 (04-10) */
            if (!nrun) { free(run); return (eos_answer){0, "nothing to complete", NULL, 0}; }
            return (eos_answer){0, "completions called", run, nrun};
        }
        if (!strcmp(name, "EOS_Platform_GetNetworkStatus")) return (eos_answer){EOS_NS_Offline, "EOS_NS_Offline", NULL, 0};
        if (!strcmp(name, "EOS_Platform_GetApplicationStatus")) return (eos_answer){EOS_AS_Foreground, "EOS_AS_Foreground", NULL, 0};
        if (!strcmp(name, "EOS_EResult_ToString")) return (eos_answer){(uint64_t)(uintptr_t)eos_result_name(args[0]), "the result's name", NULL, 0};
        if (!strcmp(name, "EOS_EResult_IsOperationComplete")) return (eos_answer){(uint32_t)args[0] != EOS_R_OperationWillRetry, "true unless EOS_OperationWillRetry", NULL, 0};
        if (!strcmp(name, "EOS_ENetworkStatus_ToString")) {
            static const char *ns[] = {"EOS_NS_Disabled", "EOS_NS_Offline", "EOS_NS_Online"};
            return (eos_answer){(uint32_t)args[0] < 3 ? (uint64_t)(uintptr_t)ns[(uint32_t)args[0]] : 0, "the status's name", NULL, 0};
        }
        if (!strcmp(name, "EOS_EApplicationStatus_ToString")) {
            static const char *as[] = {"EOS_AS_BackgroundConstrained", "EOS_AS_BackgroundUnconstrained", "EOS_AS_BackgroundSuspended", "EOS_AS_Foreground"};
            return (eos_answer){(uint32_t)args[0] < 4 ? (uint64_t)(uintptr_t)as[(uint32_t)args[0]] : 0, "the status's name", NULL, 0};
        }
        if (!strcmp(name, "EOS_GetVersion")) return (eos_answer){(uint64_t)(uintptr_t)"1.17.0", "the SDK version", NULL, 0};
        return (eos_answer){0, "0", NULL, 0};
    case EK_GETIF: {   // one handle per interface and platform: the row's place among the Platform_* rows
        int p = eos_platform_of(st, args[0]);
        if (p < 0) return (eos_answer){0, "null (not a live platform)", NULL, 0};
        const eos_export *first = eos_export_find("EOS_Platform_CheckForLauncherAndRestart");   // the first Platform_* row
        size_t slot = row >= eos_exports && row < eos_exports + EOS_NEXPORTS && first && row >= first ? (size_t)(row - first) : EOS_NSLOT - 1;
        if (slot >= EOS_NSLOT) slot = EOS_NSLOT - 1;
        return (eos_answer){(uint64_t)(uintptr_t)st->ifs[p][slot], "an interface handle, offline", NULL, 0};
    }
    case EK_ZERO: return (eos_answer){0, "0 (none offline: no count, no handle, not logged in)", NULL, 0};
    case EK_RELEASE: return (eos_answer){0, eos_obj_free(st, args[0]) ? "freed" : "nothing of the stand-in's to free", NULL, 0};
    case EK_RESULT: {
        eos_answer a = {row->res, eos_result_name(row->res), NULL, 0, 0, 0, 0, 0};
        if (row->res != EOS_R_Success && row->out < 8 && args[row->out]) { a.wr_addr = args[row->out]; a.wr_len = row->flags & EF_O4 ? 4 : 8; }   /* r126 (04-1): limpiar el out, acotado en hle_eos.c */
        return a;
    }
    case EK_CREATE: {   // a local object: a search or a modification the game fills, then hands to an async call that completes offline
        if (row->out >= 8 || !args[row->out]) return (eos_answer){EOS_R_InvalidParameters, "EOS_InvalidParameters (no output)", NULL, 0};
        int plat = eos_platform_live_owning(st, args[0]);   /* r166 (04-9) */
        if (plat < 0) return (eos_answer){EOS_R_InvalidParameters, "EOS_InvalidParameters (no live platform)", NULL, 0};
        uint64_t obj = eos_obj_new(st, plat);
        if (!obj) return (eos_answer){EOS_R_LimitExceeded, "EOS_LimitExceeded (no object free)", NULL, 0};
        /* r126 (04-1): el handle se entrega acotado (wr_*); si no
         * aterriza, hle_eos.c libera el objeto y responde
         * InvalidParameters en vez de Success con el out intacto. */
        return (eos_answer){EOS_R_Success, "EOS_Success (a local object)", NULL, 0, args[row->out], obj, obj, 8};
    }
    case EK_ASYNC: {
        uint64_t fn = args[3]; int plat = eos_platform_live_owning(st, args[0]);   /* r166 (04-9) */
        int32_t res = !args[0] || !args[1] || plat < 0 ? EOS_R_InvalidParameters : row->res;
        uint64_t ret = row->flags & EF_RETOBJ ? (res == EOS_R_InvalidParameters ? 0 : eos_obj_new(st, plat)) : row->flags & EF_RETOK ? (uint64_t)res : 0;
        /* r166 (04-2): sin objeto libre, EF_RETOBJ devolvia handle 0
         * pero la completion llegaba con el resultado normal
         * (Success/NoConnection): el guest creia la transferencia
         * viva sin handle que liberar/consultar. Como EK_CREATE:
         * LimitExceeded en la completion. */
        if ((row->flags & EF_RETOBJ) && res != EOS_R_InvalidParameters && !ret) res = EOS_R_LimitExceeded;
        if (!fn) return (eos_answer){ret, "no completion delegate: nothing queued", NULL, 0};
        if (!eos_queue(st, fn, args[2], res, row->flags & EF_CD16 ? 16 : 8, plat, row->name)) {
            /* r139 (04-8): el objeto de EF_RETOBJ quedaba vivo sin
             * completion que lo entregara; cada fallo de cola
             * consumia uno de los EOS_MAX_OBJ para siempre. */
            if ((row->flags & EF_RETOBJ) && ret) eos_obj_free(st, ret);
            return (eos_answer){0, "the queue could not grow", NULL, 0};
        }
        return (eos_answer){ret, res == EOS_R_NoConnection ? "queued: EOS_NoConnection on the next Tick" : res == EOS_R_Success ? "queued: EOS_Success on the next Tick" : res == EOS_R_LimitExceeded ? "queued: EOS_LimitExceeded on the next Tick" : "queued: EOS_InvalidParameters on the next Tick", NULL, 0};   /* r166 (04-2) */
    }
    case EK_NOTIFY:
        if (!args[0] || !args[3] || eos_platform_live_owning(st, args[0]) < 0) return (eos_answer){0, "EOS_INVALID_NOTIFICATIONID (no handle, no function or no live platform)", NULL, 0};   /* r166 (04-9) */
        if (st->next_notify == UINT64_MAX) return (eos_answer){0, "EOS_INVALID_NOTIFICATIONID (IDs exhausted)", NULL, 0};   /* r134 (04-6): envolvia a 0 (el ID invalido) y luego reusaba el 1 */
        return (eos_answer){++st->next_notify, "a notification ID (nothing notifies offline)", NULL, 0};
    default: return (eos_answer){0, "0, as the unimplemented stub (no public declaration)", NULL, 0};
    }
}

// The completions a Tick took (eos_answer.run), outside any lock: each delegate is called with its info, then the list is freed
static inline void eos_standin_deliver(eos_op *run, unsigned n) {
    if (!run) return;   // r33
    for (unsigned i = 0; i < n; i++) {
        if (!run[i].fn) continue;
        _Alignas(16) uint8_t info[EOS_INFO_SIZE];
        memset(info, 0, sizeof info);
        memcpy(info, &run[i].res, sizeof run[i].res);
        if (run[i].cdoff <= EOS_INFO_SIZE - sizeof run[i].cd) memcpy(info + run[i].cdoff, &run[i].cd, sizeof run[i].cd);   // a corrupt cdoff wrote past the stack info
        ((void (*)(const void *))(uintptr_t)run[i].fn)(info);
    }
    free(run);
}
#endif
