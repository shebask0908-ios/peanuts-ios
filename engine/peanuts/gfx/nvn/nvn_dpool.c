// NVN texture and sampler pools: one ID range per pool in the host tables (nvn_dpool.h), DM_NVN_TEXPOOL_RANGE
#include "nvn_internal.h"

// ---------- Descriptor pools ----------
// One ID space per pool. In NVN a texture or sampler ID indexes the pool the command buffer has bound (SetTexturePool / SetSamplerPool), and two pools may use the same IDs. The replay keeps
// one table for each kind, so every pool gets a base in it, in creation order: registrations go to base + ID, and binds recorded on a command buffer get the base of the pool that command
// buffer last bound (bind_handles). A game with one pool of each kind is unchanged (base 0).
// Fire Emblem: Three Houses: a 12,544-entry texture pool and a 3,856-entry sampler pool for the scene, and 4,096-entry ones its 2D UI command buffer binds. Both fill IDs from 256 up; the scene's
// default 8×8 white texture overwrote the UI's textures, and the title menu's labels, the name entry and other menus drew as plain bars or not at all. The scene also registers each draw's
// textures into fresh IDs of a ring in its large pool (8,729 and up a few seconds in); with the table's capacity taken from the last pool alone, those all read as empty slots and the screen was black
// The ranges: nvn_dpool.h
// small pools, table limits and least-recently-used slots (nvn_dpool.h). The tables' limits, which hold for small pools only: the texture IDs
// the host's texture registry holds (NVN_DPOOL_TEX_IDS = vka_treg.h TREG_PAGES * TREG_PAGE), 16,384 sampler IDs (the sampler table's size before it held 32,768,
// vka_tex_desc.c gpb_reg_samp: kept on purpose, so small sampler pools recycle as before; large pools always get a range at the table's end and use up to 32,768)
nvn_dpool_tab g_tpt = {.limit = NVN_DPOOL_TEX_IDS}, g_spt = {.limit = 4096 * 4};
static pthread_mutex_t g_dpool_mu = PTHREAD_MUTEX_INITIALIZER;
static int pow10_hit(int k) { int p = 1; while (p < k && p < 1000000000 / 10) p *= 10; return k == p; }
/* r163 (03-7): los contadores pow10 contaban para siempre con int:
 * tras ~2^31 llamadas el add_fetch desbordaba con signo (UB). Se
 * cuenta solo hasta pasar la ultima potencia que se anuncia. */
static int pow10_next(int *said) { int k = __atomic_load_n(said, __ATOMIC_RELAXED); if (k > 1000000000) return k; return __atomic_add_fetch(said, 1, __ATOMIC_RELAXED); }   // said at 1, 10, 100, ... times: a line per call buries the log
/* r117 (03-5): off negativo/pasado el pool (o pool finalizado/ajeno)
 * fabricaba un store fuera del pool que podia casar con el de otro
 * pool y compartir su rango de IDs. Sin store valido no hay alias:
 * el pool recibe rango propio como cualquier otro. */
static const void *dpool_store(const NVNmemoryPool *p, ptrdiff_t off) { pool_t o; return p && !plat_mem_read((uint64_t)(uintptr_t)p, &o, sizeof o) && o.magic == MAGIC('P', 'O', 'O', 'L') && nvn_pool_registered(p, &o.mem, &o.size, &o.flags) && o.mem && off >= 0 && (uint64_t)off < o.size ? (const void *)(o.mem + off) : 0; }   /* r129 (03-5); r150 (03-1): store de campos registrados de pool vivo */
/* r220 (03-3): registrar solo exigia el puntero al pool no nulo.
 * Un pool nunca inicializado/forjado no tiene slot ni tumba y, sin
 * expulsiones, nvn_dpool_id lo numeraba desde 0 (why=3, pensado
 * para el pool legitimo nunca colocado por tabla llena): pisaba
 * los descriptores del primer pool, y el id iba sin cota al
 * backend. El objeto tiene que ser el que Initialize escribio
 * (storage vivo, off/n validos) y el id caber en su n; el pool
 * legitimo nunca colocado sigue numerando desde 0 como antes. */
/* r221 (03-2): r220 exigia storage vivo, pero un objeto forjado
 * que apunta a un memory pool vivo con off/n plausibles pasaba
 * igual: sin slot ni tumba, dpool_id lo numeraba desde 0 y pisaba
 * el primer pool. La identidad no es el contenido guest: slot en
 * la tabla, o registro de inicializado-sin-colocar (dpool_add
 * cuando la tabla llena lo deja sin rango; su numeracion desde 0
 * es la legitima de r220). Finalize lo retira del registro. */
