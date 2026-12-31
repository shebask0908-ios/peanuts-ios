// The NVN resource owner: nvn_owner.h says what it holds, what a lookup returns and the lock order. Moved from nvn_mtl.m (the serial tables, the sharing table, the change
// generation, retirement's eligibility).
#import <Metal/Metal.h>
#include "nvn_owner.h"
#include "nvn_tex.h"
#include "../../host/dm.h"
#include <limits.h>   /* r145 (02-6): UINT_MAX propio */
#include <mach/mach.h>
#include <os/lock.h>
#include <sched.h>   /* r204 (03-1): sched_yield esperando un pin moribundo */
#include <time.h>   /* r251 (02-3): nanosleep tras los primeros giros */

#define ODIE(...) do { dm_log("[dm] [nvn-mtl] FATAL " __VA_ARGS__); abort(); } while (0)
/* r148 (02-2/02-3/02-4): degradacion OOM registrada una vez por
 * sitio, en vez de abort() alcanzable por entrada guest. */
static void own_oom_log(_Atomic int *said, const char *what) {
    if (!atomic_load(said) && !atomic_exchange(said, 1)) dm_log(   /* r160 (02-5): exchange por OOM repetido del mismo sitio */"[dm] [RED] [nvn-mtl] no memory for %s; degraded, not fatal", what);
}

os_unfair_lock g_smu = OS_UNFAIR_LOCK_INIT;

// The change generation of what serials resolve to: +1 when an entry is added, replaced or removed, a shared texture goes or is renamed, or the replay layer changes what a serial's
// object stands for (a packaged texture's upload replaced, own_note / own_epoch). Downstream caches (texture views, programs, pool tables) record it at fetch time and use what they
// fetched while it is unchanged. Which serial each change was about is recorded by generation in g_ser_log[SER_LOG] (own_note_at) for both the texture ID cache (ser_sync) and the
// pool tables (pool_walk, img_pool_gpu): a change with no note (own_epoch: an upgrade, a pool's shared textures dropped, an upload lost) or one the ring has overwritten leaves its
// generation absent, sending every texture ID down the slow path or rebuilding the pool table whole. Under g_snote_lk (taken under g_smu or alone, never the other way)
_Atomic uint64_t g_ser_gen = 1;
_Atomic uint64_t g_prog_ser_gen = 1;
static os_unfair_lock g_snote_lk = OS_UNFAIR_LOCK_INIT;
typedef struct { uint64_t gen, serial; uint8_t flags; } ser_lnote;
static ser_lnote g_ser_log[SER_LOG];
static _Thread_local uint64_t t_own_notes;
uint64_t own_self_notes(void) { return t_own_notes; }
static void own_note_flags(uint64_t serial, uint8_t flags) {
    os_unfair_lock_lock(&g_snote_lk);
    t_own_notes++;
    uint64_t g = atomic_fetch_add(&g_ser_gen, 1) + 1; g_ser_log[g % SER_LOG] = (ser_lnote){g, serial, flags};
    os_unfair_lock_unlock(&g_snote_lk);
}
void own_note(uint64_t serial) { own_note_flags(serial, 0); }
void own_epoch(void) { t_own_notes++; atomic_fetch_add(&g_ser_gen, 1); }
int own_note_info_at(uint64_t gen, uint64_t *serial, uint8_t *flags) {
    /* r123 (03-1): gen 0 casaba con el anillo a cero y se anunciaba
     * conocida con serial 0; serial nulo desreferenciaba. La
     * generacion arranca en 1 y las notas son > 1. */
    if (!gen || !serial) return 0;
    os_unfair_lock_lock(&g_snote_lk); const ser_lnote *sn = &g_ser_log[gen % SER_LOG]; int known = sn->gen == gen;
    if (known) { *serial = sn->serial; if (flags) *flags = sn->flags; }
    os_unfair_lock_unlock(&g_snote_lk);
    return known;
}
int own_note_at(uint64_t gen, uint64_t *serial) { return own_note_info_at(gen, serial, NULL); }
static nvn_hmap g_by_serial = {.klen = 8};     // Serial → MTLTexture / NvPkg / NvProg
// Unified per-object ownership record (key: object address, under g_smu). Replaces six separate pointer-keyed side-tables
// (g_by_serial_held, g_ghost_held, g_tex_pin_objects, g_alias_set, g_treg_held, g_retire_wait) plus g_ghost_names:
//   live / ghost / alias_held   counts of live serials+pins, ghost serials, and g_alias entries holding this object (directly, as a view parentTexture, or as a root backing buffer)
//   alias_direct / pins         direct g_alias and g_tex_pins refcounts on this object (alias_direct is refcounted so multi-key aliases stay shared until their last key leaves)
//   direct                      direct entries storing this object across g_by_serial, g_ghost, g_tex_pins, and g_alias
//   treg                        active g_treg buffer-texture root references (view_tbuf_root; updated via own_treg_hold under g_smu, matching the g_rmu → g_smu lock order)
//   retire_obj                  retained object waiting for its last owner hold (live + ghost + alias_held) to drop before residency retirement (NULL while alias_direct > 0)
//   ghost_serials               CFMutableSetRef of ghost serials naming this object or a view of it (O(1) eviction in drop_entries_naming_locked and ghost_recent_locked;
//                               values are non-zero serials cast to pointers)
// An entry holds its object (CFBridgingRetain), so a tracked address cannot be reused while any owner count is non-zero.
typedef struct own_res {
    uint32_t live;
    uint32_t ghost;
    uint32_t alias_held;
    uint32_t alias_direct;
    uint32_t pins;
    uint32_t direct;
    uint32_t treg;
    void *retire_obj;
    CFMutableSetRef ghost_serials;
    const void *ov_key;          /* r148 (02-1): solo en la lista overflow */
    struct own_res *ov_next;     /* r148 (02-1): idem */
} own_res_t;
enum { OWN_HOLD_LIVE = 0, OWN_HOLD_GHOST = 1, OWN_HOLD_ALIAS = 2 };
static nvn_hmap g_res_tbl = {.klen = sizeof(uintptr_t)};   // object address → own_res_t *
static uint32_t g_retire_wait_n;                           // entries in g_res_tbl with non-NULL retire_obj
static uint32_t g_ghost_names_n;                           // entries in g_res_tbl with non-NULL ghost_serials
static int g_ghost_index_incomplete;   /* r148 (02-6): indice/uso ghost degradado por OOM; own_check no lo cuenta como corrupcion */
static own_res_t *g_res_overflow;   /* r148 (02-1): registros que el put no guardo (tabla llena sin memoria para crecer) */
static inline own_res_t *own_res_get(const void *o) {
    if (!o) return NULL;
    if (g_res_tbl.n) {
        uintptr_t k = (uintptr_t)o;
        own_res_t *r = nvn_hm_get(&g_res_tbl, &k);
        if (r) return r;
    }
    for (own_res_t *r = g_res_overflow; r; r = r->ov_next) if (r->ov_key == o) return r;
    return NULL;
}
static own_res_t *own_res_get_or_new(const void *o) {
    own_res_t *r = own_res_get(o);
    if (!r) {
        r = calloc(1, sizeof *r);
        if (!r) ODIE("resource ownership record allocation failed");   /* r148 (02-1): parcial, sin registro no hay conteo seguro */
        uintptr_t k = (uintptr_t)o;
        nvn_hm_put(&g_res_tbl, &k, r);
        /* r148 (02-1): el put sin memoria no guarda (r146) y el
         * registro quedaba huerfano: los conteos subian ahi pero
         * own_res_get no lo encontraba y own_holds_locked podia
         * decir que no hay holds, con retiro prematuro. Overflow
         * enlazado que own_res_get si encuentra. */
        if (nvn_hm_get(&g_res_tbl, &k) != r) {
            r->ov_key = o;
            r->ov_next = g_res_overflow;
            g_res_overflow = r;
            static _Atomic int said;
            if (!atomic_load(&said) && !atomic_exchange(&said, 1)) dm_log("[dm] [RED] [nvn-mtl] no memory for the ownership table" /* r161 (02-5); r208 (02-5): idem */ "; records go to the overflow list");
        }
    }
    return r;
}
static inline int own_res_held(const own_res_t *r) { return r && (r->live || r->ghost || r->alias_held); }
static inline void own_res_maybe_free(const void *o, own_res_t *r) {
    if (!r || r->live || r->ghost || r->alias_held || r->alias_direct || r->pins || r->direct || r->treg || r->retire_obj || r->ghost_serials) return;
    if (r->ov_key) {   /* r148 (02-1): desenlazar del overflow */
        own_res_t **pp = &g_res_overflow;
        while (*pp && *pp != r) pp = &(*pp)->ov_next;
        if (*pp) *pp = r->ov_next;
    } else {
        uintptr_t k = (uintptr_t)o;
        nvn_hm_del(&g_res_tbl, &k);
    }
    free(r);
}
static inline void own_res_clear_retire(own_res_t *r) {
    if (!r || !r->retire_obj) return;
    void *v = r->retire_obj; r->retire_obj = NULL; g_retire_wait_n--;
    CFRelease(v);
}
// Texture serials owned by a live NVN texture object (TextureInitialize until Finalize or re-initialization, hle_nvn.c). Command records and texture pool registrations snapshot the
// texture object (tex_snap in hle_nvn.c, mtl_reg_tex), so replay can resolve a texture the game has already finalized: Breath of the Wild records each frame's transient render targets
// (the HUD captures, the 640x360 half-resolution buffers) and finalizes their objects before it submits. Those serials went back into g_by_serial and stayed there for good, as no second
// Finalize comes: about 10 a frame, 200,000 after an hour in the first shrine. A dead serial resolves through g_ghost instead, so a record replayed again soon still finds its texture.
// So does a registered ID whose texture the game finalized (a retired registration): its view goes at the end of each submission (treg_finish_submission in nvn_mtl.m) and the next
// one resolves it again. The table was a ring of NGHOST (512) whose oldest entry went when a new one came, whatever its use: while Ocarina of Time streams an area in, or rides into
// Hyrule Field, its pools name thousands of finalized textures at once, so each resolution evicted one the next would need, whose note sent its ID to be resolved again, and the ring
// never settled (3.7 million puts in 300 frames at an area transition, frames of 100-490 ms on the submit thread; up to 43 million in a window and 10-25 fps for minutes in
// GitHub issue #2213). The table is now kept by use: each entry's last lookup or put (frame and submission) in a list from least to most recently used, and past NGHOST entries
// the least recently used goes only once it is idle (GHOST_IDLE frames or GHOST_IDLE_SUBS submissions without a use: ghost_trim), so a working set larger than NGHOST stays while
// it is used and the table is back at NGHOST once it idles. Frames, not submissions alone: that game makes about 25 submissions a frame, and a window of 16 submissions left
// 99.6 % of the evictions coming back within a frame (PR #2389)
static nvn_hmap g_tex_live = {.klen = 8};   // serial → the texture object it was initialized in (mtl_tex_release), under g_smu
// The live texture serials of each memory pool, from TextureInitialize to the Finalize that ends the texture (own_tex_live_put_locked, own_tex_end_locked): a pool's Finalize ends
// the entries of exactly the textures made on its storage (own_pool_finalize_locked). The pool is recorded at initialization, so nothing here reads the game's texture object later
// (the game may have freed it). Under g_smu
static nvn_hmap g_tex_pool = {.klen = 8};                   // serial → its pool
static nvn_hmap g_pool_tex = {.klen = sizeof(uintptr_t)};   // pool → CFMutableSetRef of its live serials (as pointer-sized values; a serial is never 0)
static void pool_tex_del(uint64_t serial) {
    void *p = nvn_hm_del(&g_tex_pool, &serial); if (!p) return;
    uintptr_t pk = (uintptr_t)p; CFMutableSetRef set = nvn_hm_get(&g_pool_tex, &pk); if (!set) return;
    CFSetRemoveValue(set, (const void *)(uintptr_t)serial);
    if (!CFSetGetCount(set)) { nvn_hm_del(&g_pool_tex, &pk); CFRelease(set); }
}
static nvn_hmap g_ghost = {.klen = 8}; static uint64_t g_ghost_puts; static _Atomic uint32_t g_ghost_n;
typedef struct ghost_use { struct ghost_use *prev, *next; uint64_t serial, frame, sub; uint8_t touched; } ghost_use;   // a ghost entry's last use (touched: re-resolved after put)
static nvn_hmap g_ghost_use = {.klen = 8};    // serial → its ghost_use: the same serials as g_ghost
static ghost_use *g_ghost_lru, *g_ghost_mru;  // the list, least recently used first
// Deferred command descriptors and persistent bindings retain a texture serial independently of the guest descriptor and the bounded recently-finalized cache
typedef struct { unsigned refs; void *object; } tex_pin;
static nvn_hmap g_tex_pins = {.klen = 8};

// Active g_treg buffer-texture roots (treg_t.view_tbuf_root): retired buffer textures stay in g_alias without g_ghost entries, so alias_take_over uses this refcount to spare
// still-registered buffer textures while reclaiming dead transient ones whose descriptor slots were overwritten. Updated under g_smu (safe under g_rmu per g_rmu → g_smu).
void own_treg_hold(const void *o, int d) {
    if (!o || !d) return;
    os_unfair_lock_lock(&g_smu);
    if (d > 0) {
        own_res_t *r = own_res_get_or_new(o);
        r->treg++;
    } else {
        own_res_t *r = own_res_get(o);
        if (r && r->treg) {
            r->treg--;
            own_res_maybe_free(o, r);
        }
    }
    os_unfair_lock_unlock(&g_smu);
}
static int treg_table_holds(const void *o) { const own_res_t *r = own_res_get(o); return r && r->treg > 0; }

int serial_table_holds(const void *o) { const own_res_t *r = own_res_get(o); return r && r->live > 0; }
int entry_holds(const void *o) { const own_res_t *r = own_res_get(o); return r && (r->live || r->ghost); }
int tex_object_pinned(id o) { const own_res_t *r = own_res_get((__bridge const void *)o); return r && r->pins > 0; }
int own_object_free(id o) { os_unfair_lock_lock(&g_smu); int r = !entry_holds((__bridge void *)o); os_unfair_lock_unlock(&g_smu); return r; }
// By address alone (no message to the object: gone_note may ask after the last reference went)
int own_holds_locked(const void *o) { return own_res_held(own_res_get(o)); }
// The objects that left their last holder, for the replay layer's view cache (own_gone_take_locked): noted where total owner holds reach zero. Past GONE_MAX the list stops and
// says so, and the taker checks everything it keeps. Under g_smu
enum { GONE_MAX = 65536 };
static const void **g_gone; static unsigned g_gone_n, g_gone_cap; static int g_gone_over;
static void gone_note(const void *o) {
    if (!o || g_gone_over || own_holds_locked(o)) return;
    if (g_gone_n == GONE_MAX) { g_gone_over = 1; return; }
    if (g_gone_n == g_gone_cap) {
        unsigned cap = g_gone_cap ? 2 * g_gone_cap : 256; const void **p = realloc(g_gone, cap * sizeof *p);
        /* r146 (03-7): sin memoria era abort(); el desbordamiento ya
         * tiene contrato (g_gone_over: el que recoge revisa todo). */
        if (!p) { g_gone_over = 1; return; }
        g_gone = p; g_gone_cap = cap;
    }
    g_gone[g_gone_n++] = o;
}
int own_gone_take_locked(const void *const **list, unsigned *n) {
    int over = g_gone_over; *list = g_gone; *n = g_gone_n; g_gone_n = 0; g_gone_over = 0;
    return over;
}

