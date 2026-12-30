/* r128 (02-4): guarda de inclusion unica; la segunda inclusion
 * aborta aqui y no en una cascada de redefiniciones. */
#ifdef DM_NVN_CAPTURE_INC
#error "nvn_capture.inc: incluido dos veces (contrato: una sola vez, al final de nvn_mtl.m)"
#endif
#define DM_NVN_CAPTURE_INC
// DM_NVN_CAPTURE=<frame>:1:<path>: capture one frame at the replay boundary (nvnQueueSubmitCommands → mtl_exec) into one file, for dm/gfx/tests/nvn_replay to replay against
// the current replay code. Included at the end of nvn_mtl.m: it reads the replay layer's tables (pools, texture and sampler registries, host textures). File format: nvn_capture.h.
//
// From the frame's first submit until its present: every live pool's bytes, the registries, the programs' stage keys, the contents of every texture whose content lives only
// in Metal that the frame can reach (registered or named by a record), and each submission's record bytes with pointers written as region offsets and object indices. Before
// each later submit of the frame, the pool bytes that changed (GPU writes included) and the registry entries that changed. At the present: the presented texture's SHA-256,
// read back the same way the replayer reads its own (cap_digest). Each capture step first waits for the GPU (mtl_finish), so what is read is what the next submit sees; that
// changes the frame's timing, not what it renders. The pool bytes are copied last in each submit's step (cap_mem), as the live replay of the submit reads them. Unset, the hooks cost one load and a branch per submit and present.
#include "nvn_capture.h"
#include <crt_externs.h>

static _Atomic int g_cap_frame = -1;    // -1: not parsed yet, -2: parsing (r121 (03-9): plano entre submit/present), 0: off
static char g_cap_path[1024];
static _Atomic int g_cap_active, g_cap_failed, g_cap_done;   /* r153 (03-8): active/failed planos entre submit/present; done ya era atomico desde r122 */   /* r122 (03-8): done se leia en nvn_cap_enabled y se escribia en present/submit sin atomico */
static cap_queue_state g_cap_queues;
/* r231 (02-4): el estado de captura (g_cap_presents/submit/w,
 * mapas, regiones) es plano y los hooks no comparten cerrojo en
 * el camino directo (submit bajo g_sub_mu, present bajo
 * g_pres_mu, queue sin ninguno): un submit del frame siguiente
 * concurrente con el present que cierra la captura escribia el
 * mismo writer y podia usar mapas que cap_free_all liberaba.
 * Un mutex de captura serializa los tres hooks; con la captura
 * apagada ni se toma. */
static pthread_mutex_t g_cap_mu = PTHREAD_MUTEX_INITIALIZER;
void nvn_cap_queue(uint64_t serial, int waits) {
    if (atomic_load_explicit(&g_cap_frame, memory_order_acquire) == 0
            || atomic_load_explicit(&g_cap_done, memory_order_acquire)) return;   /* r231 (02-4): apagada/hecha, sin anotar ni cerrojo */
    pthread_mutex_lock(&g_cap_mu);
    cap_queue_note(&g_cap_queues, serial, waits);
    pthread_mutex_unlock(&g_cap_mu);
}
static uint32_t g_cap_submit;           // submits captured in the frame so far
static uint64_t g_cap_presents;         // presents seen (the frame number DM_NVN_SHOT uses)
static cap_writer g_cap_w;
static uint64_t g_cap_t0, g_cap_ns, g_cap_unmapped, g_cap_segs, g_cap_tex_bytes, g_cap_tex_n, g_cap_tex_skip;
typedef struct { uint64_t lo, size; uint32_t kind, pending; uint64_t *hash; } cap_region;   // hash: one per 4 KiB block, for the changes before later submits; pending: bytes not written yet
static cap_region *g_cap_reg; static uint32_t g_cap_nreg;
static nvn_hmap g_cap_tex = {.klen = sizeof(tex_t)}, g_cap_prog = {.klen = 16}, g_cap_dpol = {.klen = 8 + sizeof(dpool_t)}, g_cap_sync = {.klen = 8}, g_cap_pool = {.klen = 8 + sizeof(pool_t)};
static nvn_hmap g_cap_seg = {.klen = 8}, g_cap_read = {.klen = 8};
static int g_cap_no_read;   // at the present: the frame is rendered, nothing may be read back as an input any more
static uint32_t g_cap_ntex, g_cap_nprog, g_cap_ndpol, g_cap_nsync, g_cap_npool;
static cap_buf g_cap_tobj, g_cap_pobj, g_cap_progb, g_cap_dpolb, g_cap_kind;   // objects interned since the last flush
static treg_t *g_cap_treg0; static int g_cap_ntreg0; static samp_par *g_cap_sreg0; static uint8_t *g_cap_sreg0_ok; static int g_cap_nsreg0;   // the registries as last written

int nvn_cap_enabled(void) {   /* r123 (03-8) */
    int cur = atomic_load_explicit(&g_cap_frame, memory_order_acquire);
    if (cur >= 0) return cur > 0 && !atomic_load_explicit(&g_cap_done, memory_order_acquire);
    if (cur == -2) return 0;   /* otro hilo esta parseando: este submit no captura */
    if (!atomic_compare_exchange_strong(&g_cap_frame, &cur, -2)) return atomic_load(&g_cap_frame) > 0 && !atomic_load_explicit(&g_cap_done, memory_order_acquire);
    /* r121 (03-9): sscanf %d enorme era UB, n negativo capturaba igual
     * y una ruta de 1024+ se truncaba en silencio a otra ruta. */
    const char *e = getenv("DM_NVN_CAPTURE");
    if (e && strnlen(e, 1537) > 1536) e = "largo";   /* r198 (03-10): el recorte de cabeza escaneaba una ristra enorme de espacios por un <frame>:1:<path> de como mucho ~1045; cae al [RED] de formato como la basura */
    /* r141 (03-4): espacios de env.txt al principio rechazaban el
     * valor y al final de la ruta escribian en otro fichero; n=0
     * capturaba un frame igual; y la ruta se ecoaba cruda. Recorte
     * de los extremos, n>=1 y sin eco de ruta. */
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r144 (02-1): idem; solo-CRLF es no puesto, no [RED] */
    long f = 0, n = 0; const char *p = e;
    int ok = e && *e;
    if (ok) { if (*p < '0' || *p > '9') ok = 0; while (ok && *p >= '0' && *p <= '9') { f = f * 10 + (*p++ - '0'); if (f > 1000000000L) ok = 0; } }
    if (ok && *p++ != ':') ok = 0;
    if (ok) { if (*p < '0' || *p > '9') ok = 0; while (ok && *p >= '0' && *p <= '9') { n = n * 10 + (*p++ - '0'); if (n > 1000000000L) ok = 0; } }
    if (ok && (*p++ != ':' || !*p || f < 1 || n < 1)) ok = 0;
    if (!e || !*e) { atomic_store_explicit(&g_cap_frame, 0, memory_order_release); return 0; }
    if (!ok) { MLOG("[RED] DM_NVN_CAPTURE is not <frame>:1:<path> (%zu bytes); capture off", strnlen(e, 4096));   /* r145 (02-3): strlen entero solo para el log */   /* r135 (02-9): el valor crudo inyectaba lineas en el log */ atomic_store_explicit(&g_cap_frame, 0, memory_order_release); return 0; }
    size_t plen = strnlen(p, sizeof g_cap_path + 256);   /* r145 (02-3): una ruta enorme se escaneaba entera para rechazarla */
    while (plen && (p[plen - 1] == ' ' || p[plen - 1] == '\t' || p[plen - 1] == '\r' || p[plen - 1] == '\n')) plen--;
    if (!plen) { MLOG("[RED] DM_NVN_CAPTURE is not <frame>:1:<path>; capture off"); atomic_store_explicit(&g_cap_frame, 0, memory_order_release); return 0; }
    if (plen >= sizeof g_cap_path) { MLOG("[RED] DM_NVN_CAPTURE: path of %zu bytes does not fit; capture off (not truncated to another path)", plen); atomic_store_explicit(&g_cap_frame, 0, memory_order_release); return 0; }
    if (n != 1) MLOG("[RED] DM_NVN_CAPTURE: %ld frames asked, step 1 captures one; capturing frame %ld only", n, f);
    memcpy(g_cap_path, p, plen); g_cap_path[plen] = 0;
    atomic_store_explicit(&g_cap_frame, (int)f, memory_order_release);
    MLOG("DM_NVN_CAPTURE: capturing frame %ld", f);
    return 1;
}

static uint64_t cap_hash_block(const uint8_t *p, size_t n) {   // a fast 64-bit hash of a 4 KiB block (only compared with itself between submits)
    uint64_t h = 0x9E3779B97F4A7C15ull ^ n, v; size_t i = 0;
    for (; i + 8 <= n; i += 8) { memcpy(&v, p + i, 8); h = (h ^ v) * 0xff51afd7ed558ccdull; h ^= h >> 32; }
    for (; i < n; i++) h = (h ^ p[i]) * 0x100000001b3ull;
    return h;
}
static int cap_block_zero(const uint8_t *p, size_t n) {
    uint64_t acc = 0, v; size_t i = 0;
    for (; i + 8 <= n; i += 8) { memcpy(&v, p + i, 8); acc |= v; }
    for (; i < n; i++) acc |= p[i];
    return acc == 0;
}
static uint64_t cap_hash_zero(size_t n) {
    static const uint8_t z[4096];
    static _Atomic uint64_t h4k;   /* r153 (03-8): cache plana entre hilos de captura */
    if (n == 4096) { uint64_t h = atomic_load_explicit(&h4k, memory_order_acquire);
        if (!h) { h = cap_hash_block(z, 4096); atomic_store_explicit(&h4k, h, memory_order_release); } return h; }
    /* r135 (02-9): n > 4096 leia pasado z; el hash de ceros se
     * calcula sin buffer (misma formula que cap_hash_block). */
    if (n > 4096) { uint64_t h = 0x9E3779B97F4A7C15ull ^ n; size_t i = 0;
        for (; i + 8 <= n; i += 8) { h *= 0xff51afd7ed558ccdull; h ^= h >> 32; }
        for (; i < n; i++) h *= 0x100000001b3ull;
        return h; }
    return cap_hash_block(z, n);
}
/* r165 (02-6): cap_block_zero escaneaba la pagina entera y, si no
 * era cero, cap_hash_block la reescaneaba: dos pasadas por pagina
 * en cada hash de region. Una pasada con la misma formula de
 * cap_hash_block y el OR de cap_block_zero; cero sigue dando
 * cap_hash_zero, el mismo valor que antes. */
