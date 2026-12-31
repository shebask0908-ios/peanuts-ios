// NVN memory pools: Initialize / Finalize, the live-pool table, the pool census (DM_NVN_POOLS), flushed ranges, 64 KB alignment, buffer objects and pool queries
#include "nvn_internal.h"
__attribute__((weak)) void dm_gfx_pool_fileback(const void *mem, uint64_t size, int kind) { (void)mem; (void)size; (void)kind; }   // vka_mem.c (DM_MEM_FILEBACK)

// ---------- Pool census (DM_NVN_POOLS=1) ----------
// What the game's memory pools hold, to tell which of them the GPU needs as its own memory (on Android every pool with storage becomes placed Vulkan memory, committed whole:
// peanuts-docs/reference/memory.md "Placed pools commit what the game only reserved"). Per pool: its flags and size, the bytes its buffers and its textures cover (a union at 64 KiB),
// buffer-address queries, the bytes of it that physical mappings of virtual pools reach, and at the log the bytes that are not zero (4 KiB pages). Logged at presents 1, 60
// and 300, grouped by flags, then the largest pools. Coverage is what was ever covered (a finalized buffer or texture, an unmapped range keep their bits). Off: nothing is kept
enum { PC_SHIFT = 16 };
// hwm: the high-water mark, the largest end (offset + size) of a buffer or texture placed in the pool; logged when it has grown by 1 MiB or more since the last line or crosses
// 50, 75 or 90 % of the pool (hwm_log: the mark last logged), and a [RED] line for one placed outside the pool
typedef struct { const pool_t *p; const uint8_t *mem; uint64_t size; uint32_t flags, naddr, nbuf, ntex, nmap; uint8_t *bb, *tb, *mb; uint64_t hwm, hwm_log; } pcen;
static pcen *g_pc; static int g_npc, g_cpc;
static pthread_mutex_t g_pc_mu = PTHREAD_MUTEX_INITIALIZER;
/* r149 (03-5): el censo (solo DM_NVN_POOLS) buscaba linealmente por
 * identidad en cada pc_use/pc_add/pc_del bajo g_pc_mu: k pools y m
 * usos era O(k*m), y sin tope los bitmaps crecian con pools guest
 * sin fin. Indice hash identidad -> posicion con semilla por
 * proceso (sin memoria se apaga y se escanea), tope de entradas y
 * de bytes de bitmap; pasado el tope el diagnostico salta pools. */
enum { PC_MAX = 8192 };
static const pool_t **g_pc_keys; static int *g_pc_idx; static size_t g_pc_hcap, g_pc_hused; static int g_pc_hoff; static uint64_t g_pc_seed, g_pc_bytes;
static size_t pc_hash_slot(const pool_t *p) { uint64_t x=(uint64_t)(uintptr_t)p ^ g_pc_seed; x^=x>>30; x*=0xbf58476d1ce4e5b9ull; x^=x>>27; x*=0x94d049bb133111ebull; x^=x>>31; return (size_t)x & (g_pc_hcap-1); }
static int pc_hash_find(const pool_t *p) {   // g_pc_mu held; -1: no esta (o indice apagado: escanear)
    if (g_pc_hoff || !g_pc_hcap) return -2;
    size_t i=pc_hash_slot(p);
    for (size_t k=0;k<g_pc_hcap;k++) { if (!g_pc_keys[i]) return -1; if (g_pc_keys[i]==p) return g_pc_idx[i]; i=(i+1)&(g_pc_hcap-1); }
    return -1;
}
static void pc_hash_put(const pool_t *p, int idx) {   // g_pc_mu held
    if (g_pc_hoff) return;
    if (!g_pc_hcap || (g_pc_hused+1)*10>=g_pc_hcap*7) {
        size_t vivos=0; for (size_t k=0;k<g_pc_hcap;k++) vivos+=g_pc_keys[k] && g_pc_keys[k]!=(const pool_t *)1;   /* r266 (03-5): idem indice de texturas */
        size_t ncap=!g_pc_hcap?512:(vivos+1)*20<g_pc_hcap*7?g_pc_hcap:g_pc_hcap*2;
        const pool_t **nk=calloc(ncap,sizeof *nk); int *ni=calloc(ncap,sizeof *ni);
        if (!nk || !ni) { free(nk); free(ni); g_pc_hoff=1; return; }
        if (!g_pc_seed) arc4random_buf(&g_pc_seed,sizeof g_pc_seed);
        const pool_t **ok=g_pc_keys; int *oi=g_pc_idx; size_t ocap=g_pc_hcap, live=0;
        g_pc_keys=nk; g_pc_idx=ni; g_pc_hcap=ncap;
        for (size_t k=0;k<ocap;k++) if (ok[k] && ok[k]!=(const pool_t *)1) { size_t i=pc_hash_slot(ok[k]); while (g_pc_keys[i]) i=(i+1)&(g_pc_hcap-1); g_pc_keys[i]=ok[k]; g_pc_idx[i]=oi[k]; live++; }
        g_pc_hused=live; free(ok); free(oi);
    }
    size_t i=pc_hash_slot(p), tomb=SIZE_MAX;
    for (size_t k=0;k<g_pc_hcap;k++) {
        if (g_pc_keys[i]==(const pool_t *)1) { if (tomb==SIZE_MAX) tomb=i; }
        else if (!g_pc_keys[i]) { size_t at=tomb!=SIZE_MAX?tomb:i; g_pc_keys[at]=p; g_pc_idx[at]=idx; if (tomb==SIZE_MAX) g_pc_hused++; return; }
        else if (g_pc_keys[i]==p) { g_pc_idx[i]=idx; return; }
        i=(i+1)&(g_pc_hcap-1);
    }
    if (tomb!=SIZE_MAX) { g_pc_keys[tomb]=p; g_pc_idx[tomb]=idx; } else g_pc_hoff=1;
}
static void pc_hash_del(const pool_t *p) {   // g_pc_mu held
    if (g_pc_hoff || !g_pc_hcap) return;
    size_t i=pc_hash_slot(p);
    for (size_t k=0;k<g_pc_hcap;k++) { if (!g_pc_keys[i]) return; if (g_pc_keys[i]==p) { g_pc_keys[i]=(const pool_t *)1; return; } i=(i+1)&(g_pc_hcap-1); }
}
static uint64_t pc_entry_bytes(const pcen *c) { return 3 * ((((c->size + (1u << PC_SHIFT) - 1) >> PC_SHIFT) / 8) + 1); }
/* r124 (03-1): bool de env exacto. Antes todo lo que no era "0" o
 * vacio encendia, incluido "false" y la basura, y la cache era un
 * static pelado leido/escrito por varios hilos a la vez. */