// Retirement eligibility and unified owner drop.
// - Owner table drops call own_drop_locked(o) after decrementing their hold (with defer_self_retire = 1):
//   while any live, ghost, pin, sharing, or view hold remains, own_hook_drop(o, 1) (defer_obj_unref) keeps o resident; only the ref → 0 transition calls own_hook_drop(o, 0)
//   (defer_obj_release) once (consuming any pending retire_obj so o is never dropped twice). If a direct owner drops o while only child views still hold it (direct == 0), o is
//   recorded in retire_obj so dropping the last view retires o automatically.
// - External retirements (defer_drain on NvPkg / sparse run buffers / parent textures) ask own_retire_locked(o): returns 1 if no owner hold remains, else keeps o resident (parking
//   retire_obj unless g_alias directly owns o's retirement) and returns 0. Under g_smu.
static void retire_resume(const void *o, own_res_t *r) {
    if (!r || !r->retire_obj || own_res_held(r)) return;
    void *v = r->retire_obj; r->retire_obj = NULL; g_retire_wait_n--;
    id obj = CFBridgingRelease(v);
    own_hook_drop(obj, 0);
}
int own_retire_locked(id o) {
    const void *p = (__bridge const void *)o;
    own_res_t *r = own_res_get(p);
    if (!own_res_held(r)) return 1;
    if (!r->alias_direct && !r->retire_obj) {
        r->retire_obj = (void *)CFBridgingRetain(o);
        g_retire_wait_n++;
    }
    return 0;
}
static void own_drop_locked(id o) {   // caller holds g_smu and already decremented its hold with defer_self_retire = 1
    if (!o) return;
    const void *p = (__bridge const void *)o;
    own_res_t *r = own_res_get(p);
    if (!own_res_held(r)) {
        own_res_clear_retire(r);
        own_hook_drop(o, 0);
        gone_note(p);
        own_res_maybe_free(p, r);
        return;
    }
    own_hook_drop(o, 1);
    if (!r->direct && !r->retire_obj) {
        r->retire_obj = (void *)CFBridgingRetain(o);
        g_retire_wait_n++;
    }
}
static void hold_one(const void *o, int kind, int d, int is_direct, int defer_self_retire) {
    if (!o || !d) return;
    if (d > 0) {
        own_res_t *r = own_res_get_or_new(o);
        if (is_direct) {
            r->direct++;
            if (kind == OWN_HOLD_ALIAS) {
                r->alias_direct++;
                own_res_clear_retire(r);   // g_alias now owns this object's retirement directly
            }
        }
        if (kind == OWN_HOLD_LIVE) r->live++;
        else if (kind == OWN_HOLD_GHOST) r->ghost++;
        else r->alias_held++;
        return;
    }
    own_res_t *r = own_res_get(o);
    if (!r) return;   // a slot written past these helpers (a test's table) was never counted
    if (is_direct) {
        if (r->direct) r->direct--;
        if (kind == OWN_HOLD_ALIAS && r->alias_direct) r->alias_direct--;
    }
    if (kind == OWN_HOLD_LIVE) { if (r->live) r->live--; }
    else if (kind == OWN_HOLD_GHOST) { if (r->ghost) r->ghost--; }
    else { if (r->alias_held) r->alias_held--; }
    if (!own_res_held(r)) {
        if (!defer_self_retire) {
            retire_resume(o, r);
            gone_note(o);
            own_res_maybe_free(o, r);
        }
    } else if (r->retire_obj && r->alias_direct && !r->live && !r->ghost) {
        own_res_clear_retire(r);
    }
}
// An entry holding a view holds the textures the view is of and any backing pool buffer as well, and they are counted with it: an sRGB / linear twin's serial holds a view of the
// shared texture (tex_mtl_), and a buffer or linear texture (in serials, ghosts, pins, or g_alias) holds its pool's buffer, so neither can leave the residency set while an entry
// still names it (GitHub issues #2125, #3229). A texture's parent chain and backing buffer never change, so what an entry adds it takes away.
static void own_res_hold(id o, int kind, int d, int defer_self_retire) {
    if (!o || !d) return;
    hold_one((__bridge const void *)o, kind, d, 1, defer_self_retire);
    if ([o respondsToSelector:@selector(parentTexture)]) {
        id<MTLTexture> root = (id<MTLTexture>)o;
        for (id<MTLTexture> p = root.parentTexture; p; p = p.parentTexture) {
            root = p;
            hold_one((__bridge const void *)p, kind, d, 0, 0);
        }
        if ([root respondsToSelector:@selector(buffer)] && root.buffer)
            hold_one((__bridge const void *)root.buffer, kind, d, 0, 0);
    }
}
static id view_parent(id o);
static void ghost_name_one(const void *o, uint64_t k, int add) {
    if (!o) return;
    if (add) {
        own_res_t *r = own_res_get_or_new(o);
        if (!r->ghost_serials) {
            r->ghost_serials = CFSetCreateMutable(NULL, 0, NULL);
            /* r148 (02-4): OOM al indexar un ghost era abort()
             * guest; sin indice, drop_entries/ghost_recent degradan
             * (la entrada ghost sigue en su tabla). */
            if (!r->ghost_serials) { g_ghost_index_incomplete = 1; static _Atomic int said; own_oom_log(&said, "the ghost table's index by object"); return; }
            g_ghost_names_n++;
        }
        CFSetAddValue(r->ghost_serials, (const void *)(uintptr_t)k);
    } else {
        own_res_t *r = own_res_get(o);
        if (!r || !r->ghost_serials) return;
        CFSetRemoveValue(r->ghost_serials, (const void *)(uintptr_t)k);
        if (!CFSetGetCount(r->ghost_serials)) {
            CFRelease(r->ghost_serials);
            r->ghost_serials = NULL;
            g_ghost_names_n--;
            own_res_maybe_free(o, r);
        }
    }
}
// Ghost serial k's entry names o (add) or no longer does: o and each texture it is a view of (own_res_t.ghost_serials). Called while o is still retained by the caller
static void ghost_name(uint64_t k, const void *o, int add) { for (id x = (__bridge id)o; x; x = view_parent(x)) ghost_name_one((__bridge const void *)x, k, add); }

// The sharing table. Textures shared by storage (non-packaged): key = memory pool + offset + texture description. An NVN texture object is only a descriptor; an object rebuilt over the
// same storage with the same description is the same texture; SMBW rebuilds its transient render targets on new objects every frame and never Finalizes them, so building one per serial
// leaked about 13 MB of GPU memory per frame. Textures here are kept resident by the sharing table, and when the serial table replaces / deletes them it only drops its reference
// (own_hook_drop keeping it resident), never removing them from the residency set. Entries go when their pool is finalized (own_pool_finalize_locked) or another texture takes over
// their storage (alias_take_over). Under g_smu
static nvn_hmap g_alias = {.klen = sizeof(alias_key)};
static _Atomic uint32_t g_alias_n;
// The shared textures by where their storage lies, for alias_take_over and the image families' owner lookup (own_alias_at_locked): {pool, 64 KB cell of the pool} → the entries whose
// bytes reach into that cell, each with its end. It walked g_alias's whole capacity for every texture made instead: Mario Golf: Super Rush's All-Star Summit registers 134,400 textures
// and makes about 90,000 of them as the course loads, each walk 131,072 slots with a layout and a lookup per entry of the pool, and the load had not finished after 12 minutes on one
// core. An entry lies in every cell its bytes reach, so one of 8 MB is in 128 of them. Kept by alias_put and alias_del, the only writers of g_alias's keys (an upgrade replaces a value in place)
/* r147 (03-6): dentro de cada celda la busqueda era lineal en
 * alias_index (put y del): k texturas pequenas en la misma celda
 * de 64 KiB era O(k^2) bajo g_smu. Cada celda es ahora un hash
 * clave->end+1 (end >= 0; +1 porque NULL es hueco). El orden de
 * iteracion de una celda cambia: los recorridos recogen conjuntos
 * (solapes, desalojos), no dependen del orden. Sin memoria se
 * conserva la degradacion r146: celda sin indexar, aviso unico. */
typedef struct { nvn_hmap m; } alias_cell;
static nvn_hmap g_alias_cells = {.klen = 16};
static int g_alias_cells_incomplete;   /* r148 (02-6): alguna celda sin indexar por OOM; own_check no lo cuenta como corrupcion */
static void alias_cell_each(const alias_cell *v, void (^fn)(const alias_key *k, int64_t end)) {
    for (uint32_t i = 0; i < v->m.cap; i++) if (v->m.vals[i])
        fn((const alias_key *)(const void *)(v->m.keys + (size_t)i * v->m.klen), (int64_t)((uintptr_t)v->m.vals[i] - 1));
}
/* r181 (02-10): fin saturado de un rango de alias, copiado en cinco
 * sitios (indice, solapes, take-over, muertos y chequeo); un helper
 * con la misma saturacion. off >= 0 en todos los llamantes. */
static int64_t alias_hi(int64_t off, uint64_t size) {
    return size > (uint64_t)(INT64_MAX - off) ? INT64_MAX : off + (int64_t)size;
}
static void alias_index(const alias_key *k, int add) {
    nvn_texlayout L; nvn_tex_layout(&k->d, &L);
    /* Tamaño imposible (centinela 2^62) u off cercano a INT64_MAX: end
     * desbordaba y el bucle de celdas era astronómico. 64 GB ya no cabe
     * en el dispositivo; sin indexar (add y del coinciden en el corte). */
    int64_t off = k->off;   /* r181 (02-10) */
    if (off < 0 || L.size > (1ull << 36) || (uint64_t)off > (uint64_t)INT64_MAX - L.size) return;   /* off+size aún desbordaba con size <= 64 GiB */
    int64_t end = alias_hi(off, L.size), c1 = (end > off ? end - 1 : off) >> ALIAS_CELL;
    for (int64_t c = off >> ALIAS_CELL; c <= c1; c++) {
        uint64_t ck[2] = {k->pool, (uint64_t)c}; alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
        if (add) {
            if (v && nvn_hm_get(&v->m, k)) continue;
            if (!v) {
                v = calloc(1, sizeof *v);
                if (v) { v->m.klen = sizeof(alias_key); if (nvn_hm_put(&g_alias_cells, ck, v) == v) { free(v); v = NULL; } }
                if (!v) { g_alias_cells_incomplete = 1; static _Atomic int said; if (!__atomic_load_n(&said, __ATOMIC_RELAXED) && !__atomic_exchange_n(&said, 1, __ATOMIC_RELAXED))   /* r162 (02-5): exchange por celda fallida repetida, cargar primero (idem abajo, dirty y gpu_lost GL/VK) */ dm_log("[dm] [RED] [nvn-mtl] no memory for the texture sharing cells; a cell goes unindexed"); continue; }
            }
            nvn_hm_put(&v->m, k, (void *)((uintptr_t)end + 1));
            if (!nvn_hm_get(&v->m, k)) { g_alias_cells_incomplete = 1; static _Atomic int said; if (!__atomic_load_n(&said, __ATOMIC_RELAXED) && !__atomic_exchange_n(&said, 1, __ATOMIC_RELAXED))   /* r162 (02-5) */ dm_log("[dm] [RED] [nvn-mtl] no memory for the texture sharing cells; a cell goes unindexed"); }
        } else if (v && nvn_hm_del(&v->m, k) && !v->m.n) {
            nvn_hm_del(&g_alias_cells, ck); free(v->m.keys); free(v->m.vals); free(v);
        }
    }
}
/* Recorre las celdas de [lo,hi) de un pool sin iterar el span entero:
 * un MapVirtual guest gigantesco iteraba miles de millones de celdas
 * vacías bajo g_smu. Si el span supera las celdas existentes, se
 * iteran las existentes filtrando por pool y rango (la lógica de
 * primera celda compartida de cada cuerpo deduplica igual). */