static plat_ptrmap_t *g_dpool_unplaced[2]; static unsigned g_dpool_unplaced_n[2];   // g_dpool_mu; 0 texture, 1 sampler
static int dpool_unplaced_has(int ki, const void *pool) {   // g_dpool_mu held
    return g_dpool_unplaced[ki] && plat_ptrmap_get(g_dpool_unplaced[ki], pool) != NULL;
}
static void dpool_unplaced_put(int ki, const void *pool) {   // g_dpool_mu held
    if (dpool_unplaced_has(ki, pool)) return;
    if (!g_dpool_unplaced[ki]) g_dpool_unplaced[ki] = plat_ptrmap_create();
    if (!g_dpool_unplaced[ki] || g_dpool_unplaced_n[ki] >= (1u << 18)) { LOG8("[RED] descriptor pool registry: no room to remember an unplaced pool; its registrations are refused"); return; }
    plat_ptrmap_set(g_dpool_unplaced[ki], pool, (void *)1);
    if (dpool_unplaced_has(ki, pool)) g_dpool_unplaced_n[ki]++;
    else LOG8("[RED] descriptor pool registry: no memory to remember an unplaced pool; its registrations are refused");
}
static void dpool_unplaced_del(int ki, const void *pool) {   // g_dpool_mu held
    if (!dpool_unplaced_has(ki, pool)) return;
    plat_ptrmap_remove(g_dpool_unplaced[ki], pool);
    if (g_dpool_unplaced_n[ki]) g_dpool_unplaced_n[ki]--;
}
static int dpool_reg_ok(nvn_dpool_tab *t, const void *pool, int id) {
    dpool_t dp;
    if (!pool || id < 0 || plat_mem_read((uint64_t)(uintptr_t)pool, &dp, sizeof dp) ||
        !dp.pool || dp.off < 0 || dp.n <= 0 || id >= dp.n || !dpool_store((const NVNmemoryPool *)dp.pool, (ptrdiff_t)dp.off)) return 0;
    pthread_mutex_lock(&g_dpool_mu);
    int ok = nvn_dpool_slot(t, pool) >= 0 || dpool_unplaced_has(t == &g_tpt ? 0 : 1, pool);   /* r221 (03-2) */
    pthread_mutex_unlock(&g_dpool_mu);
    return ok;
}
static int dpool_add(nvn_dpool_tab *t, const void *pool, int n, const void *store, const char *kind) {   // → the pool's base (assigned at its first Initialize)
    /* r169 (03-7): los contadores pow10 eran compartidos entre
     * texturas y samplers: el conteo de un tipo consumia las
     * lineas del otro y el «times so far» mezclaba ambos. */
    static int full_said[2], ev_said[2];
    int ki = t == &g_tpt ? 0 : 1;
    pthread_mutex_lock(&g_dpool_mu);
    unsigned ev0 = t->evicted;
    int had = t->n, b = nvn_dpool_add2(t, pool, n, store), live = nvn_dpool_live(t), next = t->next, slots = t->n;
    if (b < 0) dpool_unplaced_put(ki, pool); else dpool_unplaced_del(ki, pool);   /* r221 (03-2) */
    unsigned ev = t->evicted;
    pthread_mutex_unlock(&g_dpool_mu);
    if (b < 0) {
        int k = pow10_next(&full_said[ki]);   /* r163 (03-7); r169 (03-7) */
        if (pow10_hit(k)) LOG("[RED] %s pools: no slot left (%d live, table %d of %d, %d times so far): later ones share the first pool's numbering", kind, live, next, t->limit, k);
        return 0;
    }
    if (slots > had && had && slots <= 64) LOG("[nvn] pool #%d (%s, %d entries): numbered from %d in the host table, separate from the earlier pools", slots, kind, n, b);
    if (slots > had && (slots == 128 || slots == 256 || slots == 512 || slots == NVN_NDPOOL)) LOG("[nvn] %s pools: %d slots, %d live, table %d of %d", kind, slots, live, next, t->limit);
    if (ev > ev0 && pow10_hit(pow10_next(&ev_said[ki])))   /* r163 (03-7); r169 (03-7) */
        LOG("[nvn] %s pools: %u older ones given up for newer ones (%d live, %d slots, table %d of %d: the game makes new pools without finalizing the old)", kind, ev, live, slots, next, t->limit);
    return b;
}
// The host ID of a pool's ID; -1 to skip it: a reserved ID (below 256) of a small pool, or a pool given up for a newer one (nvn_dpool.h nvn_dpool_id: its IDs would
// overwrite the first pool's). A pool never placed (no pool given up yet) reads the first pool's numbering. *small (may be NULL): whether the pool is small
static int dpool_lookup(nvn_dpool_tab *t, const void *pool, int id, int *small) {
    static int lost_said[2], res_said[2];   /* r169 (03-7): por tipo, como en dpool_add */
    int ki = t == &g_tpt ? 0 : 1;
    pthread_mutex_lock(&g_dpool_mu);
    int why = 0, h = nvn_dpool_id(t, pool, id, &why, small); unsigned ev = t->evicted;
    pthread_mutex_unlock(&g_dpool_mu);
    const char *kind = t == &g_tpt ? "texture" : "sampler";
    /* r119 (03-6): el contador se releia sin atomico para el log (carrera) */
    if (why == 2) { int k = pow10_next(&lost_said[ki]);   /* r163 (03-7); r169 (03-7) */ if (pow10_hit(k))
        LOG("[RED] a %s pool given up for a newer one is used again (%d times so far, %u given up): its registrations are skipped, binds read the first pool's numbering", kind, k, ev); }
    if (why == 1) { int k = pow10_next(&res_said[ki]);   /* r163 (03-7); r169 (03-7) */ if (pow10_hit(k)) LOG("[RED] the game uses reserved %s ID %d of a small pool (%d times so far): skipped", kind, id, k); }
    return h;
}
static int dpool_id(nvn_dpool_tab *t, const void *pool, int id) { return dpool_lookup(t, pool, id, 0); }
// What a bound pool's IDs are added to: 0 (the first pool's numbering) for a pool with no slot. *first (may be NULL): its lowest ID with host entries, 256 for a small
// pool (whose reserved IDs below it would land in the previous pool's range through base + ID), else 0. Both from one look under the lock
static int dpool_base_first(nvn_dpool_tab *t, const void *pool, int *first) {
    /* r190 (03-3): pasar por dpool_lookup(NVN_DPOOL_RESERVED) perdia
     * las bases de nvn_dpool_base_set (cap=0, sin dueno con cap: el
     * chequeo de rango de r80 devuelve -1) y el replay numeraba desde
     * 0. La base es del slot, sin validar un ID; sin slot se conserva
     * el log de pool perdido de dpool_lookup. */
    int small = 0;
    pthread_mutex_lock(&g_dpool_mu);
    int base = nvn_dpool_touch(t, pool, &small);
    pthread_mutex_unlock(&g_dpool_mu);
    if (base < 0) { int sm = 0; (void)dpool_lookup(t, pool, NVN_DPOOL_RESERVED, &sm); }
    if (first) *first = base >= 0 && small ? NVN_DPOOL_RESERVED : 0;
    return base < 0 ? 0 : base;
}
int dpool_base(nvn_dpool_tab *t, const void *pool) { return dpool_base_first(t, pool, 0); }
static void dpool_release(nvn_dpool_tab *t, const void *pool) { pthread_mutex_lock(&g_dpool_mu); int ki = t == &g_tpt ? 0 : 1; int live = pool && (nvn_dpool_slot(t, pool) >= 0 || dpool_unplaced_has(ki, pool)); dpool_unplaced_del(ki, pool); nvn_dpool_release(t, pool); pthread_mutex_unlock(&g_dpool_mu);   /* r221 (03-2) */ if (!live) LOG8("[RED] %sPoolFinalize on a pool that is not live: nothing finalized", t == &g_tpt ? "Texture" : "Sampler"); } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */
int nvn_dpool_base(const void *pool, int tex) { return dpool_base(tex ? &g_tpt : &g_spt, pool); }   // the replay's bound pools (nvn_mtl.m state_op)
// the bound pool's base and its first ID with host entries, read together (the Android replay, vka_draw.c: vka_bind.c ubo_tex_id / ubo_samp_id
// read a handle's ID below it as no descriptor)
int nvn_dpool_base_first(const void *pool, int tex, int *first) { return dpool_base_first(tex ? &g_tpt : &g_spt, pool, first); }
// The Android frame replayer (engine/gfx/vk_android/vka_replay.c), which runs in the host library without the game: a captured descriptor pool's bases, as its Initialize gave them
void nvn_dpool_base_set(const void *pool, int tex_base, int samp_base) {
    /* r179 (03-7): bases negativas quedaban como rango (los binds
     * sumaban base+id a otro pool), cada llamada anadia otra entrada
     * del mismo pool (la primera, rancia, ganaba en slot) y si una
     * tabla estaba llena la otra si se anadia: tex/samp desincronizados.
     * Validar, reutilizar la entrada del pool y anadir en ambas o en
     * ninguna. */
    if (!pool || tex_base < 0 || samp_base < 0) return;
    pthread_mutex_lock(&g_dpool_mu);
    int ti = nvn_dpool_slot(&g_tpt, pool), si = nvn_dpool_slot(&g_spt, pool);
    if ((ti >= 0 || g_tpt.n < NVN_NDPOOL) && (si >= 0 || g_spt.n < NVN_NDPOOL)) {
        if (ti < 0) ti = g_tpt.n++;
        if (si < 0) si = g_spt.n++;
        g_tpt.e[ti] = (nvn_dpool_ent){pool, tex_base, tex_base, 0, 0, 0, 0, 0}   /* r190 (03-10) */;
        g_spt.e[si] = (nvn_dpool_ent){pool, samp_base, samp_base, 0, 0, 0, 0, 0}   /* r190 (03-10) */;
    }
    pthread_mutex_unlock(&g_dpool_mu);
}
// The pools each command buffer last bound are kept in its own host state (cmd_t tex_base / samp_base). They used to be a 64-entry list of command buffers that was never cleared:
// Dark Souls Remastered binds one of 12 sampler pools in more than 64 command buffers, and every later one read its samplers through the first pool's numbering
// DM_NVN_TEXPOOL_RANGE, the IDs each texture pool takes of the host table. Ys X: Nordics makes three texture pools of 1,048,576 entries each and uses them in turn, one a
// frame: they are numbered from 0, 1048576 and 2097152, past the 2^20 IDs Vulkan's set 1 addresses (vka_treg.h TREG_GPU) and the 20-bit texture ID of a handle bound on macOS
// (bind_handles), so pools #2 and #3 read pool #1's IDs: single frames with other textures (UI atlas, sky, garbage HUD) while the camera moved (Turnip, before the Android
// replay resolved handles against the executing pool and kept IDs from 2^20 on for direct binds). DM_NVN_TEXPOOL_RANGE=<entries> (restart; 0 or unset: off) gives each texture pool at most that many IDs (a multiple of 256), so several large pools fit below 2^20; its IDs from there (or from its own size,
// rounded up to 256) are dropped with a red line. A reused finalized range may be larger than the pool: the limit is the pool's own (texpool_lim), not its range's cap.
// Without the switch nothing here runs: registrations take the descriptor pools' host ID (dpool_id) as before, with no new lines; with it, the limit applies on top of that ID.
// Ys X: Nordics: 16384 (its IDs stay below 500).
#define TEXPOOL_TABLE (1 << 20)
static int g_texpool_range;
static void texpool_range_init(void) {
    /* r90: atoi de un valor enorme es UB y v+255 envolvia int a negativo.
     * r106: "16384junk" valia 16384 y un negativo enorme envolvia en
     * strtol sin mirar errno; solo digitos exactos cuentan. */
    const char *e = getenv("DM_NVN_TEXPOOL_RANGE"); long v = 0;
    /* r137 (03-7): un valor invalido (basura, negativo, enorme) caia
     * a 0 en silencio y el rango pedido no existia sin decirlo. */
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r197 (03-5): recorte/strtol escaneaban un env enorme entero por un conteo corto; pasado eso, invalido en rojo como la basura */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r146 (03-8): recorte env.txt; solo-espacios = no puesto */
    if (e && *e) { char *end; errno = 0; v = strtol(e, &end, 10);
        while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
        if (errno || end == e || *end || v < 0) { LOG("[RED] DM_NVN_TEXPOOL_RANGE: want a non-negative entry count; range off"); v = 0; } }
    /* r171 (03-10): pasado 2^20 se recortaba en silencio y el log
     * anunciaba el tope como lo pedido. */
    if (v > TEXPOOL_TABLE) { LOG("[RED] DM_NVN_TEXPOOL_RANGE: past the 2^20 host table; clamped to %d", TEXPOOL_TABLE); v = TEXPOOL_TABLE; }
    g_texpool_range = v > 0 ? (int)((v + 255) & ~255L) : 0;
    if (g_texpool_range) LOG("[nvn] texture pool range: %d IDs of the host table at most for each texture pool (DM_NVN_TEXPOOL_RANGE)", g_texpool_range);
}
static int texpool_range(void) {
    /* r106: el static pelado era una carrera entre dos Initialize a la
     * vez (mismo patron que shp_on, r91). */
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, texpool_range_init);
    return g_texpool_range;
}
// Per slot of g_tpt (under g_dpool_mu): the pool's limit, set at each Initialize, also when it takes a finalized range; 0: none (a slot nvn_dpool_base_set made for the
// frame replayer, which has no Initialize and registers host IDs straight into the table, vka_replay.c CAP_TREG), and the usage counters of the diagnostic below
static int g_texpool_lim[NVN_NDPOOL]; static _Atomic uint64_t g_texpool_nreg[NVN_NDPOOL]; static _Atomic int g_texpool_maxid[NVN_NDPOOL];
/* r169 (03-8): escaneo lineal por registro bajo g_dpool_mu,
 * derrotando el hint que dpool_id acababa de dejar en este
 * pool: registrar alternando pools con la tabla llena era
 * O(NVN_NDPOOL) por registro. nvn_dpool_slot mira el hint. */