static int pool_env_bool(const char *name, _Atomic int *slot) {
    int v = atomic_load_explicit(slot, memory_order_acquire);
    if (v < 0) {
        const char *e = getenv(name);
        int nv = nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on");   /* r142 (03-10) */
        if (!nvn_env_vacio(e) && !nv && !nvn_env_es(e, "0") && !nvn_env_es(e, "false") && !nvn_env_es(e, "off"))
            LOG("[RED] %s: not a boolean (want 1/true/on or 0/false/off); off", name);
        int expect = -1;
        if (atomic_compare_exchange_strong_explicit(slot, &expect, nv, memory_order_acq_rel, memory_order_acquire)) v = nv;
        else v = expect;
    }
    return v;
}
static _Atomic int g_pc_on = -1, g_vlog_on = -1;
uint64_t nvn_pool_registered(const void *pool, uint8_t **mem, uint64_t *size, uint32_t *flags);   /* r151 (03-7): definido abajo, con la tabla de vivos */
void nvn_pool_use(int on);   /* r152 (03-4): definido abajo, con la tabla de vivos */
static int pc_on(void) { return pool_env_bool("DM_NVN_POOLS", &g_pc_on); }
static pcen *pc_find_mem(const pool_t *p, const uint8_t *mem) {   // caller holds g_pc_mu; r131 (03-7): mem de la foto, no guest en sitio
    int i = pc_hash_find(p);
    if (i >= 0) return g_pc[i].mem == mem ? &g_pc[i] : NULL;
    if (i == -1) return NULL;
    for (i = g_npc - 1; i >= 0; i--) if (g_pc[i].p == p && g_pc[i].mem == mem) return &g_pc[i];
    return NULL;
}
static void pc_add(const pool_t *p, const pool_t *identity) {   /* r132 (03-6): campos de la foto host, identidad guest aparte */
    if (!pc_on() || !p || !p->mem || p->flags & NVN_MEMORY_POOL_FLAGS_VIRTUAL) return;   /* r92 */
    if (p->size > (64ull << 30)) return;   /* r92: nb envolvía y el bitmap quedaba corto para pc_mark */
    uint64_t nb = ((p->size + (1u << PC_SHIFT) - 1) >> PC_SHIFT) / 8 + 1;
    pthread_mutex_lock(&g_pc_mu);
    /* r149 (03-5): deduplicar antes de crecer (antes un duplicado con
     * la tabla llena forzaba realloc y podia perder la actualizacion)
     * y topes del diagnostico. */
    { int i = pc_hash_find(identity);
      if (i >= 0) { g_pc_bytes -= pc_entry_bytes(&g_pc[i]); free(g_pc[i].bb); free(g_pc[i].tb); free(g_pc[i].mb);
                    g_pc[i] = g_pc[--g_npc]; if (i < g_npc) pc_hash_put(g_pc[i].p, i); pc_hash_del(identity); }
      else if (i == -2) for (int k = 0; k < g_npc; k++) if (g_pc[k].p == identity) { g_pc_bytes -= pc_entry_bytes(&g_pc[k]); free(g_pc[k].bb); free(g_pc[k].tb); free(g_pc[k].mb); g_pc[k--] = g_pc[--g_npc]; } }
    if (g_npc >= PC_MAX || g_pc_bytes + 3 * nb > (64ull << 20)) {
        static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] pool census: cap reached (%d pools); later pools are not counted", g_npc);
        pthread_mutex_unlock(&g_pc_mu); return;
    }
    /* r145 (03-5): el censo es solo diagnostico (DM_NVN_POOLS): sin
     * memoria era die() creando pools guest, y el realloc fallido
     * dejaba g_pc a NULL con g_cpc ya doblado. Se salta la entrada. */
    if (g_npc == g_cpc) {
        int cap = g_cpc ? 2 * g_cpc : 256;
        pcen *grown = realloc(g_pc, (size_t)cap * sizeof *g_pc);
        if (!grown) { pthread_mutex_unlock(&g_pc_mu); return; }
        g_pc = grown; g_cpc = cap;
    }
    pcen c = {identity, p->mem, p->size, (uint32_t)p->flags, 0, 0, 0, 0, calloc(nb, 1), calloc(nb, 1), calloc(nb, 1), 0, 0};
    if (!c.bb || !c.tb || !c.mb) { free(c.bb); free(c.tb); free(c.mb); pthread_mutex_unlock(&g_pc_mu); return; }
    g_pc[g_npc] = c; pc_hash_put(identity, g_npc); g_npc++; g_pc_bytes += 3 * nb;
    pthread_mutex_unlock(&g_pc_mu);
}
static void pc_del(const pool_t *p) {
    if (!pc_on() || !p) return;
    /* r151 (03-7): casaba por el mem de la foto guest: mutarlo (o el
     * alias de MapVirtual, que mueve el mem registrado) dejaba la
     * entrada del censo viva hasta el tope. La identidad manda; los
     * llamantes son Finalize verificado y el rollback propio. */
    pthread_mutex_lock(&g_pc_mu);
    { int i = pc_hash_find(p);
      if (i >= 0) { g_pc_bytes -= pc_entry_bytes(&g_pc[i]); free(g_pc[i].bb); free(g_pc[i].tb); free(g_pc[i].mb);
                    g_pc[i] = g_pc[--g_npc]; if (i < g_npc) pc_hash_put(g_pc[i].p, i); pc_hash_del(p); }
      else if (i == -2) for (int k = 0; k < g_npc; k++) if (g_pc[k].p == p) { g_pc_bytes -= pc_entry_bytes(&g_pc[k]); free(g_pc[k].bb); free(g_pc[k].tb); free(g_pc[k].mb); g_pc[k] = g_pc[--g_npc]; break; } }
    pthread_mutex_unlock(&g_pc_mu);
}
static void pc_mark(uint8_t *bm, uint64_t size, int64_t off, uint64_t n) {
    if (off < 0 || (uint64_t)off >= size || !n) return;
    uint64_t e = n > size - (uint64_t)off ? size : (uint64_t)off + n;
    for (uint64_t b = (uint64_t)off >> PC_SHIFT; b <= (e - 1) >> PC_SHIFT; b++) bm[b >> 3] |= (uint8_t)(1u << (b & 7));
}
// The share of the pool a mark reaches: 0 below 50 %, 1 from 50 %, 2 from 75 %, 3 from 90 %
static int pc_band(uint64_t m, uint64_t size) { return !size ? 0 : m >= size - size / 10 ? 3 : m >= size - size / 4 ? 2 : m >= size - size / 2 ? 1 : 0; }   /* r92: m*10/size*9 envolvían */
void pc_use(const pool_t *p, int kind, int64_t off, uint64_t n) {   // kind: 'b' buffer, 't' texture, 'a' address query, 'm' mapped into a virtual pool
    if (!pc_on() || !p) return;
    pool_t ph; if (plat_mem_read((uint64_t)(uintptr_t)p, &ph, sizeof ph) || ph.magic != MAGIC('P', 'O', 'O', 'L')) return;   /* r131 (03-7): pool referenciado no probado en esta llamada */
    if (!nvn_pool_registered(p, &ph.mem, &ph.size, &ph.flags)) return;   /* r151 (03-7): pool vivo; el censo casa por identidad (el alias mueve mem) */
    pthread_mutex_lock(&g_pc_mu);
    pcen *c = pc_find_mem(p, ph.mem);
    if (!c) { int i = pc_hash_find(p); if (i >= 0) c = &g_pc[i]; else if (i == -2) for (int k = g_npc - 1; k >= 0; k--) if (g_pc[k].p == p) { c = &g_pc[k]; break; } }   /* r151 (03-7) */
    if (c && (kind == 'b' || kind == 't')) {
        static int nout;
        if ((off < 0 || (uint64_t)off > c->size || n > c->size - (uint64_t)off) && nout < 16) {
            nout++; LOG("[RED] [nvn] pool %p+%#llx: a %s at %s%#llx+%#llx lies outside the pool", (const void *)c->mem, (unsigned long long)c->size, kind == 't' ? "texture" : "buffer",
                        off < 0 ? "-" : "", (unsigned long long)(off < 0 ? -(uint64_t)off : (uint64_t)off), (unsigned long long)n);
        }
        if (off >= 0 && n <= UINT64_MAX - (uint64_t)off && (uint64_t)off + n > c->hwm) {   /* r92: off+n envolvía */
            c->hwm = (uint64_t)off + n;
            int band = pc_band(c->hwm, c->size), crossed = band > pc_band(c->hwm_log, c->size);
            if (crossed || c->hwm - c->hwm_log >= 1048576) {
                c->hwm_log = c->hwm;
                LOG("[nvn] pool %p+%#llx high-water %#llx (%.1f MiB free%s) by a %s at %#llx+%#llx", (const void *)c->mem, (unsigned long long)c->size, (unsigned long long)c->hwm,
                    c->hwm < c->size ? (c->size - c->hwm) / 1048576.0 : 0.0, !crossed ? "" : band == 3 ? ", past 90 %" : band == 2 ? ", past 75 %" : ", past 50 %",
                    kind == 't' ? "texture" : "buffer", (unsigned long long)off, (unsigned long long)n);
            }
        }
    }
    if (c) switch (kind) {
        case 'b': c->nbuf++; pc_mark(c->bb, c->size, off, n); break;
        case 't': c->ntex++; pc_mark(c->tb, c->size, off, n); break;
        case 'm': c->nmap++; pc_mark(c->mb, c->size, off, n); break;
        default: c->naddr++;
    }
    pthread_mutex_unlock(&g_pc_mu);
}
static uint64_t pc_cover(const pcen *c, const uint8_t *bm, int none) {   // bytes of the 64 KiB blocks marked in bm, or (none) marked in no map
    uint64_t n = 0, nb = (c->size + (1u << PC_SHIFT) - 1) >> PC_SHIFT;
    for (uint64_t b = 0; b < nb; b++) {
        int m = none ? !((c->bb[b >> 3] | c->tb[b >> 3] | c->mb[b >> 3]) >> (b & 7) & 1) : bm[b >> 3] >> (b & 7) & 1;
        if (m) { uint64_t lo = b << PC_SHIFT, hi = lo + (1u << PC_SHIFT); n += (hi > c->size ? c->size : hi) - lo; }
    }
    return n;
}
static uint64_t pc_nonzero(const pcen *c) {   // bytes in 4 KiB pages that are not all zero (reads the whole pool)
    uint64_t n = 0;
    for (uint64_t o = 0; o < c->size; o += 4096) {
        uint64_t k = c->size - o < 4096 ? c->size - o : 4096, v = 0;
        if (dm_guest_unmapped((uintptr_t)(c->mem + o), k)) continue;   // (not mapped by the guest: inaccessible)
        const uint64_t *q = (const uint64_t *)(const void *)(c->mem + o);
        for (uint64_t i = 0; i < k / 8 && !v; i++) v = q[i];
        if (v) n += k;
    }
    return n;
}
static const pcen *g_pc_sort;
static int pc_cmp(const void *a, const void *b) { uint64_t x = g_pc_sort[*(const int *)a].size, y = g_pc_sort[*(const int *)b].size; return x < y ? 1 : x > y ? -1 : 0; }
void pc_log(uint64_t present) {
    if (!pc_on()) return;
    /* r152 (03-4): el censo retenia g_pc_mu mientras leia enteros
     * todos los pools (pc_nonzero) y logueaba: pc_use/pc_add/pc_del
     * de cualquier hilo esperaban una lectura de GiB, y entre la
     * comprobacion dm_guest_unmapped y la lectura el guest podia
     * desmapear sin Finalize (TOCTOU). Foto profunda bajo el mutex,
     * calculo y log fuera; nvn_pool_use excluye el desmontaje de
     * Finalize durante la lectura. Un solo pc_log a la vez (el
     * comparador qsort usa un global). */
    static _Atomic int busy;
    if (atomic_exchange_explicit(&busy, 1, memory_order_acq_rel)) return;
    enum { NG = 32, NTOP = 24 };
    struct { uint32_t flags; int n; uint64_t size, buf, tex, map, none, nz, naddr; } g[NG]; int ng = 0;
    pthread_mutex_lock(&g_pc_mu);
    int npc = g_npc;
    pcen *snap = calloc((size_t)npc + 1, sizeof *snap);
    uint64_t *nz = calloc((size_t)npc + 1, sizeof *nz); int *ix = calloc((size_t)npc + 1, sizeof *ix);
    struct { uint64_t buf, tex, map, none; } *cov = calloc((size_t)npc + 1, sizeof *cov);
    int snap_ok = snap && nz && ix && cov;
    for (int i = 0; snap_ok && i < npc; i++) {
        snap[i] = g_pc[i];
        uint64_t nb = (((snap[i].size + (1u << PC_SHIFT) - 1) >> PC_SHIFT) / 8) + 1;
        snap[i].bb = malloc(nb); snap[i].tb = malloc(nb); snap[i].mb = malloc(nb);
        if (!snap[i].bb || !snap[i].tb || !snap[i].mb) { snap_ok = 0; break; }
        memcpy(snap[i].bb, g_pc[i].bb, nb); memcpy(snap[i].tb, g_pc[i].tb, nb); memcpy(snap[i].mb, g_pc[i].mb, nb);
    }
    pthread_mutex_unlock(&g_pc_mu);
    if (!snap_ok) {
        if (snap) for (int i = 0; i < npc; i++) { free(snap[i].bb); free(snap[i].tb); free(snap[i].mb); }
        free(snap); free(nz); free(ix); free(cov);
        atomic_store_explicit(&busy, 0, memory_order_release); return;
    }
    uint64_t all = 0, allnz = 0;
    nvn_pool_use(1);
    for (int i = 0; i < npc; i++) nz[i] = pc_nonzero(&snap[i]);
    nvn_pool_use(0);
    for (int i = 0; i < npc; i++) {
        const pcen *c = &snap[i]; int k = 0; ix[i] = i;
        while (k < ng && g[k].flags != c->flags) k++;
        if (k == ng) { if (ng == NG) k = NG - 1; else { memset(&g[ng], 0, sizeof g[ng]); g[ng].flags = c->flags; ng++; } }
        cov[i].buf = pc_cover(c, c->bb, 0); cov[i].tex = pc_cover(c, c->tb, 0); cov[i].map = pc_cover(c, c->mb, 0); cov[i].none = pc_cover(c, NULL, 1);
        g[k].n++; g[k].size += c->size; g[k].buf += cov[i].buf; g[k].tex += cov[i].tex; g[k].map += cov[i].map;
        g[k].none += cov[i].none; g[k].nz += nz[i]; g[k].naddr += c->naddr; all += c->size; allnz += nz[i];
    }
    g_pc_sort = snap; qsort(ix, (size_t)npc, sizeof *ix, pc_cmp);
    LOG("[nvn] pools at present %llu: %d pools, %.0f MiB, %.0f MiB not zero (by flags: count, MiB, covered by buffers, by textures, mapped into virtual pools, by none, not zero, address queries)",
        (unsigned long long)present, npc, all / 1048576.0, allnz / 1048576.0);
    for (int k = 0; k < ng; k++)
        LOG("[nvn]   flags %#05x: %d, %.0f MiB, buffers %.0f, textures %.0f, mapped %.0f, none %.0f, not zero %.0f, address queries %llu", g[k].flags, g[k].n, g[k].size / 1048576.0,
            g[k].buf / 1048576.0, g[k].tex / 1048576.0, g[k].map / 1048576.0, g[k].none / 1048576.0, g[k].nz / 1048576.0, (unsigned long long)g[k].naddr);
    for (int t = 0; t < npc && t < NTOP; t++) {
        const pcen *c = &snap[ix[t]];
        LOG("[nvn]   pool %p+%#llx flags %#05x: %u buffers %.1f MiB, %u textures %.1f MiB, %u mappings %.1f MiB, none %.1f MiB, not zero %.1f MiB, %u address queries, high-water %#llx",
            (const void *)c->mem, (unsigned long long)c->size, c->flags, c->nbuf, cov[ix[t]].buf / 1048576.0, c->ntex, cov[ix[t]].tex / 1048576.0, c->nmap,
            cov[ix[t]].map / 1048576.0, cov[ix[t]].none / 1048576.0, nz[ix[t]] / 1048576.0, c->naddr, (unsigned long long)c->hwm);
    }
    for (int i = 0; i < npc; i++) { free(snap[i].bb); free(snap[i].tb); free(snap[i].mb); }
    free(snap); free(nz); free(ix); free(cov);
    atomic_store_explicit(&busy, 0, memory_order_release);
}