static uint64_t cap_hash_page(const uint8_t *p, size_t n) {
    uint64_t h = 0x9E3779B97F4A7C15ull ^ n, acc = 0, v; size_t i = 0;
    for (; i + 8 <= n; i += 8) { memcpy(&v, p + i, 8); acc |= v; h = (h ^ v) * 0xff51afd7ed558ccdull; h ^= h >> 32; }
    for (; i < n; i++) { acc |= p[i]; h = (h ^ p[i]) * 0x100000001b3ull; }
    return acc ? h : cap_hash_zero(n);
}
static void cap_fail(const char *why) { if (!atomic_load_explicit(&g_cap_failed, memory_order_relaxed) && !atomic_fetch_add_explicit(&g_cap_failed, 1, memory_order_relaxed))   /* r161 (02-8): idem cap_fail repetido */   /* r153 (03-8) */ MLOG("[RED] DM_NVN_CAPTURE: %s: the capture is incomplete", why); }
static void cap_free_all(void);   /* r220 (02-1): definida tras las tablas que libera */
static int cap_reject_queues(void) {
    const char *why = cap_queue_unsupported(&g_cap_queues); if (!why) return 0;
    cap_fail(why);
    // Replace a previous file at the requested path with an explicit failure too;
    // otherwise a rejected request could appear to have produced an old capture.
    if (!g_cap_w.f && !cap_open(&g_cap_w, g_cap_path)) MLOG("[RED] DM_NVN_CAPTURE: cannot write the failure marker");
    if (g_cap_w.f) { cap_put(&g_cap_w, CAP_FAIL, g_cap_submit, why, strlen(why), 0); cap_close(&g_cap_w); }
    cap_free_all();   /* r220 (02-1) */
    atomic_store_explicit(&g_cap_active, 0, memory_order_release); atomic_store_explicit(&g_cap_done, 1, memory_order_release); return 1;   /* r153 (03-8) */
}

// ---------- Regions and the address encoding ----------
static int cap_reg_find(uint64_t a) {   // the region holding address a (regions are sorted and disjoint)
    int lo = 0, hi = (int)g_cap_nreg - 1;
    /* r122 (03-8): lo+size podia envolver con una region extrema. */
    while (lo <= hi) { int m = (lo + hi) / 2; if (a < g_cap_reg[m].lo) hi = m - 1; else if (a - g_cap_reg[m].lo >= g_cap_reg[m].size) lo = m + 1; else return m; }
    return -1;
}
/* r148 (03-5): los realloc_or_die de la captura (diagnostico
 * opt-in) abortaban el proceso si el frame guest tenia mas
 * regiones/pools/registros de los que la memoria daba, en vez de
 * marcar la captura incompleta como el resto de fallos de captura
 * (cap_fail/cap_fail_file). Sin memoria: hash a NULL (los diffs lo
 * tratan como todo cambiado y no lo desreferencian), region no
 * anadida (-1, que cap_enc_addr ya tolera) o paso saltado. */
static void cap_fail_file(const char *why);
static void cap_reg_hash(cap_region *r, const uint8_t *p) {   // p: the region's bytes (or the copy that was written)
    size_t nb = (size_t)((r->size + 4095) / 4096); if (!nb) return;   /* r37: realloc sin comprobar escribía los hashes a través de NULL si fallaba (y perdía el viejo) */
    uint64_t *grown = realloc(r->hash, nb * 8);
    if (!grown) { free(r->hash); r->hash = NULL; cap_fail_file("no memory for the capture region hashes"); return; }
    r->hash = grown;
    for (size_t b = 0; b < nb; b++) { uint64_t o = (uint64_t)b * 4096; r->hash[b] = cap_hash_page(p + o, (size_t)MIN(4096, r->size - o)); }
}
// Regions are written once their index is fixed; a later region gets the next index, so the sorted order is kept in a separate index table
static uint32_t *g_cap_rid; static uint32_t g_cap_nrid, g_cap_creg;   // g_cap_rid[sorted position] = region number in the file
/* r147 (03-7): la posicion se buscaba lineal y los arrays crecian
 * de uno en uno con realloc exacto: k regiones de records guest
 * durante una captura era O(k^2) en busqueda y copias. Busqueda
 * binaria y capacidad geometrica; el memmove de insercion ordenada
 * queda (diagnostico opt-in, declarado parcial). */
static int cap_reg_pos(uint64_t lo) {   // first region with lo' >= lo
    int l = 0, r = (int)g_cap_nreg;
    while (l < r) { int m = l + (r - l) / 2; if (g_cap_reg[m].lo < lo) l = m + 1; else r = m; }
    return l;
}
static int cap_reg_add(uint64_t lo, uint64_t size, uint32_t kind) {   // a new disjoint region (its bytes are written by cap_mem); returns its sorted position
    int pos = cap_reg_pos(lo);
    if (g_cap_nreg == g_cap_creg) {
        /* r159 (02-6): doblado uint32 sin guarda envolvia a una
         * capacidad corta y la insercion escribia fuera. */
        if (g_cap_creg > UINT32_MAX / 2) { cap_fail_file("no memory for the capture regions"); return -1; }
        uint32_t cap = g_cap_creg ? g_cap_creg * 2 : 256;
        cap_region *reg = realloc(g_cap_reg, (size_t)cap * sizeof *reg);
        uint32_t *rid = reg ? realloc(g_cap_rid, (size_t)cap * sizeof *rid) : NULL;
        if (reg) g_cap_reg = reg;   // capacidad real aunque rid falle; g_cap_creg solo sube con los dos
        if (!reg || !rid) { cap_fail_file("no memory for the capture regions"); return -1; }
        g_cap_rid = rid; g_cap_creg = cap;
    }
    memmove(g_cap_reg + pos + 1, g_cap_reg + pos, (g_cap_nreg - pos) * sizeof *g_cap_reg); memmove(g_cap_rid + pos + 1, g_cap_rid + pos, (g_cap_nreg - pos) * sizeof *g_cap_rid);
    g_cap_reg[pos] = (cap_region){lo, size, kind, 1, NULL}; g_cap_rid[pos] = g_cap_nrid++; g_cap_nreg++;
    cap_reg_hash(&g_cap_reg[pos], (const uint8_t *)(uintptr_t)lo);   // the bytes now: cap_mem counts what changed before they were written
    return pos;
}
static uint32_t g_cap_cur_submit;
/* r102: cap_fail solo marcaba el log final; el fichero no decía que
 * faltaba contenido y el replayer aceptaba la captura incompleta.
 * Esto escribe además el CAP_FAIL que los lectores deben rechazar
 * (una sola vez: basta para rechazarla). */
static int g_cap_fail_written;
static void cap_fail_file(const char *why) {
    cap_fail(why);
    if (!g_cap_fail_written && g_cap_w.f) { g_cap_fail_written = 1; cap_put(&g_cap_w, CAP_FAIL, g_cap_cur_submit, why, strlen(why), 0); }
}
static char g_cap_where[96]; static const uint8_t *g_cap_where_base;   // what is being encoded, for the red lines below (a record: its op, and the base its field offsets count from)
#define CAP_WHERE(base, ...) (snprintf(g_cap_where, sizeof g_cap_where, __VA_ARGS__), g_cap_where_base = (const uint8_t *)(base))
static const char *cap_where(const uint64_t *field) {
    static char b[128]; uint64_t off = (uint64_t)((const uint8_t *)field - g_cap_where_base);
    if (g_cap_where_base && off < (64u << 20)) snprintf(b, sizeof b, "%s, field +%llu", g_cap_where, (unsigned long long)off); else strlcpy(b, g_cap_where, sizeof b);
    return b;
}
static int cap_enc_addr(void *ctx, uint64_t *field, uint64_t len, int writable) {
    (void)ctx; (void)writable;
    uint64_t v = *field; if (!v) return 1;
    int i = cap_reg_find(v);
    if (i < 0 && len && len <= (1u << 20) && nvn_host_readable(v, len)) {   // memory outside the pools a record reads (deferred handles, event words): a region of its own
        /* r122 (03-8): v+len y lo+size podian envolver. */
        /* r147 (03-7): regiones ordenadas y disjuntas: solo las
         * vecinas del punto de insercion pueden solapar [v, v+len);
         * antes se escaneaban todas por cada region nueva. */
        int pos = cap_reg_pos(v);
        for (int k = pos - 1; k <= pos; k++) {
            if (k < 0 || k >= (int)g_cap_nreg) continue;
            uint64_t rlo = g_cap_reg[k].lo, rsize = g_cap_reg[k].size, rend = rlo + rsize;   /* r169 (02-8): lo/size de la region releidos y lo+size sumado dos veces por vecina */
            if (len > UINT64_MAX - v || (rlo < v + len && rend >= rlo && v < rend)) { cap_fail("a record's memory straddles a region");
                MLOG("[RED] DM_NVN_CAPTURE: %#llx (%llu bytes) straddles region %#llx (%llu bytes): %s", (unsigned long long)v, (unsigned long long)len, (unsigned long long)rlo, (unsigned long long)rsize, cap_where(field)); return 1; }
        }
        i = cap_reg_add(v, len, 1);
    }
    if (i < 0) { if (g_cap_unmapped++ < 8) MLOG("[RED] DM_NVN_CAPTURE: a record names %#llx (%llu bytes), outside every pool: kept as it is (the replay resolves it as the live run does, to nothing): %s", (unsigned long long)v, (unsigned long long)len, cap_where(field)); return 1; }
    *field = cap_addr(g_cap_rid[i], v - g_cap_reg[i].lo);
    return 1;
}