static void alias_cells_each(uint64_t pool, int64_t lo, int64_t hi, void (^fn)(int64_t c, const alias_cell *v)) {
    if (hi <= lo) return;
    if (lo < 0) lo = 0;
    int64_t c0 = lo >> ALIAS_CELL, c1 = (hi - 1) >> ALIAS_CELL;
    if ((uint64_t)(c1 - c0) <= (uint64_t)g_alias_cells.n + 64) {
        for (int64_t c = c0; c <= c1; c++) {
            uint64_t ck[2] = {pool, (uint64_t)c};
            const alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
            if (v) fn(c, v);
        }
        return;
    }
    for (uint32_t i = 0; i < g_alias_cells.cap; i++) {
        const alias_cell *v = g_alias_cells.vals[i];
        if (!v) continue;
        uint64_t ck[2]; memcpy(ck, g_alias_cells.keys + (size_t)i * 16, 16);
        if (ck[0] != pool) continue;
        int64_t c = (int64_t)ck[1];
        if (c < c0 || c > c1) continue;
        fn(c, v);
    }
}
static nvn_hmap g_alias_seen = {.klen = sizeof(alias_key)};   // key → packed (frame, sub) of its last lookup or creation (alias_seen_pack; alias_take_over spares entries looked up lately)
_Static_assert(sizeof(uintptr_t) >= 8, "g_alias_seen packs (frame, sub) into a 64-bit value");
static inline void *alias_seen_pack(uint64_t frame, uint64_t sub) {
    return (void *)(uintptr_t)((1ull << 63) | ((frame & 0x7fffffffull) << 32) | (sub & 0xffffffffull));
}
static inline uint32_t alias_seen_sub(uintptr_t v) { return (uint32_t)v; }
static inline uint32_t alias_seen_frame(uintptr_t v) { return (uint32_t)((v >> 32) & 0x7fffffffull); }
static nvn_hmap g_alias_pool = {.klen = 8};                   // pool → malloc'ed nvn_hmap of that pool's alias_keys, so own_pool_finalize_locked avoids scanning g_alias
static uint64_t g_alias_evicted, g_alias_taken, g_alias_pool_entries, g_alias_looks;   // shared textures evicted on pool Finalize / when another texture took over their storage, serial entries that went with their pool, and entries takeovers looked at, in total (the memory report)
static int g_alias_pool_incomplete;   /* r147 (02-7): indice por pool incompleto por OOM; finalize escanea g_alias */
static void alias_pool_add(const alias_key *k) {
    uint64_t pk = k->pool;
    nvn_hmap *pm = nvn_hm_get(&g_alias_pool, &pk);
    if (!pm) {
        pm = calloc(1, sizeof *pm);
        /* r147 (02-7): pools/texturas guest sin fin era abort()
         * por OOM al crear el indice del pool. Sin indice la
         * entrada sigue en g_alias y own_pool_finalize_locked
         * la encuentra escaneando g_alias (bandera de abajo);
         * degradar sin esa bandera dejaria entradas rancias tras
         * el finalize y la textura equivocada al reusar la
         * direccion del pool. Tambien se comprueba que los put
         * quedaron guardados (r146: put sin memoria no guarda). */
        if (!pm) { g_alias_pool_incomplete = 1; return; }
        pm->klen = sizeof(alias_key);
        nvn_hm_put(&g_alias_pool, &pk, pm);
        if (nvn_hm_get(&g_alias_pool, &pk) != pm) { free(pm); g_alias_pool_incomplete = 1; return; }
    }
    nvn_hm_put(pm, k, (void *)1);
    if (!nvn_hm_get(pm, k)) g_alias_pool_incomplete = 1;
}
static void alias_pool_del(const alias_key *k) {
    uint64_t pk = k->pool;
    nvn_hmap *pm = nvn_hm_get(&g_alias_pool, &pk);
    if (!pm) return;
    nvn_hm_del(pm, k);
    if (!pm->n) {
        nvn_hm_del(&g_alias_pool, &pk);
        free(pm->keys); free(pm->vals); free(pm);
    }
}
int own_shared_locked(id o) { const own_res_t *r = own_res_get((__bridge const void *)o); return r && r->alias_direct > 0; }
int own_keeps_locked(id o) { const own_res_t *r = own_res_get((__bridge const void *)o); return r && (r->pins > 0 || r->alias_direct > 0); }
static void alias_seen(const alias_key *k, uint64_t frame, uint64_t sub) {
    nvn_hm_put(&g_alias_seen, k, alias_seen_pack(frame, sub));
}
static int alias_recent_window_locked(const alias_key *k, uint64_t frame, uint64_t sub, uint32_t idle_frames) {
    if (!idle_frames) return 0;
    uintptr_t packed = (uintptr_t)nvn_hm_get(&g_alias_seen, k);
    if (!packed) return 0;
    uint32_t df = ((uint32_t)frame - alias_seen_frame(packed)) & 0x7fffffffu;
    uint32_t ds = (uint32_t)sub - alias_seen_sub(packed);
    return df < idle_frames && ds < ALIAS_IDLE_SUBS;
}
static int alias_recent_locked(const alias_key *k, uint64_t frame, uint64_t sub) {
    return alias_recent_window_locked(k, frame, sub, ALIAS_IDLE);
}
// An active finalized (ghost) texture stays in g_ghost and updates g_ghost_use via own_resolve_ref / own_ghost_touch_batch without touching g_alias_seen.
// Check own_res_t.ghost_serials / g_ghost_use so alias_take_over_span spares recently re-used ghosts (touched == 1) while still evicting idle ghosts. Caller holds g_smu.
typedef struct { uint64_t frame, sub; int hit; } ghost_rec_ctx;
static void ghost_recent_one(const void *v, void *c) {
    ghost_rec_ctx *x = c;
    if (x->hit) return;
    uint64_t ser = (uint64_t)(uintptr_t)v;
    const ghost_use *u = nvn_hm_get(&g_ghost_use, &ser);
    if (!u || !u->touched) return;
    if (x->frame - u->frame < ALIAS_IDLE && x->sub - u->sub < ALIAS_IDLE_SUBS) x->hit = 1;
}
static int ghost_recent_locked(const void *val, uint64_t frame, uint64_t sub) {
    if (!g_ghost_names_n || !val) return 0;
    const own_res_t *r = own_res_get(val);
    if (!r || !r->ghost_serials) return 0;
    ghost_rec_ctx c = {frame, sub, 0};
    CFSetApplyFunction(r->ghost_serials, ghost_recent_one, &c);
    return c.hit;
}
// The sharing table's two writers: an entry goes in and out with its cells (alias_index), its ownership record (own_res_hold) and its last lookup (g_alias_seen).
// A removed texture drops through own_drop_locked (retiring only when its last owner hold leaves). Caller holds g_smu
static int alias_del(const alias_key *k) {
    void *old = nvn_hm_del(&g_alias, k);
    if (!old) return 0;
    atomic_store_explicit(&g_alias_n, g_alias.n, memory_order_relaxed);
    alias_index(k, 0); alias_pool_del(k); nvn_hm_del(&g_alias_seen, k);
    id o = CFBridgingRelease(old);
    own_res_hold(o, OWN_HOLD_ALIAS, -1, 1);
    own_drop_locked(o);
    return 1;
}
static void alias_put(const alias_key *k, id o, uint64_t frame, uint64_t seen) {
    id prev = hm_get_id(&g_alias, k);
    if (prev == o) { if (seen) alias_seen(k, frame, seen); return; }
    own_res_hold(o, OWN_HOLD_ALIAS, 1, 0);   // increment before removing prev so a shared backing buffer never transiently drops to 0
    if (prev) alias_del(k);
    hm_put_id(&g_alias, k, o);
    /* r148 (02-2): put sin memoria no guarda (clave nueva, tabla
     * llena): el conteo quedaba subido sin entrada y el indice por
     * celdas/pool apuntaba a una clave que g_alias no tiene. Sin
     * entrada no hay indice; se deshace el hold. */
    if (hm_get_id(&g_alias, k) != o) {
        static _Atomic int said; own_oom_log(&said, "the sharing table entry");
        own_res_hold(o, OWN_HOLD_ALIAS, -1, 0);
        return;
    }
    atomic_store_explicit(&g_alias_n, g_alias.n, memory_order_relaxed); alias_index(k, 1); alias_pool_add(k); if (seen) alias_seen(k, frame, seen);
}
id own_alias_get_locked(const alias_key *k) { return hm_get_id(&g_alias, k); }
id own_alias_peek(const alias_key *k) { os_unfair_lock_lock(&g_smu); id o = hm_get_id(&g_alias, k); os_unfair_lock_unlock(&g_smu); return o; }
int own_alias_has_any_locked(const alias_key *k, const uint8_t *twins) {
    if (!k || !k->pool) return 0;
    int ok = nvn_hm_get(&g_alias, k) != NULL;
    if (!ok && twins) {
        alias_key tk; memcpy(&tk, k, sizeof tk);
        for (int j = 0; j < 4 && twins[j] && !ok; j++) {
            tk.d.format = twins[j];
            ok = nvn_hm_get(&g_alias, &tk) != NULL;
        }
    }
    return ok;
}
int own_alias_has_any(const alias_key *k, const uint8_t *twins) {
    if (!k || !k->pool) return 0;
    os_unfair_lock_lock(&g_smu);
    int ok = own_alias_has_any_locked(k, twins);
    os_unfair_lock_unlock(&g_smu);
    return ok;
}
int own_alias_overlaps_locked(const alias_key *nk) {
    if (!nk || !nk->pool || nk->off < 0) return 0;
    nvn_texlayout L; nvn_tex_layout(&nk->d, &L);
    if (!L.size) return 0;
    int64_t lo = nk->off, hi = alias_hi(lo, L.size);   /* r181 (02-10) */
    if (hi <= lo) return 0;
    __block int hit = 0;
    alias_cells_each(nk->pool, lo, hi, ^(int64_t c, const alias_cell *v) {
        alias_cell_each(v, ^(const alias_key *k, int64_t end) {
            if (hit || k->off >= hi || end <= lo) return;
            if (c != (k->off > lo ? k->off : lo) >> ALIAS_CELL) return;
            if (!memcmp(k, nk, sizeof *k)) return;
            if (nvn_hm_get(&g_alias, k)) hit = 1;
        });
    });
    return hit;
}
int own_alias_overlaps(const alias_key *nk) {
    if (!nk || !nk->pool || nk->off < 0) return 0;
    os_unfair_lock_lock(&g_smu);
    int hit = own_alias_overlaps_locked(nk);
    os_unfair_lock_unlock(&g_smu);
    return hit;
}
void own_alias_put_locked(const alias_key *k, id o, uint64_t seen) { alias_put(k, o, own_hook_frame(), seen); }
int own_alias_del_locked(const alias_key *k) { return alias_del(k); }
static void drop_entries_naming_locked(CFSetRef gone, int live, int ghost, uint64_t **serials, uint32_t *nserials);
// A new shared texture takes over storage: entries of the same pool whose storage overlaps the new texture's under another description go, unless a live texture object still resolves
// to them (an object rebuilt over the same storage with the same description must keep finding it: SMBW's transient render targets) or a lookup found them in the last ALIAS_IDLE frames
// (and ALIAS_IDLE_SUBS submissions; frames rather than 16 submissions alone because games like Ocarina of Time submit ~25 times per frame, so 16 submissions was less than one frame and
// transient targets sharing scratch storage evicted and re-allocated each other every frame). On NVN the memory now belongs to the new texture; the old private Metal texture only held a
// copy nothing can name again. Any finalized (ghost) serial entries naming the evicted textures (or views of them) go too (drop_entries_naming_locked, each emitting own_note(serial))
// so the evicted textures are retired once the in-flight submission completes instead of staying pinned in g_retire_wait, and ser_sync/pool_walk invalidate only those IDs without
// dropping unrelated retired views. Caller holds g_smu
static uint32_t alias_take_over_span(uint64_t pool, int64_t lo, int64_t hi, const alias_key *skip_key, int skip_buf_treg, id<MTLHeap> same_heap, uint64_t frame, uint64_t sub) {
    if (!g_alias.n || hi <= lo) return 0;
    __block uint32_t n = 0, cap = 16, same_heap_kept = 0; alias_key stack_ks[16]; __block alias_key *ks = stack_ks;
    alias_cells_each(pool, lo, hi, ^(int64_t c, const alias_cell *v) {   // the entries whose storage reaches into this one's cells (alias_index)
        alias_cell_each(v, ^(const alias_key *k, int64_t end) {
            if (k->off >= hi || end <= lo) return;
            // An entry is indexed in every cell its storage reaches, so it is met in each cell of the overlap: it is looked at in the first one alone. Looked at in each, an entry
            // spared (looked up lately, or held) cost a key compare and two hash lookups per 64 KB cell: a 16 MB render target made again over storage that others share
            // repeated that hundreds of times per new texture (Ocarina of Time, iPhone 17 and Mac: alias_take_over 6% of the submit thread's busy time)
            if (c != (k->off > lo ? k->off : lo) >> ALIAS_CELL) return;
            if (skip_key && !memcmp(k, skip_key, sizeof *k)) return;
            g_alias_looks++;
            void *val = nvn_hm_get(&g_alias, k); if (!val) return;
            // Sibling textures placed in the same MTLHeap (image_texture resolution families, pair_texture MSAA pairs) share one backing allocation: evicting them frees 0 bytes.
            if (same_heap && same_heap_kept < 32 && [(__bridge id)val conformsToProtocol:@protocol(MTLTexture)] && ((__bridge id<MTLTexture>)val).heap == same_heap) {
                same_heap_kept++;
                return;
            }
            // Buffer textures are zero-copy views over the pool's MTLBuffer with no private copy, so overlapping buffer textures still registered in g_treg legitimately coexist
            // while dead transient ones whose descriptor slots were overwritten remain reclaimable once idle.
            if (alias_recent_locked(k, frame, sub) || serial_table_holds(val) || ghost_recent_locked(val, frame, sub) ||
                (skip_buf_treg && k->d.target == NVN_TEXTURE_TARGET_BUFFER && treg_table_holds(val))) return;
            if (n == cap) {
                /* r160 (02-6): doblado uint32 sin guarda, como los
                 * seis sitios de r159 (02-5); sin sitio, desalojo
                 * parcial de lo recogido. Tamano en size_t. */
                if (cap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the taken-over shared textures"); return; }
                uint32_t ncap = cap * 2;
                alias_key *nk = ks == stack_ks ? malloc((size_t)ncap * sizeof *nk) : realloc(ks, (size_t)ncap * sizeof *nk);
                /* r148 (02-4): OOM desalojando era abort() guest;
                 * desalojo parcial de lo recogido, registrado. */
                if (!nk) { static _Atomic int said; own_oom_log(&said, "the taken-over shared textures"); return; }
                if (ks == stack_ks) memcpy(nk, stack_ks, n * sizeof *nk);
                ks = nk; cap = ncap;
            }
            ks[n++] = *k;
        });
    });
    if (!n) return 0;
    uint32_t nsers = 0;
    if (g_ghost_names_n) {
        CFMutableSetRef gone = CFSetCreateMutable(NULL, (CFIndex)n, NULL);
        if (!gone) { static _Atomic int said; own_oom_log(&said, "the taken-over shared textures"); }
        else {
            for (uint32_t j = 0; j < n; j++) {
                void *val = nvn_hm_get(&g_alias, &ks[j]);
                if (val) CFSetAddValue(gone, val);
            }
            if (CFSetGetCount(gone)) {
                uint64_t *sers = NULL;
                drop_entries_naming_locked(gone, 0, 1, &sers, &nsers);
                free(sers);
            }
            CFRelease(gone);
        }
    }
    int dropped_held_buf = 0;
    for (uint32_t j = 0; j < n; j++) {
        if (ks[j].d.target == NVN_TEXTURE_TARGET_BUFFER) {
            void *val = nvn_hm_get(&g_alias, &ks[j]);
            if (val && treg_table_holds(val)) dropped_held_buf = 1;
        }
        alias_del(&ks[j]);
    }
    if (ks != stack_ks) free(ks);
    if (dropped_held_buf) own_epoch();   // retired buffer-texture registrations live in g_alias without g_ghost entries
    else if (!nsers) own_note(0);
    g_alias_taken += n;
    return n;
}
static uint32_t alias_take_over(const alias_key *nk, id<MTLHeap> same_heap, uint64_t frame, uint64_t sub) {
    if (!nk || nk->off < 0) return 0;   /* off negativo ponía hi=INT64_MAX y desalojaba todo el pool; overlaps/index ya lo rechazan */
    nvn_texlayout L; nvn_tex_layout(&nk->d, &L);
    if (!L.size) return 0;
    int64_t off = nk->off, hi = alias_hi(off, L.size);   /* r181 (02-10) */
    return alias_take_over_span(nk->pool, off, hi, nk, nk->d.target == NVN_TEXTURE_TARGET_BUFFER, same_heap, frame, sub);
}
uint32_t own_alias_take_over_range(const void *pool, int64_t lo, int64_t hi) {
    if (!pool || lo < 0 || hi <= lo || !atomic_load_explicit(&g_alias_n, memory_order_relaxed)) return 0;
    os_unfair_lock_lock(&g_smu);
    uint32_t n = alias_take_over_span((uint64_t)(uintptr_t)pool, lo, hi, NULL, 1, nil, own_hook_frame(), own_hook_submission());
    os_unfair_lock_unlock(&g_smu);
    return n;
}
int own_alias_touch_serial_locked(uint64_t serial, const alias_key *k, const uint8_t *twins) {
    if (!k) return 0;
    const void *o = nvn_hm_get(&g_by_serial, &serial);
    if (!o) return 0;
    id root = (__bridge id)o;
    for (id p = view_parent(root); p; p = view_parent(p)) root = p;
    const void *r = (__bridge const void *)root;
    if (nvn_hm_get(&g_alias, k) == r) { alias_seen(k, own_hook_frame(), own_hook_submission()); return 1; }
    if (twins) {
        alias_key tk; memcpy(&tk, k, sizeof tk);
        for (int j = 0; j < 4 && twins[j]; j++) {
            tk.d.format = twins[j];
            if (nvn_hm_get(&g_alias, &tk) == r) { alias_seen(&tk, own_hook_frame(), own_hook_submission()); return 1; }
        }
    }
    return 0;
}
uint32_t own_alias_take_over_locked(const alias_key *k) { return alias_take_over(k, nil, own_hook_frame(), own_hook_submission()); }
void own_alias_at_locked(const void *pool, int64_t off, void (^fn)(const alias_key *k, id o)) {
    uint64_t ck[2] = {(uint64_t)(uintptr_t)pool, (uint64_t)(off >> ALIAS_CELL)}; const alias_cell *cell = nvn_hm_get(&g_alias_cells, ck);   // every entry at this offset lies in its cell
    if (cell) alias_cell_each(cell, ^(const alias_key *k, int64_t end) {
        (void)end; if (k->off != off) return;
        id o = hm_get_id(&g_alias, k); if (o) fn(k, o);
    });
}
void own_alias_each_locked(void (^fn)(const alias_key *k, id o)) {
    for (uint32_t i = 0; i < g_alias.cap; i++) if (g_alias.vals[i]) fn((const alias_key *)(const void *)(g_alias.keys + (size_t)i * g_alias.klen), (__bridge id)g_alias.vals[i]);
}
own_alias_stats own_alias_stats_locked(void) { return (own_alias_stats){.n = g_alias.n, .cap = g_alias.cap, .cells = g_alias_cells.n, .evicted = g_alias_evicted, .taken = g_alias_taken, .pool_entries = g_alias_pool_entries, .looks = g_alias_looks}; }

static void prog_retired_clear_unpinned(uint64_t serial);
const void *own_live_ref_locked(uint64_t k) { return nvn_hm_get(&g_by_serial, &k); }
const void *own_live_ref(uint64_t k) { os_unfair_lock_lock(&g_smu); const void *o = nvn_hm_get(&g_by_serial, &k); os_unfair_lock_unlock(&g_smu); return o; }
void serial_put(uint64_t k, id o) {
    os_unfair_lock_lock(&g_smu);
    id old = hm_get_id(&g_by_serial, &k);
    own_res_hold(o, OWN_HOLD_LIVE, 1, 0);
    hm_put_id(&g_by_serial, &k, o);
    /* r148 (02-2): put no guardado (clave nueva sin memoria): no
     * soltar el viejo ni dejar el conteo subido sin entrada. */
    if (hm_get_id(&g_by_serial, &k) != o) {
        static _Atomic int said; own_oom_log(&said, "the serial table entry");
        own_res_hold(o, OWN_HOLD_LIVE, -1, 0);
        own_note(k); atomic_fetch_add(&g_prog_ser_gen, 1);
        os_unfair_lock_unlock(&g_smu);
        prog_retired_clear_unpinned(k);
        return;
    }
    if (old) { own_res_hold(old, OWN_HOLD_LIVE, -1, 1); own_drop_locked(old); }
    own_note(k); atomic_fetch_add(&g_prog_ser_gen, 1);
    os_unfair_lock_unlock(&g_smu);
    prog_retired_clear_unpinned(k);
}
static void live_del_locked(uint64_t k) {
    id old = hm_get_id(&g_by_serial, &k);
    if (old) { own_res_hold(old, OWN_HOLD_LIVE, -1, 1); own_drop_locked(old); hm_del_id(&g_by_serial, &k); own_note(k); atomic_fetch_add(&g_prog_ser_gen, 1); }
}
void serial_del(uint64_t k) { os_unfair_lock_lock(&g_smu); live_del_locked(k); os_unfair_lock_unlock(&g_smu); }
void prog_serial_put(uint64_t k, id o) {
    os_unfair_lock_lock(&g_smu);
    id old = hm_get_id(&g_by_serial, &k);
    own_res_hold(o, OWN_HOLD_LIVE, 1, 0);
    hm_put_id(&g_by_serial, &k, o);
    if (hm_get_id(&g_by_serial, &k) != o) {   /* r148 (02-2): idem serial_put */
        static _Atomic int said; own_oom_log(&said, "the program serial entry");
        own_res_hold(o, OWN_HOLD_LIVE, -1, 0);
        atomic_fetch_add(&g_prog_ser_gen, 1);
        os_unfair_lock_unlock(&g_smu);
        prog_retired_clear_unpinned(k);
        return;
    }
    if (old) { own_res_hold(old, OWN_HOLD_LIVE, -1, 1); own_drop_locked(old); }
    atomic_fetch_add(&g_prog_ser_gen, 1);
    os_unfair_lock_unlock(&g_smu);
    prog_retired_clear_unpinned(k);
}
void prog_serial_del(uint64_t k) {
    os_unfair_lock_lock(&g_smu);
    id old = hm_get_id(&g_by_serial, &k);
    if (old) { own_res_hold(old, OWN_HOLD_LIVE, -1, 1); own_drop_locked(old); hm_del_id(&g_by_serial, &k); atomic_fetch_add(&g_prog_ser_gen, 1); }
    os_unfair_lock_unlock(&g_smu);
}
id own_ext_take(uint64_t k) {   // not retired through the deferred-release queue, which only NVN submissions drain: the present path retires it (mtl_ext_tex_release)
    os_unfair_lock_lock(&g_smu);
    void *v = nvn_hm_del(&g_by_serial, &k); id o = v ? CFBridgingRelease(v) : nil;
    if (o) {
        own_res_clear_retire(own_res_get((__bridge const void *)o));
        own_res_hold(o, OWN_HOLD_LIVE, -1, 0);
        own_note(k);
    }
    os_unfair_lock_unlock(&g_smu);
    return o;
}

void own_tex_live_put_locked(const tex_t *t) {
    if (!t || !t->serial) return;   /* r123 (03-1): nulo/serial 0 entraba como valor NULL en el set del pool */
    nvn_hm_put(&g_tex_live, &t->serial, (void *)t);
    /* r148 (02-3): puts sin comprobar y ODIE por OOM al indexar
     * texturas guest; sin indice el finalize del pool no encuentra
     * la textura (degradado registrado), no abort(). */
    if (nvn_hm_get(&g_tex_live, &t->serial) != (void *)t) { static _Atomic int said; own_oom_log(&said, "the live texture index"); }
    pool_tex_del(t->serial);
    if (!t->pool) return;
    uintptr_t pk = (uintptr_t)t->pool; CFMutableSetRef set = nvn_hm_get(&g_pool_tex, &pk);
    if (!set) {
        set = CFSetCreateMutable(NULL, 0, NULL);
        if (!set) { static _Atomic int said; own_oom_log(&said, "the pool's texture index"); return; }
        nvn_hm_put(&g_pool_tex, &pk, (void *)set);
        if (nvn_hm_get(&g_pool_tex, &pk) != (void *)set) { CFRelease(set); static _Atomic int said; own_oom_log(&said, "the pool's texture index"); return; }
    }
    // NOLINTNEXTLINE(clang-analyzer-osx.cocoa.RetainCount): g_pool_tex owns set until pool_tex_del or own_pool_finalize_locked releases it.
    CFSetAddValue(set, (const void *)(uintptr_t)t->serial); nvn_hm_put(&g_tex_pool, &t->serial, (void *)t->pool);
    if (nvn_hm_get(&g_tex_pool, &t->serial) != (void *)t->pool) {
        CFSetRemoveValue(set, (const void *)(uintptr_t)t->serial);
        if (!CFSetGetCount(set)) { nvn_hm_del(&g_pool_tex, &pk); CFRelease(set); }
        static _Atomic int said; own_oom_log(&said, "the texture's pool index");
    }
}
int own_tex_live_locked(uint64_t serial) { return nvn_hm_get(&g_tex_live, &serial) != NULL; }
int own_tex_live(uint64_t serial) { os_unfair_lock_lock(&g_smu); int r = own_tex_live_locked(serial); os_unfair_lock_unlock(&g_smu); return r; }
int own_tex_end_locked(tex_t *t) {
    // NVNtexture is plain data, and engines finalize copies of it (Breath of the Wild about 100 a frame, Ocarina of Time every few frames, for textures whose own object lives on). A copy's Finalize ends
    // only the copy. Taken for the texture's end, it deleted the host texture, which the next read made and uploaded again: with a pool walk touching every ID (pool_gpu), 5,500 uploads and 500 MB to 1 GB
    // a frame in Ocarina of Time's Kokiri Forest, the batches' memory held until they retired. If the object the texture was initialized in no longer holds it (the game moved it), this was the last one
    const tex_t *own = nvn_hm_get(&g_tex_live, &t->serial);
    if (own && own != t) {   // read through the kernel: the game may have freed and unmapped that object
        tex_t seen; vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)own, sizeof seen, (vm_address_t)(uintptr_t)&seen, &got) == KERN_SUCCESS && got == sizeof seen && seen.magic == MAGIC('T', 'E', 'X', 0) && seen.serial == t->serial) return -1;
    }
    pool_tex_del(t->serial);
    return nvn_hm_del(&g_tex_live, &t->serial) != NULL;
}