static int texpool_slot(const void *pool) { return nvn_dpool_slot(&g_tpt, pool); }   // (caller holds g_dpool_mu)
static void texpool_init(const NVNtexturePool *tp, int n, int r) {   // DM_NVN_TEXPOOL_RANGE set: the pool's limit and a line for it
    pthread_mutex_lock(&g_dpool_mu);
    int i = texpool_slot(tp), base = i >= 0 ? g_tpt.e[i].base : 0;   /* r90: n+255 envolvia con n junto a INT_MAX */
    long rounded = ((long)n + 255) & ~255L; int lim = rounded < r ? (int)rounded : r;
    if (i >= 0) { g_texpool_lim[i] = lim; atomic_store(&g_texpool_nreg[i], 0); atomic_store(&g_texpool_maxid[i], 0); }
    pthread_mutex_unlock(&g_dpool_mu);
    if (i >= 0) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8)   /* r163 (03-8): fetch_add int sin tope, UB al envolver */ LOG("[nvn] texture pool #%d: %d entries, IDs 0-%d from host ID %d (DM_NVN_TEXPOOL_RANGE)%s", i + 1, n, lim - 1, base, base + lim > TEXPOOL_TABLE ? ": past the 2^20 IDs Vulkan's set 1 addresses" : ""); }   /* r156 (03-8): log por Initialize */
}
static int texpool_reg_id(const NVNtexturePool *tp, int id) {   // the host table ID of a registration, -1: dropped
    int h = dpool_id(&g_tpt, tp, id);   // the descriptor pools' own answer (dpool_lookup): -1 skips a reserved ID of a small pool or a pool given up
    if (!texpool_range() || h < 0) return h;   // without the switch that answer, with no line of its own
    pthread_mutex_lock(&g_dpool_mu); int i = texpool_slot(tp), base = i >= 0 ? g_tpt.e[i].base : 0, lim = i >= 0 && i < NVN_NDPOOL ? g_texpool_lim[i] : 0; pthread_mutex_unlock(&g_dpool_mu);
    if (i >= 0) {   // usage (diagnostic, with the key only): a line at each power of two of a pool's registrations from 64, with its highest ID so far
        int m = atomic_load(&g_texpool_maxid[i]); while (id > m && !atomic_compare_exchange_weak(&g_texpool_maxid[i], &m, id)) {}
        uint64_t k = atomic_fetch_add(&g_texpool_nreg[i], 1) + 1;
        if (!(k & (k - 1)) && k >= 64) LOG("[nvn] texture pool #%d (host base %d, range %d): %llu registrations, highest ID %d", i + 1, base, lim, (unsigned long long)k, atomic_load(&g_texpool_maxid[i]));
    }
    if (lim && id >= lim) {
        static _Atomic int n; if (atomic_load_explicit(&n, memory_order_relaxed) < 8 && atomic_fetch_add(&n, 1) < 8)   /* r163 (03-8) */ LOG("[RED] texture pool #%d: ID %d is past its host range of %d (DM_NVN_TEXPOOL_RANGE): the registration is dropped", i + 1, id, lim);
        return -1;
    }
    return h;   // the pool table's host ID, within the limit
}
NVN(nvnTexturePoolInitialize, NVNboolean, NVNtexturePool *tp, const NVNmemoryPool *p, ptrdiff_t off, int n) {
    if (!tp || !p || off < 0 || n <= 0) { LOG8("[RED] TexturePoolInitialize refused (no pool/storage, offset %td, count %d): not initialized", off, n); return 0; } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */   /* r90; r156 (03-8) */
    /* r168 (03-10): un pool finalizado/ajeno o un off pasado su
     * tamano daba store NULL y aun asi Initialize tenia exito y
     * registraba un rango de IDs sin storage. Sin store valido
     * no hay pool. Parcial: que los n descriptores quepan en el
     * pool no se comprueba, el tamano de descriptor no consta
     * en el arbol. */
    const void *store = dpool_store(p, off); if (!store) { LOG8("[RED] TexturePoolInitialize: storage pool is not live or offset %td is past it: not initialized", off); return 0; }
    dpool_t dp = {(const pool_t *)p, off, n};   /* r129 (03-5): objeto guest compuesto en host y entregado acotado; si no aterriza, no se registra */
    if (plat_mem_write((uint64_t)(uintptr_t)tp, &dp, sizeof dp)) { LOG8("[RED] TexturePoolInitialize: the pool object is not writable: not initialized"); return 0; } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */
    OLOG("TexturePool n=%d", n);
    int r = texpool_range(); dpool_add(&g_tpt, tp, r && n > r ? r : n, store, "texture");
    /* r114: g_tpt.next se leia sin lock tras soltarlo en dpool_add: dos
     * Initialize a la vez podian publicar la capacidad menor despues de
     * la mayor y los IDs altos leian como slots vacios. Publicar solo
     * crecimientos, serializados. */
    { static pthread_mutex_t cap_mu = PTHREAD_MUTEX_INITIALIZER; static int cap_set;
      pthread_mutex_lock(&cap_mu);
      pthread_mutex_lock(&g_dpool_mu); int nxt = g_tpt.next; pthread_mutex_unlock(&g_dpool_mu);
      if (nxt > cap_set) { cap_set = nxt; gpb_set_tex_pool_n(nxt); }
      pthread_mutex_unlock(&cap_mu); }
    if (r) texpool_init(tp, n, r);
    return 1;
}
NVN(nvnTexturePoolFinalize, void, NVNtexturePool *tp) { dpool_release(&g_tpt, tp); }   // its range is free for a later pool (nvn_dpool.h)
NVN(nvnTexturePoolRegisterTexture, void, const NVNtexturePool *tp, int id, const NVNtexture *t, const NVNtextureView *v) {
    /* r126 (03-1): solo se exigia no-nulo: una textura finalizada o
     * memoria ajena se registraba y el backend leia su descriptor
     * muerto (UAF). Magic TEX, como tex_ok en nvn_texture.c. */
    tex_t th; if (!tp || !t || plat_mem_read((uint64_t)(uintptr_t)t, &th, sizeof th) || th.magic != MAGIC('T','E','X',0)) { LOG8("[RED] TexturePoolRegisterTexture id %d refused (no pool/texture or dead texture): nothing registered", id); return; }   /* r186 (03-10): rechazo mudo, el guest creia registrado */
    /* r130 (03-10): se pasaba el puntero guest de textura/view al
     * backend, que lo leia en sitio (residual r129): una textura/view
     * corta o desmapeada tumbaba el host dentro del registro. Foto
     * host de ambas (el backend copia el descriptor al registrar,
     * como con el sampler); view ilegible = no se registra. */
    view_t vh; const view_t *vp = NULL;
    if (v) { if (plat_mem_read((uint64_t)(uintptr_t)v, &vh, sizeof vh)) { LOG8("[RED] TexturePoolRegisterTexture id %d refused (unreadable view): nothing registered", id); return; } view_sanitize(&vh); vp = &vh; }   /* r186 (03-10); r220 (03-4) */
    /* r153 (03-2): solo se exigia magic TEX: una textura forjada/
     * mutada (mem/serial arbitrarios) o finalizada se registraba y
     * el backend leia/subia desde ese rango. Storage exactamente
     * registrado del pool vivo bajo nvn_pool_use (GL sin pool vale,
     * como en Read/WriteTexels). Parcial: gpb_reg_* bajo el lock. */
    nvn_pool_use(1);
    int hid = nvn_tex_storage_ok(&th) && dpool_reg_ok(&g_tpt, tp, id) ? texpool_reg_id(tp, id) : -1;   /* r220 (03-3) */
    if (hid < 0) LOG8("[RED] TexturePoolRegisterTexture id %d refused (storage not live or id out of the pool): nothing registered", id);   /* r186 (03-10) */
    if (hid >= 0) gpb_reg_tex(hid, &th, vp);
    nvn_pool_use(0);
}
// Image descriptors live in the same pool index space as texture descriptors, and image handles are pool indices (nvnDeviceGetImageHandle; BindImages below), so an image
// registers into the same table. Hyrule Warriors: Age of Calamity registers the images its compute shaders write in the first battle (earlier games registered only textures)
NVN(nvnTexturePoolRegisterImage, void, const NVNtexturePool *tp, int id, const NVNtexture *t, const NVNtextureView *v) {
    tex_t th; if (!tp || !t || plat_mem_read((uint64_t)(uintptr_t)t, &th, sizeof th) || th.magic != MAGIC('T','E','X',0)) { LOG8("[RED] TexturePoolRegisterImage id %d refused (no pool/texture or dead texture): nothing registered", id); return; }   /* r186 (03-10) */
    view_t vh; const view_t *vp = NULL;   /* r130 (03-10): idem RegisterTexture */
    if (v) { if (plat_mem_read((uint64_t)(uintptr_t)v, &vh, sizeof vh)) { LOG8("[RED] TexturePoolRegisterImage id %d refused (unreadable view): nothing registered", id); return; } view_sanitize(&vh); vp = &vh; }   /* r220 (03-4) */
    nvn_pool_use(1);   /* r153 (03-2): idem RegisterTexture */
    int hid = nvn_tex_storage_ok(&th) && dpool_reg_ok(&g_tpt, tp, id) ? texpool_reg_id(tp, id) : -1;   /* r220 (03-3) */
    if (hid < 0) LOG8("[RED] TexturePoolRegisterImage id %d refused (storage not live or id out of the pool): nothing registered", id);
    if (hid >= 0) gpb_reg_image(hid, &th, vp);
    nvn_pool_use(0);
}
NVN(nvnSamplerPoolInitialize, NVNboolean, NVNsamplerPool *sp, const NVNmemoryPool *p, ptrdiff_t off, int n) {
    if (!sp || !p || off < 0 || n <= 0) { LOG8("[RED] SamplerPoolInitialize refused (no pool/storage, offset %td, count %d): not initialized", off, n); return 0; } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */   /* r90; r156 (03-8) */
    const void *store = dpool_store(p, off); if (!store) { LOG8("[RED] SamplerPoolInitialize: storage pool is not live or offset %td is past it: not initialized", off); return 0; }   /* r168 (03-10) */
    dpool_t dp = {(const pool_t *)p, off, n};   /* r129 (03-5) */
    if (plat_mem_write((uint64_t)(uintptr_t)sp, &dp, sizeof dp)) { LOG8("[RED] SamplerPoolInitialize: the pool object is not writable: not initialized"); return 0; } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */
    OLOG("SamplerPool n=%d", n); dpool_add(&g_spt, sp, n, store, "sampler"); return 1;
}
NVN(nvnSamplerPoolFinalize, void, NVNsamplerPool *sp) { dpool_release(&g_spt, sp); }   // (nvn_dpool.h)
NVN(nvnSamplerPoolRegisterSampler, void, const NVNsamplerPool *sp, int id, const NVNsampler *s) { samp_t sh; if (!sp || !s || plat_mem_read((uint64_t)(uintptr_t)s, &sh, sizeof sh) || sh.magic != MAGIC('S','M','P',0) || !samp_par_ok(&sh.p)) { LOG8("[RED] SamplerPoolRegisterSampler id %d refused (no pool/sampler or dead/forged sampler): nothing registered", id); return; }   /* r129 (03-5); r179 (03-9); r186 (03-10) */ int h = dpool_reg_ok(&g_spt, sp, id) ? dpool_id(&g_spt, sp, id) : -1; if (h < 0) LOG8("[RED] SamplerPoolRegisterSampler id %d refused (id out of the pool): nothing registered", id);   /* r220 (03-3) */ if (h >= 0) gpb_reg_samp(h, &sh.p); }
// straight from a builder, without a sampler object (FINAL FANTASY TACTICS - The Ivalice Chronicles registers its samplers this way)
NVN(nvnSamplerPoolRegisterSamplerBuilder, void, const NVNsamplerPool *sp, int id, const NVNsamplerBuilder *b) {
    if (!sp || !b) { LOG8("[RED] SamplerPoolRegisterSamplerBuilder id %d refused (no pool/builder): nothing registered", id); return; }   /* r186 (03-10) */
    /* r126 (03-1): los parametros se leian del builder guest en sitio
     * dentro del backend; copia host acotada (el backend copia los
     * parametros al registrar, como con el sampler). */
    /* r177 (03-9): &b->p envolvia con b cerca de UINT64_MAX y la
     * lectura acotada caia en memoria baja ajena. Direccion entera
     * con comprobacion de envoltura. */
    uint64_t ba = (uint64_t)(uintptr_t)b;
    if (ba > UINT64_MAX - offsetof(samp_builder_t, p) - sizeof(samp_par)) { LOG8("[RED] SamplerPoolRegisterSamplerBuilder id %d refused (builder address wraps): nothing registered", id); return; }   /* r186 (03-10) */
    samp_par par; if (plat_mem_read(ba + offsetof(samp_builder_t, p), &par, sizeof par) || !samp_par_ok(&par)) { LOG8("[RED] SamplerPoolRegisterSamplerBuilder id %d refused (unreadable/forged builder): nothing registered", id); return; }   /* r179 (03-9) */
    int h = dpool_reg_ok(&g_spt, sp, id) ? dpool_id(&g_spt, sp, id) : -1; if (h < 0) LOG8("[RED] SamplerPoolRegisterSamplerBuilder id %d refused (id out of the pool): nothing registered", id);   /* r220 (03-3) */ if (h >= 0) gpb_reg_samp(h, &par);
}
// Unreal Engine reads a descriptor pool's size back at device setup (Octopath Traveler 0)
/* r119 (03-6): dpool_t no tiene magic y Finalize no lo limpia: los
 * getters devolvian pool/offset/size rancios de un pool finalizado
 * (o de memoria nunca inicializada). Vivo = tiene slot en la tabla. */
