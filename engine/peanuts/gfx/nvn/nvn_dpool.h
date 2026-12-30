// The descriptor pools' ranges in the host's texture and sampler tables (nvn_dpool.c "Descriptor pools"): each pool gets a base, its registrations go to base + ID, so two pools
// that use the same IDs do not meet. Free of locks and of NVN, so engine/host/tests/t_nvn_dpool.c can check it; the caller holds its lock.
#ifndef NVN_DPOOL_H
#define NVN_DPOOL_H
#include <stdint.h>   // r32: INT32_MAX

// ASTLIBRA Revision keeps hundreds of small texture and sampler pools live during play (257 and 272 entries: NVN's 256 reserved descriptors, then 1 or 16 of the game's),
// makes thousands more and never finalizes them. With 16 ranges of 512 every pool from the 17th read the first pool's numbering (button icons on the title screen,
// scene art in the dialogue box, the HUD drawn from the font page).
// - A small pool (NVN_DPOOL_SMALL entries or fewer) gets a range for its IDs past the reserved ones only (NVN_DPOOL_RESERVED: nvnDeviceGetInteger 0x11 / 0x12):
//   16 host entries for a 272-entry pool instead of 512. Applications never register into the reserved IDs (Fire Emblem: Three Houses' pools fill from 256 up)
//   Registrations into them are skipped (nvn_dpool.c dpool_id), and the Android replay reads a bound handle's ID below 256 of a small pool as no descriptor
//   (nvn_dpool.c nvn_dpool_base_first: vka_bind.c ubo_tex_id / ubo_samp_id) instead of base + ID, which is in the previous pool's range.
//   TODO: macOS (nvn_mtl.m ubo_tex_id / pool_gpu, nvn_record.c bind_handles / DrawTexture / BindTexture at recording) still adds base + ID there
// - limit: the IDs the host table can address (textures NVN_DPOOL_TEX_IDS, the registry vka_treg.h holds; samplers 16,384, nvn_dpool.c g_spt); 0 for none.
//   the Android sampler table holds up to 32,768 IDs (vka_tex_desc.c gpb_reg_samp, g_nsamp_slots: 4096 * 8, capped by the device's limits); small pools keep the
//   16,384 limit on purpose, so their recycling is unchanged, and large pools (always at the table's end) use the rest
//   Only small pools are held to it: a large pool always gets a range at the table's end, as before the small pools, and its IDs past the table are dropped where
//   they are registered (vka_tex_desc.c gpb_reg_samp, vka_treg.h treg). Trails through Daybreak II keeps three 1,048,576-entry texture pools live: bases 0, 1 M and 2 M
// - When every slot or the table is taken, the small pool least recently initialized, registered into or bound gives its slot up to a new small pool (evicted
//   counts them). Only small pools take part: a large pool is never given up and never takes a range given up, so the first pool and the scenes' pools keep
//   their numbering. A pool given up registers nothing more (nvn_dpool_id: its IDs would be the first pool's). A command buffer recorded against a small
//   pool that is given up later reads, when it is replayed: on Android the first pool's numbering (base 0, first ID 0: vka_draw.c resolves the bound pool at
//   replay, with the "[RED] ... given up for a newer one is used again" line); on macOS the newer pool's descriptors in that range (bind_handles adds
//   CB(c)->tex_base / samp_base at recording)
#define NVN_NDPOOL 1024
#define NVN_DPOOL_TEX_IDS (16 << 20)
#define NVN_DPOOL_RESERVED 256
#define NVN_DPOOL_SMALL 512
#define NVN_DPOOL_GRAIN 16
// store: where the pool's descriptors live (its memory pool's memory + offset), NULL when not known. In NVN two pool objects initialized over the same memory
// see the same descriptors, so they share one range (an alias: cap 0, never handed out as a free range)
// lo, cap: the host entries the range holds (lo .. lo + cap); base: what the pool's IDs are added to (lo, or lo - 256 for a small pool); pool NULL: a finalized pool's range
/* r154 (03-3): dead = el objeto pool finalizado cuyo rango era este
 * slot. Sin el, un pool finalizado era indistinguible de uno nunca
 * colocado y, si nada habia sido expulsado, nvn_dpool_id lo numeraba
 * desde 0: registrar en el pisaba los descriptores del primer pool.
 * La tumba se pierde si el slot se recicla (parcial, acotado). */