static void tex_pin_set(tex_pin *pin, id object) {   // g_smu held
    id old = (__bridge id)pin->object; if (old == object) return;
    void *old_ref = pin->object;
    if (object) {
        pin->object = (void *)CFBridgingRetain(object);
        own_res_t *r = own_res_get_or_new(pin->object);
        r->pins++;
        own_res_hold(object, OWN_HOLD_LIVE, 1, 0);
    } else {
        pin->object = NULL;
    }
    if (old_ref) {
        own_res_t *r = own_res_get(old_ref);
        if (r && r->pins) r->pins--;
        own_res_hold(old, OWN_HOLD_LIVE, -1, 1);
        own_drop_locked(old);
        CFRelease(old_ref);
    }
}
void mtl_tex_pin(uint64_t serial) {
    if (!serial) return; os_unfair_lock_lock(&g_smu);
    tex_pin *pin = nvn_hm_get(&g_tex_pins, &serial);
    /* r148 (02-3): OOM/put no guardado era abort() o pin huerfano
     * con refs subidos que el unpin nunca encontraba (fuga y
     * retencion perdida); sin pin, registrado. */
    if (!pin) {
        pin = calloc(1, sizeof *pin);
        if (!pin) { static _Atomic int said; own_oom_log(&said, "texture retention"); os_unfair_lock_unlock(&g_smu); return; }
        nvn_hm_put(&g_tex_pins, &serial, pin);
        if (nvn_hm_get(&g_tex_pins, &serial) != pin) { free(pin); static _Atomic int said; own_oom_log(&said, "texture retention"); os_unfair_lock_unlock(&g_smu); return; }
    }
    if (pin->refs < UINT_MAX) pin->refs++;   /* r145 (02-6): envolver a 0 soltaba el pin con referencias vivas; saturado, el unpin no lo libera */
    if (!pin->object) { id o = hm_get_id(&g_by_serial, &serial); if (!o) o = hm_get_id(&g_ghost, &serial); tex_pin_set(pin, o); }
    os_unfair_lock_unlock(&g_smu);
}
void mtl_tex_unpin(uint64_t serial) {
    if (!serial) return; os_unfair_lock_lock(&g_smu); tex_pin *pin = nvn_hm_get(&g_tex_pins, &serial);
    if (pin && pin->refs < UINT_MAX && !--pin->refs) { nvn_hm_del(&g_tex_pins, &serial); tex_pin_set(pin, nil); free(pin); }   /* r145 (02-6) */
    os_unfair_lock_unlock(&g_smu);
}
// The ghost table's order of use. Caller holds g_smu
static void use_unlink(ghost_use *u) {
    if (u->prev) u->prev->next = u->next; else g_ghost_lru = u->next;
    if (u->next) u->next->prev = u->prev; else g_ghost_mru = u->prev;
    u->prev = u->next = NULL;
}
static void ghost_used(uint64_t k, int touch) {   // a lookup (touch=1) or a put (touch=0) of k's ghost entry: stamped, and the most recently used
    ghost_use *u = nvn_hm_get(&g_ghost_use, &k);
    /* r148 (02-3): OOM era abort(); put no guardado enlazaba un
     * registro que ghost_del_locked no desenlaza (cabeza LRU
     * atascada y poda sin avanzar). Sin registro: la entrada ghost
     * no se poda, degradado registrado. */
    if (!u) {
        u = calloc(1, sizeof *u);
        if (!u) { g_ghost_index_incomplete = 1; static _Atomic int said; own_oom_log(&said, "the ghost table"); return; }
        u->serial = k; nvn_hm_put(&g_ghost_use, &k, u);
        if (nvn_hm_get(&g_ghost_use, &k) != u) { free(u); g_ghost_index_incomplete = 1; static _Atomic int said; own_oom_log(&said, "the ghost table"); return; }
    }
    else if (u != g_ghost_mru) use_unlink(u);
    u->frame = own_hook_frame(); u->sub = own_hook_submission();
    u->touched = touch ? 1 : 0;
    if (u != g_ghost_mru) { u->prev = g_ghost_mru; if (g_ghost_mru) g_ghost_mru->next = u; else g_ghost_lru = u; g_ghost_mru = u; }
}
static void ghost_del_locked(uint64_t k, int evicted) {   // k's ghost entry goes with its place in the list; the serial resolves anew (a note)
    ghost_use *u = nvn_hm_del(&g_ghost_use, &k); if (u) { use_unlink(u); free(u); }
    id old = hm_get_id(&g_ghost, &k); if (!old) return;
    ghost_name(k, (__bridge void *)old, 0);
    own_res_hold(old, OWN_HOLD_GHOST, -1, 1);
    own_drop_locked(old);
    hm_del_id(&g_ghost, &k);
    atomic_store_explicit(&g_ghost_n, g_ghost.n, memory_order_relaxed);
    own_note_flags(k, evicted ? OWN_NOTE_GHOST_EVICT : 0);
}
// Idle entries past NGHOST go, least recently used first, at most `budget` of them; the first entry in use ends the walk (every one after it was used later)
static void ghost_trim(unsigned budget) {
    uint64_t frame = own_hook_frame(), sub = own_hook_submission();
    for (; budget && g_ghost.n > NGHOST && g_ghost_lru; budget--) {
        const ghost_use *u = g_ghost_lru;
        if (frame - u->frame < GHOST_IDLE && sub - u->sub < GHOST_IDLE_SUBS) break;
        ghost_del_locked(u->serial, 1);
    }
}
void own_ghost_trim(void) { os_unfair_lock_lock(&g_smu); ghost_trim(GHOST_TRIM); os_unfair_lock_unlock(&g_smu); }
int own_ghost_any(void) { return atomic_load_explicit(&g_ghost_n, memory_order_relaxed) != 0; }
int own_ghost_over_cap(void) { return atomic_load_explicit(&g_ghost_n, memory_order_relaxed) > NGHOST; }
void own_ghost_touch_batch(const uint64_t *serials, size_t n) {
    if (!n || !serials || !own_ghost_any()) return;   /* r123 (03-1) */
    os_unfair_lock_lock(&g_smu);
    if (g_ghost.n) {
        for (size_t i = 0; i < n; i++) {
            uint64_t k = serials[i];
            if (k && nvn_hm_get(&g_ghost, &k)) ghost_used(k, 1);
        }
    }
    os_unfair_lock_unlock(&g_smu);
}
const void *own_ghost_ref_locked(uint64_t k) { return g_ghost.n ? nvn_hm_get(&g_ghost, &k) : NULL; }
void own_ghost_each_locked(void (^fn)(uint64_t serial, id o)) {
    if (!fn || !g_ghost.n) return;   /* r123 (03-1) */
    for (uint32_t i = 0; i < g_ghost.cap; i++) {
        if (!g_ghost.vals[i]) continue;
        uint64_t k; memcpy(&k, g_ghost.keys + (size_t)i * 8, 8); fn(k, (__bridge id)g_ghost.vals[i]);
    }
}
const void *own_resolve_ref(uint64_t k) {
    os_unfair_lock_lock(&g_smu); const void *o = nvn_hm_get(&g_by_serial, &k);
    if (!o && g_ghost.n && (o = nvn_hm_get(&g_ghost, &k))) ghost_used(k, 1);
    if (!o) { tex_pin *pin = nvn_hm_get(&g_tex_pins, &k); if (pin) o = pin->object; }
    os_unfair_lock_unlock(&g_smu); return o;
}
const void *own_peek_ref_locked(uint64_t k) {
    const void *o = nvn_hm_get(&g_by_serial, &k);
    if (!o && g_ghost.n) o = nvn_hm_get(&g_ghost, &k);
    if (!o) { tex_pin *pin = nvn_hm_get(&g_tex_pins, &k); if (pin) o = pin->object; }
    return o;
}
const void *own_peek_ref(uint64_t k) {
    os_unfair_lock_lock(&g_smu); const void *o = own_peek_ref_locked(k);
    os_unfair_lock_unlock(&g_smu); return o;
}
static void tex_put_locked(uint64_t k, id o) {   // serials from 2^62 up are external textures (mtl_ext_tex), never initialized by the game
    nvn_hmap *m = k >= (1ull << 62) || nvn_hm_get(&g_tex_live, &k) ? &g_by_serial : &g_ghost;
    int ghost = m == &g_ghost;   /* r168 (02-7): m == &g_ghost comparado en cada paso del put */
    int kind = ghost ? OWN_HOLD_GHOST : OWN_HOLD_LIVE;
    id old = hm_get_id(m, &k);
    if (!old && ghost) g_ghost_puts++;
    if (old && ghost) ghost_name(k, (__bridge void *)old, 0);
    own_res_hold(o, kind, 1, 0);
    if (ghost) ghost_name(k, (__bridge void *)o, 1);
    hm_put_id(m, &k, o);
    /* r148 (02-2): put no guardado: deshacer hold e indice ghost,
     * no soltar el viejo ni crear registro de uso para una entrada
     * ghost que no existe (el pin si retiene el objeto). */
    if (hm_get_id(m, &k) != o) {
        static _Atomic int said; own_oom_log(&said, "the texture serial entry");
        if (ghost) {
            ghost_name(k, (__bridge void *)o, 0);
            if (old) ghost_name(k, (__bridge void *)old, 1);
        }
        own_res_hold(o, kind, -1, 0);
        tex_pin *pin = nvn_hm_get(&g_tex_pins, &k); if (pin) tex_pin_set(pin, o);
        own_note(k);
        return;
    }
    tex_pin *pin = nvn_hm_get(&g_tex_pins, &k); if (pin) tex_pin_set(pin, o);
    if (old) { own_res_hold(old, kind, -1, 1); own_drop_locked(old); }
    own_note(k);
    if (ghost) { atomic_store_explicit(&g_ghost_n, g_ghost.n, memory_order_relaxed); ghost_used(k, 0); ghost_trim(2); }   // two per put: idle entries drain faster than new ones come
}
void tex_put(uint64_t k, id o) { os_unfair_lock_lock(&g_smu); tex_put_locked(k, o); os_unfair_lock_unlock(&g_smu); }

// A serial's shared texture is found and published in one hold: a pool's Finalize on the game's thread between the two (as when tex_mtl_ looked up, let g_smu go and then called
// tex_put) gave the serial a texture already evicted and retired
id own_alias_take(uint64_t serial, const alias_key *k) {
    os_unfair_lock_lock(&g_smu);
    id o = hm_get_id(&g_alias, k); if (o) { alias_seen(k, own_hook_frame(), own_hook_submission()); tex_put_locked(serial, o); }
    os_unfair_lock_unlock(&g_smu); return o;
}
// The takeover, the entry and the serial's publication in one hold. A texture another thread registered under the key since the caller's lookup missed is the one the storage's
// serials share: the serial takes it, and the caller retires its own (replacing it instead, as the table did, left the first serial a texture no longer shared)
id own_alias_publish(uint64_t serial, const alias_key *k, id o) {
    id<MTLHeap> same_heap = [o conformsToProtocol:@protocol(MTLTexture)] ? ((id<MTLTexture>)o).heap : nil;
    os_unfair_lock_lock(&g_smu);
    uint64_t frame = own_hook_frame(), now = own_hook_submission(); id cur = hm_get_id(&g_alias, k);
    if (cur) { alias_seen(k, frame, now); o = cur; }
    else { alias_take_over(k, same_heap, frame, now); alias_put(k, o, frame, now); }
    tex_put_locked(serial, o);
    os_unfair_lock_unlock(&g_smu); return o;
}
id own_alias_take_retired(const alias_key *k) {
    os_unfair_lock_lock(&g_smu);
    id o = hm_get_id(&g_alias, k); if (o) alias_seen(k, own_hook_frame(), own_hook_submission());
    os_unfair_lock_unlock(&g_smu); return o;
}
id own_alias_publish_retired(const alias_key *k, id o) {
    id<MTLHeap> same_heap = [o conformsToProtocol:@protocol(MTLTexture)] ? ((id<MTLTexture>)o).heap : nil;
    os_unfair_lock_lock(&g_smu);
    uint64_t frame = own_hook_frame(), now = own_hook_submission(); id cur = hm_get_id(&g_alias, k);
    if (cur) { alias_seen(k, frame, now); o = cur; }
    else { alias_take_over(k, same_heap, frame, now); alias_put(k, o, frame, now); }
    os_unfair_lock_unlock(&g_smu); return o;
}