// The interface a program's shaders were translated with, as the replay layer resolved it: per stage a hash of its bindings, vertex inputs and thread group size (the
// replayer computes the same from its own libraries and compares). It hashes their values field by field, and a field at 0 adds nothing (header key iface 2), so a field
// widened or added to nvn_refl.h later keeps the hash of every shader that does not use it. A hash of the structs' bytes (captures without the key) changed for every
// program when 682fdd26 widened nvn_rbind.n and added soff, and the replayer refused every capture although no binding had changed
#define CAP_IFACE 2
static void cap_iface_put(CC_SHA256_CTX *c, uint32_t tag, uint64_t v) { if (!v) return; uint64_t x[2] = {tag, v}; CC_SHA256_Update(c, x, sizeof x); }
static void cap_iface(NvProg *o, uint64_t out[6]) {
    for (int st = 0; st < 6; st++) {
        NvShader *sh = o ? o->sh[st] : nil; out[st] = 0; if (!sh) continue;
        const nvn_refl *r = &sh->rf; int nb = MAX(0, MIN(r->nb, NVN_REFL_MAXB)), nv = MAX(0, MIN(r->nv, NVN_REFL_MAXV));
        CC_SHA256_CTX c; uint8_t md[32]; CC_SHA256_Init(&c);
        cap_iface_put(&c, 1, (uint64_t)nb + 1); cap_iface_put(&c, 2, (uint64_t)nv + 1);
        for (int i = 0; i < 3; i++) cap_iface_put(&c, 3 + i, r->tg[i]);
        for (int i = 0; i < nb; i++) { const nvn_rbind *b = &r->b[i]; uint32_t t = 1u << 24 | (uint32_t)i << 8;   // binding i, field f: tag t + f
            const uint64_t f[] = {b->kind, b->rw, b->dtt, b->dpf, b->reg, b->aid, b->off, b->n, b->soff, b->f1d, b->atom, b->sreg};
            for (uint32_t k = 0; k < sizeof f / sizeof *f; k++) cap_iface_put(&c, t + k, f[k]); }
        for (int i = 0; i < nv; i++) { uint32_t t = 2u << 24 | (uint32_t)i << 8;
            const uint64_t f[] = {r->v[i].loc, r->v[i].ct, r->v[i].nvn, r->v[i].sh[0], r->v[i].sh[1], r->v[i].sh[2]};
            for (uint32_t k = 0; k < sizeof f / sizeof *f; k++) cap_iface_put(&c, t + k, f[k]); }
        CC_SHA256_Final(md, &c); memcpy(&out[st], md, 8); out[st] |= 1;
    }
}
// ---------- Objects ----------
static int cap_enc_obj(void *ctx, int kind, uint64_t *field, uint8_t *payload, uint32_t size);
static const cap_ops g_cap_enc = {cap_enc_addr, cap_enc_obj};
static void cap_tex_read(const tex_t *t, int rec);
static uint64_t cap_pool_obj(const pool_t *p) {
    if (!p) return 0;
    /* r122 (03-8): el objeto nombrado por un record se copiaba sin
     * comprobar legibilidad ni magic: uno al borde de pagina tumbaba
     * el host en vez de marcar la captura incompleta. */
    pool_t ph;   /* r131 (03-9): readable+memcpy en sitio era TOCTOU; foto acotada */
    if (plat_mem_read((uint64_t)(uintptr_t)p, &ph, sizeof ph) || ph.magic != MAGIC('P', 'O', 'O', 'L')) { cap_fail_file("a record names a pool object that is not readable or not live"); return 0; }
    const pool_t *orig = p; p = &ph;
    uint8_t k[8 + sizeof(pool_t)]; memcpy(k, &orig, 8); memcpy(k + 8, p, sizeof *p);
    void *have = nvn_hm_get(&g_cap_pool, k); if (have) return cap_obj(CAP_K_POOL, (uint64_t)(uintptr_t)have - 1);
    uint32_t idx = g_cap_npool++; if (nvn_hm_put(&g_cap_pool, k, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture pool object");   /* r203 (03-3): put ignorado = indice duplicado al repetir el objeto */
    cap_pobj o = {idx, p->flags, (uint64_t)(uintptr_t)p->mem, p->size, p->vmode, 0};
    if (p->vmode == 2) cap_fail("a sparse virtual pool (step 1 does not capture page tables)");
    cap_enc_addr(NULL, &o.mem, 0, 0); cap_buf_put(&g_cap_pobj, &o, sizeof o);
    return cap_obj(CAP_K_POOL, idx);
}
static void cap_tex_enc(tex_t *t, const char *what) {   // cap_tex_fields, labelled for the red lines (inside a record: the record's label follows)
    char sv[sizeof g_cap_where]; const uint8_t *sb = g_cap_where_base; memcpy(sv, g_cap_where, sizeof sv);
    CAP_WHERE(t, "%s ser=%llu%s%s", what, (unsigned long long)t->serial, sb ? " in " : "", sb ? sv : "");
    cap_tex_fields(t, &g_cap_enc, NULL);
    memcpy(g_cap_where, sv, sizeof sv); g_cap_where_base = sb;
}
static uint64_t cap_tex_obj(const tex_t *src) {   // a texture snapshot (by content), relocated
    /* r122 (03-8): idem pool, con magic TEX. */
    tex_t t;   /* r131 (03-9) */
    if (!src || plat_mem_read((uint64_t)(uintptr_t)src, &t, sizeof t) || t.magic != MAGIC('T', 'E', 'X', 0)) { cap_fail_file("a record names a texture object that is not readable or not live"); return 0; }
    void *have = nvn_hm_get(&g_cap_tex, &t); if (have) return cap_obj(CAP_K_TEX, (uint64_t)(uintptr_t)have - 1);
    uint32_t idx = g_cap_ntex++; if (nvn_hm_put(&g_cap_tex, &t, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture texture object");   /* r203 (03-3) */
    cap_tex_read(&t, 1);
    cap_tex_enc(&t, "texture object");
    uint32_t hd[2] = {idx, 0}; cap_buf_put(&g_cap_tobj, hd, 8); cap_buf_put(&g_cap_tobj, &t, sizeof t);
    return cap_obj(CAP_K_TEX, idx);
}
static const uint8_t *g_cap_orig;   // the record's payload in the game's memory (the copy is walked)
static uint64_t cap_seg_get(uint64_t addr);
static int cap_enc_obj(void *ctx, int kind, uint64_t *field, uint8_t *payload, uint32_t size) {
    (void)ctx; uint64_t v = *field; if (!v && kind != CAP_K_SEG) return 1;
    switch (kind) {
        case CAP_K_SEG: *field = cap_obj(CAP_K_SEG, cap_seg_get(v)); return 1;
        case CAP_K_POOL: *field = cap_pool_obj((const pool_t *)(uintptr_t)v); return 1;
        case CAP_K_TEX:
            if (g_cap_orig && v >= (uint64_t)(uintptr_t)g_cap_orig && v - (uint64_t)(uintptr_t)g_cap_orig <= size && sizeof(tex_t) <= size - (v - (uint64_t)(uintptr_t)g_cap_orig)) {   /* r122 (03-8): la suma envolvia */   // the snapshot inside the record
                uint64_t off = v - (uint64_t)(uintptr_t)g_cap_orig; tex_t *in = (tex_t *)(payload + off);
                cap_tex_read(in, 1); cap_tex_enc(in, "texture snapshot"); *field = cap_obj(CAP_K_TEXIN, off); return 1;
            }
            *field = cap_tex_obj((const tex_t *)(uintptr_t)v); return 1;
        case CAP_K_PROG: {
            const prog_t *p = (const prog_t *)(uintptr_t)v;
            /* r122 (03-8): serial/nstage/depth se leian sin validar. */
            prog_t ph;   /* r131 (03-9) */
            if (plat_mem_read(v, &ph, sizeof ph) || ph.magic != MAGIC('P', 'R', 'O', 'G')) { cap_fail_file("a record names a program object that is not readable or not live"); *field = 0; return 1; }
            p = &ph;
            uint64_t k[2] = {v, p->serial};
            void *have = nvn_hm_get(&g_cap_prog, k); if (have) { *field = cap_obj(CAP_K_PROG, (uint64_t)(uintptr_t)have - 1); return 1; }
            uint32_t idx = g_cap_nprog++; if (nvn_hm_put(&g_cap_prog, k, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture program object");   /* r203 (03-3) */
            cap_prog o = {.index = idx, .nstage = p->nstage, .serial = p->serial, .depth = p->depth};
            for (unsigned s = 0; s < p->nstage && s < 6; s++) if (prog_key(p, s, o.key[s])) o.ok |= (uint8_t)(1u << s);
            cap_iface(prog_get(p), o.iface);
            cap_buf_put(&g_cap_progb, &o, sizeof o); *field = cap_obj(CAP_K_PROG, idx); return 1;
        }
        case CAP_K_DPOOL: {
            const dpool_t *d = (const dpool_t *)(uintptr_t)v;
            /* r122 (03-8): el dpool se copiaba sin validar legibilidad;
             * no tiene magic en su layout, asi que legibilidad y n>0, y
             * su pool interno pasa por cap_pool_obj ya validado. */
            dpool_t at;   /* r131 (03-9) */
            if (plat_mem_read(v, &at, sizeof at) || at.n <= 0) { cap_fail_file("a record names a descriptor pool that is not readable"); *field = 0; return 1; }
            d = &at; if (d->base >= 0) at.base = nvn_dpool_base(d, 1);   // a pool that got another base is another object
            uint8_t k[8 + sizeof(dpool_t)]; memcpy(k, &v, 8); memcpy(k + 8, &at, sizeof at);
            void *have = nvn_hm_get(&g_cap_dpol, k); if (have) { *field = cap_obj(CAP_K_DPOOL, (uint64_t)(uintptr_t)have - 1); return 1; }
            uint32_t idx = g_cap_ndpol++; if (nvn_hm_put(&g_cap_dpol, k, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture descriptor pool");   /* r203 (03-3) */
            cap_dpol o = {idx, d->n, cap_pool_obj(d->pool), d->off, nvn_dpool_base(&at, 1), nvn_dpool_base(&at, 0)};
            cap_buf_put(&g_cap_dpolb, &o, sizeof o); *field = cap_obj(CAP_K_DPOOL, idx); return 1;
        }
        case CAP_K_SYNC: {
            void *have = nvn_hm_get(&g_cap_sync, &v); uint32_t idx = have ? (uint32_t)(uintptr_t)have - 1 : g_cap_nsync++;
            if (!have && nvn_hm_put(&g_cap_sync, &v, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture sync object");   /* r203 (03-3) */
            *field = cap_obj(CAP_K_SYNC, idx); return 1;
        }
    }
    return 0;
}

// ---------- Segments ----------
static uint64_t *g_cap_segq; static uint32_t g_cap_nseg, g_cap_segq_cap;
static uint64_t cap_seg_get(uint64_t addr) {   // a segment's index in this submit (queued to be copied)
    void *have = nvn_hm_get(&g_cap_seg, &addr); if (have) return (uint64_t)(uintptr_t)have - 1;
    uint32_t idx = g_cap_nseg++; if (nvn_hm_put(&g_cap_seg, &addr, (void *)(uintptr_t)(idx + 1))) cap_fail_file("no memory to index a capture segment");   /* r203 (03-3) */
    /* r146 (02-6): realloc_or_die mataba el host si la cola de
     * segmentos no crecia bajo presion de memoria guest; la
     * captura se marca incompleta y cap_seg_write salta el indice
     * sin sitio, como los demas fallos de captura. */
    if (g_cap_nseg > g_cap_segq_cap) {
        if (g_cap_segq_cap > UINT32_MAX / 2) cap_fail_file("the capture segment queue could not grow");   /* r159 (02-6) */
        uint32_t want = g_cap_segq_cap > UINT32_MAX / 2 ? g_cap_segq_cap : g_cap_segq_cap ? g_cap_segq_cap * 2 : 256;
        uint64_t *q = realloc(g_cap_segq, (size_t)want * 8);
        if (q) { g_cap_segq = q; g_cap_segq_cap = want; }
        else cap_fail_file("the capture segment queue could not grow");
    }
    if (idx < g_cap_segq_cap) g_cap_segq[idx] = addr;
    return idx;
}
static void cap_seg_write(uint32_t idx) {   // copy the records from the segment start to its END or JUMP, then encode them in the copy
    if (idx >= g_cap_segq_cap) return;   /* r146 (02-6): sin sitio en la cola, ya marcado incompleta */
    const uint8_t *p = (const uint8_t *)(uintptr_t)g_cap_segq[idx]; size_t n = 0;
    uint64_t segAddr = (uint64_t)(uintptr_t)p;   /* r166 (02-3): (uint64_t)(uintptr_t)p+n rehecho por record del segmento */
    for (;;) {
        /* r122 (03-8): la cabecera y el tramo se leian en sitio sin
         * comprobar legibilidad: un segmento que cruza a una pagina
         * no mapeada tumbaba el host en vez de marcar incompleta. */
        op_hdr h;   /* r131 (03-9): cabecera guest acotada, no readable+memcpy TOCTOU */
        if (plat_mem_read(segAddr + n, &h, sizeof h)) { cap_fail_file("a submitted segment is not readable"); MLOG("[RED] DM_NVN_CAPTURE: segment %p offset %zu is not readable", p, n); break; }   /* r166 (02-3) */
        uint32_t hsize = h.size;   /* r166 (02-3): h.size pedido en cada chequeo y al avanzar */
        if (hsize < 8 || (hsize & 7) || hsize > (64u << 20) || h.op >= OP_COUNT_) { cap_fail("a corrupt record in a submitted segment"); MLOG("[RED] DM_NVN_CAPTURE: segment %p offset %zu: op %u size %u", p, n, h.op, hsize); break; }
        if (!nvn_host_readable(segAddr + n, hsize)) { cap_fail_file("a submitted segment record is not readable whole"); MLOG("[RED] DM_NVN_CAPTURE: segment %p offset %zu record of %u bytes is not readable whole", p, n, hsize); break; }
        n += hsize;
        if (h.op == OP_END || h.op == OP_JUMP) break;
        if (n > (256u << 20)) { cap_fail("a segment longer than 256 MiB without END"); break; }
    }
    /* r146 (02-6): idem al copiar el segmento (hasta 256 MiB
     * guest): malloc comprobado e incompleta, no die. */
    uint8_t *b = malloc(8 + n);
    if (!b) { cap_fail_file("a captured segment could not be copied"); MLOG("[RED] DM_NVN_CAPTURE: segment %u of %zu bytes could not be copied", idx, n); return; }
    uint32_t hd[2] = {idx, (uint32_t)n}; memcpy(b, hd, 8);
    /* r131 (03-9): nvn_host_readable + memcpy en sitio era TOCTOU
     * (diagnostico DM_NVN_CAPTURE): copia acotada, ilegible = la
     * captura se marca incompleta en vez de tumbar el host. */
    if (n && plat_mem_read(segAddr, b + 8, n))   /* r166 (02-3) */ { cap_fail_file("a submitted segment went away while captured"); MLOG("[RED] DM_NVN_CAPTURE: segment %p+%zu is not readable whole", p, n); free(b); return; }
    for (size_t o = 0; o < n;) {
        op_hdr h; memcpy(&h, b + 8 + o, 8);
        uint8_t *rec = b + 8 + o + 8;   /* r166 (02-3): b+8+o+8 rehecho tres veces por record */
        g_cap_orig = p + o + 8; CAP_WHERE(rec, "op %u (%u bytes) at +%zu of segment %u", h.op, h.size, o, idx);
        const char *unsupported = cap_record_unsupported(h.op);
        if (unsupported) { cap_fail(unsupported); cap_put(&g_cap_w, CAP_FAIL, g_cap_cur_submit, unsupported, strlen(unsupported), 0); }
        if (!cap_rec_fields(h.op, rec, h.size, &g_cap_enc, NULL)) { cap_fail("a record the capture walk does not know"); MLOG("[RED] DM_NVN_CAPTURE: op %u size %u not walked", h.op, h.size); }
        o += h.size;
    }
    g_cap_orig = NULL; CAP_WHERE(NULL, "-");
    cap_put(&g_cap_w, CAP_SEGM, g_cap_cur_submit, b, 8 + n, 1); free(b); g_cap_segs++;
}

// ---------- Textures whose content lives only in Metal ----------
static int cap_pf_bpp(MTLPixelFormat f, int plane) {   // bytes per pixel of a plane (0 = not readable as plain texels)
    if (f == MTLPixelFormatDepth32Float_Stencil8) return plane ? 1 : 4;
    if (plane) return 0;
    if (f == MTLPixelFormatA8Unorm || (f >= MTLPixelFormatR8Unorm && f <= MTLPixelFormatR8Sint) || f == MTLPixelFormatStencil8) return 1;
    if ((f >= MTLPixelFormatR16Unorm && f <= MTLPixelFormatR16Float) || (f >= MTLPixelFormatRG8Unorm && f <= MTLPixelFormatRG8Sint) || (f >= MTLPixelFormatB5G6R5Unorm && f <= MTLPixelFormatBGR5A1Unorm) || f == MTLPixelFormatDepth16Unorm) return 2;
    if ((f >= MTLPixelFormatR32Uint && f <= MTLPixelFormatR32Float) || (f >= MTLPixelFormatRG16Unorm && f <= MTLPixelFormatRG16Float) || (f >= MTLPixelFormatRGBA8Unorm && f <= MTLPixelFormatRGBA8Sint)
        || f == MTLPixelFormatBGRA8Unorm || f == MTLPixelFormatBGRA8Unorm_sRGB || (f >= MTLPixelFormatRGB10A2Unorm && f <= MTLPixelFormatBGR10A2Unorm) || f == MTLPixelFormatDepth32Float) return 4;
    if ((f >= MTLPixelFormatRG32Uint && f <= MTLPixelFormatRG32Float) || (f >= MTLPixelFormatRGBA16Unorm && f <= MTLPixelFormatRGBA16Float)) return 8;
    if (f >= MTLPixelFormatRGBA32Uint && f <= MTLPixelFormatRGBA32Float) return 16;
    return 0;
}
// ASTC formats come in three runs (sRGB from 186, LDR from 204, HDR from 222), one per block footprint, 16 bytes a block. The 8x5 and larger footprints sit one value above the
// order below: the 5th entry (value +5) names no format. Returns 0 for any other format
static int cap_astc_block(MTLPixelFormat f, uint32_t *bw, uint32_t *bh) {
    static const uint8_t dim[15][2] = {{4, 4}, {5, 4}, {5, 5}, {6, 5}, {6, 6}, {0, 0}, {8, 5}, {8, 6}, {8, 8}, {10, 5}, {10, 6}, {10, 8}, {10, 10}, {12, 10}, {12, 12}};
    int base = f >= MTLPixelFormatASTC_4x4_sRGB && f <= MTLPixelFormatASTC_12x12_sRGB ? MTLPixelFormatASTC_4x4_sRGB
             : f >= MTLPixelFormatASTC_4x4_LDR && f <= MTLPixelFormatASTC_12x12_LDR ? MTLPixelFormatASTC_4x4_LDR
             : f >= MTLPixelFormatASTC_4x4_HDR && f <= MTLPixelFormatASTC_12x12_HDR ? MTLPixelFormatASTC_4x4_HDR : 0;
    if (!base || !dim[f - base][0]) return 0;
    *bw = dim[f - base][0]; *bh = dim[f - base][1]; return 16;
}
// bytes per block of a plane and the block's size in texels (1x1 for plain texels; BC formats 4x4; ASTC their footprint); 0 = a format the capture cannot read back
static int cap_pf_block(MTLPixelFormat f, int plane, uint32_t *bw, uint32_t *bh) {
    *bw = *bh = 1;
    int b = cap_pf_bpp(f, plane); if (b || plane) return b;
    if ((b = cap_astc_block(f, bw, bh))) return b;
    *bw = *bh = 4;
    if (f == MTLPixelFormatBC1_RGBA || f == MTLPixelFormatBC1_RGBA_sRGB || f == MTLPixelFormatBC4_RUnorm || f == MTLPixelFormatBC4_RSnorm) return 8;
    if ((f >= MTLPixelFormatBC2_RGBA && f <= MTLPixelFormatBC3_RGBA_sRGB) || f == MTLPixelFormatBC5_RGUnorm || f == MTLPixelFormatBC5_RGSnorm
        || (f >= MTLPixelFormatBC6H_RGBFloat && f <= MTLPixelFormatBC7_RGBAUnorm_sRGB)) return 16;
    *bw = *bh = 1; return 0;
}
static int cap_tex_planes(MTLPixelFormat f) { return f == MTLPixelFormatDepth32Float_Stencil8 ? 2 : 1; }
static MTLBlitOption cap_plane_opt(MTLPixelFormat f, int plane) { return f != MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionNone : plane ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil; }
// Read every level and slice of a texture into one shared buffer (the replayer fills its texture from the same layout); returns the subresource table
static id<MTLBuffer> cap_tex_readback(id<MTLTexture> t, cap_tsub **subs, uint32_t *nsub) {
    MTLTextureType tt = t.textureType; MTLPixelFormat pf = t.pixelFormat;   /* r168 (02-4): textureType/pixelFormat/arrayLength/mipmapLevelCount/width/height/depth pedidos por subrecurso */
    NSUInteger al = t.arrayLength, levels = t.mipmapLevelCount, tw = t.width, th = t.height, td = t.depth;
    uint32_t slices = (uint32_t)(tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray ? 6 * al : al), np = (uint32_t)cap_tex_planes(pf);
    /* r146 (02-7): MDIE si calloc fallaba, mientras el buffer
     * Metal nulo ya degradaba a nil y el llamante marca fallo de
     * captura y hace free(subs); mismo camino sin morir. */
    *nsub = 0; *subs = calloc(MAX((size_t)levels * slices * np, 1), sizeof **subs);   /* r168 (02-4) */
    if (!*subs) return nil;
    uint64_t total = 0;
    for (uint32_t pl = 0; pl < np; pl++) for (uint32_t lv = 0; lv < levels; lv++) for (uint32_t sl = 0; sl < slices; sl++) {   /* r168 (02-4) */
        uint32_t w = (uint32_t)MAX(tw >> lv, 1u), h = (uint32_t)MAX(th >> lv, 1u), d = tt == MTLTextureType3D ? (uint32_t)MAX(td >> lv, 1u) : 1;
        uint32_t bw, bh; uint64_t bpb = (uint64_t)cap_pf_block(pf, (int)pl, &bw, &bh), row = (uint64_t)((w + bw - 1) / bw) * bpb, img = row * ((h + bh - 1) / bh);
        (*subs)[(*nsub)++] = (cap_tsub){lv, sl, w, h, d, pl, row, img, img * d}; total += img * d;
    }
    id<MTLBuffer> b = [g_dev newBufferWithLength:MAX(total, 16u) options:MTLResourceStorageModeShared];
    if (!b) return nil;
    id<MTLCommandBuffer> cb = q_cb(); id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder]; uint64_t off = 0;
    for (uint32_t i = 0; i < *nsub; i++) { cap_tsub *s = &(*subs)[i];
        [e copyFromTexture:t sourceSlice:s->slice sourceLevel:s->level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(s->w, s->h, s->d) toBuffer:b destinationOffset:off
            destinationBytesPerRow:s->row destinationBytesPerImage:s->img options:cap_plane_opt(pf, (int)s->plane)];   /* r168 (02-4) */
        off += s->bytes; }
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    /* r102: sin comprobar cb.error, un command buffer fallido se
     * capturaba como contenido válido. */
    if (!cb || cb.error) { MLOG("[RED] DM_NVN_CAPTURE: texture readback command buffer failed: %s", (cb.error ? cb.error.localizedDescription.UTF8String : NULL) ?: "no command buffer"); return   /* r201 (03-4) */ nil; }
    return b;
}
static nvn_hmap g_cap_mtex = {.klen = 8};   // MTLTextures already read (several serials can share one)
static void cap_tex_read(const tex_t *t, int rec) {   // rec: named by a record (a target, a copy or clear end), not only registered   // the content of a texture the frame can reach, if it lives only in Metal (a render target, a copy destination): read it now, before this submit runs
    if (g_cap_no_read || !t || !t->serial || t->magic != MAGIC('T', 'E', 'X', 0)) return;
    uintptr_t seen = (uintptr_t)nvn_hm_get(&g_cap_read, &t->serial);   // 1: done; 2: registered without a host texture (a record naming it later still looks for shared storage)
    if (seen == 1 || (seen == 2 && !rec)) return;
    id o = tex_get(t->serial);
    if (!o) {   // no host texture for this serial yet: its first use takes the host texture of an earlier one with the same storage and shape, content included (tex_mtl,
                // the storage-sharing table). Breath of the Wild records its transient render targets under new serials every frame and registers them to sample them;
                // their content from the frame before was not captured, the replay made them empty, and the G-buffer differed from the live run in about 50 pixels (and
                // a second replay from the first). Only for textures a record names: through the registry (even only those the GPU writes, or
                // only those shared within the last 16 submissions) it reached about 19,500 textures (18.5 GB) in Breath of the Wild
        if (rec) { alias_key ak = tex_alias_key(t); o = own_alias_peek(&ak); }
    }
    { uintptr_t want = !o && !rec ? 2 : 1; nvn_hm_put(&g_cap_read, &t->serial, (void *)want);
      if ((uintptr_t)nvn_hm_get(&g_cap_read, &t->serial) != want) cap_fail_file("no memory to index a capture texture read"); }   /* r203 (03-3): sin marca, la lectura y el kind se repetian */
    if (!seen) {   // how the replay layer holds it
        int live = own_tex_live(t->serial);
        int cpu = tex_cpu_written(t) || ([o isKindOfClass:[NvPkg class]] && !t->has_layout);
        cap_tknd k = {*t, (live ? CAP_TK_LIVE : 0) | (cpu ? CAP_TK_CPU : 0), 0};
        if (k.kind) { cap_tex_enc(&k.t, "texture kind"); cap_buf_put(&g_cap_kind, &k, sizeof k); }
    }
    if (!o || [o isKindOfClass:[NvPkg class]] || ![o conformsToProtocol:@protocol(MTLTexture)]) return;   // made at first use (as live, from the pools), or uploaded from the pools
    id<MTLTexture> mt = o; if (mt.parentTexture) mt = mt.parentTexture;
    if (mt.buffer || mt.storageMode == MTLStorageModeMemoryless) return;   // reads pool memory in place, or has no content
    uint64_t key = (uint64_t)(uintptr_t)(__bridge void *)mt; int again = nvn_hm_get(&g_cap_mtex, &key) != NULL;
    uint32_t bw_, bh_;
    NSUInteger mt_samples = mt.sampleCount, mt_w = mt.width, mt_h = mt.height;   /* r167 (02-3): sampleCount/pixelFormat/width/height/textureType/arrayLength pedidos en el chequeo, el log y la cabecera */
    MTLPixelFormat mt_pf = mt.pixelFormat;
    if (mt_samples > 1 || !cap_pf_block(mt_pf, 0, &bw_, &bh_)) {
        /* r102: saltarla solo con log dejaba una captura incompleta que
         * el replayer aceptaba como buena; marca de fallo en el fichero. */
        if (!again) { g_cap_tex_skip++; if (g_cap_tex_skip <= 8) MLOG("[RED] DM_NVN_CAPTURE: texture ser=%llu %lux%lu format %lu samples %lu: content not captured (%s)", (unsigned long long)t->serial,
            (unsigned long)mt_w, (unsigned long)mt_h, (unsigned long)mt_pf, (unsigned long)mt_samples, mt_samples > 1 ? "multisampled" : "format the capture cannot read back"); nvn_hm_put(&g_cap_mtex, &key, (void *)1);
            cap_fail_file("a texture's content was not captured (multisampled or a format the capture cannot read back)"); }
        return;
    }
    nvn_hm_put(&g_cap_mtex, &key, (void *)1);
    if (!nvn_hm_get(&g_cap_mtex, &key)) cap_fail_file("no memory to index a capture host texture");   /* r203 (03-3): sin marca, el readback se repetia */
    cap_tsub *subs; uint32_t nsub; id<MTLBuffer> b = cap_tex_readback(mt, &subs, &nsub);
    if (!b) { free(subs); cap_fail_file("a texture readback could not be made or its command buffer failed"); return; }
    MTLTextureType mt_type = mt.textureType; NSUInteger mt_layers = mt.arrayLength;   /* r167 (02-3) */
    cap_tpix h = {*t, (uint32_t)mt_pf, (uint32_t)mt_type, (uint32_t)mt_w, (uint32_t)mt_h, (uint32_t)mt.depth, (uint32_t)mt.mipmapLevelCount,
                  (uint32_t)(mt_type == MTLTextureTypeCube || mt_type == MTLTextureTypeCubeArray ? 6 * mt_layers : mt_layers), (uint32_t)mt_samples, nsub, 0};
    cap_tex_enc(&h.t, "texture contents");
    cap_buf c = {0}; cap_buf_put(&c, &h, sizeof h); cap_buf_put(&c, subs, nsub * sizeof *subs);
    uint64_t total = 0; for (uint32_t i = 0; i < nsub; i++) total += subs[i].bytes;
    cap_buf_put(&c, b.contents, (size_t)total);
    if (c.oom) cap_fail_file("out of memory building the texture pixels chunk");   /* r217 (02-5): oom local sin mirar, chunk truncado como entero (patron r205) */
    cap_put(&g_cap_w, CAP_TPIX, g_cap_cur_submit, c.p, c.n, 1);
    g_cap_tex_bytes += total; g_cap_tex_n++;
    cap_buf_free(&c); free(subs);
}

// ---------- Registries ----------
static void cap_registries(uint32_t submit) {   // the entries that differ from the last written ones (all of them at submit 1)
    cap_buf tb = {0}, sb = {0}; tex_t *reads = NULL; int nreads = 0;
    os_unfair_lock_lock(&g_rmu);
    if (g_cap_ntreg0 < g_ntreg) {
        treg_t *grown = realloc(g_cap_treg0, g_ntreg * sizeof *grown);
        if (!grown) { os_unfair_lock_unlock(&g_rmu); cap_fail_file("no memory for the captured texture registry"); return; }   /* r148 (03-5) */
        g_cap_treg0 = grown; memset(g_cap_treg0 + g_cap_ntreg0, 0, (g_ntreg - g_cap_ntreg0) * sizeof *g_cap_treg0); g_cap_ntreg0 = g_ntreg;
    }
    reads = malloc((size_t)MAX(g_ntreg, 1) * sizeof *reads);
    if (!reads) cap_fail_file("no memory for the captured texture reads");   /* r148 (03-5): sin reads no se leen contenidos, el registro va igual */
    for (int i = 0; i < g_ntreg; i++) {
        treg_t *r = &g_treg[i], *o = &g_cap_treg0[i];
        if (r->ok == o->ok && (!r->ok || (r->gone == o->gone && r->has_v == o->has_v && !memcmp(&r->t, &o->t, sizeof r->t) && (!r->has_v || !memcmp(&r->v, &o->v, sizeof r->v))))) continue;
        cap_treg e = {i, (uint8_t)r->ok, (uint8_t)r->has_v, (uint8_t)(r->ok && r->gone), 0, r->t, r->v}; o->ok = r->ok; o->gone = r->gone; o->has_v = r->has_v; o->t = r->t; o->v = r->v;
        // An ID whose memory pool was finalized: the pool object is freed, and Pokemon Scarlet reuses the memory (its registry entries read a texture's bytes as their pool's
        // address, size and mode). Nothing makes a texture from such an ID, so neither the pool nor the storage is captured
        if (e.gone) e.t.pool = NULL, e.t.mem = NULL;
        else if (r->ok && reads) reads[nreads++] = r->t;   /* r148 (03-5) */
        cap_buf_put(&tb, &e, sizeof e);
    }
    if (g_cap_nsreg0 < g_nsreg) {
        samp_par *grown = realloc(g_cap_sreg0, g_nsreg * sizeof *grown);
        uint8_t *ok = grown ? realloc(g_cap_sreg0_ok, g_nsreg) : NULL;
        if (grown) g_cap_sreg0 = grown;
        if (!grown || !ok) {   /* r148 (03-5): el registro de texturas ya compuesto se escribe; samplers sin capturar */
            os_unfair_lock_unlock(&g_rmu); cap_fail_file("no memory for the captured sampler registry");
            for (size_t o = 0; o < tb.n; o += sizeof(cap_treg)) { cap_treg *e = (cap_treg *)(tb.p + o); if (e->ok) { char w[32]; snprintf(w, sizeof w, "texture registry entry %d", e->tid); cap_tex_enc(&e->t, w); } }
            for (int i = 0; i < nreads; i++) cap_tex_read(&reads[i], 0);
            free(reads);
            if (tb.oom) cap_fail_file("out of memory building the texture registry chunk");   /* r217 (02-5) */
            if (tb.n) cap_put(&g_cap_w, CAP_TREG, submit, tb.p, tb.n, 1);
            cap_buf_free(&tb); cap_buf_free(&sb);
            return;
        }
        g_cap_sreg0_ok = ok; memset(g_cap_sreg0_ok + g_cap_nsreg0, 0, g_nsreg - g_cap_nsreg0); g_cap_nsreg0 = g_nsreg;
    }
    for (int i = 0; i < g_nsreg; i++) {
        /* r102: el desregistro de un sampler se saltaba con continue y
         * el replay conservaba el viejo; emitir la baja (gone=1, como
         * cap_treg ok=0 en texturas) y olvidar el estado capturado. */
        if (!g_sreg_ok[i]) {
            if (g_cap_sreg0_ok[i]) { cap_sreg e = {i, 1, g_cap_sreg0[i]}; g_cap_sreg0_ok[i] = 0; cap_buf_put(&sb, &e, sizeof e); }
            continue;
        }
        if (g_cap_sreg0_ok[i] && !memcmp(&g_sreg[i], &g_cap_sreg0[i], sizeof g_sreg[i])) continue;
        cap_sreg e = {i, 0, g_sreg[i]}; g_cap_sreg0[i] = g_sreg[i]; g_cap_sreg0_ok[i] = 1; cap_buf_put(&sb, &e, sizeof e);
    }
    os_unfair_lock_unlock(&g_rmu);
    for (size_t o = 0; o < tb.n; o += sizeof(cap_treg)) { cap_treg *e = (cap_treg *)(tb.p + o); if (e->ok) { char w[32]; snprintf(w, sizeof w, "texture registry entry %d", e->tid); cap_tex_enc(&e->t, w); } }
    for (int i = 0; i < nreads; i++) cap_tex_read(&reads[i], 0);   // outside the registry lock: q_cb and the readback take other locks
    free(reads);
    if (tb.oom || sb.oom) cap_fail_file("out of memory building a registry chunk");   /* r217 (02-5) */
    if (tb.n) cap_put(&g_cap_w, CAP_TREG, submit, tb.p, tb.n, 1);
    if (sb.n) cap_put(&g_cap_w, CAP_SREG, submit, sb.p, sb.n, 1);
    cap_buf_free(&tb); cap_buf_free(&sb);
}

// ---------- The frame ----------
static void cap_head(void) {
    cap_buf h = {0}; char line[2048];
#define KV(...) do { int n_ = snprintf(line, sizeof line, __VA_ARGS__); cap_buf_put(&h, line, n_ > 0 ? (size_t)MIN(n_, (int)sizeof line - 1) : 0); } while (0)   /* r83: snprintf < 0 (error de codificación) cast a size_t era SIZE_MAX */
    char exe[1024]; uint32_t en = sizeof exe; char commit[128] = "unknown";
    if (!_NSGetExecutablePath(exe, &en)) { char cmd[1400], *d = dirname(exe);   /* r83: una comilla en la ruta salía del '..' y el shell ejecutaba el resto */
        if (!strchr(d, '\'')) { snprintf(cmd, sizeof cmd, "git -C '%s' describe --always --dirty --abbrev=12 2>/dev/null", d);
        FILE *p = popen(cmd, "r"); if (p) { int got = fgets(commit, sizeof commit, p) != NULL;
            /* r200 (03-4): pclose sin comprobar: la salida parcial de
             * un git que fallo se fiaba como commit de la captura. */
            if (got && !pclose(p)) { commit[strcspn(commit, "\t\r\n")] = 0;   /* r124 (03-9): tab en el commit forjaba el KV */
            /* r199 (03-8): un ESC u otro control en la salida de git
             * viajaba crudo a la captura compartible. */
            for (char *q = commit; *q; q++) if ((unsigned char)*q < 0x20 || *q == 0x7f) *q = ' ';
            if (!commit[0]) strlcpy(commit, "unknown", sizeof commit);
        } else { if (!got) pclose(p); strlcpy(commit, "unknown", sizeof commit); } } } }
    KV("format\t%u\n", CAP_VERSION); KV("iface\t%d\n", CAP_IFACE); KV("chain\t%s\n", DMSH_CHAIN); KV("commit\t%s\n", commit); KV("title\t%s\n", DM_GAME_ID); KV("build\t%s\n", dm_main_build());
    KV("frame\t%d\n", atomic_load(&g_cap_frame)); KV("frames\t1\n"); KV("mtl_frame\t%llu\n", (unsigned long long)atomic_load(&g_cur_frame));   // the replay layer's frame number: the replayer takes it, so frame-keyed diagnostics (DM_NVN_TEXDUMP, DM_NVN_PASSDUMP) select the same frame
    /* r124 (03-9): se volcaban todas las DM_* enteras a la captura
     * (archivo compartible): rutas y cualquier valor sensible con ese
     * prefijo, y un tab/salto en el valor forjaba lineas KV del head.
     * Se sanea tab/salto, se acota y las claves sensibles van sin valor. */
    /* r146 (02-5): una clave DM_* artesanal enorme sin '=' se
     * escaneaba entera (y por cada marca sensible), el strchr
     * recorria valores de megabytes y el numero de variables
     * hacia crecer la cabecera sin cota. Escaneo acotado a lo que
     * la linea puede guardar; sin '=' en ese tramo, sensible por
     * defecto y sin valor. Tope de lineas volcadas. */
    int env_lineas = 0;
    for (char **e = *_NSGetEnviron(); *e && env_lineas < 256; e++) if (!strncmp(*e, "DM_", 3) && strncmp(*e, "DM_NVN_CAPTURE=", 15)) {
        env_lineas++;
        char limpio[512]; size_t li = 0;
        size_t elen = strnlen(*e, sizeof limpio);
        const char *eq = memchr(*e, '=', elen);
        size_t klen = eq ? (size_t)(eq - *e) : elen;
        int sensible = !eq && elen == sizeof limpio;
        static const char *const marcas[] = {"TOKEN", "SECRET", "PASSWORD", "PASSWD", "_KEY", "AUTH", "CREDENTIAL"};
        static const size_t marcas_len[] = {5, 6, 8, 6, 4, 4, 10};   /* r167 (02-5): strlen de cada marca por variable DM_ volcada */
        for (size_t m = 0; m < sizeof marcas / sizeof *marcas && !sensible; m++) {
            size_t ml = marcas_len[m];
            /* r199 (03-8): la marca era sensible a mayusculas: un
             * DM_api_key volcaba su valor entero a la captura. */
            for (size_t at = 0; at + ml <= klen; at++) {
                size_t j = 0;
                while (j < ml) { char c = (*e)[at + j]; if (c >= 'a' && c <= 'z') c -= 32; if (c != marcas[m][j]) break; j++; }
                if (j == ml) { sensible = 1; break; }
            }
        }
        for (size_t qi = 0; qi < elen && li + 1 < sizeof limpio; qi++) {
            const char *q = *e + qi;
            if (sensible && eq && q > eq) break;
            limpio[li++] = (unsigned char)*q < 0x20 || *q == 0x7f ? ' ' : *q;   /* r199 (03-8): ESC y demas controles tambien */
        }
        if (sensible && eq && li + 4 < sizeof limpio) { memcpy(limpio + li, "=...", 4); li += 4; }
        limpio[li] = 0;
        KV("env\t%s\n", limpio);
    }
#undef KV
    if (h.oom) cap_fail_file("out of memory building the capture header chunk");   /* r217 (02-5) */
    cap_put(&g_cap_w, CAP_HEAD, 0, h.p, h.n, 0); cap_buf_free(&h);
    const char *lay = cap_layout(); cap_put(&g_cap_w, CAP_LAYT, 0, lay, strlen(lay), 0);
    // sdk_ounce: the Switch 2's NVN2 (dm_sdk_ounce, from the game's sdk module). The replayer runs no guest code and no nvnDeviceInitialize,
    // so without it NVN2 compute dispatch counts, bindless UBO handles, implicit storage-image usage, MSAA sample rows and timestamp units stay on Switch 1 paths.
    snprintf(line, sizeof line, "tex_pool_n\t%d\nsamp_pool_n\t%d\norigin_ll\t%d\nqueue_origin_ll\t%d\ndepth_zero\t%d\nsdk_ounce\t%d\n",
             g_tpool_n, g_spool_n, atomic_load(&g_origin_ll), g_queue_origin_ll, atomic_load(&g_depth_zero), dm_sdk_ounce() != 0);
    cap_put(&g_cap_w, CAP_STAT, 0, line, strlen(line), 0);
}
// A large pool (BIG_MIN or more) lives in g_big, with g_pools holding only the 16 MiB chunks lookups have made so far (big_lookup) and a whole-pool entry once promoted
// (big_full). List each large pool whole in place of its chunks so untouched ranges (such as packaged textures uploaded through up_big_src) stay in its kind-0 region and
// CAP_PADD instead of falling into kind-1 outside-pool regions. Regions larger than CAP_SPAN_MAX are written sparsely (header-only CAP_REGN + bounded CAP_RSPA chunks).
static void cap_pools(uint32_t submit) {   // regions for pools not covered yet (all of them at submit 1), and the replay layer's pool list
    typedef struct { uint64_t lo, hi; int big; } pool_rng;
    os_unfair_lock_lock(&g_mu);
    int n0 = g_npool, nb = g_nbig; pool_rng *ps = malloc((size_t)MAX(n0 + nb, 1) * sizeof *ps); int n = 0;
    if (!ps) { os_unfair_lock_unlock(&g_mu); cap_fail_file("no memory for the capture pool list"); return; }   /* r148 (03-5) */
    /* r149 (02-2): cada pool escaneaba todos los big bajo g_mu
     * (pools x big, n guest, bloqueando submit en captura). Copia
     * plana bajo el lock y barrido ordenado fuera: un pool esta en
     * un big si el mayor hi de los big con lo <= su lo cubre su hi. */
    for (int i = 0; i < n0; i++)
        if (g_pools[i].hi > g_pools[i].lo) ps[n++] = (pool_rng){g_pools[i].lo, g_pools[i].hi, 0};
    for (int k = 0; k < nb; k++) if (g_big[k].hi > g_big[k].lo) ps[n++] = (pool_rng){g_big[k].lo, g_big[k].hi, 1};
    os_unfair_lock_unlock(&g_mu);
    qsort_b(ps, (size_t)n, sizeof *ps, ^int(const void *a, const void *b) {
        const pool_rng *x = a, *y = b;
        if (x->lo != y->lo) return x->lo < y->lo ? -1 : 1;
        if (x->hi != y->hi) return x->hi > y->hi ? -1 : 1;
        return y->big - x->big;
    });
    { int m = 0; uint64_t big_hi = 0;
      for (int i = 0; i < n; i++) {
          if (ps[i].big) { if (ps[i].hi > big_hi) big_hi = ps[i].hi; ps[m++] = ps[i]; }
          else if (ps[i].hi > big_hi) ps[m++] = ps[i];
      }
      n = m; }
    for (int i = 0; i < n;) {   // overlapping pools make one region
        uint64_t lo = ps[i].lo, hi = ps[i].hi; int j = i + 1;
        while (j < n && ps[j].lo < hi) { hi = MAX(hi, ps[j].hi); j++; }
        int k = cap_reg_find(lo);
        if (k < 0 || g_cap_reg[k].lo + g_cap_reg[k].size < hi) {
            if (k >= 0 || cap_reg_find(hi - 1) >= 0) cap_fail("a pool grew over an existing region during the frame");
            else cap_reg_add(lo, hi - lo, 0);
        }
        i = j;
    }
    cap_buf b = {0};
    for (int i = 0; i < n; i++) { cap_padd a = {ps[i].lo, ps[i].hi - ps[i].lo}; cap_enc_addr(NULL, &a.mem, 0, 0); cap_buf_put(&b, &a, sizeof a); }
    if (b.oom) cap_fail_file("out of memory building the pool address chunk");   /* r217 (02-5) */
    cap_put(&g_cap_w, CAP_PADD, submit, b.p, b.n, 1); cap_buf_free(&b); free(ps);
}
// Bounded span stream for CAP_RSPA (sparse region init) and CAP_PDIF (per-submit diffs): flushes at CAP_SPAN_MAX so copy + LZFSE scratch stays bounded (~33 MiB).
typedef struct { cap_buf b; uint32_t tag, submit, rid; int open; size_t hdr; uint64_t off, len; } cap_span_w;
static void cap_span_close(cap_span_w *s) {
    if (!s->open) return;
    /* r217 (02-5): si el cap_buf_put de la cabecera fallo por OOM,
     * hdr apunta al final (o b.p es NULL) y este memcpy escribia
     * fuera del buffer o sobre NULL. Sin cabecera entera no se
     * parchea nada y la captura queda marcada incompleta. */
    if (s->b.oom || s->hdr + sizeof(cap_span) > s->b.n) {
        cap_fail_file("out of memory building a capture span chunk");
        s->open = 0;
        return;
    }
    cap_span sp = {s->rid, 0, s->off, s->len};
    memcpy(s->b.p + s->hdr, &sp, sizeof sp);
    s->open = 0;
}
static void cap_span_flush(cap_span_w *s) {
    cap_span_close(s);
    if (s->b.oom) cap_fail_file("out of memory building a capture span chunk");   /* r217 (02-5) */
    if (s->b.n) { cap_put(&g_cap_w, s->tag, s->submit, s->b.p, s->b.n, 1); s->b.n = 0; }
    s->b.oom = 0;   /* r217 (02-5): sin reset, un OOM envenenaba todos los spans siguientes del mismo escritor */
}
static void cap_span_put(cap_span_w *s, uint32_t rid, uint64_t off, const uint8_t *p, size_t len) {
    if (s->open && (s->rid != rid || s->off + s->len != off)) cap_span_close(s);
    if (!s->open) {
        cap_span sp = {rid, 0, off, 0};
        s->rid = rid; s->off = off; s->len = 0; s->hdr = s->b.n; s->open = 1;
        cap_buf_put(&s->b, &sp, sizeof sp);
    }
    cap_buf_put(&s->b, p, len); s->len += len;
    if (s->b.n >= CAP_SPAN_MAX) cap_span_flush(s);
}
// The pool bytes, last in a submit's step: the texture readbacks and the records before it take seconds, the game's other threads run meanwhile, and the live replay of the
// submit reads the pools as they are once the step ends. Small regions (<= CAP_SPAN_MAX) are written whole as dense CAP_REGN; larger ones emit header-only CAP_REGN plus
// bounded CAP_RSPA chunks of their non-zero 4 KiB blocks (keeping untouched pages unmaterialized in capture and replay). Of existing regions, the 4 KiB blocks that changed
// since they were last written go as bounded CAP_PDIF chunks.
static uint64_t cap_reg_write(uint32_t submit) {   // the new regions; → their bytes that changed after they were found (what a copy at that point would have missed)
    uint64_t moved = 0;
    cap_span_w sw = {.tag = CAP_RSPA, .submit = submit};
    for (uint32_t i = 0; i < g_cap_nreg; i++) {
        cap_region *r = &g_cap_reg[i]; if (!r->pending) continue;
        size_t nb = (size_t)((r->size + 4095) / 4096);
        cap_regn hh = {g_cap_rid[i], r->kind, r->lo, r->size}; r->pending = 0;
        if (r->size > CAP_SPAN_MAX) {
            cap_put(&g_cap_w, CAP_REGN, submit, &hh, sizeof hh, 0);
            for (size_t k = 0; k < nb; k++) {
                uint64_t o = (uint64_t)k * 4096; size_t len = (size_t)MIN(4096, r->size - o);
                const uint8_t *src = (const uint8_t *)(uintptr_t)r->lo + o;
                if (cap_block_zero(src, len)) {
                    uint64_t h = cap_hash_zero(len);
                    if (!r->hash || h != r->hash[k]) moved += len;
                    if (r->hash) r->hash[k] = h;
                    cap_span_close(&sw);
                    continue;
                }
                uint8_t blk[4096]; memcpy(blk, src, len);
                uint64_t h = cap_hash_block(blk, len);
                if (!r->hash || h != r->hash[k]) moved += len;
                if (r->hash) r->hash[k] = h;   // of the copy: a write after it is a change for the next diff
                cap_span_put(&sw, g_cap_rid[i], o, blk, len);
            }
            cap_span_close(&sw);
            continue;
        }
        for (size_t k = 0; k < nb; k++) { uint64_t o = (uint64_t)k * 4096; size_t len = (size_t)MIN(4096, r->size - o); if (!r->hash || cap_hash_page((const uint8_t *)(uintptr_t)r->lo + o, len) != r->hash[k]) moved += len; }
        uint8_t *b = malloc(sizeof hh + r->size); if (!b) { cap_fail("out of memory for a region"); continue; }
        memcpy(b, &hh, sizeof hh); memcpy(b + sizeof hh, (const void *)(uintptr_t)r->lo, (size_t)r->size);
        cap_reg_hash(r, b + sizeof hh);   // of the copy: a write after it is a change for the next diff
        cap_put(&g_cap_w, CAP_REGN, submit, b, sizeof hh + r->size, 1); free(b);
    }
    cap_span_flush(&sw); cap_buf_free(&sw.b);
    return moved;
}
static void cap_mem(uint32_t submit) {
    uint64_t moved = cap_reg_write(submit);
    if (moved) MLOG("DM_NVN_CAPTURE: submit %u: %llu bytes of the pools changed while it was captured (written as they are at its end)", submit, (unsigned long long)moved);
    cap_span_w sw = {.tag = CAP_PDIF, .submit = submit};
    for (uint32_t i = 0; i < g_cap_nreg; i++) {
        cap_region *r = &g_cap_reg[i]; size_t nb = (size_t)((r->size + 4095) / 4096);
        for (size_t k = 0; k < nb; k++) {
            uint64_t o = (uint64_t)k * 4096; size_t len = (size_t)MIN(4096, r->size - o);
            const uint8_t *src = (const uint8_t *)(uintptr_t)r->lo + o;
            if (r->hash && cap_hash_page(src, len) == r->hash[k]) { cap_span_close(&sw); continue; }
            uint8_t blk[4096]; memcpy(blk, src, len);
            uint64_t h = cap_hash_block(blk, len);
            if (r->hash && h == r->hash[k]) { cap_span_close(&sw); continue; }
            if (r->hash) r->hash[k] = h;
            cap_span_put(&sw, g_cap_rid[i], o, blk, len);
        }
        cap_span_close(&sw);
    }
    cap_span_flush(&sw); cap_buf_free(&sw.b);
}
static void cap_flush_objs(uint32_t submit) {
    if (g_cap_pobj.oom || g_cap_tobj.oom || g_cap_progb.oom || g_cap_dpolb.oom || g_cap_kind.oom) cap_fail("out of memory building an object chunk");   /* r106 */
    if (g_cap_pobj.n) cap_put(&g_cap_w, CAP_POBJ, submit, g_cap_pobj.p, g_cap_pobj.n, 1);
    if (g_cap_tobj.n) cap_put(&g_cap_w, CAP_TOBJ, submit, g_cap_tobj.p, g_cap_tobj.n, 1);
    if (g_cap_progb.n) cap_put(&g_cap_w, CAP_PROG, submit, g_cap_progb.p, g_cap_progb.n, 1);
    if (g_cap_dpolb.n) cap_put(&g_cap_w, CAP_DPOL, submit, g_cap_dpolb.p, g_cap_dpolb.n, 1);
    if (g_cap_kind.n) cap_put(&g_cap_w, CAP_TKND, submit, g_cap_kind.p, g_cap_kind.n, 1);
    g_cap_pobj.n = g_cap_tobj.n = g_cap_progb.n = g_cap_dpolb.n = g_cap_kind.n = 0;
    g_cap_pobj.oom = g_cap_tobj.oom = g_cap_progb.oom = g_cap_dpolb.oom = g_cap_kind.oom = 0;   /* r106 */
}
// A capture step takes seconds to minutes on the thread that submits or presents, which may hold a time-constraint (real-time) policy declared for a few milliseconds a frame
// (hle_nvn.c rt_declare). The kernel then lets it run in short slices only: Pokemon Scarlet's pool bytes took 1,175 s to compress where the same data takes 55 s,
// and Breath of the Wild's 118 s where it now takes 29. The step runs under the standard policy, and the thread gets its own back after it
typedef struct { int rt; thread_time_constraint_policy_data_t p; } cap_policy;
static cap_policy cap_policy_standard(void) {
    cap_policy c = {0}; thread_t th = pthread_mach_thread_np(pthread_self()); mach_msg_type_number_t n = THREAD_TIME_CONSTRAINT_POLICY_COUNT; boolean_t dflt = 0;
    if (thread_policy_get(th, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&c.p, &n, &dflt) == KERN_SUCCESS && !dflt) {
        thread_standard_policy_data_t st = {0};
        c.rt = thread_policy_set(th, THREAD_STANDARD_POLICY, (thread_policy_t)&st, THREAD_STANDARD_POLICY_COUNT) == KERN_SUCCESS;
    }
    return c;
}
static void cap_policy_restore(cap_policy c) { if (c.rt) thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&c.p, THREAD_TIME_CONSTRAINT_POLICY_COUNT); }
static void cap_submit_step(int n, const uint64_t *h);
static void cap_present_step(const tex_t *t, const int crop[4]);
// Hook: nvnQueueSubmitCommands, under the submit lock, before the submission is replayed
void nvn_cap_submit(int n, const uint64_t *h) {
    if (!nvn_cap_enabled()) return;
    pthread_mutex_lock(&g_cap_mu);   /* r231 (02-4) */
    if (!cap_reject_queues() && g_cap_presents + 1 == (uint64_t)atomic_load(&g_cap_frame)) {
        cap_policy c = cap_policy_standard(); cap_submit_step(n, h); cap_policy_restore(c);
    }
    pthread_mutex_unlock(&g_cap_mu);
}
static void cap_submit_step(int n, const uint64_t *h) {
    uint64_t t0 = now_ns();
    mtl_finish();   // what the previous submissions wrote is in memory now: the pools and textures are read as this submit will see them
    g_cap_cur_submit = ++g_cap_submit;
    if (!atomic_load_explicit(&g_cap_active, memory_order_acquire)) {   /* r153 (03-8) */
        if (!cap_open(&g_cap_w, g_cap_path)) { MLOG("[RED] DM_NVN_CAPTURE: cannot write the capture file: capture off"); atomic_store_explicit(&g_cap_done, 1, memory_order_release); return; }
        atomic_store_explicit(&g_cap_active, 1, memory_order_release); g_cap_t0 = t0;   /* r153 (03-8) */
        cap_head();
    }
    cap_pools(g_cap_cur_submit);
    uint64_t t1 = now_ns(); cap_registries(g_cap_cur_submit);
    uint64_t t2 = now_ns(); nvn_hm_clear(&g_cap_seg, NULL); g_cap_nseg = 0;
    uint32_t *top = malloc((size_t)MAX(n, 1) * 4);
    if (!top) cap_fail_file("no memory for the capture segment list");   /* r148 (03-5): segmentos sin lista, captura incompleta */
    for (int i = 0; top && i < n; i++) top[i] = (uint32_t)cap_seg_get(h[i]);
    for (uint32_t i = 0; i < g_cap_nseg; i++) cap_seg_write(i);   // segments called or jumped to are queued while the earlier ones are written
    cap_flush_objs(g_cap_cur_submit);
    uint64_t t3 = now_ns(); cap_mem(g_cap_cur_submit);
    MLOG("DM_NVN_CAPTURE: submit %u: registries and their textures %.1f s, records and their textures %.1f s, pool bytes %.1f s", g_cap_cur_submit, (t2 - t1) / 1e9, (t3 - t2) / 1e9, (now_ns() - t3) / 1e9);
    if (g_cap_nsync) { uint32_t ns = g_cap_nsync; cap_put(&g_cap_w, CAP_SYNC, g_cap_cur_submit, &ns, 4, 0); }
    cap_buf s = {0}; uint32_t nn = top ? (uint32_t)n : 0; cap_buf_put(&s, &nn, 4); if (top) cap_buf_put(&s, top, (size_t)n * 4);   /* r148 (03-5) */
    if (s.oom) cap_fail_file("out of memory building the submit chunk");   /* r217 (02-5) */
    cap_put(&g_cap_w, CAP_SUBM, g_cap_cur_submit, s.p, s.n, 0); cap_buf_free(&s); free(top);
    g_cap_ns += now_ns() - t0;
}

// The presented texture's digest: wait for the GPU, read level 0 slice 0 into a tightly packed buffer, SHA-256 of those bytes; pix (optional) receives the bytes too, for the
// pixel comparison. The replayer calls the same function
static int cap_digest(const tex_t *t, uint8_t md[32], uint64_t *bytes, uint32_t *w, uint32_t *hh, uint32_t *pf, const char *png, cap_buf *pix) {
    mtl_finish();
    id o = t && t->serial ? tex_get(t->serial) : nil; if ([o isKindOfClass:[NvPkg class]]) o = ((NvPkg *)o)->tex;
    id<MTLTexture> mt = o; if (!mt) return 0;
    MTLPixelFormat mpf = mt.pixelFormat;   /* r168 (02-5): pixelFormat/width/height pedidos tres veces en el digest */
    int bpp = cap_pf_bpp(mpf, 0); if (!bpp) return 0;
    NSUInteger mw = mt.width, mh = mt.height;
    size_t row = mw * (size_t)bpp, n = row * mh;
    if (!n || n > UINT32_MAX) return 0;   /* r37: CC_LONG truncaba el digest y un buffer nil recibía la copia */
    id<MTLBuffer> b = [g_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    if (!b) return 0;
    id<MTLCommandBuffer> cb = q_cb(); id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromTexture:mt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(mw, mh, 1)   /* r168 (02-5) */ toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:n];
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    /* r102: un command buffer fallido daba un digest de bytes no
     * escritos como si fuera el frame presentado. */
    if (!cb || cb.error) { MLOG("[RED] DM_NVN_CAPTURE: presented texture readback command buffer failed: %s", (cb.error ? cb.error.localizedDescription.UTF8String : NULL) ?: "no command buffer"); return   /* r201 (03-4) */ 0; }
    CC_SHA256(b.contents, (CC_LONG)n, md);
    if (pix) cap_buf_put(pix, b.contents, n);
    *bytes = n; *w = (uint32_t)mw; *hh = (uint32_t)mh; *pf = (uint32_t)mpf;   /* r168 (02-5) */
    if (png) shot(mt, png, 0, NULL);
    return 1;
}
static void cap_hex(const uint8_t *md, char out[65]) { for (int i = 0; i < 32; i++) snprintf(out + 2 * i, 3, "%02x", md[i]); }

// Hook: nvnQueuePresentTexture, before the present is queued
void nvn_cap_present(const tex_t *t, const int crop[4]) {
    if (!nvn_cap_enabled()) return;
    pthread_mutex_lock(&g_cap_mu);   /* r231 (02-4) */
    if (!cap_reject_queues()) {
        g_cap_presents++;
        if (!atomic_load_explicit(&g_cap_active, memory_order_acquire) || g_cap_presents != (uint64_t)atomic_load(&g_cap_frame)) {
            if (g_cap_presents >= (uint64_t)atomic_load(&g_cap_frame) && !atomic_load_explicit(&g_cap_active, memory_order_acquire)) { MLOG("[RED] DM_NVN_CAPTURE: frame %d presented without a submit: nothing captured", atomic_load(&g_cap_frame)); atomic_store_explicit(&g_cap_done, 1, memory_order_release); }
        } else {
            cap_policy c = cap_policy_standard(); cap_present_step(t, crop); cap_policy_restore(c);
        }
    }
    pthread_mutex_unlock(&g_cap_mu);
}
/* r220 (02-1): la captura es de un solo frame y al cerrar
 * (present o rechazo) nadie vuelve a tocar sus tablas
 * (g_cap_done apaga los hooks), pero hashes de regiones,
 * mapas de objetos, buffers y fotos de registros quedaban
 * retenidos para todo el proceso: en un frame grande, los
 * hashes solos son 8 bytes por pagina de pool. Liberar
 * todo al terminar; los valores de los mapas son indices,
 * no punteros con dueno. */
static void cap_free_all(void) {
    for (uint32_t i = 0; i < g_cap_nreg; i++) free(g_cap_reg[i].hash);
    free(g_cap_reg); g_cap_reg = NULL; g_cap_nreg = 0;
    free(g_cap_rid); g_cap_rid = NULL; g_cap_nrid = g_cap_creg = 0;
    nvn_hmap *maps[] = {&g_cap_tex, &g_cap_prog, &g_cap_dpol, &g_cap_sync, &g_cap_pool, &g_cap_seg, &g_cap_read, &g_cap_mtex};
    for (size_t i = 0; i < sizeof maps / sizeof *maps; i++) {
        free(maps[i]->keys); free(maps[i]->vals);
        maps[i]->keys = NULL; maps[i]->vals = NULL; maps[i]->cap = maps[i]->n = maps[i]->grow_failed_cap = 0;
    }
    free(g_cap_segq); g_cap_segq = NULL; g_cap_nseg = g_cap_segq_cap = 0;
    cap_buf_free(&g_cap_tobj); cap_buf_free(&g_cap_pobj); cap_buf_free(&g_cap_progb); cap_buf_free(&g_cap_dpolb); cap_buf_free(&g_cap_kind);
    free(g_cap_treg0); g_cap_treg0 = NULL; g_cap_ntreg0 = 0;
    free(g_cap_sreg0); g_cap_sreg0 = NULL; free(g_cap_sreg0_ok); g_cap_sreg0_ok = NULL; g_cap_nsreg0 = 0;
}
static void cap_present_step(const tex_t *t, const int crop[4]) {
    uint64_t t0 = now_ns();
    cap_pres p = {0}; cap_buf px = {0}; char png[1100]; snprintf(png, sizeof png, "%s.live.png", g_cap_path);
    g_cap_cur_submit = g_cap_submit + 1; g_cap_no_read = 1;
    if (t) { p.tex = cap_tex_obj(t); cap_flush_objs(g_cap_cur_submit); cap_reg_write(g_cap_cur_submit); }
    if (crop) memcpy(p.crop, crop, sizeof p.crop);
    p.frame = (uint32_t)atomic_load(&g_cap_frame);
    if (!t || !cap_digest(t, p.sha256, &p.bytes, &p.width, &p.height, &p.pixfmt, png, &px)) cap_fail_file("the presented texture could not be read back");   /* r102: marca en el fichero, no solo log */
    g_cap_ns += now_ns() - t0; p.capture_ms = g_cap_ns / 1e6;
    if (px.oom) cap_fail_file("out of memory building the presented pixels chunk");   /* r205 (03-2): oom sin mirar, LPIX truncado como entero */
    cap_put(&g_cap_w, CAP_PRES, g_cap_cur_submit, &p, sizeof p, 0);
    if (px.n) cap_put(&g_cap_w, CAP_LPIX, g_cap_cur_submit, px.p, px.n, 1);
    cap_buf_free(&px);
    {   // the pools as the frame left them (after the GPU finished): the replayer compares its own, which tells pool writes it did not make (the CPU writing during the frame) from ones it made differently
        cap_buf hb = {0};
        for (uint32_t i = 0; i < g_cap_nreg; i++) {
            cap_region *r = &g_cap_reg[i]; uint32_t nb = (uint32_t)((r->size + 4095) / 4096), hd[2] = {g_cap_rid[i], nb}; cap_buf_put(&hb, hd, 8);
            for (uint32_t k = 0; k < nb; k++) { uint64_t o = (uint64_t)k * 4096, h = cap_hash_page((const uint8_t *)(uintptr_t)r->lo + o, (size_t)MIN(4096, r->size - o)); cap_buf_put(&hb, &h, 8); }
        }
        if (hb.oom) cap_fail_file("out of memory building the pool hashes chunk");   /* r205 (03-2): idem PHSH */
        cap_put(&g_cap_w, CAP_PHSH, g_cap_cur_submit, hb.p, hb.n, 1); cap_buf_free(&hb);
    }
    /* r205 (03-1): varios cap_fail (region a caballo, pool sparse,
     * registro corrupto/desconocido, OOM de objetos/region) solo
     * marcaban el log: el fichero cerraba con END y sin CAP_FAIL y
     * el replayer aceptaba la captura incompleta. Marca central
     * antes de cerrar si hubo fallo y aun no hay marca. */
    if (atomic_load_explicit(&g_cap_failed, memory_order_relaxed) && !g_cap_fail_written)
        cap_fail_file("the capture is incomplete (see the red line above)");
    uint64_t raw = g_cap_w.raw, stored = g_cap_w.stored;
    int ok = cap_close(&g_cap_w); char hex[65]; cap_hex(p.sha256, hex);
    MLOG("%sDM_NVN_CAPTURE: frame %d: %u submits, %llu segments, %u regions, %u textures (%llu read back, %.1f MB; %llu not captured), %llu addresses outside the pools; "
         "%.1f MB (%.1f MB raw) in %.0f ms%s; live digest %s (%ux%u format %u)",
         atomic_load_explicit(&g_cap_failed, memory_order_relaxed) || !ok ? "[RED] " : "",   /* r153 (03-8) */ atomic_load(&g_cap_frame), g_cap_submit, (unsigned long long)g_cap_segs, g_cap_nreg, g_cap_ntex, (unsigned long long)g_cap_tex_n, g_cap_tex_bytes / 1048576.0,
         (unsigned long long)g_cap_tex_skip, (unsigned long long)g_cap_unmapped, stored / 1048576.0, raw / 1048576.0, p.capture_ms, ok ? "" : " (write failed)", hex, p.width, p.height, p.pixfmt);
    cap_free_all();   /* r220 (02-1) */
    atomic_store_explicit(&g_cap_active, 0, memory_order_release); atomic_store_explicit(&g_cap_done, 1, memory_order_release);   /* r153 (03-8) */
}