static int dpool_live(nvn_dpool_tab *t, const void *pool) { pthread_mutex_lock(&g_dpool_mu); int r = nvn_dpool_slot(t, pool) >= 0; pthread_mutex_unlock(&g_dpool_mu); return r; }
static int dpool_snap(nvn_dpool_tab *t, const void *pool, dpool_t *out) { int ok = pool && dpool_live(t, pool) && !plat_mem_read((uint64_t)(uintptr_t)pool, out, sizeof *out) && out->pool && out->off >= 0 && out->n > 0; if (!ok) LOG8("[RED] %sPool getter on a pool that is not live: answering the empty value anyway", t == &g_tpt ? "Texture" : "Sampler"); return ok; } /* r187 (03-2): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-5); r179 (03-8): el objeto guest mutado devolvia pool nulo/off negativo/n<=0 como reales (Initialize exige los tres) */
NVN(nvnTexturePoolGetMemoryPool, const NVNmemoryPool *, const NVNtexturePool *tp) { dpool_t dp; return dpool_snap(&g_tpt, tp, &dp) ? (const NVNmemoryPool *)dp.pool : NULL; }   /* r129 (03-5) */
NVN(nvnTexturePoolGetMemoryOffset, ptrdiff_t, const NVNtexturePool *tp) { dpool_t dp; return dpool_snap(&g_tpt, tp, &dp) ? (ptrdiff_t)dp.off : 0; }   /* r129 (03-5) */
NVN(nvnTexturePoolGetSize, int, const NVNtexturePool *tp) { dpool_t dp; return dpool_snap(&g_tpt, tp, &dp) ? dp.n : 0; }   /* r129 (03-5) */
NVN(nvnSamplerPoolGetMemoryPool, const NVNmemoryPool *, const NVNsamplerPool *sp) { dpool_t dp; return dpool_snap(&g_spt, sp, &dp) ? (const NVNmemoryPool *)dp.pool : NULL; }   /* r129 (03-5) */
NVN(nvnSamplerPoolGetMemoryOffset, ptrdiff_t, const NVNsamplerPool *sp) { dpool_t dp; return dpool_snap(&g_spt, sp, &dp) ? (ptrdiff_t)dp.off : 0; }   /* r129 (03-5) */
NVN(nvnSamplerPoolGetSize, int, const NVNsamplerPool *sp) { dpool_t dp; return dpool_snap(&g_spt, sp, &dp) ? dp.n : 0; }   /* r129 (03-5) */