// ---------- Memory pools ----------
/* r170 (03-7): pool y buffer builder eran las familias sin mutex
 * (texture/sampler/view/program lo tienen desde r166): dos setters
 * concurrentes se pisaban campos y un getter/Initialize podia ver
 * la foto a medio reescribir. *_load lo toma y *_store lo suelta;
 * getters/Initialize usan *_load_ro. La mutacion directa guest
 * sigue siendo TOCTOU (parcial). Orden: g_pl_init_mu -> g_pb_mu. */
static pthread_mutex_t g_pb_mu = PTHREAD_MUTEX_INITIALIZER;
static __thread int t_pb_held;
static int pb_load(const NVNmemoryPoolBuilder *b, pool_builder_t *h) { pthread_mutex_lock(&g_pb_mu); if (!b || plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h)) { pthread_mutex_unlock(&g_pb_mu); LOG8("[RED] nvnMemoryPoolBuilder setter/defaults: the builder is not readable: its previous contents are not kept"); return 0; } t_pb_held = 1; return 1; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */
static int pb_load_ro(const NVNmemoryPoolBuilder *b, pool_builder_t *h) { pthread_mutex_lock(&g_pb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h); pthread_mutex_unlock(&g_pb_mu); if (!ok) LOG8("[RED] nvnMemoryPoolBuilder getter/Initialize: the builder is not readable: answering the empty value / not initialized"); return ok; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */
/* r170 (03-8): store/defaults mudos (residual r159): si la entrega
 * no aterrizaba, el guest conservaba los valores anteriores y
 * Initialize usaba el builder viejo sin que nada lo dijera. */
static void pb_store(NVNmemoryPoolBuilder *b, const pool_builder_t *h) { if (!t_pb_held) pthread_mutex_lock(&g_pb_mu); t_pb_held = 0; if (!b) LOG8("[RED] nvnMemoryPoolBuilder setter/defaults with no builder: nothing set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, sizeof *h)) LOG8("[RED] nvnMemoryPoolBuilder setter: the builder is not writable: the previous storage/flags stay"); /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */ pthread_mutex_unlock(&g_pb_mu); }
NVN_SHARED(nvnMemoryPoolBuilderSetDefaults, void, NVNmemoryPoolBuilder *b) { pool_builder_t h = {0}; pb_store(b, &h); } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
/* r130 (03-1): setters/getters del builder de pool guest en sitio
 * (residual r129): un builder corto/solo-lectura/al borde de pagina
 * tumbaba el host. Snapshot host acotado y entrega acotada. */
NVN_SHARED(nvnMemoryPoolBuilderSetDevice, void, NVNmemoryPoolBuilder *b, NVNdevice *d) { pool_builder_t h; if (pb_load(b, &h)) { h.dev = d; pb_store(b, &h); } }
NVN_SHARED(nvnMemoryPoolBuilderSetStorage, void, NVNmemoryPoolBuilder *b, void *m, size_t n) { pool_builder_t h; if (pb_load(b, &h)) { h.mem = m; h.size = n; pb_store(b, &h); } }
NVN_SHARED(nvnMemoryPoolBuilderSetFlags, void, NVNmemoryPoolBuilder *b, int f) { pool_builder_t h; if (pb_load(b, &h)) { h.flags = f; pb_store(b, &h); } }
// the pool builder's getters (New Pokemon Snap reads the pool and its size back)
NVN_NOPROTO(nvnMemoryPoolBuilderGetDevice, NVNdevice *, const NVNmemoryPoolBuilder *b) { pool_builder_t h; return pb_load_ro(b, &h) ? h.dev : NULL; }
NVN_NOPROTO(nvnMemoryPoolBuilderGetMemory, void *, const NVNmemoryPoolBuilder *b) { pool_builder_t h; return pb_load_ro(b, &h) ? h.mem : NULL; }
NVN_NOPROTO(nvnMemoryPoolBuilderGetSize, size_t, const NVNmemoryPoolBuilder *b) { pool_builder_t h; return pb_load_ro(b, &h) ? h.size : 0; }
NVN_NOPROTO(nvnMemoryPoolBuilderGetFlags, int, const NVNmemoryPoolBuilder *b) { pool_builder_t h; return pb_load_ro(b, &h) ? (int)h.flags : 0; }
// Live pools, for threads that read a texture's pool after the game's call returned (the Vulkan replay). A registered texture keeps its pool's pointer, a guest address: the game
// may finalize the pool and unmap the memory holding the pool object (and the texture's storage) while the texture ID is still registered and not yet written by the replay
// (Mario Kart World on the phone, m22 / m23: SIGSEGV reading pool_t.vp of an unmapped pool object in nvn_sparse_pool, and earlier in an upload of that texture's storage). So the
// replay never reads a pool object directly: nvn_pool_live answers from this table, and reads the object only under its lock, which nvnMemoryPoolFinalize takes before anything is
// released (the game unmaps the object's memory after Finalize returns; vp itself changes under g_vp_mu, read here only as set or not). gen is the pool's Initialize serial: a
// pool initialized again at the same address is another pool. A reader that goes on to read the texture's storage holds nvn_pool_use (a read lock) from its liveness check until
// it is done; nvnMemoryPoolFinalize takes it for writing before the pool leaves the table, so a pool cannot be finalized, and its memory unmapped, under such a reader
/* r150 (03-1): la tabla guarda tambien mem/size/flags registrados
 * al publicar el pool. Antes solo guardaba identidad+gen y cada
 * ruta (Finalize/Flush/GetBufferAddress/Buffer*) combinaba esa
 * identidad viva con campos de una foto guest mutable: otro hilo
 * guest podia mutar mem/size/flags tras la foto y el host
 * desmontaba/anunciaba rangos forjados de un pool vivo. Los campos
 * que mandan son los registrados; MapVirtual alias actualiza mem
 * con nvn_pool_set_mem. */
typedef struct { const pool_t *p; uint64_t gen; uint8_t *mem; uint64_t size; uint32_t flags; } plive;
static plive *g_pl; static uint32_t g_npl, g_cpl; static uint64_t g_plgen;   // open addressing, g_cpl a power of two; p == (void *)1: a deleted slot; g_npl: used slots, deleted ones included
static pthread_mutex_t g_pl_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_rwlock_t g_pl_use = PTHREAD_RWLOCK_INITIALIZER;
void nvn_pool_use(int on) { if (on) pthread_rwlock_rdlock(&g_pl_use); else pthread_rwlock_unlock(&g_pl_use); }   // (never taken twice by one thread: a waiting writer would block the second)
static uint32_t pl_hash(const pool_t *p) { uint64_t h = (uint64_t)(uintptr_t)p * 0x9E3779B97F4A7C15ull; return (uint32_t)(h >> 32); }
static _Atomic uint64_t g_plfin;   // pools finalized (or initialized again at a live pool's address) so far: nvn_pool_fin
uint64_t nvn_pool_fin(void) { return atomic_load_explicit(&g_plfin, memory_order_acquire); }
static plive *pl_find(const pool_t *p) {   // caller holds g_pl_mu
    if (!g_cpl) return NULL;
    for (uint32_t i = pl_hash(p) & (g_cpl - 1), k = 0; k < g_cpl; k++, i = (i + 1) & (g_cpl - 1)) { if (!g_pl[i].p) return NULL; if (g_pl[i].p == p) return &g_pl[i]; }
    return NULL;
}
/* r146 (03-2): pools guest sin fin acababan en die() al crecer la
 * tabla de vivos. Sin memoria se conserva la tabla vieja y se sigue
 * en ella si queda hueco; llena sin poder crecer, el pool no se
 * registra (nvn_pool_live lo da por no vivo) con linea roja unica. */
static int pl_put(const pool_t *p, uint64_t gen, uint8_t *mem, uint64_t size, uint32_t flags) {   // caller holds g_pl_mu; 0: no registrado
    plive *e = pl_find(p); if (e) { e->gen = gen; e->mem = mem; e->size = size; e->flags = flags; atomic_fetch_add(&g_plfin, 1); return 1; }
    if ((g_npl + 1) * 2 > g_cpl) {   // rehash, dropping the deleted slots: twice the size only when the live pools need it
        uint32_t oc = g_cpl, live = 0; for (uint32_t i = 0; i < oc; i++) live += g_pl[i].p && g_pl[i].p != (const pool_t *)1;
        uint32_t nc = !oc ? 1024 : (live + 1) * 4 > oc ? oc * 2 : oc; plive *o = g_pl, *n = calloc(nc, sizeof *n);
        if (n) {
            g_pl = n; g_cpl = nc; g_npl = 0;
            for (uint32_t i = 0; i < oc; i++) if (o[i].p && o[i].p != (const pool_t *)1) (void)pl_put(o[i].p, o[i].gen, o[i].mem, o[i].size, o[i].flags);
            free(o);
        } else { static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] live pool table: no host memory to grow; new pools may go unregistered"); }
    }
    /* r152 (03-3): con OOM al crecer se conservaba la tabla vieja,
     * pero g_npl cuenta tambien los slots borrados: g_npl >= g_cpl
     * rechazaba el registro aunque quedaran borrados reutilizables.
     * Solo se rechaza si la sonda acotada no halla hueco real. */
    if (!g_cpl) return 0;
    uint32_t i = pl_hash(p) & (g_cpl - 1), k = 0;
    while (k < g_cpl && g_pl[i].p && g_pl[i].p != (const pool_t *)1) { i = (i + 1) & (g_cpl - 1); k++; }
    if (k >= g_cpl) return 0;
    if (!g_pl[i].p) g_npl++;   // (a deleted slot reused is counted already)
    g_pl[i] = (plive){p, gen, mem, size, flags};
    return 1;
}
void nvn_pool_note(const void *p) {   /* r146 (03-2); r150 (03-1): registrar la foto del pool host al anotarlo */
    pool_t oh; int ok = p && !plat_mem_read((uint64_t)(uintptr_t)p, &oh, sizeof oh) && oh.magic == MAGIC('P', 'O', 'O', 'L');
    pthread_mutex_lock(&g_pl_mu); (void)pl_put((const pool_t *)p, ++g_plgen, ok ? oh.mem : NULL, ok ? oh.size : 0, ok ? oh.flags : 0); pthread_mutex_unlock(&g_pl_mu);
}   // a pool object the host made itself (the frame replayer)
/* r150 (03-1): campos registrados de un pool vivo (0 = no vivo o
 * objeto ilegible/sin magic, como nvn_pool_live). */
uint64_t nvn_pool_registered(const void *pool, uint8_t **mem, uint64_t *size, uint32_t *flags) {
    if (mem) *mem = NULL; if (size) *size = 0; if (flags) *flags = 0;
    if (!pool) return 0;
    pthread_mutex_lock(&g_pl_mu); plive *e = pl_find((const pool_t *)pool); uint64_t g = e ? e->gen : 0;
    if (g) { pool_t oh; if (plat_mem_read((uint64_t)(uintptr_t)pool, &oh, sizeof oh) || oh.magic != MAGIC('P', 'O', 'O', 'L')) g = 0;
             else { if (mem) *mem = e->mem; if (size) *size = e->size; if (flags) *flags = e->flags; } }
    pthread_mutex_unlock(&g_pl_mu); return g;
}
void nvn_pool_set_mem(const void *pool, uint8_t *mem) {   /* r150 (03-1): MapVirtual alias mueve el almacenamiento */
    pthread_mutex_lock(&g_pl_mu); plive *e = pool ? pl_find((const pool_t *)pool) : NULL; if (e) e->mem = mem; pthread_mutex_unlock(&g_pl_mu);
}
static void pl_del(const pool_t *p) { pthread_mutex_lock(&g_pl_mu); plive *e = pl_find(p); if (e) { e->p = (const pool_t *)1; e->gen = 0; atomic_fetch_add(&g_plfin, 1); } pthread_mutex_unlock(&g_pl_mu); }   // (the slot stays counted until a grow)
// Whether pool is live: its Initialize serial (0: not live, or no pool), and under the table's lock its flags and whether it reads through a page table (nvn_sparse_pool)
uint64_t nvn_pool_live(const void *pool, unsigned *flags, int *sparse) {
    if (flags) *flags = 0;
    if (sparse) *sparse = 0;
    if (!pool) return 0;
    pthread_mutex_lock(&g_pl_mu); plive *e = pl_find((const pool_t *)pool); uint64_t g = e ? e->gen : 0;
    /* r132 (03-5): flags/vp se leian en sitio bajo el lock: pool
     * desmapeado sin Finalize tumbaba aunque la tabla dijera vivo.
     * Foto acotada; ilegible = no vivo. */
    if (g) { pool_t oh; if (plat_mem_read((uint64_t)(uintptr_t)pool, &oh, sizeof oh) || oh.magic != MAGIC('P', 'O', 'O', 'L')) g = 0;
             else { if (flags) *flags = (unsigned)e->flags; if (sparse) *sparse = oh.vp != NULL; } }   /* r150 (03-1): flags registrados, no de la foto guest */
    pthread_mutex_unlock(&g_pl_mu); return g;
}
// A descriptor names storage. After a pool is recreated, the same offset must still
// address the registered bytes. Only inspect the pool object while it is in the live table.
int nvn_pool_registration_live(const tex_t *t, uint64_t gen) {
    if (!t) return 0;   /* r92 */
    pthread_mutex_lock(&g_pl_mu);
    plive *e = pl_find(t->pool);
    int live = e && e->gen == gen;
    if (e && !live && t->mem && t->L.size && t->off >= 0) {
        pool_t ph;   /* r132 (03-5): mem/flags/size en sitio -> foto acotada */
        uint64_t off = (uint64_t)t->off;
        live = !plat_mem_read((uint64_t)(uintptr_t)e->p, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L') &&
            e->mem && !(e->flags & (NVN_MEMORY_POOL_FLAGS_VIRTUAL | NVN_MEMORY_POOL_FLAGS_PHYSICAL)) &&
            off <= e->size && t->L.size <= e->size - off &&
            (uintptr_t)t->mem >= (uintptr_t)e->mem && (uintptr_t)t->mem - (uintptr_t)e->mem == off;   /* r150 (03-1) */
    }
    pthread_mutex_unlock(&g_pl_mu);
    return live;
}
// Pools whose GPU address is not on a 64 KB boundary: on hardware NVN maps every pool at a GPU address aligned to the GPU's big page, here the GPU address is the storage's
// CPU address. StandardAllocator blocks of 64 KB and more are 64 KB aligned for that (engine/host/sa_align.h); a pool counted here took its storage from elsewhere (another
// allocator, a static buffer, a part of a larger block), and an engine that cuts it at 64 KB relative to its GPU address loses the front (Vanillaware's ring heaps). Counted, the first 8 logged
static _Atomic uint32_t g_pool_unaligned;
static void pool_check_big_align(const pool_t *o) {
    if (o->size < 0x10000 || !((uintptr_t)o->mem & 0xffff)) return;
    uint32_t k = atomic_fetch_add_explicit(&g_pool_unaligned, 1, memory_order_relaxed) + 1;
    if (k <= 8 || !(k & (k - 1))) LOG("[nvn] memory pool %p size %#llx flags %#x: GPU address %#llx is %#llx past a 64 KB boundary (hardware: big-page aligned); %u such pools so far",
        (const void *)o, (unsigned long long)o->size, o->flags, (unsigned long long)(uintptr_t)o->mem, (unsigned long long)((uintptr_t)o->mem & 0xffff), k);
}
// Host-page-aligned re-backing for misaligned PHYSICAL|CPU_NO_ACCESS pools (nxnative): the CPU cannot access them, so backing
// them with host-page-aligned storage (content copied) makes vm_remap into sparse virtual pools zero-copy instead of shadowed.
typedef struct { uint8_t *mem, *orig; size_t alen; } reback_t;   /* mem NULL: vacio; (void *)1: tumba */
/* r149 (03-6): era una lista escaneada en cada Finalize: k pools
 * misaligned PHYSICAL|CPU_NO_ACCESS finalizados era O(k^2). Hash
 * abierto por mem con semilla por proceso y tumbas. */
static reback_t *g_reback; static size_t g_creback, g_reback_used; static uint64_t g_reback_seed; static pthread_mutex_t g_reback_mu = PTHREAD_MUTEX_INITIALIZER;
static size_t reback_slot(const uint8_t *mem) { uint64_t x=(uint64_t)(uintptr_t)mem ^ g_reback_seed; x^=x>>30; x*=0xbf58476d1ce4e5b9ull; x^=x>>27; x*=0x94d049bb133111ebull; x^=x>>31; return (size_t)x & (g_creback-1); }
static int reback_add(uint8_t *mem, uint8_t *orig, size_t alen) {   /* r146 (03-2): 0 = sin registro (el llamante no usa el reback) */
    pthread_mutex_lock(&g_reback_mu);
    if (!g_creback || (g_reback_used+1)*10 >= g_creback*7) {
        size_t vivos=0; for (size_t k=0;k<g_creback;k++) vivos+=g_reback[k].mem && g_reback[k].mem!=(uint8_t *)1;   /* r266 (03-5) */
        size_t nc = !g_creback ? 64 : (vivos+1)*20<g_creback*7 ? g_creback : 2 * g_creback;
        reback_t *grown = calloc(nc, sizeof *grown);
        if (!grown) { pthread_mutex_unlock(&g_reback_mu); return 0; }
        if (!g_reback_seed) arc4random_buf(&g_reback_seed, sizeof g_reback_seed);
        reback_t *old = g_reback; size_t oc = g_creback, live = 0;
        g_reback = grown; g_creback = nc;
        for (size_t i = 0; i < oc; i++) if (old[i].mem && old[i].mem != (uint8_t *)1) {
            size_t at = reback_slot(old[i].mem); while (g_reback[at].mem) at = (at+1) & (g_creback-1);
            g_reback[at] = old[i]; live++;
        }
        g_reback_used = live; free(old);
    }
    size_t i = reback_slot(mem), tomb = SIZE_MAX;
    for (size_t k = 0; k < g_creback; k++) {
        if (g_reback[i].mem == (uint8_t *)1) { if (tomb == SIZE_MAX) tomb = i; }
        else if (!g_reback[i].mem) { size_t at = tomb != SIZE_MAX ? tomb : i; g_reback[at] = (reback_t){mem, orig, alen}; if (tomb == SIZE_MAX) g_reback_used++; pthread_mutex_unlock(&g_reback_mu); return 1; }
        else if (g_reback[i].mem == mem) { g_reback[i].orig = orig; g_reback[i].alen = alen; pthread_mutex_unlock(&g_reback_mu); return 1; }
        i = (i+1) & (g_creback-1);
    }
    if (tomb != SIZE_MAX) { g_reback[tomb] = (reback_t){mem, orig, alen}; pthread_mutex_unlock(&g_reback_mu); return 1; }
    pthread_mutex_unlock(&g_reback_mu); return 0;
}
static uint8_t *reback_take(const uint8_t *mem, size_t *alen_out) {
    uint8_t *orig = NULL;
    pthread_mutex_lock(&g_reback_mu);
    if (g_creback) { size_t i = reback_slot(mem);
        for (size_t k = 0; k < g_creback; k++) {
            if (!g_reback[i].mem) break;
            if (g_reback[i].mem == mem) { orig = g_reback[i].orig; if (alen_out) *alen_out = g_reback[i].alen; g_reback[i].mem = (uint8_t *)1; break; }
            i = (i+1) & (g_creback-1);
        } }
    pthread_mutex_unlock(&g_reback_mu);
    return orig;
}
/* r128 (03-6): Initialize publicaba magic + tabla de vivos y despues
 * cambiaba o->mem (reback/vpool) y registraba rangos sin lock: un
 * lector concurrente veia un pool vivo con el mem guest original o
 * nulo (un evento guardaba val sobre el storage viejo, la grabacion
 * escribia en el rango que el reback iba a sustituir) y un Finalize
 * en esa ventana desmontaba el pool mientras Initialize seguia
 * registrandolo y devolvia 1. Ahora: Initialize y Finalize se
 * serializan con g_pl_init_mu (la interna de Finalize no lo toma, la
 * llama Initialize al re-inicializar), el pool se construye entero
 * con magic 0 y fuera de la tabla (reback, vpool y registros
 * primero) y magic + tabla se publican al final bajo el write lock
 * de g_pl_use, el mismo que los lectores de evento/cmdmem respetan
 * en lectura. */
static pthread_mutex_t g_pl_init_mu = PTHREAD_MUTEX_INITIALIZER;
static void pool_finalize_locked(NVNmemoryPool *p);   // g_pl_init_mu held
/* r130 (03-2): builder/objeto pool guest en sitio en Initialize/
 * Finalize/queries. El objeto se sigue mutando dentro (vp/mem/asked)
 * por identidad, asi que se prueba entero legible/escribible con
 * plat_mem_* (reescritura de la propia foto) antes de tocarlo; si no
 * cabe, Initialize devuelve 0 sin registrar nada. */
static int pool_snap(const NVNmemoryPool *p, pool_t *h) { return p && !plat_mem_read((uint64_t)(uintptr_t)p, h, sizeof *h) && h->magic == MAGIC('P', 'O', 'O', 'L'); }
static int pool_probe(NVNmemoryPool *p, pool_t *h) { return p && !plat_mem_read((uint64_t)(uintptr_t)p, h, sizeof *h) && !plat_mem_write((uint64_t)(uintptr_t)p, h, sizeof *h); }
static void fl_drop(const uint8_t *a, uint64_t n);   /* r148 (03-10): rollback de Initialize, ver abajo */
NVN_SHARED(nvnMemoryPoolInitialize, NVNboolean, NVNmemoryPool *p, const NVNmemoryPoolBuilder *b) {
    if (!p || !b) return 0;   /* r92 */
    /* r132 (03-6): el objeto se construia mutando el guest en sitio
     * (magic/flags/mem/size/vp/vmode/marcas, reback y vpool encima).
     * Composicion entera en host; los registros guardan la identidad
     * guest aparte y el objeto aterriza entero al publicar. */
    pool_t oh; pool_t *o = &oh;
    pthread_mutex_lock(&g_pl_init_mu);   /* r128 (03-6) */
    /* r117 (03-1): re-Initialize sin Finalize pisaba mem/flags/vp y
     * dejaba vivos los registros del pool anterior (dirty, gpb, shp,
     * census, reback, vpool): rangos de otro pool seguian protegidos/
     * anunciados y el reback/vpool viejos se perdian sin liberar.
     * Como textura/programa: soltar el anterior primero. El builder
     * se copia antes, por si comparte memoria con el objeto. */
    pool_builder_t sb; if (!pb_load_ro(b, &sb))   /* r170 (03-7) */ { pthread_mutex_unlock(&g_pl_init_mu); return 0; } const pool_builder_t *s = &sb;   /* r130 (03-2) */
    pool_t old; if (!pool_probe(p, &old)) { pthread_mutex_unlock(&g_pl_init_mu); return 0; }   /* r130 (03-2): objeto entero escribible antes de desmontar/publicar */
    if (old.magic == MAGIC('P', 'O', 'O', 'L')) pool_finalize_locked(p);   /* r128 (03-6): ya bajo g_pl_init_mu */
    /* r128 (03-6): campos sin publicar (magic 0, fuera de la tabla);
     * el serial se reserva ya para shp_add, pero pl_put va al final. */
    o->magic = 0; o->flags = s->flags; o->mem = s->mem; o->size = s->size; o->vp = NULL; o->vmode = 0; o->asked = o->addr_whole = o->has_buf = 0;
    pthread_mutex_lock(&g_pl_mu); uint64_t gen = ++g_plgen; pthread_mutex_unlock(&g_pl_mu);
    /* r152 (03-2): un pool VIRTUAL con storage del builder entraba
     * como fisico (reback si PHYSICAL|CPU_NO_ACCESS, gpb/fileback/
     * dirty abajo) pero Finalize/rollback solo desregistran el
     * storage no virtual (el alias es prestado): registros y reback
     * quedaban vivos tras Finalize. El storage virtual no se
     * registra ni se re-respalda; quien lo anuncia es
     * GetBufferAddress/Buffer/Texture, como el alias. */
    if (o->mem && !(o->flags & NVN_MEMORY_POOL_FLAGS_VIRTUAL) && (o->flags & NVN_MEMORY_POOL_FLAGS_PHYSICAL) && (o->flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) {
        uint64_t pg = (uint64_t)getpagesize();
        if (pg && (((uintptr_t)o->mem) & (pg - 1)) && o->size <= (uint64_t)SIZE_MAX - pg) {   /* r92: alen envolvía a un mmap diminuto y memcpy(o->size) lo desbordaba */
            size_t alen = (size_t)((o->size + pg - 1) & ~(pg - 1));
            void *al = alen ? mmap(NULL, alen, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0) : MAP_FAILED;
            if (al != MAP_FAILED) {
                /* r126 (03-2): memcpy sobre el storage guest en sitio:
                 * un storage corto/sin mapear o un size exagerado leia
                 * fuera de la asignacion y tumbaba el host (o copiaba
                 * memoria ajena al pool). Copia acotada por trozos; si
                 * no cabe entera no hay reback y el pool queda como
                 * estaba, sin publicar el mmap a medias. */
                int ok = 1;
                for (uint64_t done = 0; done < o->size;) { size_t chunk = o->size - done > (64u << 10) ? (64u << 10) : (size_t)(o->size - done);
                    if (plat_mem_read((uint64_t)(uintptr_t)(o->mem + done), (uint8_t *)al + done, chunk)) { ok = 0; break; } done += chunk; }
                if (ok && reback_add(al, o->mem, alen)) o->mem = al;   /* r146 (03-2): sin registro no hay reback, el pool queda con su storage */
                else if (ok) { LOG("[RED] MemoryPoolInitialize: no host memory to register the aligned re-backing: the pool keeps its storage"); munmap(al, alen); }
                else { LOG("[RED] MemoryPoolInitialize: PHYSICAL|CPU_NO_ACCESS storage at %p is not readable whole (%#llx bytes): no aligned re-backing", (void *)o->mem, (unsigned long long)o->size); munmap(al, alen); }
            }
        }
    }
    if (o->mem && !(o->flags & NVN_MEMORY_POOL_FLAGS_VIRTUAL) && (o->flags & NVN_MEMORY_POOL_FLAGS_SHADER_CODE) && shp_on()) shp_add(o, (const pool_t *)p, gen);   // (Shader-code pools)
    if (!o->mem && (o->flags & 0x200)) { uint8_t *vr = vpool_reserve(o, (const pool_t *)p); if (vr) o->mem = vr; }   // a virtual pool's own address range until its first mapping decides (see MapVirtual)
    else if (o->mem && !(o->flags & NVN_MEMORY_POOL_FLAGS_VIRTUAL)) {   /* r152 (03-2): ver arriba */
        gpb_pool_add(o->mem, o->size); pool_check_big_align(o);
        // File-backed pools (vka_mem.c, DM_MEM_FILEBACK; shader code by default on Android): kind 1 shader code, 2 a pool that may hold texture storage (not physical, virtual or compressible)
        int fbk = (o->flags & NVN_MEMORY_POOL_FLAGS_SHADER_CODE) ? 1 : !(o->flags & (NVN_MEMORY_POOL_FLAGS_PHYSICAL | NVN_MEMORY_POOL_FLAGS_VIRTUAL | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE)) ? 2 : 0;
        if (fbk) dm_gfx_pool_fileback(o->mem, o->size, fbk);
        nvn_dirty_add_range(o->mem, o->size); pc_add(o, (const pool_t *)p);
    }
    /* r128 (03-6): publicacion al final, con reback/vpool/registros
     * ya hechos, bajo el write lock de g_pl_use + g_pl_mu (orden que
     * Finalize y los lectores con nvn_pool_use ya usan). */
    pthread_rwlock_wrlock(&g_pl_use);
    pthread_mutex_lock(&g_pl_mu);
    o->magic = MAGIC('P', 'O', 'O', 'L');
    if (plat_mem_write((uint64_t)(uintptr_t)p, o, sizeof *o)) {   /* r132 (03-6): no aterriza, no se publica vivo */
        pthread_mutex_unlock(&g_pl_mu); pthread_rwlock_unlock(&g_pl_use);
        /* r148 (03-10): revision del tramo reconstruido en r147 y de
         * su borde con Initialize: los registros (dirty/gpb/shp/
         * censo/reback/vpool) se hacen antes de publicar y el probe
         * solo acota la ventana; un desmapeo concurrente entre el
         * probe y la publicacion devolvia 0 dejando los registros
         * vivos sobre un pool que nunca existio (rango protegido/
         * anunciado, reback y reserva vpool fugados). Rollback con
         * los mismos inversos que pool_finalize_locked, sobre la
         * foto host. */
        { uint32_t z = 0; (void)plat_mem_write((uint64_t)(uintptr_t)p, &z, sizeof z); }
        pc_del((const pool_t *)p); shp_del((const pool_t *)p);
        if ((o->flags & 0x200) && o->vp) vpool_release(o, (const pool_t *)p);
        if (o->mem && !(o->flags & 0x200)) {
            vshadow_drop_phys(o->mem, o->size);
            nvn_dirty_remove_range(o->mem); gpb_pool_del(o->mem); fl_drop(o->mem, o->size);
            size_t alen = 0;
            uint8_t *orig = ((o->flags & (NVN_MEMORY_POOL_FLAGS_PHYSICAL | NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) ==
                             (NVN_MEMORY_POOL_FLAGS_PHYSICAL | NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) ? reback_take(o->mem, &alen) : NULL;
            if (orig) { gpb_finish(); munmap(o->mem, alen); }
        }
        gpb_alias_drop_pool(p);
        pthread_mutex_unlock(&g_pl_init_mu); return 0; }
    (void)pl_put((const pool_t *)p, gen, o->mem, o->size, o->flags);   /* r146 (03-2); r150 (03-1) */
    pthread_mutex_unlock(&g_pl_mu);
    pthread_rwlock_unlock(&g_pl_use);
    if (!o->mem && !(o->flags & 0x200)) LOG("[RED] MemoryPoolInitialize: non-virtual pool has no storage flags=%#x size=%#llx", o->flags, o->size);
    { if (pool_env_bool("DM_NVN_VLOG", &g_vlog_on)) { LOG("[nvn] MemoryPool %p mem=%p size=%#llx flags=%#x", (void *)p, (void *)o->mem, (unsigned long long)o->size, o->flags); void dm_backtrace(uint64_t fp); dm_backtrace((uint64_t)__builtin_frame_address(0)); } }   /* r124 (03-1): antes se releia en cada pool y "false" encendia */
    OLOG("MemoryPool %p mem=%p size=%#llx flags=%#x", (void *)p, (void *)o->mem, o->size, o->flags);
    pthread_mutex_unlock(&g_pl_init_mu);   /* r128 (03-6) */
    return 1;
}
static void fl_add(const uint8_t *a, uint64_t n); static void fl_drop(const uint8_t *a, uint64_t n);   // flushed ranges, see nvn_flushed
/* r147: este tramo (pool_finalize_locked, Finalize, FlushMappedRange,
 * GetBufferAddress y la tabla de rangos flushed) se borro por error al
 * aplicar la correccion 03-2 y se reconstruyo desde las referencias
 * vivas del arbol (registros de Initialize y sus inversos, comentarios
 * r113/r128/r130/r132 y las lineas que quedaron citadas en informes).
 * El coordinador debe contrastarlo con la copia previa a la ronda
 * antes de darlo por bueno; no es una correccion de la ronda. */
static void pool_finalize_locked(NVNmemoryPool *p) {   // g_pl_init_mu held
    pool_t hs; if (!pool_snap(p, &hs)) return; pool_t *o = &hs;   /* r130 (03-2): foto acotada */
    /* r149 (03-4): el tramo reconstruido en r147 solo exigia el magic:
     * un objeto artesanal con magic POOL y campos forjados desmontaba
     * registros ajenos (vp forjado desreferenciado en vpool_release,
     * dirty/gpb/flushed/shadow sobre rangos arbitrarios, reback de
     * otro pool si el mem copiado coincidia). Sin pool vivo en la
     * tabla no hay efectos: solo se reclama el magic. Un pool legitimo
     * no registrado por OOM de pl_put (r146) queda sin desmontar,
     * degradacion declarada. */
    /* r150 (03-1): mem/size/flags de la foto guest se sustituyen por
     * los registrados al publicar: mutar el objeto vivo entre la
     * foto y el desmontaje ya no desmonta rangos forjados. vp sigue
     * de la foto y lo valida vpool_release contra su registro. */
    if (!nvn_pool_registered(p, &hs.mem, &hs.size, &hs.flags)) { uint32_t z = 0; (void)plat_mem_write((uint64_t)(uintptr_t)p, &z, sizeof z);
        static _Atomic unsigned said; if (atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] MemoryPoolFinalize: pool %p is not a live pool; ignored", (void *)p);   /* r170 (03-10): sin carga previa envolvia y reabria el log */ return; }
    { uint32_t z = 0; (void)plat_mem_write((uint64_t)(uintptr_t)p, &z, sizeof z); }   /* r113: magic reclamado al entrar */
    pthread_rwlock_wrlock(&g_pl_use); pl_del((const pool_t *)p); pthread_rwlock_unlock(&g_pl_use);
    pc_del((const pool_t *)p); shp_del((const pool_t *)p);
    if ((o->flags & 0x200) && o->vp) vpool_release(o, (const pool_t *)p);
    if (o->mem && !(o->flags & 0x200)) {   // A virtual pool's storage is borrowed from a physical pool; do not unregister it
        vshadow_drop_phys(o->mem, o->size);   // shadow copies into this physical pool go before its storage does
        nvn_dirty_remove_range(o->mem); gpb_pool_del(o->mem); fl_drop(o->mem, o->size);
        size_t alen = 0;
        uint8_t *orig = ((o->flags & (NVN_MEMORY_POOL_FLAGS_PHYSICAL | NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) ==
                         (NVN_MEMORY_POOL_FLAGS_PHYSICAL | NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) ? reback_take(o->mem, &alen) : NULL;
        if (orig) { gpb_finish(); munmap(o->mem, alen); o->mem = orig; }   // GPU done first: run buffers may alias the re-backed pages
    }
    if ((o->flags & 0x200)) (void)plat_mem_write((uint64_t)(uintptr_t)p + offsetof(pool_t, vp), &o->vp, sizeof o->vp);   /* r132 (03-6): vp ya liberado en la foto */
    gpb_alias_drop_pool(p);   /* r113: magic ya reclamado al entrar */
}
NVN_SHARED(nvnMemoryPoolFinalize, void, NVNmemoryPool *p) {
    pthread_mutex_lock(&g_pl_init_mu); pool_finalize_locked(p); pthread_mutex_unlock(&g_pl_init_mu);   /* r128 (03-6) */
}
NVN(nvnMemoryPoolFlushMappedRange, void, const NVNmemoryPool *p, ptrdiff_t off, size_t n) {   // see ft_add and nvn_flushed
    pool_t hs; const pool_t *o = &hs;   /* r130 (03-2): foto acotada */
    if (!pool_snap(p, &hs) || off < 0) { LOG8("[RED] MemoryPoolFlushMappedRange refused (pool not live or offset %td): nothing flushed", off); return; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r117 (03-2) */
    if (!nvn_pool_registered(p, &hs.mem, &hs.size, &hs.flags) || !o->mem || (uint64_t)off > o->size) { LOG8("[RED] MemoryPoolFlushMappedRange: the pool/range is not live: nothing flushed"); return; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r149 (03-4); r150 (03-1) */
    if (n > o->size - (uint64_t)off) n = (size_t)(o->size - (uint64_t)off);
    if (!(o->flags & 0x200)) fl_add(o->mem + off, n);
    ft_flush(o->mem + off, n);
}
NVN(nvnMemoryPoolGetBufferAddress, NVNbufferAddress, const NVNmemoryPool *p) {
    pool_t hs; if (!pool_snap(p, &hs)) { LOG8("[RED] MemoryPoolGetBufferAddress on a pool that is not live: answering 0 anyway"); return 0; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */ const pool_t *o = &hs;   /* r130 (03-2) */
    if (!nvn_pool_registered(p, &hs.mem, &hs.size, &hs.flags)) { LOG8("[RED] MemoryPoolGetBufferAddress: the pool is not registered live: answering 0 anyway"); return 0; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r149 (03-4); r150 (03-1) */
    pc_use((const pool_t *)p, 'a', 0, 0); vpool_taken((const pool_t *)p); { uint8_t one = 1; (void)plat_mem_write((uint64_t)(uintptr_t)p + offsetof(pool_t, asked), &one, 1); }
    if (o->mem && !shp_skip(SHK_ADDR, (uint64_t)(uintptr_t)o->mem, o->size)) gpb_pool_need(o->mem, o->size, "the pool's address");   // (a shader-code pool under DM_VK_PLACE_SHADER_POOLS=0: not)
    return (NVNbufferAddress)o->mem;
}
// Flushed ranges (every game): what the CPU published with nvnMemoryPoolFlushMappedRange, as disjoint [lo, hi) spans sorted by start (touching spans merge), dropped with their pool.
// Until the GPU first uses a texture it has not written it, so storage the game flushed before that first use is the texture's content: tex_init_fill (nvn_mtl.m) fills the new GPU
// texture from it once, as it does for a pool the CPU cannot access. Breath of the Wild copies its precomputed sky scattering tables (System/KSys/sky.skybin: a 256x32x16 RGBA16F 3D
// texture and two 2D ones) into CPU_CACHED pools of their own with memcpy and flushes them (main+0x1257d50); as GPU textures of zeros the sky had no scattered light and came out
// brownish grey instead of blue (GitHub issue #52). Textures the CPU keeps writing after their first use still need the profile's tex_flush_upload / tex_dirty_upload
typedef struct { const uint8_t *lo, *hi; } fl_span;
static fl_span *g_fl; static size_t g_nfl, g_cfl; static pthread_mutex_t g_fl_mu = PTHREAD_MUTEX_INITIALIZER;
static size_t fl_find(const uint8_t *a, int touch) {   // the first span that ends after a (touch: or at a); g_fl_mu held
    size_t l = 0, h = g_nfl;
    while (l < h) { size_t m = (l + h) / 2; if (g_fl[m].hi < a || (!touch && g_fl[m].hi == a)) l = m + 1; else h = m; }
    return l;
}
/* r147 (03-2): spans disjuntos en orden descendente insertaban
 * desplazando toda la cola cada vez, sin tope: O(n^2) bajo g_fl_mu
 * con n de flushes guest. Al llegar al tope se fusionan pares
 * adyacentes (sobreaproxima el flush, como el split sin memoria de
 * r145: a lo sumo rellena una textura desde su storage) y la tabla
 * queda acotada; el desplazamiento por insercion tambien. */
enum { FL_MAX = 8192 };
static void fl_coarsen(void) {   // g_fl_mu held, g_nfl >= 2
    size_t w = 0;
    for (size_t r = 0; r < g_nfl; r += 2) {
        const uint8_t *hi = g_fl[r + 1 < g_nfl ? r + 1 : r].hi;
        g_fl[w++] = (fl_span){g_fl[r].lo, hi};
    }
    g_nfl = w;
}
static void fl_add(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINT64_MAX - (uintptr_t)a) return;   /* r92: a+n envolvía el span */
    const uint8_t *b = a + n;
    pthread_mutex_lock(&g_fl_mu);
    size_t i, j;
    for (;;) {
        const uint8_t *a0 = a, *b0 = b;
        i = fl_find(a, 1); j = i;
        if (i < g_nfl && g_fl[i].lo <= a && b <= g_fl[i].hi) { pthread_mutex_unlock(&g_fl_mu); return; }   // already covered (a buffer flushed every frame)
        while (j < g_nfl && g_fl[j].lo <= b) { if (g_fl[j].lo < a) a = g_fl[j].lo; if (g_fl[j].hi > b) b = g_fl[j].hi; j++; }   // spans i .. j-1 overlap or touch [a, b): merged into one
        if (i != j || g_nfl < FL_MAX) break;
        fl_coarsen(); a = a0; b = b0;   // reintentar sobre la tabla fusionada (puede quedar cubierto)
    }
    if (i == j) {
        /* r145 (03-6): flushes guest disjuntos sin fin hacian crecer
         * la tabla hasta die() (y el realloc fallido la perdia). Sin
         * memoria se descarta este span: a lo sumo se pierde la pista
         * de relleno de una textura, el juego sigue. */
        if (g_nfl == g_cfl) {
            size_t cap = g_cfl ? 2 * g_cfl : 256;
            fl_span *grown = realloc(g_fl, cap * sizeof *g_fl);
            if (!grown) {
                static _Atomic int said;
                if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed))
                    LOG("[RED] flushed ranges: no host memory for more spans; later flushes are not tracked");
                pthread_mutex_unlock(&g_fl_mu);
                return;
            }
            g_fl = grown; g_cfl = cap;
        }
        memmove(g_fl + i + 1, g_fl + i, (g_nfl - i) * sizeof *g_fl); g_nfl++;
    } else if (j > i + 1) { memmove(g_fl + i + 1, g_fl + j, (g_nfl - j) * sizeof *g_fl); g_nfl -= j - i - 1; }
    g_fl[i] = (fl_span){a, b};
    pthread_mutex_unlock(&g_fl_mu);
}
static void fl_drop(const uint8_t *a, uint64_t n) {   // a pool goes: its part of every span (spans of neighbouring pools may have merged with it)
    if (!a || n > UINT64_MAX - (uintptr_t)a) return;   /* r92 */
    const uint8_t *b = a + n;
    pthread_mutex_lock(&g_fl_mu);
    /* r147 (03-2): cada span borrado desplazaba la cola entera:
     * soltar un pool sobre k spans era O(k*n). Una pasada con
     * indice de escritura y un solo desplazamiento final. */
    size_t i = fl_find(a, 0), w = i;
    for (; i < g_nfl && g_fl[i].lo < b; i++) {
        fl_span s = g_fl[i];
        if (s.lo < a && s.hi > b) {   // the pool lies inside the span: split it (last overlapping span)
            /* r153 (03-7): partir no miraba FL_MAX: fl_add acota la
             * tabla fusionando, pero cada Finalize de un pool dentro
             * de un span sumaba un span sin tope (memmove O(n) por
             * finalize, tabla sin fin). Al tope se conserva el span
             * entero, sobreaproximando como el OOM de r145. */
            if (g_nfl >= FL_MAX) {
                g_fl[w++] = s;
                memmove(g_fl + w, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl);
                g_nfl = w + (g_nfl - i - 1);
                pthread_mutex_unlock(&g_fl_mu);
                return;
            }
            if (g_nfl == g_cfl) {
                size_t cap = g_cfl ? 2 * g_cfl : 256;
                fl_span *grown = realloc(g_fl, cap * sizeof *g_fl);
                if (!grown) {   /* r145 (03-6): partir sin memoria era die(); span entero (sobreaproxima) */
                    g_fl[w++] = s;
                    memmove(g_fl + w, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl);
                    g_nfl = w + (g_nfl - i - 1);
                    pthread_mutex_unlock(&g_fl_mu);
                    return;
                }
                g_fl = grown; g_cfl = cap;
            }
            memmove(g_fl + w + 2, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl);
            g_fl[w] = (fl_span){s.lo, a}; g_fl[w + 1] = (fl_span){b, s.hi};
            g_nfl = w + 2 + (g_nfl - i - 1);
            pthread_mutex_unlock(&g_fl_mu);
            return;
        }
        if (s.lo < a) g_fl[w++] = (fl_span){s.lo, a};
        else if (s.hi > b) g_fl[w++] = (fl_span){b, s.hi};
        // else: wholly inside the pool, dropped
    }
    memmove(g_fl + w, g_fl + i, (g_nfl - i) * sizeof *g_fl);
    g_nfl = w + (g_nfl - i);
    pthread_mutex_unlock(&g_fl_mu);
}
int nvn_flushed(const void *p, uint64_t n) {   // whether the CPU flushed any of [p, p + n)
    const uint8_t *a = p; if (!a || !n || n > UINT64_MAX - (uintptr_t)a) return 0;   /* r92 */
    pthread_mutex_lock(&g_fl_mu);
    size_t i = fl_find(a, 0); int r = i < g_nfl && g_fl[i].lo < a + n;
    pthread_mutex_unlock(&g_fl_mu);
    return r;
}

// Buffer object = pool + offset + size; the GPU address and the CPU mapping are both the pool's host pointer + offset (same convention as MemoryPoolGetBufferAddress)
typedef struct { NVNdevice *dev; const pool_t *pool; int64_t off; uint64_t size; } buf_builder_t;   FITS(buf_builder_t, NVNbufferBuilder);
// Guest ring allocators write offset/size directly at +0x18/+0x20 (issue #723).
// The intervening driver bytes have no host meaning; keep them reserved.
typedef struct { uint32_t magic; const pool_t *pool; uint8_t reserved[8]; int64_t off; uint64_t size; } buf_t; FITS(buf_t, NVNbuffer);
_Static_assert(offsetof(buf_t, off) == 0x18, "NVNbuffer guest offset");
_Static_assert(offsetof(buf_t, size) == 0x20, "NVNbuffer guest size");
#define BB(b) ((buf_builder_t *)(b))
#define BF(b) ((const buf_t *)(b))
/* r170 (03-7): idem pool builder, ver g_pb_mu. */
static pthread_mutex_t g_bb_mu = PTHREAD_MUTEX_INITIALIZER;
static __thread int t_bb_held;
static int bb_load(const NVNbufferBuilder *b, buf_builder_t *h) { pthread_mutex_lock(&g_bb_mu); if (!b || plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h)) { pthread_mutex_unlock(&g_bb_mu); LOG8("[RED] nvnBufferBuilder setter/defaults: the builder is not readable: its previous contents are not kept"); return 0; } t_bb_held = 1; return 1; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */
static int bb_load_ro(const NVNbufferBuilder *b, buf_builder_t *h) { pthread_mutex_lock(&g_bb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h); pthread_mutex_unlock(&g_bb_mu); if (!ok) LOG8("[RED] nvnBufferBuilder getter/Initialize: the builder is not readable: answering the empty value / not initialized"); return ok; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */
/* r170 (03-8): idem pb_store. */
static void bb_store(NVNbufferBuilder *b, const buf_builder_t *h) { if (!t_bb_held) pthread_mutex_lock(&g_bb_mu); t_bb_held = 0; if (!b) LOG8("[RED] nvnBufferBuilder setter/defaults with no builder: nothing set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, sizeof *h)) LOG8("[RED] nvnBufferBuilder setter: the builder is not writable: the previous storage stays"); /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */ pthread_mutex_unlock(&g_bb_mu); }
NVN(nvnBufferBuilderSetDefaults, void, NVNbufferBuilder *b) { buf_builder_t h = {0}; if (b) (void)bb_load(b, &h); /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */ NVNdevice *d = h.dev; memset(&h, 0, sizeof h); h.dev = d; bb_store(b, &h); }   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
/* r130 (03-1/03-2): builder/objeto buffer guest en sitio (residual
 * r129). Snapshot acotado; Initialize solo publica si el objeto
 * aterriza entero. */
static int buf_snap(const NVNbuffer *buf, buf_t *h) { return buf && !plat_mem_read((uint64_t)(uintptr_t)buf, h, sizeof *h) && h->magic == MAGIC('B', 'U', 'F', 0); }
NVN(nvnBufferBuilderSetDevice, void, NVNbufferBuilder *b, NVNdevice *d) { buf_builder_t h; if (bb_load(b, &h)) { h.dev = d; bb_store(b, &h); } }
NVN(nvnBufferBuilderSetStorage, void, NVNbufferBuilder *b, NVNmemoryPool *p, ptrdiff_t off, size_t n) { buf_builder_t h; if (bb_load(b, &h)) { h.pool = (const pool_t *)p; h.off = off; h.size = n; bb_store(b, &h); } }
NVN(nvnBufferInitialize, NVNboolean, NVNbuffer *buf, const NVNbufferBuilder *b) {
    buf_builder_t bh; if (!buf || !bb_load_ro(b, &bh))   /* r170 (03-7) */ { LOG("[RED] BufferInitialize: no buffer/builder or a negative offset"); return 0; }
    const buf_builder_t *bb = &bh;   /* r130 (03-2) */
    if (bb->off < 0) { LOG("[RED] BufferInitialize: no buffer/builder or a negative offset"); return 0; }
    /* r120 (03-3): el pool no se comprobaba: uno finalizado o ajeno
     * daba su mem/flags rancios y el buffer nacia sobre esa memoria. */
    pool_t ph; int pool_ok = bb->pool && pool_snap((const NVNmemoryPool *)bb->pool, &ph) && nvn_pool_registered(bb->pool, &ph.mem, &ph.size, &ph.flags) && ph.mem;   /* r149 (03-4); r150 (03-1) */
    if (!pool_ok) { LOG("[RED] BufferInitialize: pool has no storage (pool %p flags %#x offset %#llx size %#llx)", (const void *)bb->pool, pool_ok ? ph.flags : 0, (unsigned long long)bb->off, (unsigned long long)bb->size); return 0; }   /* r130 (03-2): pool guest en sitio */
    // The NVN driver does not check a buffer's range against its pool, and the host's own GPU access never goes by the buffer: it takes an address and a length from the command (gpb_addr resolves it
    // in the pool's memory and reports a range that leaves the pool as its own red line). Breath of the Wild creates a 256 KB buffer over a 144 KB pool for a screen readback that feeds a
    // compressing encoder (when the pause menu opens, and near a save commit): the buffer's one use is a texture-to-buffer copy of the picture's own extent, which lies inside the pool. Not an error by itself: one line.
    if (bb->size > UINT64_MAX - (uint64_t)bb->off || (uint64_t)bb->off + bb->size > ph.size) ONCE_LOG("BufferInitialize: a buffer reaches past the end of its pool (offset %#llx size %#llx pool %#llx); only an access that leaves the pool is an error, and it is reported where it happens", (unsigned long long)bb->off, (unsigned long long)bb->size, (unsigned long long)ph.size);
    buf_t nb = {.magic = MAGIC('B', 'U', 'F', 0), .pool = bb->pool, .off = bb->off, .size = bb->size};
    if (plat_mem_write((uint64_t)(uintptr_t)buf, &nb, sizeof nb)) return 0;   /* r130 (03-2): no aterriza, no se anuncia */
    vpool_taken(bb->pool);
    pc_use(bb->pool, 'b', bb->off, bb->size);
    if ((uint64_t)bb->off <= ph.size && !shp_skip(SHK_BUFOBJ, (uint64_t)(uintptr_t)(ph.mem + bb->off), bb->size < ph.size - (uint64_t)bb->off ? bb->size : ph.size - (uint64_t)bb->off))
        gpb_pool_need(ph.mem + bb->off, bb->size < ph.size - (uint64_t)bb->off ? bb->size : ph.size - (uint64_t)bb->off, "a buffer");   /* r149 (03-4): off fuera del pool no envuelve el puntero ni anuncia de mas */
    OLOG("BufferInitialize %p pool=%p off=%#llx size=%#llx", (void *)buf, (const void *)bb->pool, (unsigned long long)bb->off, (unsigned long long)bb->size);
    return 1;
}
NVN(nvnBufferFinalize, void, NVNbuffer *buf) { buf_t h; if (!buf_snap(buf, &h)) LOG8("[RED] BufferFinalize on a buffer that is not live: nothing finalized"); else { uint32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)buf, &z, sizeof z)) LOG8("[RED] nvnBufferFinalize: the magic clear is not writable: the buffer stays live"); } }   /* r130 (03-2); r170 (03-9): mudo, a diferencia del resto de finalize desde r161 */
NVN(nvnBufferSetDebugLabel, void, NVNbuffer *buf, const char *s) { (void)buf; (void)s; ONCE_LOG("[RED] BufferSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1) */
NVN(nvnBufferGetAddress, NVNbufferAddress, const NVNbuffer *buf) { buf_t h; pool_t ph; if (!buf_snap(buf, &h) || !h.pool || !pool_snap((const NVNmemoryPool *)h.pool, &ph) || !nvn_pool_registered(h.pool, &ph.mem, &ph.size, &ph.flags) || !ph.mem || h.off < 0 || (uint64_t)h.off > ph.size) { LOG8("[RED] BufferGetAddress on a buffer/pool that is not live: answering 0 anyway"); return 0; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-2); r149 (03-4); r150 (03-1) */
    vpool_taken(h.pool); { uint64_t need = h.size < ph.size - (uint64_t)h.off ? h.size : ph.size - (uint64_t)h.off;
    if (!shp_skip(SHK_BUFOBJ, (uint64_t)(uintptr_t)(ph.mem + h.off), need)) gpb_pool_need(ph.mem + h.off, need, "a buffer's address"); } return (NVNbufferAddress)(ph.mem + h.off); }
/* r150 (03-2): Map/GetFlags/GetSize solo exigian el magic de la
 * foto guest: un pool finalizado o copiado devolvia su mem rancio o
 * forjado como puntero CPU escribible. Pool vivo y campos
 * registrados, como GetBufferAddress desde r149. */
NVN(nvnBufferMap, void *, const NVNbuffer *buf) { buf_t h; pool_t ph; if (!buf_snap(buf, &h) || !h.pool || !pool_snap((const NVNmemoryPool *)h.pool, &ph) || !nvn_pool_registered(h.pool, &ph.mem, &ph.size, &ph.flags) || !ph.mem || h.off < 0 || (uint64_t)h.off > ph.size) { LOG8("[RED] BufferMap on a buffer/pool that is not live: answering NULL anyway"); return NULL; } return ph.flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS ? NULL : ph.mem + h.off; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-2); r150 (03-2) */
NVN(nvnBufferGetSize, size_t, const NVNbuffer *buf) { buf_t h; if (!buf_snap(buf, &h)) { LOG8("[RED] BufferGetSize on a buffer that is not live: answering the empty value anyway"); return 0; } return (size_t)h.size; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */
NVN(nvnBufferGetMemoryPool, NVNmemoryPool *, const NVNbuffer *buf) { buf_t h; if (!buf_snap(buf, &h)) { LOG8("[RED] BufferGetMemoryPool on a buffer that is not live: answering the empty value anyway"); return NULL; } return (NVNmemoryPool *)h.pool; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */
NVN(nvnBufferGetMemoryOffset, ptrdiff_t, const NVNbuffer *buf) { buf_t h; if (!buf_snap(buf, &h)) { LOG8("[RED] BufferGetMemoryOffset on a buffer that is not live: answering the empty value anyway"); return 0; } return (ptrdiff_t)h.off; } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */
/* r150 (03-3/03-4): Flush/Invalidate de buffer y pool eran no-op.
 * El flush de pool si registraba el rango (fl_add/ft_flush: la pista
 * de relleno de texturas), asi que un juego que publica con
 * BufferFlushMappedRange no dejaba pista; y la espera de
 * InvalidateMappedRange (nvn_queue_wait_range, opt-in por perfil
 * invalidate_wait) no tenia ningun llamante: la maquinaria de
 * escritores GPU estaba muerta. Debil: en iOS la cola no se compila
 * y el submit es sincrono, sin escritores en vuelo que esperar. */
/* r247 (02-2): weak_import en Apple (weak a secas no es
 * referencia debil en Mach-O): sin la cola, NULL y no espera,
 * como promete el comentario de arriba. */
#if defined(__APPLE__)
__attribute__((weak_import)) void nvn_queue_wait_range(uint64_t lo, uint64_t hi);
#else
__attribute__((weak)) void nvn_queue_wait_range(uint64_t lo, uint64_t hi);
#endif
static void pool_range_flush(const NVNmemoryPool *p, int64_t base, ptrdiff_t off, size_t n, uint64_t limit) {
    pool_t hs; if (!pool_snap(p, &hs) || base < 0 || off < 0) return;
    /* r151 (03-6): el flush de buffer solo se acotaba al pool: un
     * rango pasado el buffer registraba como publicado el storage
     * de otra textura del mismo pool. Acotar tambien al buffer. */
    if ((uint64_t)off >= limit) return; if (n > limit - (uint64_t)off) n = (size_t)(limit - (uint64_t)off);
    if (!nvn_pool_registered(p, &hs.mem, &hs.size, &hs.flags) || !hs.mem) return;
    uint64_t at = (uint64_t)base + (uint64_t)off;
    if (at < (uint64_t)base || at > hs.size) return;
    if (n > hs.size - at) n = (size_t)(hs.size - at);
    if (!(hs.flags & 0x200)) fl_add(hs.mem + at, n);
    ft_flush(hs.mem + at, n);
}
static void pool_range_invalidate(const NVNmemoryPool *p, int64_t base, ptrdiff_t off, size_t n, uint64_t limit) {
    pool_t hs; if (!pool_snap(p, &hs) || base < 0 || off < 0 || !nvn_queue_wait_range) return;
    if ((uint64_t)off >= limit) return; if (n > limit - (uint64_t)off) n = (size_t)(limit - (uint64_t)off);   /* r151 (03-6) */
    if (!nvn_pool_registered(p, &hs.mem, &hs.size, &hs.flags) || !hs.mem) return;
    uint64_t at = (uint64_t)base + (uint64_t)off;
    if (at < (uint64_t)base || at > hs.size) return;
    if (n > hs.size - at) n = (size_t)(hs.size - at);
    if (n) nvn_queue_wait_range((uint64_t)(uintptr_t)(hs.mem + at), (uint64_t)(uintptr_t)(hs.mem + at) + n);
}
NVN(nvnBufferFlushMappedRange, void, const NVNbuffer *buf, ptrdiff_t off, size_t n) { buf_t h; if (buf_snap(buf, &h) && h.pool) pool_range_flush((const NVNmemoryPool *)h.pool, h.off, off, n, h.size); else LOG8("[RED] BufferFlushMappedRange on a buffer that is not live: nothing flushed"); } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */   /* r151 (03-6) */
NVN(nvnBufferInvalidateMappedRange, void, const NVNbuffer *buf, ptrdiff_t off, size_t n) { buf_t h; if (buf_snap(buf, &h) && h.pool) pool_range_invalidate((const NVNmemoryPool *)h.pool, h.off, off, n, h.size); else LOG8("[RED] BufferInvalidateMappedRange on a buffer that is not live: nothing invalidated"); } /* r187 (03-4): rechazo/respuesta muda, ver ronda-187 */   /* r151 (03-6) */

// Memory pool queries
NVN(nvnMemoryPoolGetFlags, NVNmemoryPoolFlags, const NVNmemoryPool *p) { pool_t h; if (!pool_snap(p, &h) || !nvn_pool_registered(p, &h.mem, &h.size, &h.flags)) { LOG8("[RED] MemoryPoolGetFlags on a pool that is not live: answering 0 anyway"); return 0; } return (NVNmemoryPoolFlags)h.flags; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-2); r150 (03-2) */
NVN(nvnMemoryPoolMap, void *, const NVNmemoryPool *p) { pool_t h; if (!pool_snap(p, &h) || !nvn_pool_registered(p, &h.mem, &h.size, &h.flags)) { LOG8("[RED] MemoryPoolMap on a pool that is not live: answering NULL anyway"); return NULL; } return h.flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS ? NULL : h.mem; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r150 (03-2) */
NVN(nvnMemoryPoolGetSize, size_t, const NVNmemoryPool *p) { pool_t h; if (!pool_snap(p, &h) || !nvn_pool_registered(p, &h.mem, &h.size, &h.flags)) { LOG8("[RED] MemoryPoolGetSize on a pool that is not live: answering 0 anyway"); return 0; } return (size_t)h.size; } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r150 (03-2) */
NVN(nvnMemoryPoolInvalidateMappedRange, void, const NVNmemoryPool *p, ptrdiff_t off, size_t n) { pool_t h; if (!pool_snap(p, &h) || off < 0) LOG8("[RED] MemoryPoolInvalidateMappedRange refused (pool not live or offset %td): nothing invalidated", off); else pool_range_invalidate(p, 0, off, n, UINT64_MAX); } /* r187 (03-3): rechazo/respuesta muda, ver ronda-187 */   /* r150 (03-3) */
NVN(nvnMemoryPoolSetDebugLabel, void, NVNmemoryPool *p, const char *s) { (void)p; (void)s; ONCE_LOG("[RED] MemoryPoolSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1) */
// Builder and pool queries
NVN(nvnBufferBuilderGetSize, size_t, const NVNbufferBuilder *b) { buf_builder_t h; return bb_load_ro(b, &h) ? (size_t)h.size : 0; }   /* r130 (03-1) */
NVN(nvnBufferBuilderGetMemoryOffset, ptrdiff_t, const NVNbufferBuilder *b) { buf_builder_t h; return bb_load_ro(b, &h) ? (ptrdiff_t)h.off : 0; }
// The storage set with SetStorage (EA SPORTS FC 27's Frostbite renderer reads it back from its texture builders before it initializes the textures). The pool getters return the
// pool's address, as nvnTextureGetMemoryPool does; the header the prototypes come from declares the builders' by value, so they get no signature check
NVN_NOPROTO(nvnBufferBuilderGetMemoryPool, NVNmemoryPool *, const NVNbufferBuilder *b) { buf_builder_t h; return bb_load_ro(b, &h) ? (NVNmemoryPool *)h.pool : NULL; }   /* r130 (03-1) */