// sRGB / linear views (tex_mtl_'s twin of a shared texture). A view shares its parent's bytes only while the parent is in the sharing table: a parent that left it (evicted with its
// pool, taken over, upgraded) no longer holds the storage's bytes, and neither does the view. The parent's place there is checked in the same hold of g_smu as the view's entry
// changes, so no entry names a view whose parent had already gone. Publishing first and taking the entry back with serial_del when the parent turned out gone (as tex_mtl_ did)
// let another thread resolve the view in between, and for a finalized serial left it in the ghost table for good: serial_del ends a live entry only, which is what a finalize wants.
static id view_parent(id o) { return [o respondsToSelector:@selector(parentTexture)] ? ((id<MTLTexture>)o).parentTexture : nil; }
static int view_kept(id o) { return own_keeps_locked(o); }   // a pinned or shared object keeps its view valid
int own_view_put(uint64_t k, const alias_key *pk, id<MTLTexture> view) {
    os_unfair_lock_lock(&g_smu);
    id p = view_parent(view); int ok = p && hm_get_id(&g_alias, pk) == p;
    if (ok) { alias_seen(pk, own_hook_frame(), own_hook_submission()); tex_put_locked(k, view); }
    os_unfair_lock_unlock(&g_smu); return ok;
}
int own_view_drop_stale(uint64_t k, id view) {
    os_unfair_lock_lock(&g_smu);
    id p = view_parent(view); int stale = p && !view_kept(view) && !view_kept(p);
    if (stale) {
        id live = hm_get_id(&g_by_serial, &k);
        if (live == view) live_del_locked(k);
        else if (!live && hm_get_id(&g_ghost, &k) == view) ghost_del_locked(k, 0);   // an entry another thread changed meanwhile is not this view's: it stays
    }
    os_unfair_lock_unlock(&g_smu); return stale;
}

int own_rename_locked(id from, id to, uint64_t serial) {
    nvn_hmap *tables[] = {&g_by_serial, &g_ghost}; int named = 0;
    for (unsigned j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        void *old = tables[j]->vals[i]; if (!old) continue;
        id repl = nil;
        if (old == (__bridge void *)from) repl = to;
        else if ([(__bridge id)old conformsToProtocol:@protocol(MTLTexture)] && [to conformsToProtocol:@protocol(MTLTexture)]) {
            id<MTLTexture> v = (__bridge id<MTLTexture>)old;
            if (v.parentTexture == from) {
                id<MTLTexture> dt = (id<MTLTexture>)to;
                MTLTextureType vtype = v.textureType;   /* r169 (02-6): v.textureType pedido tres veces por vista hija renombrada */
                NSUInteger ns = vtype == MTLTextureType3D ? 1 : v.arrayLength * (vtype == MTLTextureTypeCube || vtype == MTLTextureTypeCubeArray ? 6 : 1);
                repl = [dt newTextureViewWithPixelFormat:v.pixelFormat textureType:vtype levels:NSMakeRange(v.parentRelativeLevel, v.mipmapLevelCount) slices:NSMakeRange(v.parentRelativeSlice, ns) swizzle:v.swizzle];
            }
        }
        if (!repl) continue;
        uint64_t k; memcpy(&k, tables[j]->keys + (size_t)i * tables[j]->klen, sizeof k);
        int kind = j == 0 ? OWN_HOLD_LIVE : OWN_HOLD_GHOST;
        tables[j]->vals[i] = (void *)CFBridgingRetain(repl);
        if (j == 1) ghost_name(k, old, 0);
        own_res_hold(repl, kind, 1, 0);
        if (j == 1) ghost_name(k, (__bridge void *)repl, 1);
        own_res_hold((__bridge id)old, kind, -1, 0);
        if (old != (__bridge void *)from) own_hook_drop((__bridge id)old, 1);   // keep replaced child views alive until the submission in flight completes
        CFRelease(old); named |= (k == serial && old == (__bridge void *)from);
    }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) if (g_tex_pins.vals[i]) { tex_pin *pin = g_tex_pins.vals[i]; if (pin->object == (__bridge void *)from) tex_pin_set(pin, to); }
    for (uint32_t i = 0; i < g_alias.cap; i++) {   // the sharing table: values replaced in place (its keys, cells and last lookups stay)
        if (g_alias.vals[i] != (__bridge void *)from) continue;
        void *old = g_alias.vals[i];
        own_res_hold(to, OWN_HOLD_ALIAS, 1, 0);
        g_alias.vals[i] = (void *)CFBridgingRetain(to);
        own_res_hold(from, OWN_HOLD_ALIAS, -1, 0);
        CFRelease(old);
    }
    gone_note((__bridge const void *)from);
    return named;
}
// The rename and the asking serial's new object in one hold: published after g_smu was let go (as the upgrade did), a reader in between found the serial's old view, of a parent no
// longer shared
int own_upgrade(id from, id to, uint64_t serial, id put) {
    os_unfair_lock_lock(&g_smu);
    int named = own_rename_locked(from, to, serial);
    own_epoch();   // every serial that named `from` resolves to `to` now: no one note
    if (put && !(named && put == to)) tex_put_locked(serial, put);
    os_unfair_lock_unlock(&g_smu); return named;
}