typedef struct { const void *pool; int base, lo, cap, small; const void *store; uint64_t use; const void *dead; } nvn_dpool_ent;   /* r232 (03-1): use/clock de 32 bits envolvian: tras 2^31 toques sin usar un pool, la comparacion con signo del LRU lo leia como recien usado y expulsaba otro vivo */
/* r189 (03-1): hint solo recuerda un pool: alternar registros/binds
 * entre dos pools alejados escaneaba hasta NVN_NDPOOL entradas por
 * llamada (cientos de pools vivos, ASTLIBRA). Cache directa de 64
 * slots por puntero, validada siempre contra e[slot].pool: un slot
 * liberado/reciclado no casa y se busca como antes. */
typedef struct { const void *pool; int slot; } nvn_dpool_cache;
typedef struct { nvn_dpool_ent e[NVN_NDPOOL]; int n, next, limit, hint; uint64_t clock; unsigned evicted;   /* r232 (03-1) */ nvn_dpool_cache cache[64]; } nvn_dpool_tab;   // n slots made, next: where a new range starts
static inline unsigned nvn_dpool_cache_at(const void *pool) { uint64_t x = (uint64_t)(uintptr_t)pool >> 4; x *= 0x9e3779b97f4a7c15ull; return (unsigned)(x >> 58) & 63; }

static inline int nvn_dpool_range_live(const nvn_dpool_tab *t, int skip, int lo) {   // another live object uses the range starting at lo
    if (!t) return 0;   // r32
    for (int i = 0; i < t->n && i < NVN_NDPOOL; i++) if (i != skip && t->e[i].pool && t->e[i].lo == lo) return 1;
    return 0;
}
// A new range of `size` host entries at the table's end; -1 past the limit, which holds only for a small pool
static inline int nvn_dpool_grow(nvn_dpool_tab *t, int size, int small) {
    /* r32: size/next wrapped int and the new range aliased an old one */
    if (!t || size <= 0 || t->next < 0 || size > INT32_MAX - t->next) return -1;
    if (small && t->limit < 0) return -1;   // r80: a corrupt limit was no limit
    if (small && t->limit > 0 && t->next + size > t->limit) return -1;
    int lo = t->next; t->next += size; return lo;
}

// The least recently used live small pool that can give its slot up: with need > 0, one whose range holds `need` entries and no other live object shares; with need 0,
// any (an alias's slot, or a range nobody else uses). -1: none. A pool whose range another live object shares is passed over (a few tries: the scan stays linear)
static inline int nvn_dpool_lru_small(const nvn_dpool_tab *t, int need) {
    if (!t || need < 0) return -1;   // r32
    int skip[8], ns = 0;
    for (;;) {
        int v = -1;
        for (int i = 0; i < t->n && i < NVN_NDPOOL; i++) {
            const nvn_dpool_ent *e = &t->e[i];
            if (!e->pool || e->small != 1 ||   /* r80: small=2 was evictable */ (need ? e->cap < need : 0) || (v >= 0 && e->use >= t->e[v].use)   /* r232 (03-1): orden total en 64 bits, sin ventana de envoltura */) continue;
            int sk = 0; for (int k = 0; k < ns; k++) sk |= skip[k] == i;
            if (!sk) v = i;
        }
        if (v < 0) return -1;
        if (!(need ? 0 : !t->e[v].cap) && nvn_dpool_range_live(t, v, t->e[v].lo)) { if (ns == 8) return -1; skip[ns++] = v; continue; }
        return v;
    }
}