// Shared textures another one drew over. On NVN a texture object only describes memory: once the GPU writes another texture over the same bytes, they belong to that one, and what the
// first held is gone on the console too, whether or not its object lives on. The takeover (alias_take_over) applies that only when a new texture is made, and spares an entry a live
// object still resolves to, as an object rebuilt over the same storage must keep finding it (SMBW's transient render targets). An entry a live object holds stayed for as long as the
// object lived, then: Ocarina of Time keeps about 900 texture objects over its 304 MB render-target pool and uses about 70 of them at a time, each of the rest a Metal copy of bytes
// newer targets have drawn over. They held 2.7 of the pool's 2.9 GB in Kakariko Village on the Mac (a census of the test host: unused for 20 s or more, overlapped by a texture used
// since), and iOS ended the game for memory at an area load (about 6.1 GB). So an entry the replay layer covers goes once it has been unused for `idle` while another covered entry of
// its pool wrote its bytes after that use: the content is dead on the console as well. The idle time keeps a texture whose bytes lie in a part of a larger one that the larger one's
// writes leave alone (a smaller resolution's target in a dynamic-resolution buffer, PR #1453): it is read every frame. Its serial entries go with it, live and ghost, and the next use
// makes it again (tex_mtl_), as after a finalize; a pin (a queued descriptor or a saved binding) keeps it. Caller holds g_smu
// The serial entries that name an object of `gone` or a view of one (an sRGB / linear twin) go, each a note: live ones when `live`, finalized ones (ghost) when `ghost`; collected
// first, as a removal shifts the table's entries. For the live table, the held counts say how many entries name them (count_add counts a view's parents too), so a live table none
// of them is held in is not walked, and a walk ends once it has found them all (a pin counts there too and is no entry: then the walk goes to the end). For the ghost table,
// g_ghost_names indexes entries by object directly. *serials (malloc'ed, the caller frees it; NULL when none) lists them, *nserials of them. A pin keeps its object. Caller holds g_smu
typedef struct { uintptr_t n; } held_sum_ctx;
static void held_sum_live_one(const void *v, void *c) { const own_res_t *r = own_res_get(v); if (r) ((held_sum_ctx *)c)->n += r->live; }
static uintptr_t held_sum_live(CFSetRef set) { held_sum_ctx c = {0}; if (g_res_tbl.n) CFSetApplyFunction(set, held_sum_live_one, &c); return c.n; }
// The ghost serials naming an object of `gone` (own_res_t.ghost_serials), each once, appended to *ks
typedef struct { CFMutableSetRef out; } ghost_named_ctx;
static void ghost_named_one(const void *v, void *c) { CFSetAddValue(((ghost_named_ctx *)c)->out, v); }
static void ghost_named_obj(const void *o, void *c) {
    const own_res_t *r = own_res_get(o);
    if (!r || !r->ghost_serials) return;
    ghost_named_ctx *ctx = c;
    if (!ctx->out) { ctx->out = CFSetCreateMutable(NULL, 0, NULL); if (!ctx->out) { static _Atomic int said; own_oom_log(&said, "the ghost serials naming released textures"); return; } }
    CFSetApplyFunction(r->ghost_serials, ghost_named_one, ctx);
}
static void ghost_named_collect(CFSetRef gone, uint64_t **ks, uint32_t *nk, uint32_t *kcap) {
    ghost_named_ctx c = {NULL};
    CFSetApplyFunction(gone, ghost_named_obj, &c);
    if (!c.out) return;
    CFIndex m = CFSetGetCount(c.out);
    if (m) {
        const void **vs = malloc((size_t)m * sizeof *vs);
        if (!vs) { static _Atomic int said; own_oom_log(&said, "the ghost serials naming released textures"); CFRelease(c.out); return; }
        CFSetGetValues(c.out, vs);
        /* r159 (02-5): *nk+m y el doblado uint32 sin guarda
         * envolvia a una capacidad corta y la copia escribia fuera. */
        if ((uint64_t)*nk + (uint64_t)m > *kcap) {
            uint64_t want = (uint64_t)*nk + (uint64_t)m;
            if (want > UINT32_MAX) { static _Atomic int said; own_oom_log(&said, "the released textures' serials"); free(vs); CFRelease(c.out); return; }
            uint32_t cap = *kcap ? *kcap : 64; while (cap < want) { if (cap > UINT32_MAX / 2) { cap = (uint32_t)want; break; } cap *= 2; }
            uint64_t *n = realloc(*ks, cap * sizeof **ks);
            if (!n) { static _Atomic int said; own_oom_log(&said, "the released textures' serials"); free(vs); CFRelease(c.out); return; }
            *ks = n; *kcap = cap;
        }
        for (CFIndex i = 0; i < m; i++) (*ks)[(*nk)++] = (uint64_t)(uintptr_t)vs[i];
        free(vs);
    }
    CFRelease(c.out);
}
static void drop_entries_naming_locked(CFSetRef gone, int live, int ghost, uint64_t **serials, uint32_t *nserials) {
    uint64_t *ks = NULL; uint32_t nk = 0, kcap = 0;
    if (serials) *serials = NULL;
    if (nserials) *nserials = 0;
    if (!gone) return;   /* r123 (03-1): como own_pool_unmap_range_locked */
    uintptr_t named = live && g_by_serial.n ? held_sum_live(gone) : 0, found = 0;
    for (uint32_t i = 0; named && found < named && i < g_by_serial.cap; i++) {
        void *o = g_by_serial.vals[i]; if (!o) continue;
        int hit = 0; for (id x = (__bridge id)o; x && !hit; x = view_parent(x)) hit = CFSetContainsValue(gone, (__bridge const void *)x);
        if (!hit) continue;
        for (id x = (__bridge id)o; x; x = view_parent(x)) found += CFSetContainsValue(gone, (__bridge const void *)x);   // as the held counts count it
        if (nk == kcap) { if (kcap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the released textures' serials"); break; } kcap = kcap ? kcap * 2 : 64; uint64_t *n = realloc(ks, (size_t)kcap * sizeof *ks); if (!n) { static _Atomic int said; own_oom_log(&said, "the released textures' serials"); break; } ks = n; }   /* r159 (02-5) */
        memcpy(&ks[nk++], g_by_serial.keys + (size_t)i * g_by_serial.klen, sizeof *ks);
    }
    uint32_t nlive = nk;
    if (ghost && g_ghost_names_n) ghost_named_collect(gone, &ks, &nk, &kcap);
    for (uint32_t i = 0; i < nk; i++) { if (i < nlive) live_del_locked(ks[i]); else ghost_del_locked(ks[i], 0); }   // each a note
    if (serials && nserials) { *serials = ks; *nserials = nk; } else free(ks);   /* r123 (03-1) */
}
// A memory pool's Finalize. On NVN it ends the pool's memory, and with it every texture made on that storage, whether or not the game has finalized the texture objects yet.
// - The pool's textures leave the sharing table (the keys collected first, then deleted: deletion shifts entries back). The sharing table used not to evict: Mario's pools stay for
//   good, so entries are bounded; Engage frees pools on scene changes and rebuilds on new ones, so the old pools' render targets and other private textures stayed in the table
//   forever (about 0.8 GB more GPU memory over 850 s of the title demo), and linear textures built directly on a pool also kept the whole pool buffer alive. Also, when a pool
//   object's address is reused, old entries would hand a texture on the old storage to the new pool's texture at the same offset and description.
// - The entries of the pool's live texture objects go (g_pool_tex), whatever they hold: a shared texture, a view of one, a packaged texture, its texture taken over by the GPU. Kept
//   until the object's own Finalize, an entry held the Metal texture and its memory: Ocarina of Time finalizes its 12288x12288 Depth16 shadow target's 288 MB pool at the load into
//   Hyrule Field and the texture object only at the load back into Kakariko Village, after it has made the target again, so the old 300 MB heap stayed resident through the whole
//   field and beside the new one at the village load (docs/reference/memory.md, A texture object finalized after its pool kept the pool's memory). The objects keep their place in
//   g_tex_live: their own Finalize comes later and finds nothing to end.
// - The finalized serials' entries (ghost) that name one of those objects go too: a ghost entry is kept by use, and one under NGHOST is never trimmed. So does any other entry that
//   still names one (drop_entries_naming_locked, which the held counts usually let skip its walk).
// `also` (may be NULL): objects of the pool the replay layer knows of besides these (its packaged textures, which finalized serials may hold); own_hook_parts adds the textures each
// object stands for (a package's texture, which the GPU's first write over its storage hands to its serials). The work encoded before the Finalize still has them: the release waits
// for the submission in flight (own_hook_drop), and a pin (a queued descriptor, a saved binding) still holds them. A later lookup of such a serial finds no host texture (nvn_mtl.m's
// tex_mtl_: a texture of a pool that is gone makes nothing). → how many sharing-table entries went. Caller holds g_smu
static void gone_add(CFMutableSetRef gone, id o) { if (!o) return; CFSetAddValue(gone, (__bridge const void *)o); own_hook_parts(o, ^(id part) { if (part) CFSetAddValue(gone, (__bridge const void *)part); }); }
uint32_t own_pool_finalize_locked(const void *pool, CFSetRef also) {
    uint32_t n = 0; alias_key *ks = NULL;
    uint64_t ap = (uint64_t)(uintptr_t)pool;
    const nvn_hmap *pm = nvn_hm_get(&g_alias_pool, &ap);
    if (g_alias_pool_incomplete) {
        /* r147 (02-7): el indice por pool perdio entradas por OOM;
         * g_alias es la fuente completa (sin duplicados del indice). */
        uint32_t cnt = 0;
        for (uint32_t i = 0; i < g_alias.cap; i++) {
            if (!g_alias.vals[i]) continue;
            alias_key tk; memcpy(&tk, g_alias.keys + (size_t)i * g_alias.klen, sizeof tk);
            if (tk.pool == ap) cnt++;
        }
        if (cnt) {
            ks = malloc(cnt * sizeof *ks);
            if (!ks) { static _Atomic int said; own_oom_log(&said, "the finalized pool's shared textures"); }
            if (ks) for (uint32_t i = 0; i < g_alias.cap; i++) {
                if (!g_alias.vals[i]) continue;
                alias_key tk; memcpy(&tk, g_alias.keys + (size_t)i * g_alias.klen, sizeof tk);
                if (tk.pool == ap) ks[n++] = tk;
            }
        }
    } else if (pm && pm->n) {
        ks = malloc(pm->n * sizeof *ks);
        if (!ks) { static _Atomic int said; own_oom_log(&said, "the finalized pool's shared textures"); }
        if (ks) for (uint32_t i = 0; i < pm->cap; i++) {
            if (!pm->vals[i]) continue;
            memcpy(&ks[n++], pm->keys + (size_t)i * pm->klen, sizeof *ks);
        }
    }
    CFMutableSetRef gone = CFSetCreateMutable(NULL, 0, NULL);
    if (!gone) {   /* r148 (02-4): sin conjunto, al menos salen las compartidas */
        static _Atomic int said; own_oom_log(&said, "the finalized pool's textures");
        for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
        free(ks); g_alias_evicted += n;
        if (n) own_epoch();
        return n;
    }
    for (uint32_t j = 0; j < n; j++) gone_add(gone, hm_get_id(&g_alias, &ks[j]));
    if (also) { CFIndex na = CFSetGetCount(also); const void **vs = malloc((size_t)(na ? na : 1) * sizeof *vs);
        if (!vs) { static _Atomic int said; own_oom_log(&said, "the finalized pool's textures"); }
        else { CFSetGetValues(also, vs); for (CFIndex j = 0; j < na; j++) gone_add(gone, (__bridge id)vs[j]); free(vs); } }
    uintptr_t pk = (uintptr_t)pool; CFMutableSetRef mine = nvn_hm_del(&g_pool_tex, &pk);   // the pool's live texture objects: their serials leave the index with it
    CFIndex nm = mine ? CFSetGetCount(mine) : 0; const void **ms = NULL;
    if (nm) { ms = malloc((size_t)nm * sizeof *ms); if (!ms) { static _Atomic int said; own_oom_log(&said, "the finalized pool's textures"); nm = 0; } else CFSetGetValues(mine, ms); }
    uint64_t dropped = 0;
    for (CFIndex j = 0; j < nm; j++) {
        uint64_t serial = (uint64_t)(uintptr_t)ms[j]; nvn_hm_del(&g_tex_pool, &serial);
        id o = hm_get_id(&g_by_serial, &serial); if (!o) continue;
        gone_add(gone, o); live_del_locked(serial); dropped++;
    }
    free(ms); if (mine) CFRelease(mine);
    if (CFSetGetCount(gone)) { uint64_t *sers = NULL; uint32_t nsers = 0; drop_entries_naming_locked(gone, 1, 1, &sers, &nsers); free(sers); dropped += nsers; }
    CFRelease(gone);
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    free(ks); g_alias_evicted += n; g_alias_pool_entries += dropped;
    if (n) own_epoch();   // no note for the sharing table: the IDs of the pool's textures are many, and its finalize marks them gone besides (each serial entry that went has its note)
    return n;
}
// Sparse virtual pool unmap/overwrite of [lo, hi) (nvnMemoryPoolMapVirtual): detaching or replacing the physical backing of a virtual range invalidates non-sparse shared textures
// overlapping [lo, hi) just as nvnMemoryPoolFinalize invalidates the whole pool. Walks only the affected 64 KB cells in g_alias_cells. Partially sparse textures (NVN_TEXTURE_FLAGS_SPARSE)
// that are still held by a live texture object or pin are spared because their other tiles may stay mapped; finalized ones go. Caller holds g_smu.
uint32_t own_pool_unmap_range_locked(const void *pool, int64_t lo, int64_t hi, uint64_t **serials, uint32_t *nserials) {
    if (serials) *serials = NULL;
    if (nserials) *nserials = 0;
    if (!pool || !g_alias.n || hi <= lo) return 0;
    __block uint32_t n = 0, cap = 0; __block alias_key *ks = NULL;
    alias_cells_each((uint64_t)(uintptr_t)pool, lo, hi, ^(int64_t c, const alias_cell *v) {
        alias_cell_each(v, ^(const alias_key *k, int64_t end) {
            if (k->off >= hi || end <= lo) return;
            if (c != ((k->off > lo ? k->off : lo) >> ALIAS_CELL)) return;
            void *val = nvn_hm_get(&g_alias, k); if (!val) return;
            if ((k->d.flags & NVN_TEXTURE_FLAGS_SPARSE) && serial_table_holds(val)) return;
            if (n == cap) {
                if (cap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the unmapped virtual range's shared textures"); return; }   /* r159 (02-5) */
                cap = cap ? cap * 2 : 16;
                alias_key *nk = realloc(ks, (size_t)cap * sizeof *ks);
                if (!nk) { static _Atomic int said; own_oom_log(&said, "the unmapped virtual range's shared textures"); return; }
                ks = nk;
            }
            ks[n++] = *k;
        });
    });
    if (!n) return 0;
    CFMutableSetRef gone = CFSetCreateMutable(NULL, (CFIndex)n, NULL);
    if (!gone) { static _Atomic int said; own_oom_log(&said, "the unmapped virtual range's shared textures"); }
    int dropped_held_buf = 0;
    for (uint32_t j = 0; j < n; j++) {
        id o = hm_get_id(&g_alias, &ks[j]);
        if (!o) continue;
        if (ks[j].d.target == NVN_TEXTURE_TARGET_BUFFER && treg_table_holds((__bridge const void *)o)) dropped_held_buf = 1;
        if (gone) gone_add(gone, o);
    }
    uint64_t *sers = NULL; uint32_t nsers = 0;
    if (gone && CFSetGetCount(gone)) drop_entries_naming_locked(gone, 1, 1, &sers, &nsers);
    if (gone) CFRelease(gone);
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    free(ks);
    g_alias_evicted += n; g_alias_pool_entries += nsers;
    if (dropped_held_buf) own_epoch();
    if (serials && nserials) { *serials = sers; *nserials = nsers; }
    else free(sers);
    return n;
}
/* r240 (r238 03-1): candidata del barrido de muertas, ordenada por
 * antiguedad (u.use) y bytes de clave en empate. */
typedef struct { alias_key k; void *val; own_use u; } dead_cand;
static int dead_cand_cmp(const void *a, const void *b) {
    const dead_cand *x = a, *y = b;
    if (x->u.use != y->u.use) return x->u.use < y->u.use ? -1 : 1;
    return memcmp(&x->k, &y->k, sizeof x->k);
}
own_dead_stats own_alias_dead_locked(uint32_t now, uint32_t idle, uint32_t alias_idle, own_use_fn use_of, uint32_t max, uint64_t **serials, uint32_t *nserials) {
    own_dead_stats st = {0};
    if (serials) *serials = NULL;
    if (nserials) *nserials = 0;
    if (!use_of || !g_alias.n) return st;   /* r123 (03-1) */
    uint64_t frame = own_hook_frame(), sub = own_hook_submission();
    CFMutableSetRef pinned = CFSetCreateMutable(NULL, 0, NULL), dead = CFSetCreateMutable(NULL, 0, NULL);   // a pin holds a view's parents too (held_add)
    if (!pinned || !dead) {   /* r148 (02-4): barrido opcional, OOM no aborta */
        static _Atomic int said; own_oom_log(&said, "the dead shared textures' sets");
        if (pinned) CFRelease(pinned);
        if (dead) CFRelease(dead);
        return st;
    }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) { tex_pin *pin = g_tex_pins.vals[i]; if (!pin || !pin->object) continue;
        for (id o = (__bridge id)pin->object; o; o = view_parent(o)) CFSetAddValue(pinned, (__bridge const void *)o); }
    alias_key *vk = NULL; uint32_t nv = 0, cap = 0;
    /* r240 (r238 03-1): las victimas salian en orden de slot del
     * hmap, cuya semilla es arc4random por tabla: con mas muertas
     * que max, cuales se liberaban en la pasada dependia del
     * arranque. Primero se recogen las candidatas por antiguedad
     * (solo las guardas baratas; use_of se sigue preguntando a toda
     * entrada no-buffer, como antes) y se ordenan por u.use y, en
     * empate, por los bytes de la clave: la pasada libera las mas
     * viejas primero, igual en cada arranque con la misma historia.
     * Las guardas caras (celdas, pinned) siguen en la segunda
     * pasada y solo hasta llenar max, como antes. */
    dead_cand *cand = NULL; uint32_t ncand = 0, capcand = 0; int cand_oom = 0;   /* r241 (03-1) */
    for (uint32_t i = 0; i < g_alias.cap; i++) {   // every non-buffer entry is asked (the replay layer keeps the stamps of those it is asked about)
        void *val = g_alias.vals[i]; if (!val) continue;
        const alias_key *k = (const alias_key *)(const void *)(g_alias.keys + (size_t)i * g_alias.klen);
        if (k->d.target == NVN_TEXTURE_TARGET_BUFFER) continue;
        own_use u; if (!use_of((__bridge id)val, &u) || !u.use || now < u.use || now - u.use < idle) continue;
        /* r241 (03-1): sin memoria al recoger, seguir con lo recogido
         * liberaba las mas viejas de un subconjunto elegido por slot
         * del hmap, justo lo que r240 quito. El barrido es opcional
         * (r148): sin candidatas completas no se libera ninguna y la
         * siguiente pasada lo reintenta entero. */
        if (ncand == capcand) { if (capcand > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the dead shared textures' candidates"); cand_oom = 1; break; } capcand = capcand ? capcand * 2 : 64; dead_cand *n = realloc(cand, (size_t)capcand * sizeof *cand); if (!n) { static _Atomic int said; own_oom_log(&said, "the dead shared textures' candidates"); cand_oom = 1; break; } cand = n; }
        cand[ncand].k = *k; cand[ncand].val = val; cand[ncand].u = u; ncand++;
    }
    if (cand_oom) { free(cand); CFRelease(pinned); CFRelease(dead); return st; }   /* r241 (03-1) */
    if (ncand > 1) qsort(cand, ncand, sizeof *cand, dead_cand_cmp);   /* r240 (r238 03-1) */
    for (uint32_t ci = 0; ci < ncand && nv < max; ci++) {
        void *val = cand[ci].val;
        const alias_key *k = &cand[ci].k;
        own_use u = cand[ci].u;
        // Spare only live serials (and treg roots), not finalized g_ghost entries: finalized ShaderWrite / non-COMPRESSIBLE targets
        // overwritten by another texture are dead and their ghost entries are dropped below via drop_entries_naming_locked.
        if (u.unheld_only && (serial_table_holds(val) || treg_table_holds(val))) continue;
        if (alias_recent_window_locked(k, frame, sub, alias_idle)) continue;
        nvn_texlayout L; nvn_tex_layout(&k->d, &L); if (!L.size || k->off < 0) continue;   /* off negativo: hi=INT64_MAX escaneaba todo el pool */
        int64_t lo = k->off, hi = alias_hi(lo, L.size); __block int over = 0;   /* r181 (02-10) */
        alias_cells_each(k->pool, lo, hi, ^(int64_t c, const alias_cell *v) {   // the entries whose bytes reach into its cells (alias_index)
            alias_cell_each(v, ^(const alias_key *ek, int64_t eend) {
                if (over || ek->d.target == NVN_TEXTURE_TARGET_BUFFER) return;
                int64_t start = ek->off;
                // Each entry is indexed in every cell it reaches. Check a pair once, in its first shared cell.
                if ((MAX(lo, start) >> ALIAS_CELL) != c || start >= hi || eend <= lo) return;
                void *x = nvn_hm_get(&g_alias, ek); own_use xu;
                // The writer already owns the same allocation. Releasing this descriptor would leave its backing resident.
                over = x && x != val && use_of((__bridge id)x, &xu) && xu.wr > u.use &&
                       (!u.shared_storage || u.shared_storage != xu.shared_storage);
            });
        });
        if (!over) continue;
        if (CFSetContainsValue(pinned, val)) { st.pinned++; continue; }
        if (nv == cap) { if (cap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the released shared textures"); break; } cap = cap ? cap * 2 : 64; alias_key *n = realloc(vk, (size_t)cap * sizeof *vk); if (!n) { static _Atomic int said; own_oom_log(&said, "the released shared textures"); break; } vk = n; }   /* r159 (02-5) */
        vk[nv++] = *k; CFSetAddValue(dead, val);
    }
    free(cand);   /* r240 (r238 03-1) */
    CFRelease(pinned);
    if (nv) {
        uint64_t *ks = NULL; uint32_t nk = 0; drop_entries_naming_locked(dead, 1, 1, &ks, &nk);
        for (uint32_t j = 0; j < nv; j++) {
            id o = hm_get_id(&g_alias, &vk[j]);
            if ([o respondsToSelector:@selector(allocatedSize)]) st.bytes += ((id<MTLTexture>)o).allocatedSize;
            alias_del(&vk[j]);
        }
        st.n = nv; st.serials = nk;
        if (serials && nserials) { *serials = ks; *nserials = nk; } else free(ks);   /* r123 (03-1) */
    }
    free(vk); CFRelease(dead);
    return st;
}

// Immutable host program descriptors: NVN reads an NVNprogram at BindProgram, so the game may finalize, reuse or unmap its guest storage before submitting the command buffer
// (Xenoblade Chronicles 2 Switch 2 Edition, Torna). Keeping one never-freed host prog_t per initialization serial lets OP_BIND_PROGRAM carry immutable program identity in its
// existing 24-byte record: submit never rereads guest memory and address reuse never aliases a newer program onto an older recording.
// The read cache holds only pointers to initialized, never-freed slab entries, so a single acquire load on the recording hot path is lock-free and race-free.
enum { PROG_SLAB_N = 256, PROG_CACHE_N = 4096 };
typedef struct prog_slab { prog_t items[PROG_SLAB_N]; struct prog_slab *next; } prog_slab;
static prog_slab *g_prog_slabs;
static unsigned g_prog_slab_used = PROG_SLAB_N;
static nvn_hmap g_prog_desc = {.klen = 8};
static nvn_hmap g_prog_desc0 = {.klen = 16};   // r123 (03-2): descriptores sin serial, por contenido
static _Atomic uintptr_t g_prog_desc_cache[PROG_CACHE_N];
static os_unfair_lock g_prog_desc_lk = OS_UNFAIR_LOCK_INIT;
static const prog_t k_prog_empty = {.magic = MAGIC('P', 'R', 'O', 'G')};
static const prog_t k_prog_zero;
static inline unsigned prog_desc_slot(uint64_t serial) { return (unsigned)((serial * 0x9E3779B97F4A7C15ull) >> 52); }
static int prog_desc_equal(const prog_t *a, const prog_t *b) {
    if (a->magic != b->magic || a->nstage != b->nstage || a->depth != b->depth || a->serial != b->serial) return 0;
    for (size_t i = 0; i < sizeof a->sd / sizeof a->sd[0]; i++) {
        if (a->sd[i].data != b->sd[i].data || a->sd[i].control != b->sd[i].control) return 0;
    }
    return 1;
}
static prog_t *prog_slab_alloc_locked(const prog_t *src) {
    if (g_prog_slab_used >= PROG_SLAB_N) {
        prog_slab *s = calloc(1, sizeof *s);
        /* r159 (02-2): ODIE por OOM al crecer el slab de descriptores
         * (seriales guest sin cota, nunca liberados); NULL y el
         * llamante degrada al descriptor vacio, sin indexarlo como
         * si fuera el serial pedido. */
        if (!s) { static _Atomic int said; own_oom_log(&said, "the program descriptor slab"); return NULL; }
        s->next = g_prog_slabs; g_prog_slabs = s; g_prog_slab_used = 0;
    }
    prog_t *dst = &g_prog_slabs->items[g_prog_slab_used++];
    *dst = *src;
    return dst;
}
/* r148 (02-5): dedupe por contenido compartido entre serial 0 y
 * descriptor mutado con serial; la clave incluye el serial, asi
 * que no mezcla programas. Caller holds g_prog_desc_lk. */
static const prog_t *prog_desc_dedupe_locked(const prog_t *p) {
    uint64_t key[2] = {0xcbf29ce484222325ull, 0x9e3779b97f4a7c15ull};
    uint64_t words[4 + 2 * (sizeof p->sd / sizeof p->sd[0])];
    words[0] = p->magic; words[1] = p->nstage; words[2] = p->depth; words[3] = p->serial;
    for (size_t i = 0; i < sizeof p->sd / sizeof p->sd[0]; i++) {
        words[4 + 2 * i] = (uint64_t)(uintptr_t)p->sd[i].data;
        words[5 + 2 * i] = (uint64_t)(uintptr_t)p->sd[i].control;
    }
    for (size_t i = 0; i < sizeof words / sizeof *words; i++) {
        key[0] = (key[0] ^ words[i]) * 0x100000001b3ull;
        key[1] = (key[1] ^ (words[i] + i)) * 0xff51afd7ed558ccdull;
        key[1] ^= key[1] >> 29;
    }
    const prog_t *have = nvn_hm_get(&g_prog_desc0, key);
    if (have && prog_desc_equal(have, p)) return have;
    const prog_t *copy = prog_slab_alloc_locked(p);
    if (!copy) return &k_prog_empty;   /* r159 (02-2): no indexar el vacio bajo esta clave */
    if (!have) {
        nvn_hm_put(&g_prog_desc0, key, (void *)copy);
        if (nvn_hm_get(&g_prog_desc0, key) != copy) { static _Atomic int said; own_oom_log(&said, "the program descriptor index"); }
    }
    return copy;
}
const prog_t *own_prog_record(const prog_t *p) {
    if (!p) return NULL;
    uint64_t ser = p->serial;
    if (!ser) {
        if (prog_desc_equal(p, &k_prog_empty)) return &k_prog_empty;
        if (prog_desc_equal(p, &k_prog_zero)) return &k_prog_zero;
        /* r123 (03-2): cada llamada con el mismo descriptor sin
         * serial gastaba una entrada de slab nunca liberada; un
         * BindProgram repetido de un programa sin inicializar
         * fugaba sin cota. Dedupe por contenido (dos hashes
         * independientes; una colision de ambos con otro contenido
         * cae a copia propia). */
        os_unfair_lock_lock(&g_prog_desc_lk);
        const prog_t *copy = prog_desc_dedupe_locked(p);
        os_unfair_lock_unlock(&g_prog_desc_lk);
        return copy;
    }
    unsigned slot = prog_desc_slot(ser);
    const prog_t *cached = (const prog_t *)atomic_load_explicit(&g_prog_desc_cache[slot], memory_order_acquire);
    /* r100: the fast path compared serial/nstage/magic only, so a
     * descriptor re-recorded under the same serial with different
     * shader data or depth got the cached (wrong) snapshot back --
     * the locked path below keeps such a mutated copy apart
     * (prog_desc_equal), the cache bypassed that check entirely. */
    if (__builtin_expect(cached && prog_desc_equal(cached, p), 1)) return cached;
    os_unfair_lock_lock(&g_prog_desc_lk);
    const prog_t *have = nvn_hm_get(&g_prog_desc, &ser);
    if (have) {
        if (prog_desc_equal(have, p)) {
            atomic_store_explicit(&g_prog_desc_cache[slot], (uintptr_t)have, memory_order_release);
            os_unfair_lock_unlock(&g_prog_desc_lk);
            return have;
        }
        // A caller mutated fields of a copied descriptor without minting a new serial (unit tests): keep its own immutable snapshot without displacing the canonical entry.
        /* r148 (02-5): la copia mutada no se guardaba en ningun
         * indice: repetir la misma variante (memoria guest reusada
         * con el mismo serial) gastaba slab nunca liberado sin
         * cota hasta el ODIE de prog_slab_alloc_locked. Dedupe por
         * contenido como el serial 0. */
        const prog_t *copy = prog_desc_dedupe_locked(p);
        os_unfair_lock_unlock(&g_prog_desc_lk);
        return copy;
    }
    prog_t *copy = prog_slab_alloc_locked(p);
    if (!copy) { os_unfair_lock_unlock(&g_prog_desc_lk); return &k_prog_empty; }   /* r159 (02-2): ni tabla ni cache con el vacio */
    nvn_hm_put(&g_prog_desc, &ser, copy);
    if (nvn_hm_get(&g_prog_desc, &ser) != copy) { static _Atomic int said; own_oom_log(&said, "the program descriptor table"); }
    atomic_store_explicit(&g_prog_desc_cache[slot], (uintptr_t)copy, memory_order_release);
    os_unfair_lock_unlock(&g_prog_desc_lk);
    return copy;
}
const prog_t *own_prog_find(uint64_t serial) {
    if (!serial) return NULL;
    unsigned slot = prog_desc_slot(serial);
    const prog_t *cached = (const prog_t *)atomic_load_explicit(&g_prog_desc_cache[slot], memory_order_acquire);
    if (cached && cached->serial == serial) return cached;
    os_unfair_lock_lock(&g_prog_desc_lk);
    const prog_t *have = nvn_hm_get(&g_prog_desc, &serial);
    os_unfair_lock_unlock(&g_prog_desc_lk);
    return have;
}

// A submitted descriptor and a queue binding hold the compiled program by its immutable initialization serial. Retaining it must not mint serial aliases:
// alias churn invalidates texture tables and changes composite-program keys
typedef struct { unsigned refs, retired, dying; pthread_t dying_tid; } prog_pin;   /* r204 (03-1): dying = ultimo unpin borrando el serial */
// The pins have a lock of their own: a streamed submission pins on the game's thread without the submission lock (nvn_queue.inc). Release and unpin still run under the
// submission lock, which serial_del needs; they decide under the pin lock and drop the serial after it. g_prog_retired remembers finalized serials so a command buffer
// submitted after nvnProgramFinalize still reconstructs the program on demand and drops its rebuilt g_by_serial entry once its last pin goes (with no timer or leak)
static nvn_hmap g_prog_pins = {.klen = 8};
static nvn_hmap g_prog_retired = {.klen = 8};
static _Atomic unsigned g_prog_retired_n;
static os_unfair_lock g_prog_pin_lk = OS_UNFAIR_LOCK_INIT;
static void prog_retired_clear_unpinned(uint64_t serial) {
    if (!atomic_load_explicit(&g_prog_retired_n, memory_order_relaxed)) return;
    os_unfair_lock_lock(&g_prog_pin_lk);
    if (!nvn_hm_get(&g_prog_pins, &serial) && nvn_hm_del(&g_prog_retired, &serial))
        atomic_fetch_sub_explicit(&g_prog_retired_n, 1, memory_order_relaxed);
    os_unfair_lock_unlock(&g_prog_pin_lk);
}
void mtl_prog_release(prog_t *p) {
    if (!p || !p->serial) return;   /* r123 (03-1) */
    os_unfair_lock_lock(&g_prog_pin_lk);
    if (!nvn_hm_get(&g_prog_retired, &p->serial)) {
        nvn_hm_put(&g_prog_retired, &p->serial, (void *)1);
        /* r148 (02-3): el conteo subia aunque el put no guardara y
         * prog_retired_clear_unpinned nunca lo bajaba. */
        if (nvn_hm_get(&g_prog_retired, &p->serial)) atomic_fetch_add_explicit(&g_prog_retired_n, 1, memory_order_relaxed);
        else { static _Atomic int said; own_oom_log(&said, "the retired program table"); }
    }
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &p->serial);
    if (pin) pin->retired = 1;
    /* r204 (03-1): un pin moribundo ya decidio con el retired de
     * antes; si este release llega despues, el serial lo borra el
     * (prog_serial_del es idempotente) y ningun pin nuevo puede
     * nacer hasta que el moribundo salga de la tabla. */
    int del = !pin || pin->dying;
    os_unfair_lock_unlock(&g_prog_pin_lk);
    if (del) prog_serial_del(p->serial);
}
void mtl_prog_unpin(prog_t *p) {
    if (!p || !p->serial) return;   /* r123 (03-1) */
    os_unfair_lock_lock(&g_prog_pin_lk);
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &p->serial);
    if (!pin || pin->refs >= UINT_MAX || --pin->refs) { os_unfair_lock_unlock(&g_prog_pin_lk); return; }   /* r145 (02-6) */
    /* r204 (03-1): el pin salia de la tabla antes de borrar el
     * serial y un own_prog_pin concurrente creaba otro pin para el
     * mismo serial: el borrado caia sobre la entrada ya retenida
     * por el pin nuevo. Moribundo en la tabla hasta borrar; el pin
     * nuevo espera a que salga (own_prog_pin). */
    pin->dying = 1; pin->dying_tid = pthread_self(); int retired = pin->retired;
    os_unfair_lock_unlock(&g_prog_pin_lk);
    if (retired) prog_serial_del(p->serial);
    os_unfair_lock_lock(&g_prog_pin_lk);
    /* r204 (03-1): reentrada del propio hilo durante el borrado
     * resucita el pin (own_prog_pin); entonces no se retira. */
    int gone = nvn_hm_get(&g_prog_pins, &p->serial) == pin && pin->dying && !pin->refs;
    if (gone) nvn_hm_del(&g_prog_pins, &p->serial);
    os_unfair_lock_unlock(&g_prog_pin_lk);
    if (gone) free(pin);
}
void own_prog_pin(uint64_t serial) {
    if (!serial) return;   /* r123 (03-1): un pin del serial 0 nunca se soltaba */
    os_unfair_lock_lock(&g_prog_pin_lk);
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &serial);
    /* r251 (02-3): el giro era sched_yield sin cota; si el hilo
     * que borra esta desalojo bajo presion termica, cada lector
     * quemaba un nucleo agravandola. Tras unos giros, dormir
     * 50 us entre miradas (misma respuesta, mismo pin). */
    for (unsigned spin = 0; pin && pin->dying && !pthread_equal(pin->dying_tid, pthread_self()); spin++) {   /* r204 (03-1): ver mtl_prog_unpin */
        os_unfair_lock_unlock(&g_prog_pin_lk);
        if (spin < 64) sched_yield();
        else { struct timespec ts = {0, 50000}; nanosleep(&ts, NULL); }
        os_unfair_lock_lock(&g_prog_pin_lk); pin = nvn_hm_get(&g_prog_pins, &serial);
    }
    if (pin && pin->dying) pin->dying = 0;   /* r204 (03-1): reentrada del hilo que borra: el pin resucita, el serial se reconstruye al usarlo */
    if (!pin) {
        /* r148 (02-3): OOM/put no guardado era abort() o pin
         * huerfano; sin pin, registrado. */
        pin = calloc(1, sizeof *pin);
        if (!pin) { static _Atomic int said; own_oom_log(&said, "program retention"); os_unfair_lock_unlock(&g_prog_pin_lk); return; }
        pin->retired = nvn_hm_get(&g_prog_retired, &serial) != NULL;
        nvn_hm_put(&g_prog_pins, &serial, pin);
        if (nvn_hm_get(&g_prog_pins, &serial) != pin) { free(pin); static _Atomic int said; own_oom_log(&said, "program retention"); os_unfair_lock_unlock(&g_prog_pin_lk); return; }
    }
    if (pin->refs < UINT_MAX) pin->refs++;   /* r145 (02-6) */
    os_unfair_lock_unlock(&g_prog_pin_lk);
}

own_alias_unheld own_alias_unheld_locked(void) {
    own_alias_unheld s = {0}; uint64_t now = own_hook_submission();
    CFMutableSetRef sized = CFSetCreateMutable(NULL, 0, NULL);      // standalone/sparse textures counted
    CFMutableSetRef heaps = CFSetCreateMutable(NULL, 0, NULL);      // unique placement MTLHeaps counted
    CFMutableSetRef wr_heaps = CFSetCreateMutable(NULL, 0, NULL);   // unique placement MTLHeaps with >= 1 writable texture
    if (!sized || !heaps || !wr_heaps) {   /* r148 (02-4): diagnostico, OOM no aborta */
        static _Atomic int said; own_oom_log(&said, "the unheld shared textures' sets");
        if (sized) CFRelease(sized);
        if (heaps) CFRelease(heaps);
        if (wr_heaps) CFRelease(wr_heaps);
        return s;
    }
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        void *v = g_alias.vals[i]; id o = (__bridge id)v;
        if (!v || entry_holds(v) || tex_object_pinned(o) || treg_table_holds(v)) continue;
        s.entries++;
        alias_key k; memcpy(&k, g_alias.keys + (size_t)i * g_alias.klen, sizeof k);
        uintptr_t packed = (uintptr_t)nvn_hm_get(&g_alias_seen, &k);
        if (packed) {
            uint32_t idle = (uint32_t)now - alias_seen_sub(packed);
            if (idle < 0x80000000u && idle > s.oldest_idle) s.oldest_idle = idle;
        }
        if ([o respondsToSelector:@selector(buffer)] && ((id<MTLTexture>)o).buffer != nil) { s.buf_entries++; continue; }
        int is_sparse = [o respondsToSelector:@selector(isSparse)] && ((id<MTLTexture>)o).isSparse;
        id<MTLHeap> h = !is_sparse && [o respondsToSelector:@selector(heap)] ? ((id<MTLTexture>)o).heap : nil;
        int writable = [o respondsToSelector:@selector(usage)] && (((id<MTLTexture>)o).usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
        if (h) {
            s.heap_entries++;
            const void *hk = (__bridge const void *)h;
            uint64_t hb = h.allocatedSize ? h.allocatedSize : h.size;
            if (!CFSetContainsValue(heaps, hk)) {
                CFSetAddValue(heaps, hk);
                s.heaps++;
                s.bytes += hb;
                s.heap_bytes += hb;
            }
            if (writable && !CFSetContainsValue(wr_heaps, hk)) {
                CFSetAddValue(wr_heaps, hk);
                s.writable_bytes += hb;
            }
            continue;
        }
        if (is_sparse) s.sparse_entries++;
        else s.plain_entries++;
        if (CFSetContainsValue(sized, v) || ![o respondsToSelector:@selector(allocatedSize)]) continue;
        CFSetAddValue(sized, v);
        uint64_t b = ((id<MTLResource>)o).allocatedSize;
        s.bytes += b;
        if (is_sparse) s.sparse_bytes += b;
        else s.plain_bytes += b;
        if (writable) s.writable_bytes += b;
    }
    CFRelease(sized); CFRelease(heaps); CFRelease(wr_heaps);
    return s;
}
own_stats own_stats_locked(void) { return (own_stats){.live = g_by_serial.n, .live_cap = g_by_serial.cap, .ghost = g_ghost.n, .retire_wait = g_retire_wait_n, .ghost_puts = g_ghost_puts}; }
void own_each_locked(void (^fn)(uint64_t serial, id o, int ghost)) {
    if (!fn) return;   /* r123 (03-1) */
    const nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
    for (int j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        if (!tables[j]->vals[i]) continue;
        uint64_t k; memcpy(&k, tables[j]->keys + (size_t)i * 8, 8); fn(k, (__bridge id)tables[j]->vals[i], j);
    }
}
uint32_t own_drop_where_locked(int (^gone)(id o), void (^each)(uint64_t serial)) {
    if (!gone) return 0;   /* r123 (03-1) */
    uint32_t n = 0;
    for (int j = 0; j < 2; j++) {   // the keys first, then the deletes (a delete moves entries)
        nvn_hmap *t = j ? &g_ghost : &g_by_serial; uint64_t *ks = NULL; uint32_t nk = 0, kcap = 0;
        for (uint32_t i = 0; i < t->cap; i++) {
            if (!t->vals[i] || !gone((__bridge id)t->vals[i])) continue;
            /* r145 (02-7): realloc por entrada copiaba la lista
             * entera cada vez (O(n^2) con muchos seriales guest). */
            if (nk == kcap) { if (kcap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the dropped serials"); break; } kcap = kcap ? kcap * 2 : 64; uint64_t *nks = realloc(ks, (size_t)kcap * sizeof *ks); if (!nks) { static _Atomic int said; own_oom_log(&said, "the dropped serials"); break; } ks = nks; }   /* r159 (02-5) */
            memcpy(&ks[nk++], t->keys + (size_t)i * 8, 8);
        }
        for (uint32_t i = 0; i < nk; i++) { if (j) ghost_del_locked(ks[i], 0); else live_del_locked(ks[i]); if (each) each(ks[i]); }
        n += nk; free(ks);
    }
    return n;
}
void own_drop_object(id obj) {
    if (!obj) return;
    os_unfair_lock_lock(&g_smu);
    CFMutableSetRef gone = CFSetCreateMutable(NULL, 0, NULL);
    if (!gone) { static _Atomic int said; own_oom_log(&said, "the dropped texture set"); }
    else {
        CFSetAddValue(gone, (__bridge const void *)obj);
        uint64_t *sers = NULL; uint32_t nsers = 0;
        drop_entries_naming_locked(gone, 1, 1, &sers, &nsers);
        free(sers);
        CFRelease(gone);
    }
    uint32_t n = 0, kcap = 0; alias_key *ks = NULL;
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        if (g_alias.vals[i] != (__bridge void *)obj) continue;
        if (n == kcap) { if (kcap > UINT32_MAX / 2) { static _Atomic int said; own_oom_log(&said, "the dropped shared keys"); break; } kcap = kcap ? kcap * 2 : 16; alias_key *nk = realloc(ks, (size_t)kcap * sizeof *nk); if (!nk) { static _Atomic int said; own_oom_log(&said, "the dropped shared keys"); break; } ks = nk; }   /* r145 (02-7); r159 (02-5) */
        memcpy(&ks[n++], g_alias.keys + (size_t)i * g_alias.klen, sizeof *ks);
    }
    int dropped_held_buf = 0;
    for (uint32_t j = 0; j < n; j++) {
        if (ks[j].d.target == NVN_TEXTURE_TARGET_BUFFER && treg_table_holds((__bridge const void *)obj)) dropped_held_buf = 1;
        alias_del(&ks[j]);
    }
    if (dropped_held_buf) own_epoch();
    free(ks);
    os_unfair_lock_unlock(&g_smu);
}
static void expect_inc(CFMutableDictionaryRef want, const void *o) {
    CFDictionarySetValue(want, o, (const void *)((uintptr_t)CFDictionaryGetValue(want, o) + 1));
}
static void expect_one(CFMutableDictionaryRef want, id o) {   // o, each texture it is a view of, and any backing buffer, once more
    id last = nil;
    for (; o; o = [o respondsToSelector:@selector(parentTexture)] ? ((id<MTLTexture>)o).parentTexture : nil) {
        last = o;
        expect_inc(want, (__bridge const void *)o);
    }
    if (last && [last respondsToSelector:@selector(buffer)]) {
        id buf = ((id<MTLTexture>)last).buffer;
        if (buf) expect_inc(want, (__bridge const void *)buf);
    }
}
typedef struct { int field; const char *what; int ok; char *why; size_t n; } check_field_ctx;
static uint32_t res_field(const own_res_t *r, int field) {
    if (!r) return 0;
    switch (field) {
        case 0: return r->live;
        case 1: return r->ghost;
        case 2: return r->alias_held;
        case 3: return r->alias_direct;
        case 4: return r->pins;
        default: return r->direct;
    }
}
static void check_want_one(const void *k, const void *v, void *c) {
    check_field_ctx *x = c;
    if (!x->ok) return;
    const own_res_t *r = own_res_get(k);
    uint32_t have = res_field(r, x->field);
    uintptr_t want = (uintptr_t)v;
    if ((uintptr_t)have != want) {
        snprintf(x->why, x->n, "%s count of %#lx: %u, the tables say %lu", x->what, (unsigned long)(uintptr_t)k, have, (unsigned long)want);
        x->ok = 0;
    }
}
static int check_want_dict(const char *what, int field, CFMutableDictionaryRef want, char *why, size_t n) {
    check_field_ctx c = {field, what, 1, why, n};
    CFDictionaryApplyFunction(want, check_want_one, &c);
    return c.ok;
}
int own_check_locked(char *why, size_t n) {
    if (!why || !n) return 0;   /* r123 (03-1): snprintf(NULL, n>0) */
    why[0] = 0;
    CFMutableDictionaryRef live = CFDictionaryCreateMutable(NULL, 0, NULL, NULL),
                           ghost = CFDictionaryCreateMutable(NULL, 0, NULL, NULL),
                           alias_held = CFDictionaryCreateMutable(NULL, 0, NULL, NULL),
                           alias_direct = CFDictionaryCreateMutable(NULL, 0, NULL, NULL),
                           pins = CFDictionaryCreateMutable(NULL, 0, NULL, NULL),
                           direct = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    if (!live || !ghost || !alias_held || !alias_direct || !pins || !direct) {   /* r148 (02-4): el chequeo es diagnostico */
        snprintf(why, n, "no memory for the owner check");
        if (live) CFRelease(live);
        if (ghost) CFRelease(ghost);
        if (alias_held) CFRelease(alias_held);
        if (alias_direct) CFRelease(alias_direct);
        if (pins) CFRelease(pins);
        if (direct) CFRelease(direct);
        return 0;
    }
    for (uint32_t i = 0; i < g_by_serial.cap; i++) if (g_by_serial.vals[i]) { expect_one(live, (__bridge id)g_by_serial.vals[i]); expect_inc(direct, g_by_serial.vals[i]); }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) { tex_pin *pin = g_tex_pins.vals[i]; if (pin && pin->object) { expect_one(live, (__bridge id)pin->object); expect_inc(pins, pin->object); expect_inc(direct, pin->object); } }
    for (uint32_t i = 0; i < g_ghost.cap; i++) if (g_ghost.vals[i]) { expect_one(ghost, (__bridge id)g_ghost.vals[i]); expect_inc(direct, g_ghost.vals[i]); }
    for (uint32_t i = 0; i < g_alias.cap; i++) if (g_alias.vals[i]) { expect_one(alias_held, (__bridge id)g_alias.vals[i]); expect_inc(alias_direct, g_alias.vals[i]); expect_inc(direct, g_alias.vals[i]); }
    int ok = check_want_dict("live", 0, live, why, n) && check_want_dict("ghost", 1, ghost, why, n) &&
             check_want_dict("alias_held", 2, alias_held, why, n) && check_want_dict("alias_direct", 3, alias_direct, why, n) &&
             check_want_dict("pins", 4, pins, why, n) && check_want_dict("direct", 5, direct, why, n);
    // Verify every entry in g_res_tbl matches the ground-truth counts, has no empty zombie record, and satisfies retire_obj / ghost_serials invariants
    uint64_t want_names = 0, have_names = 0;
    uint32_t have_retire = 0, have_ghost_sets = 0;
    for (uint32_t i = 0; ok && i < g_res_tbl.cap; i++) {
        const own_res_t *r = g_res_tbl.vals[i]; if (!r) continue;
        uintptr_t k; memcpy(&k, g_res_tbl.keys + (size_t)i * g_res_tbl.klen, sizeof k);
        const void *p = (const void *)k;
        if (!r->live && !r->ghost && !r->alias_held && !r->alias_direct && !r->pins && !r->direct && !r->treg && !r->retire_obj && !r->ghost_serials) {
            snprintf(why, n, "empty own_res_t zombie for %#lx", (unsigned long)k); ok = 0; break;
        }
        if ((uintptr_t)r->live != (uintptr_t)CFDictionaryGetValue(live, p)) { snprintf(why, n, "live count of %#lx: %u, the tables say %lu", (unsigned long)k, r->live, (unsigned long)(uintptr_t)CFDictionaryGetValue(live, p)); ok = 0; break; }
        if ((uintptr_t)r->ghost != (uintptr_t)CFDictionaryGetValue(ghost, p)) { snprintf(why, n, "ghost count of %#lx: %u, the tables say %lu", (unsigned long)k, r->ghost, (unsigned long)(uintptr_t)CFDictionaryGetValue(ghost, p)); ok = 0; break; }
        if ((uintptr_t)r->alias_held != (uintptr_t)CFDictionaryGetValue(alias_held, p)) { snprintf(why, n, "alias_held count of %#lx: %u, the tables say %lu", (unsigned long)k, r->alias_held, (unsigned long)(uintptr_t)CFDictionaryGetValue(alias_held, p)); ok = 0; break; }
        if ((uintptr_t)r->alias_direct != (uintptr_t)CFDictionaryGetValue(alias_direct, p)) { snprintf(why, n, "alias_direct count of %#lx: %u, the tables say %lu", (unsigned long)k, r->alias_direct, (unsigned long)(uintptr_t)CFDictionaryGetValue(alias_direct, p)); ok = 0; break; }
        if ((uintptr_t)r->pins != (uintptr_t)CFDictionaryGetValue(pins, p)) { snprintf(why, n, "pins count of %#lx: %u, the tables say %lu", (unsigned long)k, r->pins, (unsigned long)(uintptr_t)CFDictionaryGetValue(pins, p)); ok = 0; break; }
        if ((uintptr_t)r->direct != (uintptr_t)CFDictionaryGetValue(direct, p)) { snprintf(why, n, "direct count of %#lx: %u, the tables say %lu", (unsigned long)k, r->direct, (unsigned long)(uintptr_t)CFDictionaryGetValue(direct, p)); ok = 0; break; }
        if (r->retire_obj) {
            have_retire++;
            if (!own_res_held(r)) { snprintf(why, n, "retired object %#lx waits with no owner hold", (unsigned long)k); ok = 0; break; }
            if (r->alias_direct) { snprintf(why, n, "retired object %#lx waits while directly in g_alias", (unsigned long)k); ok = 0; break; }
        }
        if (r->ghost_serials) {
            have_ghost_sets++;
            CFIndex m = CFSetGetCount(r->ghost_serials);
            if (!m) { snprintf(why, n, "ghost index: %#lx has an empty set of serials", (unsigned long)k); ok = 0; break; }
            have_names += (uint64_t)m;
        }
    }
    /* r148 (02-6): los registros overflow (02-1) tambien cuentan */
    for (const own_res_t *r = g_res_overflow; ok && r; r = r->ov_next) {
        if (r->retire_obj) have_retire++;
        if (r->ghost_serials) { have_ghost_sets++; have_names += (uint64_t)CFSetGetCount(r->ghost_serials); }
    }
    if (ok && have_retire != g_retire_wait_n) { snprintf(why, n, "retire_wait count %u, found %u", g_retire_wait_n, have_retire); ok = 0; }
    if (ok && have_ghost_sets != g_ghost_names_n) { snprintf(why, n, "ghost_names count %u, found %u", g_ghost_names_n, have_ghost_sets); ok = 0; }
    // The ghost table's index by object (own_res_t.ghost_serials): each entry is listed under its object and each texture that is a view of, and under nothing else
    for (uint32_t i = 0; ok && i < g_ghost.cap; i++) {
        if (!g_ghost.vals[i]) continue;
        uint64_t k; memcpy(&k, g_ghost.keys + (size_t)i * 8, 8);
        for (id x = (__bridge id)g_ghost.vals[i]; ok && x; x = view_parent(x)) {
            const own_res_t *r = own_res_get((__bridge const void *)x); want_names++;
            if (!g_ghost_index_incomplete && (!r || !r->ghost_serials || !CFSetContainsValue(r->ghost_serials, (const void *)(uintptr_t)k))) { snprintf(why, n, "ghost index: serial %llu is not listed under %p", (unsigned long long)k, (__bridge const void *)x); ok = 0; }
        }
    }
    if (ok && !g_ghost_index_incomplete && have_names != want_names) { snprintf(why, n, "ghost index: %llu listings, the ghost table names %llu", (unsigned long long)have_names, (unsigned long long)want_names); ok = 0; }
    // Each ghost serial has one place in the list of use and each place a ghost serial (a place left behind would evict a later entry of the serial, one missing would keep its
    // entry for good), the list's links agree both ways, and its uses go from oldest to newest (ghost_trim stops at the first entry in use)
    uint32_t places = 0; const ghost_use *prev = NULL;
    for (const ghost_use *u = g_ghost_lru; ok && u; prev = u, u = u->next) {
        if (++places > g_ghost_use.n) { snprintf(why, n, "the ghost list is longer than its %u records (a cycle)", g_ghost_use.n); ok = 0; break; }
        if (u->prev != prev) { snprintf(why, n, "ghost list: serial %llu's back link is wrong", (unsigned long long)u->serial); ok = 0; }
        else if (nvn_hm_get(&g_ghost_use, &u->serial) != u) { snprintf(why, n, "ghost list: serial %llu's record is not the one its table names", (unsigned long long)u->serial); ok = 0; }
        else if (!nvn_hm_get(&g_ghost, &u->serial)) { snprintf(why, n, "ghost list: serial %llu has no ghost entry", (unsigned long long)u->serial); ok = 0; }
        else if (prev && (u->frame < prev->frame || u->sub < prev->sub)) { snprintf(why, n, "ghost list: serial %llu (frame %llu, submission %llu) used before the one ahead of it", (unsigned long long)u->serial, (unsigned long long)u->frame, (unsigned long long)u->sub); ok = 0; }
    }
    if (ok && prev != g_ghost_mru) { snprintf(why, n, "the ghost list does not end at its most recently used entry"); ok = 0; }
    if (ok && !g_ghost_index_incomplete && (places != g_ghost.n || g_ghost_use.n != g_ghost.n)) { snprintf(why, n, "%u places in the ghost list, %u records, %u ghost serials", places, g_ghost_use.n, g_ghost.n); ok = 0; }
    // The pool index: each indexed serial is a live texture object's and lies in its pool's set, and each set holds only serials indexed under that pool
    uint64_t in_sets = 0;
    for (uint32_t i = 0; ok && i < g_pool_tex.cap; i++) {
        CFSetRef set = g_pool_tex.vals[i]; if (!set) continue;
        uintptr_t pool; memcpy(&pool, g_pool_tex.keys + (size_t)i * g_pool_tex.klen, sizeof pool);
        CFIndex m = CFSetGetCount(set); in_sets += (uint64_t)m;
        if (!m) { snprintf(why, n, "pool %#lx has an empty set of live textures", (unsigned long)pool); ok = 0; break; }
        const void **vs = malloc((size_t)m * sizeof *vs);
        if (!vs) { snprintf(why, n, "no memory for the owner check"); ok = 0; break; }
        CFSetGetValues(set, vs);
        for (CFIndex j = 0; ok && j < m; j++) {
            uint64_t serial = (uint64_t)(uintptr_t)vs[j];
            if ((uintptr_t)nvn_hm_get(&g_tex_pool, &serial) != pool) { snprintf(why, n, "serial %llu is in pool %#lx's set but indexed under another", (unsigned long long)serial, (unsigned long)pool); ok = 0; }
            else if (!nvn_hm_get(&g_tex_live, &serial)) { snprintf(why, n, "serial %llu is in pool %#lx's set but not live", (unsigned long long)serial, (unsigned long)pool); ok = 0; }
        }
        free(vs);
    }
    if (ok && in_sets != g_tex_pool.n) { snprintf(why, n, "%llu serials in the pools' sets, %u indexed", (unsigned long long)in_sets, g_tex_pool.n); ok = 0; }
    // The sharing table: each key lies in every cell its bytes reach and in no other, and a last lookup is kept for entries only
    uint64_t want_ents = 0;
    for (uint32_t i = 0; ok && i < g_alias.cap; i++) {
        if (!g_alias.vals[i]) continue;
        const alias_key *k = (const alias_key *)(const void *)(g_alias.keys + (size_t)i * g_alias.klen);
        if (!own_shared_locked((__bridge id)g_alias.vals[i])) { snprintf(why, n, "shared texture %p (pool %#llx offset %#llx) has alias_direct == 0", g_alias.vals[i], (unsigned long long)k->pool, (unsigned long long)k->off); ok = 0; break; }
        /* r148 (02-6): con el indice por pool incompleto (r147
         * 02-7) exigirlo aqui era falso fallo de corrupcion. */
        if (!g_alias_pool_incomplete) { const nvn_hmap *pm = nvn_hm_get(&g_alias_pool, &k->pool);
          if (!pm || !nvn_hm_get(pm, k)) { snprintf(why, n, "shared entry (pool %#llx offset %#llx) is missing from the pool index", (unsigned long long)k->pool, (unsigned long long)k->off); ok = 0; break; } }
        nvn_texlayout L; nvn_tex_layout(&k->d, &L);
        /* alias_index no indexa off<0, tamaño >64 GiB u off cercano a
         * INT64_MAX a propósito: exigirle celdas aquí era falso fallo
         * y, con end desbordado, un bucle astronómico bajo g_smu. */
        int64_t off = k->off;   /* r181 (02-10) */
        if (off < 0 || L.size > (1ull << 36) || (uint64_t)off > (uint64_t)INT64_MAX - L.size) continue;
        int64_t end = alias_hi(off, L.size), c1 = (end > off ? end - 1 : off) >> ALIAS_CELL;
        for (int64_t c = off >> ALIAS_CELL; ok && c <= c1; c++) {
            uint64_t ck[2] = {k->pool, (uint64_t)c}; const alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
            /* r148 (02-6): celda sin indexar por OOM, no corrupcion */
            if (!g_alias_cells_incomplete && (!v || !nvn_hm_get(&v->m, k))) { snprintf(why, n, "shared entry (pool %#llx offset %#llx) is missing from cell %lld of the index", (unsigned long long)k->pool, (unsigned long long)k->off, (long long)c); ok = 0; }
            want_ents++;
        }
    }
    uint64_t ents = 0;
    for (uint32_t i = 0; ok && i < g_alias_cells.cap; i++) if (g_alias_cells.vals[i]) ents += ((const alias_cell *)g_alias_cells.vals[i])->m.n;
    if (ok && !g_alias_cells_incomplete && ents != want_ents) { snprintf(why, n, "%llu index entries for the %llu cells the shared entries reach", (unsigned long long)ents, (unsigned long long)want_ents); ok = 0; }
    uint64_t pool_ents = 0;
    for (uint32_t i = 0; ok && i < g_alias_pool.cap; i++) {
        const nvn_hmap *pm = g_alias_pool.vals[i]; if (!pm) continue;
        if (!pm->n) { snprintf(why, n, "shared pool index has an empty pool map"); ok = 0; break; }
        pool_ents += pm->n;
    }
    if (ok && !g_alias_pool_incomplete && pool_ents != g_alias.n) { snprintf(why, n, "%llu entries in the shared pool index, %u in the sharing table", (unsigned long long)pool_ents, g_alias.n); ok = 0; }
    for (uint32_t i = 0; ok && i < g_alias_seen.cap; i++)
        if (g_alias_seen.vals[i] && !nvn_hm_get(&g_alias, g_alias_seen.keys + (size_t)i * g_alias_seen.klen)) { snprintf(why, n, "a last lookup kept for a key with no shared entry"); ok = 0; }
    CFRelease(live); CFRelease(ghost); CFRelease(alias_held); CFRelease(alias_direct); CFRelease(pins); CFRelease(direct);
    return ok;
}