// The pool's base: its own if it has one; the base of a pool over the same storage (store); else the smallest finalized range that holds it, else a new range at the
// table's end, else (a small pool only) the least recently used small pool's slot. -1: no slot at all (the caller numbers it from 0, sharing the first pool's IDs). A pool that takes a
// finalized range finds the old pool's registrations there until it registers its own, as an NVN pool's new descriptors are whatever its memory held
static inline int nvn_dpool_add2(nvn_dpool_tab *t, const void *pool, int n, const void *store) {
    /* r32: pool NULL matched a finalized entry and took its base; n
     * negative/huge wrapped need to a range another pool owns */
    if (!t || !pool || n <= 0 || n > INT32_MAX - 512) return -1;
    if (t->n < 0) t->n = 0;
    if (t->n > NVN_NDPOOL) t->n = NVN_NDPOOL;
    int small = t->n > 0 && n > NVN_DPOOL_RESERVED && n <= NVN_DPOOL_SMALL;   // the first pool keeps base 0 and its whole range
    int need = small ? (n - NVN_DPOOL_RESERVED + NVN_DPOOL_GRAIN - 1) & ~(NVN_DPOOL_GRAIN - 1) : (n + 255) & ~255, fit = -1, lo;
    t->clock++;
    for (int i = 0; i < t->n; i++) if (t->e[i].dead == pool) t->e[i].dead = 0;   /* r154 (03-3): vivo otra vez */
    for (int i = 0; i < t->n; i++) if (t->e[i].pool == pool) {
        /* r106: re-Initialize del mismo objeto con otro tamano/storage
         * devolvia la base vieja con su cap/small/store: un pool mayor
         * perdia los IDs pasados el cap viejo y uno menor aceptaba IDs
         * fuera de su tamano. Si el rango actual sirve (o es un alias
         * sobre el mismo storage), se conserva; si no, el rango queda
         * libre y se asigna de nuevo abajo. */
        /* r234 (03-1): el alias (cap 0) se conservaba al re-Initialize
         * mayor sin mirar el cap del rango compartido: los IDs pasados
         * ese cap se rechazaban en nvn_dpool_id aunque el objeto ya
         * declaraba n. El alias solo sirve si el rango aguanta need,
         * como al crearlo abajo; si no, se reasigna como el dueno. */
        int alias_ok = 0;
        if (!t->e[i].cap && store && t->e[i].store == store && (t->e[i].small == 1) == small) {
            int range_cap = 0;
            for (int k = 0; k < t->n; k++) if (t->e[k].lo == t->e[i].lo && t->e[k].cap > range_cap) range_cap = t->e[k].cap;
            alias_ok = range_cap >= need;
        }
        if ((t->e[i].small == 1 ? small && t->e[i].cap >= need : t->e[i].cap >= n) || alias_ok) {
            t->e[i].use = t->clock; t->hint = i; if (store) t->e[i].store = store;
            if (t->e[i].cap && !nvn_dpool_range_live(t, i, t->e[i].lo)) {   /* r106: un pool menor no acepta IDs de su tamano anterior */
                int want = t->e[i].small == 1 ? need : (n + 255) & ~255;
                if (want < t->e[i].cap) t->e[i].cap = want;
            }
            return t->e[i].base;
        }
        t->e[i].dead = pool; t->e[i].pool = 0; break;   /* r154 (03-3): si la reasignacion falla, no numerar desde 0 */
    }
    if (store) {
        int own = -1, slot = -1;
        for (int i = 0; i < t->n; i++) if (t->e[i].store == store && t->e[i].lo >= 0 && t->e[i].base >= 0 && t->e[i].cap >= need && (t->e[i].small == 1) == small && (own < 0 || t->e[i].cap > t->e[own].cap)) own = i;
        if (own >= 0) {
            if (!t->e[own].pool) { t->e[own].pool = pool; t->e[own].use = t->clock; t->hint = own; return t->e[own].base; }   // the storage's own range, finalized: this object takes it back   /* r173 (03-8): hint sin poner, cada id escaneaba la tabla */
            for (int i = 0; i < t->n && slot < 0; i++) if (!t->e[i].pool && !t->e[i].cap) slot = i;   // a finalized alias's slot
            if (slot < 0 && t->n < NVN_NDPOOL) slot = t->n++;
            // no slot: the newest alias of this storage gives its slot (the game made another object over the same memory without finalizing the old one)
            for (int i = t->n - 1; i >= 0 && slot < 0; i--) if (t->e[i].store == store && !t->e[i].cap) slot = i;
            if (slot >= 0) { nvn_dpool_ent o = t->e[own]; if (t->e[slot].pool && t->e[slot].pool != pool && t->evicted < ~0u) t->evicted++;   /* r167 (03-8): evicted envolvia a 0 y nvn_dpool_id volvia a numerar desde 0 un pool expulsado (IDs del primer pool); saturar, solo se mira != 0 */   /* r134 (03-4): el alias que cede su slot quedaba sin contar como expulsado y nvn_dpool_id lo numeraba desde 0 (IDs del primer pool) */ t->e[slot] = (nvn_dpool_ent){pool, o.base, o.lo, 0, small, store, t->clock, 0}   /* r190 (03-10): dead explicito, -Wextra */; t->hint = slot; return o.base; }   /* r173 (03-8) */
        }
    }
    /* r189 (03-2): cada candidato libre llamaba a range_live, que
     * escanea toda la tabla: add era O(n^2) con n=1024 y miles de
     * pools. Conjunto hash de los lo vivos una vez; el candidato es
     * libre, asi que el skip de range_live no cambia el resultado. */
    { int live_lo[2048]; for (int i = 0; i < 2048; i++) live_lo[i] = -1;
      for (int i = 0; i < t->n; i++) if (t->e[i].pool && t->e[i].lo >= 0) {
          unsigned h = ((unsigned)t->e[i].lo * 2654435761u) >> 21;
          while (live_lo[h] >= 0 && live_lo[h] != t->e[i].lo) h = (h + 1) & 2047;
          live_lo[h] = t->e[i].lo;
      }
      for (int i = 0; i < t->n; i++) {
          if (t->e[i].pool || t->e[i].lo < 0 || t->e[i].cap < need) continue;
          unsigned h = ((unsigned)t->e[i].lo * 2654435761u) >> 21;
          while (live_lo[h] >= 0 && live_lo[h] != t->e[i].lo) h = (h + 1) & 2047;
          if (live_lo[h] < 0 && (fit < 0 || t->e[i].cap < t->e[fit].cap)) fit = i;
      } }
    if (fit >= 0) lo = t->e[fit].lo, need = t->e[fit].cap;
    else if (t->n < NVN_NDPOOL && (lo = nvn_dpool_grow(t, need, small)) >= 0) fit = t->n++;
    else if (small) {   // every slot or the table is taken: the least recently used small pool gives its slot up. Large pools are never given up
        int v = t->n == NVN_NDPOOL ? nvn_dpool_lru_small(t, 0) : -1;   // the slots ran out: the least recently used small pool's slot
        if (v >= 0 && t->e[v].cap >= need && !nvn_dpool_range_live(t, v, t->e[v].lo)) lo = t->e[v].lo, need = t->e[v].cap;   // with its range
        else if (v < 0 || (lo = nvn_dpool_grow(t, need, small)) < 0) {   // or with a new range (its own is too small, or shared by its other object)
            v = nvn_dpool_lru_small(t, need);   // the table is full: the least recently used small pool whose range holds the new one
            if (v < 0) return -1;
            lo = t->e[v].lo, need = t->e[v].cap;
        }
        fit = v;   /* r129 (03-8): evicted subia aqui, antes del grow de abajo que puede fallar y devolver -1 con la victima aun viva: el diagnostico contaba expulsiones que no ocurrieron */
    } else return -1;   // a large pool with every slot taken: it shares the first pool's numbering
    if (small && lo < NVN_DPOOL_RESERVED) {   // the first pool's range (from 0): a small pool there would number its IDs below 0, so it takes it whole, or a new range
        if (need >= n) small = 0;
        else { int g = nvn_dpool_grow(t, need, small); if (g < 0) return -1; lo = g; }
    }
    if (t->e[fit].pool && t->e[fit].pool != pool && t->evicted < ~0u) t->evicted++;   /* r129 (03-8): solo al sobrescribir de verdad un pool vivo; r167 (03-8): saturar, no envolver a 0 */
    t->e[fit] = (nvn_dpool_ent){pool, small ? lo - NVN_DPOOL_RESERVED : lo, lo, need, small, store, t->clock, 0}   /* r190 (03-10) */;
    t->hint = fit;
    return t->e[fit].base;
}
static inline int nvn_dpool_add(nvn_dpool_tab *t, const void *pool, int n) { return nvn_dpool_add2(t, pool, n, 0); }
static inline int nvn_dpool_slot(const nvn_dpool_tab *t, const void *pool) {   // the pool's slot, -1 when it has none
    if (!t || !pool) return -1;   // r32: NULL matched every finalized slot
    if (t->hint >= 0 && t->hint < NVN_NDPOOL && t->hint < t->n && t->e[t->hint].pool == pool) return t->hint;   // r80: corrupt n let hint read past the table
    { const nvn_dpool_cache *c = &t->cache[nvn_dpool_cache_at(pool)];   /* r189 (03-1) */
      if (c->pool == pool && c->slot >= 0 && c->slot < NVN_NDPOOL && c->slot < t->n && t->e[c->slot].pool == pool) return c->slot; }
    for (int i = 0; i < t->n && i < NVN_NDPOOL; i++) if (t->e[i].pool == pool) return i;
    return -1;
}
static inline void nvn_dpool_cache_put(nvn_dpool_tab *t, const void *pool, int slot) {   /* r189 (03-1) */
    if (!t || !pool || slot < 0) return;
    nvn_dpool_cache *c = &t->cache[nvn_dpool_cache_at(pool)]; c->pool = pool; c->slot = slot;
}
static inline int nvn_dpool_find(const nvn_dpool_tab *t, const void *pool) {   // its base; 0 when it has none
    int i = nvn_dpool_slot(t, pool);
    return i < 0 || t->e[i].base < 0 ? 0 : t->e[i].base;   /* r192 (03-8): una base negativa corrupta salia como base valida contra el contrato */
}
// nvn_dpool_find for a use of the pool (a registration or a bind): marks it recently used; -1 when it has no slot. *small: whether its IDs below 256 have no range
static inline int nvn_dpool_touch(nvn_dpool_tab *t, const void *pool, int *small) {
    if (small) *small = 0;   /* r196 (03-3): sin slot, *small quedaba del pool anterior (nvn_dpool_id ya lo ponia) */
    int i = nvn_dpool_slot(t, pool);
    if (i < 0) return -1;
    t->e[i].use = ++t->clock; t->hint = i; nvn_dpool_cache_put(t, pool, i);   /* r189 (03-1) */
    if (small) *small = t->e[i].small == 1;
    return t->e[i].base;
}
// The host ID of a pool's ID for a registration or a bind (marks the pool used), -1 to skip it. *why: 0 placed; 1 a reserved ID (below 256) of a small pool, skipped;
// 2 the pool was given up for a newer one (evicted), skipped: its IDs would overwrite the first pool's; 3 a pool never placed (nothing given up yet: the table
// was full of large pools), numbered from 0 as before the small pools. *small (may be NULL): whether the pool is small
static inline int nvn_dpool_id(nvn_dpool_tab *t, const void *pool, int id, int *why, int *small) {
    int sm = 0, b = t ? nvn_dpool_touch(t, pool, &sm) : -1;   // r32: why may be NULL, id negative named another pool's entry
    if (small) *small = sm;
    if (id < 0) { if (why) *why = 1; return -1; }
    if (b < 0) { int dead = 0; if (t && pool) for (int i = 0; i < t->n && i < NVN_NDPOOL; i++) dead |= t->e[i].dead == pool;   /* r154 (03-3) */
        /* r194 (03-7): slot vivo con base negativa corrupta contaba como nunca colocado y numeraba desde 0 (IDs del primer pool) si nada habia sido expulsado */
        if (t && pool && nvn_dpool_slot(t, pool) >= 0) dead = 1;
        if (why) *why = dead || (t && t->evicted) ? 2 : 3;
        return dead || (t && t->evicted) ? -1 : id; }
    if (sm && id < NVN_DPOOL_RESERVED) { if (why) *why = 1; return -1; }
    /* r80: an ID past the pool's range named the next pool's entry. The
     * range's cap is the largest cap at its lo (an alias holds cap 0). */
    { int i = nvn_dpool_slot(t, pool), cap = t->e[i].cap;
      if (!cap) for (int k = 0; k < t->n && k < NVN_NDPOOL; k++) if (t->e[k].lo == t->e[i].lo && t->e[k].cap > cap) cap = t->e[k].cap;
      if (!cap || (sm ? id - NVN_DPOOL_RESERVED >= cap : id >= cap)) { if (why) *why = 1; return -1; }   /* r232 (03-2): 256+cap desbordaba con signo (UB) con un cap forjado cerca de INT32_MAX; id>=256 ya esta garantizado por la guarda de reservados */ }
    if (id > INT32_MAX - b) { if (why) *why = 1; return -1; }
    if (why) *why = 0;
    return b + id;
}
static inline int nvn_dpool_live(const nvn_dpool_tab *t) { int k = 0; if (!t) return 0; for (int i = 0; i < t->n && i < NVN_NDPOOL; i++) k += t->e[i].pool != 0; return k; }
// nvnTexturePoolFinalize / nvnSamplerPoolFinalize: the pool's range is free for a later pool (kept at its place: the table does not shrink)
static inline void nvn_dpool_release(nvn_dpool_tab *t, const void *pool) { int i = t ? nvn_dpool_slot(t, pool) : -1; if (i >= 0) { t->e[i].dead = pool; t->e[i].pool = 0; } }   /* r154 (03-3) */
#endif
