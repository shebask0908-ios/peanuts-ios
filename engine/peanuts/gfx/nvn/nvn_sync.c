// NVN syncs, events and queue objects (submit is in nvn_present.c)
#include "nvn_internal.h"

// ---------- Sync / events ----------
// a sync pointer below 0x10000 (a NULL NVNsync the game passes to SyncWait, QueueWaitSync or QueueFenceSync) is no sync object: the host
// would read or write through it and fault. An earlier port of Mario + Rabbids Sparks of Hope crashed this way after a battle; the
// guest cause is not known. The call passes as a sync that has nothing to wait for (below), is logged once per function with its guest caller, and is counted
_Atomic uint64_t nvn_sync_low_n;   // calls with a sync pointer below 0x10000, all three functions together (diagnostics)
static int sync_low(const char *fn, const void *s, int which, uint64_t ra) {
    static _Atomic int seen[3];
    if ((uintptr_t)s >= 0x10000) return 0;
    atomic_fetch_add_explicit(&nvn_sync_low_n, 1, memory_order_relaxed);
    if (!atomic_exchange_explicit(&seen[which], 1, memory_order_relaxed)) {
        module_t *m = module_of((void *)ra);
        LOG("[RED] [nvn] %s: the sync pointer is %p, not a sync object: the call passes (guest caller %s+%#llx)", fn, s, m ? m->name : "?",
            m ? (unsigned long long)(ra - (uint64_t)m->base) : (unsigned long long)ra);
    }
    return 1;
}

/* r127 (03-1): un handle GL (kind 3) se liberaba en Finalize/re-Initialize
 * mientras otro hilo esperaba sobre el snapshot que acababa de tomar:
 * espera sobre un GLsync liberado (y reutilizable por otro sync). El
 * snapshot y la reclamacion del handle ocurren ahora bajo g_sync_mu y
 * cada espera registra una referencia: quien reclama marca la entrada
 * muerta y el ultimo esperante libera el handle. */
static pthread_mutex_t g_sync_mu = PTHREAD_MUTEX_INITIALIZER;
typedef struct glref { uint64_t fence; int refs, dead; struct glref *next; } glref;
/* r149 (03-7): lista unica escaneada en find/claim/salida bajo
 * g_sync_mu: esperas concurrentes sobre k fences GL distintos era
 * O(k^2). Cubetas por fence mezclado con semilla por proceso; las
 * entradas se siguen retirando al ultimo esperante/claim. */
enum { GLREF_BUCKETS = 256 };
static glref *g_glrefs[GLREF_BUCKETS];   // g_sync_mu
static uint64_t g_glref_seed;
static glref **glref_bucket(uint64_t fence) {   // g_sync_mu held
    if (!g_glref_seed) arc4random_buf(&g_glref_seed, sizeof g_glref_seed);
    uint64_t x = fence ^ g_glref_seed; x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; x ^= x >> 31;
    return &g_glrefs[x & (GLREF_BUCKETS - 1)];
}
static glref *glref_find(uint64_t fence) {   // g_sync_mu held
    for (glref *r = *glref_bucket(fence); r; r = r->next) if (r->fence == fence && !r->dead) return r;
    return NULL;
}
static void glref_unlink(glref *r) {   // g_sync_mu held
    glref **pp = glref_bucket(r->fence); while (*pp && *pp != r) pp = &(*pp)->next; if (*pp) *pp = r->next;
}
/* Reclama el handle GL de o si lo hay (g_sync_mu held): el objeto deja de
 * nombrarlo antes de soltar el lock, asi ningun esperante nuevo lo toma.
 * Devuelve el handle a liberar fuera del lock, o 0 si un esperante lo
 * tiene registrado (lo liberara el ultimo al salir). */
/* r130 (03-6/03-7): builders event/queue y objetos sync/event/queue
 * guest en sitio (residual r129). Snapshot/entrega acotados con
 * plat_mem_*; Initialize solo devuelve 1 si el objeto aterriza. */
static int sync_load(const sync_t *o, sync_t *h) { return o && !plat_mem_read((uint64_t)(uintptr_t)o, h, sizeof *h) && h->magic == MAGIC('S', 'Y', 'N', 'C'); }
/* r132 (03-1): la publicacion eran dos plat_mem_write (fence y
 * luego kind): si el segundo fallaba quedaba fence nuevo con kind
 * viejo, y sin orden release frente a lectores atomicos directos.
 * Una sola escritura entera compuesta en host; no garantiza
 * atomicidad formal frente al backend que dereferencia el objeto
 * (frente 02), pero no deja estado intermedio por fallo parcial. */
void nvn_sync_publish_guest(const sync_t *o, uint32_t kind, uint64_t fence) {
    sync_t h = {MAGIC('S', 'Y', 'N', 'C'), kind, fence};
    if (o && plat_mem_write((uint64_t)(uintptr_t)o, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sync publish: the sync object is not writable"); }   /* r160 (03-5): publicacion muda, kind/fence rancios */
}
static void sync_publish_guest(const sync_t *o, uint32_t kind, uint64_t fence) { nvn_sync_publish_guest(o, kind, fence); }
static uint64_t sync_claim_fence(uint64_t fence) {   /* r218 (03-5): reclamo por fence, sin releer el objeto guest */
    glref *r = glref_find(fence);
    if (!r) return fence;
    /* r128 (03-3): una espera que termino antes del claim dejaba la
     * entrada con refs=0 y no muerta; el claim la marcaba dead y
     * devolvia 0 («lo liberara el ultimo esperante») sin esperante
     * ya: handle y entrada fugados por frame (el juego reinicializa
     * sus dos syncs cada frame). Sin esperantes, se retira aqui y
     * el handle se libera fuera del lock; solo se difiere si refs>0. */
    if (!r->refs) {
        glref_unlink(r);
        free(r);
        return fence;
    }
    r->dead = 1;
    return 0;
}
static uint64_t sync_claim_gl(sync_t *o) {
    sync_t h; uint64_t fence;
    if (!sync_load(o, &h) || sync_snapshot(&h, &fence) != 3 || !fence) return 0;
    sync_publish_guest(o, 0, 0);
    return sync_claim_fence(fence);
}
/* Espera GL si o es un sync vivo kind 3 en este instante: *is_gl dice si
 * lo era (si no, el llamante sigue con los kinds 1/2). La referencia se
 * registra bajo el mismo lock que reclama, sin ventana entre snapshot y
 * registro. */
static int sync_wait_gl(const sync_t *o, uint64_t timeout, int *is_gl) {
    *is_gl = 0;
    pthread_mutex_lock(&g_sync_mu);
    sync_t h; uint64_t fence;
    if (!sync_load(o, &h) || sync_snapshot(&h, &fence) != 3 || !fence) { pthread_mutex_unlock(&g_sync_mu); return 0; }
    glref *r = glref_find(fence);
    /* r145 (03-7): sin memoria para la referencia era die() en una
     * espera guest; se responde como espera fallida (timeout / la
     * cola sigue, segun el llamante) sin esperar sobre un handle que
     * nadie protege de su liberacion. */
    if (!r) { r = calloc(1, sizeof *r); if (!r) { *is_gl = 1; pthread_mutex_unlock(&g_sync_mu); return 0; } r->fence = fence; glref **b = glref_bucket(fence); r->next = *b; *b = r; }
    r->refs++; *is_gl = 1;
    pthread_mutex_unlock(&g_sync_mu);
    int ok = nvn_gl_sync_wait(fence, timeout);
    uint64_t free_now = 0;
    pthread_mutex_lock(&g_sync_mu);
    /* r128 (03-3): la entrada se retira al salir el ultimo esperante
     * haya claim o no (un claim posterior ya no la encuentra y libera
     * el handle el mismo); antes quedaba viva con refs=0 hasta un
     * claim que la daba por diferida y la fugaba. */
    if (--r->refs == 0) {
        glref_unlink(r);
        if (r->dead) free_now = fence;
        free(r);
    }
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);
    return ok;
}
static uint32_t sync_snapshot_locked(const sync_t *o, uint64_t *fence) {
    pthread_mutex_lock(&g_sync_mu);
    sync_t h; uint32_t kind = sync_load(o, &h) ? sync_snapshot(&h, fence) : 0;
    if (!kind) *fence = 0;
    pthread_mutex_unlock(&g_sync_mu);
    return kind;
}
static int dev_ok_snap(const NVNdevice *d) { dev_t_ h; return d && !plat_mem_read((uint64_t)(uintptr_t)d, &h, sizeof h) && h.magic == MAGIC('D', 'E', 'V', 0); }
/* r128 (03-4): InitializeFromFencedGLSync creaba el handle fuera del
 * lock y al volver solo exigia magic == SYNC: finalizado y
 * reinicializado en la ventana (como sync normal o como otro fenced),
 * el magic volvia a ser SYNC y el GLsync se publicaba sobre la
 * encarnacion nueva, reclamando de paso el suyo. Generacion host por
 * objeto (g_sync_mu): Initialize/Finalize/QueueFenceSync/host-signal
 * y la primera fase del fenced-init la suben; la publicacion exige
 * la misma generacion que se capturo antes de crear el handle. Las
 * entradas no se liberan (acotadas por direcciones de sync vistas,
 * como las de glref). */
/* r147 (03-5): la lista enlazada de generaciones se escaneaba
 * entera en cada bump/consulta y las entradas nunca se liberan:
 * syncs en k direcciones distintas era O(k^2) bajo g_sync_mu.
 * Hash abierto por direccion, crecimiento geometrico; sin memoria
 * para crecer se conserva la degradacion r145 (generacion que
 * sync_gen_of no encontrara). */
typedef struct { const sync_t *o; uint64_t gen; } syncgen;
static syncgen *g_syncgens; static size_t g_syncgen_cap, g_syncgen_n; static uint64_t g_syncgen_seq, g_syncgen_seed;   // g_sync_mu
static size_t syncgen_slot(const sync_t *o) {   // g_sync_mu held, cap > 0: hueco de o o el libre donde iria
    size_t mask = g_syncgen_cap - 1;
    /* r149 (03-7): direcciones guest precalculables con la mezcla
     * fija formaban un cluster; semilla por proceso. Las entradas
     * siguen sin liberarse por direccion distinta (declarado). */
    if (!g_syncgen_seed) arc4random_buf(&g_syncgen_seed, sizeof g_syncgen_seed);
    uint64_t x = (uint64_t)(uintptr_t)o ^ g_syncgen_seed; x ^= x >> 30; x *= 0xbf58476d1ce4e5b9ull; x ^= x >> 27; x *= 0x94d049bb133111ebull; x ^= x >> 31;
    size_t i = (size_t)x & mask;
    while (g_syncgens[i].o && g_syncgens[i].o != o) i = (i + 1) & mask;
    return i;
}
static int syncgen_grow(void) {   // g_sync_mu held
    size_t cap = g_syncgen_cap ? g_syncgen_cap * 2 : 256;
    syncgen *nt = calloc(cap, sizeof *nt);
    if (!nt) return 0;
    syncgen *old = g_syncgens; size_t ocap = g_syncgen_cap;
    g_syncgens = nt; g_syncgen_cap = cap;
    for (size_t i = 0; i < ocap; i++) if (old[i].o) g_syncgens[syncgen_slot(old[i].o)] = old[i];
    free(old);
    return 1;
}
static uint64_t sync_gen_bump(const sync_t *o) {   // g_sync_mu held
    if (!g_syncgen_cap || (g_syncgen_n + 1) * 10 >= g_syncgen_cap * 7) {
        if (!syncgen_grow() && (!g_syncgen_cap || g_syncgen_n >= g_syncgen_cap))
            return ++g_syncgen_seq;   /* r145 (03-7): sin entrada, generacion no encontrable */
    }
    size_t i = syncgen_slot(o);
    if (!g_syncgens[i].o) { g_syncgens[i].o = o; g_syncgen_n++; }
    return g_syncgens[i].gen = ++g_syncgen_seq;
}
static uint64_t sync_gen_of(const sync_t *o) {   // g_sync_mu held; 0 = nunca registrado
    if (!g_syncgen_cap) return 0;
    size_t i = syncgen_slot(o);
    return g_syncgens[i].o == o ? g_syncgens[i].gen : 0;
}
void nvn_pool_use(int on);   // nvn_pool.c: read lock contra el unmap del Finalize del pool (03-2)
uint64_t nvn_pool_live(const void *pool, unsigned *flags, int *sparse);   // nvn_pool.c: serial del pool vivo, 0 si no lo esta

NVN(nvnSyncInitialize, NVNboolean, NVNsync *s, NVNdevice *d) {
    /* r182 (03-1): device nulo publicaba un sync vivo con exito (solo
     * se rechazaba presente-pero-muerto), como QueueInitialize antes
     * de r181 03-8. Device vivo exigido antes de reclamar/publicar. */
    if (!s || !dev_ok_snap(d)) { LOG8("[RED] nvnSyncInitialize without a live device: no sync"); return 0; }   /* r130 (03-7) */
    /* r106: re-Initialize sobre un sync GL (kind 3) perdia el handle sin
     * liberarlo, como ya evitaba InitializeFromFencedGLSync.
     * r127 (03-1): reclamarlo bajo lock, liberarlo diferido si se espera. */
    pthread_mutex_lock(&g_sync_mu);
    uint64_t free_now = sync_claim_gl((sync_t *)s);
    sync_t nh = {MAGIC('S', 'Y', 'N', 'C'), 0, 0};
    int landed = !plat_mem_write((uint64_t)(uintptr_t)s, &nh, sizeof nh);
    if (!landed) LOG8("[RED] nvnSyncInitialize: the sync object is not writable: no sync");   /* r190 (03-9): rechazo mudo */
    if (landed) sync_gen_bump((const sync_t *)s);
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);
    return landed; }
/* r122 (03-3): Finalize escribia magic=0 sobre memoria ajena si el
 * objeto no era un sync vivo. Solo un sync vivo se finaliza. */
NVN(nvnSyncFinalize, void, NVNsync *s) { sync_t *o = (sync_t *)s; if (!o) { LOG8("[RED] SyncFinalize with no sync: nothing finalized"); return; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r92 */
    /* r127 (03-1): magic/kind se reclaman bajo lock antes de liberar; una
     * espera en curso conserva el handle por su referencia. */
    pthread_mutex_lock(&g_sync_mu);
    sync_t h; if (!sync_load(o, &h)) { pthread_mutex_unlock(&g_sync_mu); LOG8("[RED] SyncFinalize on a sync that is not live: nothing finalized"); return; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
    /* r168 (03-2): tras limpiar el magic se publicaba (0,0) con
     * sync_publish_guest, que compone siempre {SYNC,kind,fence}:
     * el sync finalizado resucitaba vivo con kind 0 y un
     * QueueFenceSync posterior lo fenceaba. Una sola escritura
     * acotada a cero, como EventFinalize.
     * r218 (03-5): el claim GL y el bump de generacion corrian
     * antes de esa escritura: si fallaba, el objeto seguia vivo
     * {SYNC,3,fence} con el handle ya liberado, y un segundo
     * Finalize lo reclamaba otra vez (glref ya retirado: el fence
     * se devolvia y liberaba dos veces). Reclamar el objeto
     * primero; si no aterriza, nada se suelta y puede reintentarse. */
    { sync_t z = {0}; if (plat_mem_write((uint64_t)(uintptr_t)o, &z, sizeof z)) { pthread_mutex_unlock(&g_sync_mu); LOG8("[RED] nvnSyncFinalize: the clear is not writable: the sync stays live"); return; } }   /* r161 (03-9) */
    uint64_t fence; uint64_t free_now = sync_snapshot(&h, &fence) == 3 && fence ? sync_claim_fence(fence) : 0;
    sync_gen_bump(o);   /* r128 (03-4) */
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now); }   // a GL fence's handle
// GL interop (see TextureBuilderSetGLTextureName). main+0x972d40 (NARUTO X BORUTO Ultimate Ninja STORM CONNECTIONS 1.70) calls it on the GL thread right after its
// glFenceSync and glFlush, with a pointer to a 32-bit status it does not read, then waits on the sync with QueueWaitSync before the NVN pass that draws the GL texture
NVN_NOPROTO(nvnSyncInitializeFromFencedGLSync, NVNboolean, NVNsync *s, NVNdevice *d, const void *glsync, int32_t *status) {
    sync_t *o = (sync_t *)s;
    /* r181 (03-1): esta salida y la de escritura fallida devolvian 0
     * sin escribir *status (r180 solo cerro la de generacion): el
     * guest leia su status rancio solo en estas vias. */
    if (!o || !dev_ok_snap(d)) { LOG8("[RED] nvnSyncInitializeFromFencedGLSync without a live device: no sync"); if (status)   /* r182 (03-1): idem SyncInitialize */ { int32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)status, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sync initialize: the status out is not writable"); } } return 0; }   /* r130 (03-7) */
    pthread_mutex_lock(&g_sync_mu);   /* r127 (03-1): idem SyncInitialize */
    uint64_t free_now = sync_claim_gl(o);
    sync_t nh = {MAGIC('S', 'Y', 'N', 'C'), 0, 0};
    if (plat_mem_write((uint64_t)(uintptr_t)o, &nh, sizeof nh)) { pthread_mutex_unlock(&g_sync_mu); if (free_now) nvn_gl_sync_free(free_now); if (status) { int32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)status, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sync initialize: the status out is not writable"); } } return 0; }   /* r130 (03-7); r181 (03-1) */
    uint64_t gen = sync_gen_bump(o);   /* r128 (03-4): la encarnacion que va a recibir el handle */
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);   // (the game initializes its two syncs again every frame)
    uint64_t h = glsync ? nvn_gl_sync_from_gl(glsync) : 0;
    pthread_mutex_lock(&g_sync_mu);
    sync_t h2; if (!sync_load(o, &h2) || sync_gen_of(o) != gen) {   /* r128 (03-4); r130 (03-7) */
        pthread_mutex_unlock(&g_sync_mu);
        if (h) nvn_gl_sync_free(h);
        /* r180 (03-10): este fallo no escribia *status y el de
         * glsync nulo si (0): el guest leia su status rancio solo
         * en esta via. El mismo cero acotado en todo fallo. */
        if (status) { int32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)status, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sync initialize: the status out is not writable"); } }
        return 0;
    }
    free_now = sync_claim_gl(o);   // otro re-Initialize pudo publicar el suyo entretanto
    sync_publish_guest(o, h ? 3u : 0u, h);
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);
    /* r118 (03-6): *status guest en sitio; copia acotada */
    if (status) { int32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)status, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn sync initialize: the status out is not writable"); } }   /* r160 (03-5) */
    return h != 0;
}
// A GLsync handle for the GL layer (glWaitSync / glClientWaitSync / glDeleteSync take it) that is signalled when the sync's NVN fence has completed. main+0x973984 calls it
// after QueueFenceSync on the pass that read the GL texture, then glWaitSync on the result: the next GL frame does not draw into the texture before NVN has read it
NVN_NOPROTO(nvnSyncCreateGLSync, int32_t, const NVNsync *s, uint64_t *glsync) {
    const sync_t *o = (const sync_t *)s;
    if (!glsync || !o) { LOG8("[RED] SyncCreateGLSync refused (%s): no GL sync", glsync ? "no sync" : "no out"); return 1; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r92 */
    /* r118 (03-6): *glsync guest en sitio; primero un cero acotado
     * (si no cabe, no se crea un GLsync que nadie recibe) y luego
     * el valor, tambien acotado. */
    uint64_t z = 0;
    if (plat_mem_write((uint64_t)(uintptr_t)glsync, &z, sizeof z)) { LOG8("[RED] SyncCreateGLSync: the out is not writable: no GL sync created"); return 1; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
    uint64_t fence; uint32_t kind = sync_snapshot_locked(o, &fence);   /* r127 (03-1) */
    uint64_t made = (kind == 1 || kind == 2) ? nvn_gl_sync_to_gl(fence, kind) : 0;
    if (!made) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] SyncCreateGLSync on a sync with no NVN fence (fenced %u): no GL sync", kind); }
    /* r125 (03-8): si el handle no aterriza (desmapeo en carrera tras
     * el cero), el GLsync creado quedaba fugado: nadie lo recibe. */
    if (made && plat_mem_write((uint64_t)(uintptr_t)glsync, &made, sizeof made)) { nvn_gl_sync_free(made); LOG8("[RED] SyncCreateGLSync: the handle out is not writable: the GL sync was freed"); return 1; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
    return made ? 0 : 1;
}

NVN(nvnSyncSetDebugLabel, void, NVNsync *s, const char *l) { (void)s; (void)l; ONCE_LOG("[RED] SyncSetDebugLabel: labels are not kept on the host; later calls not logged"); }   /* r183 (03-1) */
// Fence = "all commands previously submitted to the queue have completed": record the fence value of the most recent submit
NVN(nvnQueueFenceSync, void, NVNqueue *q, NVNsync *s, NVNsyncCondition c, int f) {
    if (sync_low("nvnQueueFenceSync", s, 0, (uint64_t)__builtin_return_address(0))) return;   // a NULL sync is not written
    { sync_t h; if (!sync_load((const sync_t *)s, &h)) { LOG8("[RED] QueueFenceSync on a sync that is not live: no fence"); return; } } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-7) */
    /* r122 (03-2): la queue se ignoraba: una nula/finalizada/ajena
     * fenceaba el sync como si hubiera habido submit en ella. */
    /* r259 (02-5): validar la queue y leer el ultimo fence
     * iba sin g_sub_mu, el cerrojo que QueueFinalize toma
     * para limpiar magic/registro y olvidar el serial: un
     * finalize intercalado dejaba fencear una queue muerta
     * con el fence de una sumision posterior ajena. Validar
     * y capturar el fence bajo g_sub_mu (se suelta antes de
     * g_sync_mu: sin anidar); la publicacion se linealiza
     * en la captura. */
    pthread_mutex_lock(&g_sub_mu);
    queue_t qh; int queue_live = q && !plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) && qh.magic == MAGIC('Q', 'U', 'E', 'U') && nvn_queue_serial_ok(q, qh.serial);
    uint64_t fence = queue_live ? gpb_last_fence() : 0;
    pthread_mutex_unlock(&g_sub_mu);
    if (!queue_live) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueueFenceSync on a queue that is not live: no fence"); return; }   /* r130 (03-7); r224 (03-1): registro de r221, una copia/forjada no fencea ni reclama el GL del sync */
    (void)c; (void)f;
    pthread_mutex_lock(&g_sync_mu);   /* r127 (03-1): fencear sobre un kind 3 fugaba su handle y dejaba esperantes sobre el */
    sync_t h; int live = sync_load((const sync_t *)s, &h);
    uint64_t free_now = live ? sync_claim_gl((sync_t *)s) : 0;
    if (live) { sync_publish_guest((sync_t *)s, 1, fence); sync_gen_bump((const sync_t *)s); }   /* r259 (02-5): fence capturado bajo g_sub_mu */
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);
}
// A sync object that was never fenced waits until timeout, as on a real device; a fenced one is released only after the GPU has actually completed up to that fence value
// A GPU-side wait on a sync. A sync not fenced yet (fenced later by another thread) is not waited for here; logged once
// The Android replay (vka_worker.c) orders the queue's later work after the fence's submission; a sync not fenced yet passes at once, as a snapshot of nothing to wait for (the
// SDK's semantics: DRAGON BALL Sparking! ZERO waits on its own queue before that queue's first fence of the sync, upstream 9b69d27d)
/* r182 (03-2): la via GL esperaba y devolvia 1 con queue
 * nula/finalizada/ajena sin la linea roja que la via fence da desde
 * r172. Misma comprobacion antes de la espera GL; la espera se
 * conserva (ordenacion pedida), solo deja de ser muda. */
static void queue_wait_gl_check(NVNqueue *q) {
    queue_t qh; if (!q || plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) || qh.magic != MAGIC('Q', 'U', 'E', 'U')) { static _Atomic int qonce; if (!atomic_exchange(&qonce, 1)) LOG("[RED] [nvn] QueueWaitSync on a queue that is not live: the GL wait still runs"); }
}
NVN(nvnQueueWaitSync, NVNboolean, NVNqueue *q, const NVNsync *s) {
    if (sync_low("nvnQueueWaitSync", s, 1, (uint64_t)__builtin_return_address(0))) return 1;   // a NULL sync has nothing to wait for
    const sync_t *o = (const sync_t *)s; static _Atomic int once;
    { uint64_t pf; if (sync_snapshot_locked(o, &pf) == 3) queue_wait_gl_check(q); }   /* r182 (03-2) */
    /* r127 (03-1): la espera GL registra referencia antes de soltar el lock */
    int is_gl; int gl_ok = sync_wait_gl(o, UINT64_MAX, &is_gl);
    if (is_gl) { if (!gl_ok) { static _Atomic int r; if (!atomic_exchange(&r, 1)) LOG("[RED] [nvn] QueueWaitSync: waiting for a GL fence failed: the queue goes on"); } return 1; }
    uint64_t fence; uint32_t kind = sync_snapshot_locked(o, &fence);   /* r114: tras Finalize kind=3 esperaba un handle GL ya liberado */
    if (kind > 3) { LOG8("[RED] [nvn] QueueWaitSync: sync kind %u is not one the host publishes: no wait", kind); return 1; }   /* r191 (03-1): kind forjado esperaba un fence arbitrario */
    if (kind == 3) {   // publicado entre la comprobacion GL y el snapshot: esperar ese, no pasarlo
        queue_wait_gl_check(q);   /* r182 (03-2) */
        gl_ok = sync_wait_gl(o, UINT64_MAX, &is_gl);
        if (is_gl && !gl_ok) { static _Atomic int r; if (!atomic_exchange(&r, 1)) LOG("[RED] [nvn] QueueWaitSync: waiting for a GL fence failed: the queue goes on"); }
        return 1;
    }
    if (!kind) { if (!atomic_exchange(&once, 1)) LOG("[nvn] QueueWaitSync: the sync object has no fence yet: the wait passes"); return 1; }
    /* r172 (03-10): con un fence real y una queue nula/finalizada
     * la espera se saltaba en silencio (QueueFenceSync ya lo dice
     * en rojo desde r122): el trabajo posterior corria sin la
     * ordenacion pedida y nada lo anunciaba. */
    /* r260 (02-1): gemelo de r259 (02-5): validar la queue
     * fuera de g_sub_mu y encolar la espera dentro con el
     * serial capturado dejaba que un finalize intercalado
     * olvidara el serial y la barrera cayera sobre una cola
     * muerta (o resucitada por cola_de con ese serial).
     * Validar y encolar bajo el mismo cerrojo. */
    pthread_mutex_lock(&g_sub_mu);
    queue_t qh; int queue_live = q && !plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) && qh.magic == MAGIC('Q', 'U', 'E', 'U') && nvn_queue_serial_ok(q, qh.serial);
    if (queue_live) gpb_queue_wait_fence(qh.serial, fence);
    pthread_mutex_unlock(&g_sub_mu);
    if (!queue_live) { static _Atomic int qonce; if (!atomic_exchange(&qonce, 1)) LOG("[RED] [nvn] QueueWaitSync on a queue that is not live: no wait"); return 1; }   /* r130 (03-7); r221 (03-3); r260 (02-1) */
    return 1;
}
_Atomic uint64_t g_sync_ns;
// SyncWait's answers by kind, and QueueFinish calls, for diagnostics (vka_draw.c, DM_VK_DISP_OBJ): [0] already signaled, [1] satisfied after a wait, [2] timed out on a fenced
// sync, [3] a sync never fenced (already signaled at once), [4] QueueFinish   //
_Atomic uint64_t nvn_sync_wait_n[5];
NVN(nvnSyncWait, NVNsyncWaitResult, const NVNsync *s, uint64_t timeout) {
    if (sync_low("nvnSyncWait", s, 2, (uint64_t)__builtin_return_address(0))) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED;   // a NULL sync is already signaled
    const sync_t *o = (const sync_t *)s;
    int is_gl; int gl_ok = sync_wait_gl(o, timeout, &is_gl);   /* r127 (03-1): referencia registrada */
    if (is_gl) return gl_ok ? NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED : NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED;   // a GL fence (GL interop)
    uint64_t fence; uint32_t kind = sync_snapshot_locked(o, &fence);   /* r114: idem QueueWaitSync */
    if (kind > 3) { LOG8("[RED] [nvn] SyncWait: sync kind %u is not one the host publishes: answering already signaled", kind); return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED; }   /* r191 (03-1) */
    if (kind == 3) { gl_ok = sync_wait_gl(o, timeout, &is_gl); return !is_gl || gl_ok ? NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED : NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED; }
    if (!kind) { atomic_fetch_add_explicit(&nvn_sync_wait_n[3], 1, memory_order_relaxed); return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED; }
    int (*w)(uint64_t, uint64_t) = kind == 2 ? gpb_wait_acq : gpb_wait;
    if (w(fence, 0)) { atomic_fetch_add_explicit(&nvn_sync_wait_n[0], 1, memory_order_relaxed); return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED; }
    uint64_t t0 = now_ns(); int ok = w(fence, timeout); atomic_fetch_add(&g_sync_ns, now_ns() - t0);   // the frame's blocked SyncWait time (@sync_ms)
    atomic_fetch_add_explicit(&nvn_sync_wait_n[ok ? 1 : 2], 1, memory_order_relaxed);
    return ok ? NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED : NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED;
}
/* r166 (03-10): defaults/storage escribian el builder entero y
 * EventInitialize lo leia sin lock comun: la foto podia mezclar pool
 * de un SetStorage con off de otro (o de defaults). Un mutex para
 * las tres operaciones; la mutacion directa guest sigue TOCTOU. */
static pthread_mutex_t g_evb_mu = PTHREAD_MUTEX_INITIALIZER;
NVN(nvnEventBuilderSetDefaults, void, NVNeventBuilder *b) { if (!b) LOG8("[RED] EventBuilderSetDefaults with no builder: defaults not set"); else { pthread_mutex_lock(&g_evb_mu); ev_builder_t h = {0}; if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnEventBuilderSetDefaults: the builder is not writable: defaults not set"); } pthread_mutex_unlock(&g_evb_mu); } }   /* r159 (03-5): store mudo, como device/program antes de r158 */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
NVN(nvnEventBuilderSetStorage, void, NVNeventBuilder *b, const NVNmemoryPool *p, int64_t off) {
    /* r181 (03-10): un offset negativo se guardaba crudo y el getter
     * lo devolvia, aunque EventInitialize rechaza ese storage: el
     * builder quedaba en un estado que el arbol considera invalido.
     * Rechazado sin tocar el builder anterior. */
    if (off < 0) { LOG8("[RED] nvnEventBuilderSetStorage offset %lld: dropped", (long long)off); return; }
    /* r182 (03-3): el pool se guardaba crudo (nulo/finalizado/ajeno) y
     * el getter lo devolvia, aunque EventInitialize rechaza ese
     * storage. Misma foto de pool vivo que EventInitialize (magic +
     * registro + mem, bajo el read lock de pools); sin pool vivo el
     * builder anterior queda intacto. El rango/alineacion del offset
     * sigue siendo de EventInitialize, no se inventa aqui. */
    nvn_pool_use(1);
    pool_t ph; int pool_ok = p && !plat_mem_read((uint64_t)(uintptr_t)p, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L') &&
                             nvn_pool_registered(p, &ph.mem, &ph.size, &ph.flags) && ph.mem;
    nvn_pool_use(0);
    if (!pool_ok) { LOG8("[RED] nvnEventBuilderSetStorage: the pool is not live: storage not set"); return; }
    pthread_mutex_lock(&g_evb_mu); ev_builder_t h = {(const pool_t *)p, off}; if (!b) LOG8("[RED] EventBuilderSetStorage with no builder: storage not set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnEventBuilderSetStorage: the builder is not writable: storage not set"); } pthread_mutex_unlock(&g_evb_mu); }   /* r159 (03-5) */   /* r130 (03-6) */
/* r128 (03-5): ev_t se escribia entero en Initialize/Finalize y
 * Signal/GetValue lo leian campo a campo sin lock del evento: un
 * Finalize/re-Initialize intercalado daba pool/off de una encarnacion
 * y val de otra, y si el pool nuevo tenia el mismo mem+off la
 * comprobacion de r127 pasaba y la escritura caia en el evento
 * equivocado (carrera de datos sobre memoria guest). Lock del evento:
 * Initialize/Finalize escriben bajo el y cada uso toma una foto
 * coherente de ev_t bajo el; la validacion del pool sigue bajo el
 * read lock de pools, con la foto ya tomada (orden: nunca g_ev_mu
 * dentro de nvn_pool_use salvo al publicar en Initialize). */
static pthread_mutex_t g_ev_mu = PTHREAD_MUTEX_INITIALIZER;
static ev_t ev_snapshot(const ev_t *o) {
    ev_t snap = {0};
    if (!o) return snap;
    pthread_mutex_lock(&g_ev_mu); if (plat_mem_read((uint64_t)(uintptr_t)o, &snap, sizeof snap)) snap = (ev_t){0}; pthread_mutex_unlock(&g_ev_mu);   /* r130 (03-7) */
    return snap;
}
NVN(nvnEventInitialize, NVNboolean, NVNevent *e, const NVNeventBuilder *b) {
    /* r128 (03-5): el builder guest se copia acotado y el pool se
     * valida bajo el read lock de pools (su Finalize desmapea bajo el
     * write lock): mem/size leidos sin el podian ser de un pool ya
     * finalizado o a medio publicar. */
    ev_builder_t sb;
    pthread_mutex_lock(&g_evb_mu); int sb_ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, &sb, sizeof sb); pthread_mutex_unlock(&g_evb_mu);   /* r166 (03-10) */
    if (!e || !sb_ok) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-9): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] EventInitialize has no storage in its pool"); return 0; }   /* r156 (03-5): log por llamada */
    const ev_builder_t *s = &sb;
    /* r92: off negativo/pasado el pool hacía de Signal una escritura
     * atómica arbitraria fuera del pool (val = mem + off sin mirar) */
    /* r117 (03-4): el pool no se comprobaba: uno finalizado (mem/size
     * rancios) o ajeno daba un evento cuyo Signal escribe en ese rango. */
    nvn_pool_use(1);
    pool_t ph; int pool_ok = s->pool && !plat_mem_read((uint64_t)(uintptr_t)s->pool, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L');
    /* r151 (03-3): mem/size de la foto guest: Signal escribia en un
     * rango forjado de un pool vivo mutado. Campos registrados. */
    int ok = pool_ok && nvn_pool_registered(s->pool, &ph.mem, &ph.size, &ph.flags) &&
             ph.mem && s->off >= 0 && (uint64_t)s->off <= ph.size && ph.size - (uint64_t)s->off >= 4 && !(s->off & 3);
    if (!ok) { nvn_pool_use(0); static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-9): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] EventInitialize has no storage in its pool"); return 0; }   /* r156 (03-5) */
    ev_t ne = {MAGIC('E', 'V', 'N', 'T'), (volatile uint32_t *)(ph.mem + s->off), s->pool, s->off};
    pthread_mutex_lock(&g_ev_mu); int landed = !plat_mem_write((uint64_t)(uintptr_t)e, &ne, sizeof ne); pthread_mutex_unlock(&g_ev_mu);   /* r130 (03-7) */
    /* r168 (03-3): vpool_taken antes de aterrizar: si la escritura
     * del evento fallaba, Initialize devolvia 0 pero el pool ya
     * quedaba marcado taken sin via de desmarcarlo. Solo si aterriza
     * (aun bajo el read lock de pools). */
    if (!landed) LOG8("[RED] nvnEventInitialize: the event object is not writable: no event");   /* r191 (03-6): rechazo mudo */
    if (landed) vpool_taken(s->pool);
    nvn_pool_use(0);
    return landed;
}
NVN(nvnEventFinalize, void, NVNevent *e) {   /* r92; r114; r122 (03-3) */
    if (!e) { LOG8("[RED] EventFinalize with no event: nothing finalized"); return; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
    pthread_mutex_lock(&g_ev_mu);
    ev_t h; if (plat_mem_read((uint64_t)(uintptr_t)e, &h, sizeof h) || h.magic != MAGIC('E', 'V', 'N', 'T')) LOG8("[RED] EventFinalize on an event that is not live: nothing finalized"); else { ev_t z = {0}; if (plat_mem_write((uint64_t)(uintptr_t)e, &z, sizeof z)) LOG8("[RED] nvnEventFinalize: the clear is not writable: the event stays live"); } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r161 (03-9) */   /* r130 (03-7) */
    pthread_mutex_unlock(&g_ev_mu);
}
/* r127 (03-2): el evento guardaba val=pool->mem+off y Signal/GetValue lo
 * desreferenciaban con solo el magic EVNT: tras MemoryPoolFinalize ese
 * rango puede estar desmapeado (reback/vpool) o reutilizado. Cada uso
 * revalida pool vivo y val==mem+off bajo el read lock de pools, cuyo
 * write lock toma el Finalize alrededor del unmap (nvn_pool.c): sin pool
 * vivo no se toca la memoria. */
static int ev_live(const ev_t *o) {   // nvn_pool_use(1) held; o es la foto coherente de ev_snapshot (r128 03-5)
    /* r128 (03-5): ademas del magic, el pool tiene que estar en la
     * tabla de vivos (un pool a medio publicar o ya retirado no vale
     * aunque su magic aun se lea). */
    pool_t ph;
    return o->magic == MAGIC('E', 'V', 'N', 'T') && o->pool && !plat_mem_read((uint64_t)(uintptr_t)o->pool, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L') &&
           nvn_pool_registered(o->pool, &ph.mem, &ph.size, &ph.flags) &&   /* r151 (03-3) */
           ph.mem && o->off >= 0 && (uint64_t)o->off <= ph.size && ph.size - (uint64_t)o->off >= 4 &&
           !(o->off & 3) && o->val == (const volatile uint32_t *)(ph.mem + o->off);   /* r130 (03-7) */
}
/* r132 (03-10): SignalEvent/WaitEvent grababan val con solo magic
 * EVNT y val no nulo, sin la revalidacion de pool vivo de la via CPU
 * (ev_live): un evento forjado o de pool finalizado grababa un
 * puntero arbitrario para que el replay lo leyera/escribiera. */
int nvn_ev_live_guest(const ev_t *snap) {
    nvn_pool_use(1); int ok = ev_live(snap); nvn_pool_use(0); return ok;
}
NVN(nvnEventGetValue, uint32_t, const NVNevent *e) { if (!e) { LOG8("[RED] EventGetValue with no event: answering 0 anyway"); return 0; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r92; r114: magic */
    ev_t snap = ev_snapshot((const ev_t *)e);   /* r128 (03-5) */
    nvn_pool_use(1); int live = ev_live(&snap); uint32_t v = live ? __atomic_load_n((const uint32_t *)snap.val, __ATOMIC_ACQUIRE) : 0; nvn_pool_use(0); if (!live) LOG8("[RED] EventGetValue on an event that is not live: answering 0 anyway"); return v; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
/* r156 (03-6): los getters solo exigian magic EVNT: un evento
 * forjado o de pool finalizado devolvia pool/off arbitrarios como
 * reales (GetValue/Signal ya revalidan con ev_live). */
NVN_NOPROTO(nvnEventGetMemoryPool, const NVNmemoryPool *, const NVNevent *e) { ev_t snap = ev_snapshot((const ev_t *)e); nvn_pool_use(1); int live = ev_live(&snap); const NVNmemoryPool *r = live ? (const NVNmemoryPool *)snap.pool : NULL; nvn_pool_use(0); if (!live) LOG8("[RED] EventGetMemoryPool on an event that is not live: answering NULL anyway"); return r; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
NVN_NOPROTO(nvnEventGetMemoryOffset, int64_t, const NVNevent *e) { ev_t snap = ev_snapshot((const ev_t *)e); nvn_pool_use(1); int live = ev_live(&snap); int64_t r = live ? snap.off : 0; nvn_pool_use(0); if (!live) LOG8("[RED] EventGetMemoryOffset on an event that is not live: answering 0 anyway"); return r; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
/* Atomic, as the GPU completion publish is (nvn_event_publish_gpu): a plain
 * read-modify-write ADD lost increments against a concurrent GPU publish or
 * another CPU signal, and a plain store could land before the writes it
 * releases. */
static int ev_signal(const ev_t *e, int mode, uint32_t v) { if (!e) return 0;   /* r92; r114: Signal tras Finalize escribia en el pool */
    /* r120 (03-7): un mode inventado caia en el store como si fuera
     * WRITE; solo ADD y WRITE senalan. */
    if (mode != NVN_EVENT_SIGNAL_MODE_ADD && mode != NVN_EVENT_SIGNAL_MODE_WRITE) return 0;
    ev_t snap = ev_snapshot(e);   /* r128 (03-5): foto coherente antes de validar */
    nvn_pool_use(1);   /* r127 (03-2): pool vivo revalidado, unmap excluido */
    if (!ev_live(&snap)) { nvn_pool_use(0); return 0; }
    if (mode == NVN_EVENT_SIGNAL_MODE_ADD) __atomic_fetch_add((uint32_t *)snap.val, v, __ATOMIC_RELEASE);
    else __atomic_store_n((uint32_t *)snap.val, v, __ATOMIC_RELEASE);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    nvn_pool_use(0);
    return 1;
}
/* r125 (03-8): se despertaba a los esperantes aunque el evento fuera
 * invalido o el modo no senalara nada. */
NVN(nvnEventSignal, void, NVNevent *e, NVNeventSignalMode m, uint32_t v) { if (ev_signal((const ev_t *)e, m, v)) gpb_event_cpu_signal(); else LOG8("[RED] EventSignal refused (event not live or mode %d): nothing signalled", (int)m); } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */

// ---------- Queue ----------
#define QB(b) ((queue_builder_t *)(b))
static pthread_mutex_t g_qb_mu = PTHREAD_MUTEX_INITIALIZER;   /* r154 (03-4): idem window builder (nvn_present.c) */
NVN(nvnQueueBuilderSetDefaults, void, NVNqueueBuilder *b) {
    if (!b) { LOG8("[RED] QueueBuilderSetDefaults with no builder: defaults not set"); return; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */ pthread_mutex_lock(&g_qb_mu); queue_builder_t h = {0}; (void)plat_mem_read((uint64_t)(uintptr_t)b, &h, sizeof h); NVNdevice *dev = h.dev; memset(&h, 0, sizeof h); h.dev = dev;
    h.cmd_sz = 65536; h.comp_sz = 262144; h.ctl_sz = 16384; h.flush = 4096;   // Device defaults
    if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnQueueBuilderSetDefaults: the builder is not writable: defaults not set"); } pthread_mutex_unlock(&g_qb_mu);   /* r159 (03-6): store mudo */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
}
static int qb_load_ro(const NVNqueueBuilder *b, queue_builder_t *h) { pthread_mutex_lock(&g_qb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h); pthread_mutex_unlock(&g_qb_mu); if (!ok) LOG8("[RED] nvnQueueBuilder getter/Initialize: the builder is not readable: answering 0 / not initialized"); return ok; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-6); r166 (03-9): sin el mutex, getter/Initialize veian la foto a medio reescribir */
static int qb_load(const NVNqueueBuilder *b, queue_builder_t *h) { if (!b) { LOG8("[RED] nvnQueueBuilder setter with no builder: nothing set"); return 0; } pthread_mutex_lock(&g_qb_mu); if (plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h)) { pthread_mutex_unlock(&g_qb_mu); LOG8("[RED] nvnQueueBuilder setter: the builder is not readable: nothing set"); return 0; } return 1; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r154 (03-4): el lock se suelta en qb_store */
static void qb_store(NVNqueueBuilder *b, const queue_builder_t *h) { if (!b) LOG8("[RED] nvnQueueBuilder setter with no builder: nothing set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, sizeof *h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-8): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvn queue builder is not writable: the change is not set"); } pthread_mutex_unlock(&g_qb_mu); }   /* r159 (03-6) */
NVN(nvnQueueBuilderSetDevice, void, NVNqueueBuilder *b, NVNdevice *d) { queue_builder_t h; if (qb_load(b, &h)) { h.dev = d; qb_store(b, &h); } }
NVN(nvnQueueBuilderSetFlags, void, NVNqueueBuilder *b, int f) { queue_builder_t h; if (qb_load(b, &h)) { h.flags = f; qb_store(b, &h); } }
NVN(nvnQueueBuilderSetCommandMemorySize, void, NVNqueueBuilder *b, size_t n) { queue_builder_t h; if (qb_load(b, &h)) { h.cmd_sz = n; qb_store(b, &h); } }
NVN(nvnQueueBuilderSetComputeMemorySize, void, NVNqueueBuilder *b, size_t n) { queue_builder_t h; if (qb_load(b, &h)) { h.comp_sz = n; qb_store(b, &h); } }
NVN(nvnQueueBuilderSetControlMemorySize, void, NVNqueueBuilder *b, size_t n) { queue_builder_t h; if (qb_load(b, &h)) { h.ctl_sz = n; qb_store(b, &h); } }
NVN(nvnQueueBuilderSetCommandFlushThreshold, void, NVNqueueBuilder *b, size_t n) { queue_builder_t h; if (qb_load(b, &h)) { h.flush = n; qb_store(b, &h); } }
// Queue memory: the sum of the command + compute + control blocks rounded to 4 KiB (the host does not use it; the game only needs to allocate this size)
NVN(nvnQueueBuilderGetQueueMemorySize, size_t, const NVNqueueBuilder *b) {
    queue_builder_t hs; if (!qb_load_ro(b, &hs)) return 0; const queue_builder_t *o = &hs;   /* r130 (03-6) */
    size_t t = o->cmd_sz; if (o->comp_sz > SIZE_MAX - t || o->ctl_sz > SIZE_MAX - t - o->comp_sz) return SIZE_MAX & ~(size_t)4095;
    t += o->comp_sz + o->ctl_sz;
    if (t > SIZE_MAX - 4095) return SIZE_MAX & ~(size_t)4095;   /* r106: el redondeo envolvia una suma casi SIZE_MAX a un tamano diminuto */
    return (t + 4095) & ~(size_t)4095;
}
NVN(nvnQueueBuilderSetQueueMemory, void, NVNqueueBuilder *b, void *m, size_t n) { queue_builder_t h; if (qb_load(b, &h)) { h.mem = m; h.mem_sz = n; qb_store(b, &h); } }
static void queue_finalize_locked(NVNqueue *q);   /* r156 (03-7) */
/* r156 (03-7): Initialize/Finalize de la misma queue sin lock comun:
 * dos Initialize a la vez finalizaban el mismo serial y publicaban
 * dos, uno perdido; un Finalize intercalado olvidaba el serial de la
 * encarnacion nueva o dejaba viva una queue ya olvidada. Un mutex
 * para el ciclo entero (el Finalize interno no lo retoma). */
static pthread_mutex_t g_queue_mu = PTHREAD_MUTEX_INITIALIZER;
/* r221 (03-3): el serial de la queue vive en el objeto guest y los
 * seriales son secuenciales: un objeto forjado con magic QUEU y el
 * serial de otra queue la olvidaba al finalizar, la activaba al
 * enviar y esperaba fences en su nombre. Registro host direccion ->
 * serial de Initialize; mutex hoja propio (nunca se toma otro lock
 * con el tomado: submit lo consulta bajo g_sub_mu y Finalize toma
 * g_queue_mu -> g_sub_mu). */
static pthread_mutex_t g_queue_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static plat_ptrmap_t *g_queue_reg; static unsigned g_queue_reg_n;
static void queue_reg_put(const NVNqueue *q, uint64_t serial) {
    pthread_mutex_lock(&g_queue_reg_mu);
    if (!g_queue_reg) g_queue_reg = plat_ptrmap_create();
    if (g_queue_reg && serial) {
        int had = plat_ptrmap_get(g_queue_reg, q) != NULL;
        if (had || g_queue_reg_n < (1u << 18)) { plat_ptrmap_set(g_queue_reg, q, (void *)(uintptr_t)serial); if (!had && plat_ptrmap_get(g_queue_reg, q)) g_queue_reg_n++; }
        else LOG8("[RED] queue registry full: a later queue is not registered and its submits are dropped");
    }
    pthread_mutex_unlock(&g_queue_reg_mu);
}
static int queue_reg_del(const NVNqueue *q, uint64_t serial) {   // 1: era la registrada con ese serial (y ya no)
    pthread_mutex_lock(&g_queue_reg_mu);
    int ok = g_queue_reg && serial && (uint64_t)(uintptr_t)plat_ptrmap_get(g_queue_reg, q) == serial;
    if (ok) { plat_ptrmap_remove(g_queue_reg, q); if (g_queue_reg_n) g_queue_reg_n--; }
    pthread_mutex_unlock(&g_queue_reg_mu);
    return ok;
}
int nvn_queue_serial_ok(const void *q, uint64_t serial) {
    if (!q || !serial) return 0;
    pthread_mutex_lock(&g_queue_reg_mu);
    int ok = g_queue_reg && (uint64_t)(uintptr_t)plat_ptrmap_get(g_queue_reg, q) == serial;
    pthread_mutex_unlock(&g_queue_reg_mu);
    return ok;
}
static NVNboolean queue_initialize_locked(NVNqueue *q, const NVNqueueBuilder *b) {
    queue_builder_t bh; if (!q || !qb_load_ro(b, &bh)) { if (!q) LOG8("[RED] QueueInitialize with no queue: not initialized"); return 0; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-7) */
    /* r181 (03-8): con device ausente/muerto/ajeno se publicaba una
     * queue viva sin device y con origen inventado y se devolvia 1.
     * Sin device valido no inicializa (como ProgramInitialize), y se
     * comprueba antes de desmontar la queue anterior. */
    NVNdevice *d = bh.dev; dev_t_ dh; int dev_ok = d && !plat_mem_read((uint64_t)(uintptr_t)d, &dh, sizeof dh) && dh.magic == MAGIC('D', 'E', 'V', 0);
    if (!dev_ok) { LOG8("[RED] QueueInitialize: the builder's device is not live: not initialized"); return 0; }
    queue_t old; int had = !plat_mem_read((uint64_t)(uintptr_t)q, &old, sizeof old) && old.magic == MAGIC('Q', 'U', 'E', 'U');
    if (had && plat_mem_write((uint64_t)(uintptr_t)q, &old, sizeof old)) { LOG8("[RED] QueueInitialize: the queue object is not writable: not initialized"); return 0; }   /* r190 (03-9): rechazo mudo */
    if (had) queue_finalize_locked(q);
    queue_t nh = {MAGIC('Q', 'U', 'E', 'U'), d, 0, dh.origin == NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT, nvn_new_serial()};
    /* r253 (02-4): el objeto guest se publicaba antes de
     * registrar su serial: un submit/present concurrente en
     * ese hueco veia magic y serial validos pero el registro
     * aun no, y se descartaba como forjado. Registrar antes
     * de publicar y retirar si la publicacion no aterriza. */
    queue_reg_put(q, nh.serial);   /* r221 (03-3) */
    if (plat_mem_write((uint64_t)(uintptr_t)q, &nh, sizeof nh)) { queue_reg_del(q, nh.serial); LOG8("[RED] QueueInitialize: the queue object is not writable: not initialized"); return 0; }   /* r190 (03-9) */
    OLOG("QueueInitialize %p", (void *)q); return 1;
}
NVN(nvnQueueInitialize, NVNboolean, NVNqueue *q, const NVNqueueBuilder *b) {
    pthread_mutex_lock(&g_queue_mu); NVNboolean r = queue_initialize_locked(q, b); pthread_mutex_unlock(&g_queue_mu); return r;   /* r156 (03-7) */
}
static void queue_finalize_locked(NVNqueue *q) {
    if (!q) return;   /* r92 */
    /* r114: sin magic, un segundo Finalize (o uno sobre memoria ajena)
     * repetia gpb_queue_forget con un serial que podia ser de otra queue. */
    pthread_mutex_lock(&g_sub_mu);
    queue_t h; if (!plat_mem_read((uint64_t)(uintptr_t)q, &h, sizeof h) && h.magic == MAGIC('Q', 'U', 'E', 'U')) { uint32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)q, &z, sizeof z)) LOG8("[RED] nvnQueueFinalize: the magic clear is not writable: the queue stays live"); else if (queue_reg_del(q, h.serial)) gpb_queue_forget(h.serial); else LOG8("[RED] nvnQueueFinalize: the serial is not the one Initialize gave this queue: no queue forgotten"); }   /* r221 (03-3) */   /* r161 (03-9); r218 (03-4): el forget corria aunque el magic no aterrizara: queue viva en guest con su serial ya olvidado, y el reintento repetia el forget */   /* r130 (03-7) */
    pthread_mutex_unlock(&g_sub_mu);
}
NVN(nvnQueueFinalize, void, NVNqueue *q) {
    pthread_mutex_lock(&g_queue_mu); queue_finalize_locked(q); pthread_mutex_unlock(&g_queue_mu);   /* r156 (03-7) */
}
NVN(nvnQueueGetError, NVNqueueGetErrorResult, NVNqueue *q, NVNqueueErrorInfo *info) {
    /* r118 (03-6): memset guest en sitio; ceros host copiados acotados */
    if (info) { NVNqueueErrorInfo z = {0}; if (plat_mem_write((uint64_t)(uintptr_t)info, &z, sizeof z)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvnQueueGetError: the info out is not writable"); } }   /* r160 (03-5) */
    /* r120 (03-7): una queue finalizada/nula respondia NO_ERROR en
     * silencio como una viva; se dice en rojo (sin inventar un
     * resultado de error que el header no nombra aqui). */
    { queue_t h; if (!q || plat_mem_read((uint64_t)(uintptr_t)q, &h, sizeof h) || h.magic != MAGIC('Q', 'U', 'E', 'U')) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueueGetError on a queue that is not live"); } }
    return NVN_QUEUE_GET_ERROR_RESULT_GPU_NO_ERROR;
}
NVN(nvnQueueFlush, void, NVNqueue *q) { queue_t h; if (!q || plat_mem_read((uint64_t)(uintptr_t)q, &h, sizeof h) || h.magic != MAGIC('Q', 'U', 'E', 'U')) LOG8("[RED] QueueFlush on a queue that is not live: nothing flushed"); else ONCE_LOG("QueueFlush: nothing to flush on the host (submits are not batched); later calls not logged"); }   /* r183 (03-2): no-op mudo con cualquier queue, a diferencia de QueueFinish/GetError */
NVN(nvnQueueResetMemoryUsageCounts, void, NVNqueue *q) { queue_t h; if (!q || plat_mem_read((uint64_t)(uintptr_t)q, &h, sizeof h) || h.magic != MAGIC('Q', 'U', 'E', 'U')) LOG8("[RED] QueueResetMemoryUsageCounts on a queue that is not live: nothing reset"); else ONCE_LOG("QueueResetMemoryUsageCounts: the host keeps no queue memory totals; later calls not logged"); }   /* r183 (03-2) */   // the host keeps no queue memory totals (GetTotal*MemoryUsed), so there is nothing to reset; Village in the Shade calls it every frame
NVN(nvnQueueFinish, void, NVNqueue *q) { /* r260 (02-3): gemelo de r259 (02-5): validar sin g_sub_mu dejaba finalizar la queue entre la validacion y gpb_finish, que acaba el trabajo de todas; validar bajo el cerrojo y soltar antes de gpb_finish (lo toma el), la validacion linealiza como la captura de r259 (02-5) */ pthread_mutex_lock(&g_sub_mu); queue_t h; int queue_live = q && !plat_mem_read((uint64_t)(uintptr_t)q, &h, sizeof h) && h.magic == MAGIC('Q', 'U', 'E', 'U') && nvn_queue_serial_ok(q, h.serial); pthread_mutex_unlock(&g_sub_mu); if (!queue_live) { LOG8("[RED] QueueFinish on a queue that is not live: nothing finished"); return; }   /* r224 (03-1): registro de r221, una copia/forjada no acaba el trabajo de todas */ /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-7) */   /* r120 (03-7): Finish de queue finalizada/nula acababa el trabajo de todas */ atomic_fetch_add_explicit(&nvn_sync_wait_n[4], 1, memory_order_relaxed); gpb_finish(); }
/* r170 (03-6): los getters leian el builder sin g_evb_mu (r166 lo
 * puso en defaults/storage/initialize): la foto podia mezclar el
 * pool de un SetStorage con el offset de otro. */
NVN_NOPROTO(nvnEventBuilderGetMemoryPool, NVNmemoryPool *, const NVNeventBuilder *b) { ev_builder_t h; pthread_mutex_lock(&g_evb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, &h, sizeof h); pthread_mutex_unlock(&g_evb_mu); if (!ok) LOG8("[RED] EventBuilderGetMemoryPool on a builder that is not readable: answering the empty value anyway"); return ok ? (NVNmemoryPool *)h.pool : NULL; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-6) */
NVN_NOPROTO(nvnEventBuilderGetMemoryOffset, int64_t, const NVNeventBuilder *b) { ev_builder_t h; pthread_mutex_lock(&g_evb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, &h, sizeof h); pthread_mutex_unlock(&g_evb_mu); if (!ok) LOG8("[RED] EventBuilderGetMemoryOffset on a builder that is not readable: answering the empty value anyway"); return ok ? h.off : 0; } /* r187 (03-7): rechazo/respuesta muda, ver ronda-187 */
// Queue priority: the host has one Vulkan queue
NVN_NOPROTO(nvnQueueBuilderSetQueuePriority, void, NVNqueueBuilder *b, int prio) { (void)prio;
    /* r182 (03-5): no-op mudo total, tambien con builder ilegible. */
    queue_builder_t h; if (!qb_load_ro(b, &h)) LOG8("[RED] nvnQueueBuilderSetQueuePriority: the builder is not readable: priority not set");
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueueBuilderSetQueuePriority: not supported on the host (one queue); later calls not logged"); }
// A queue NVN2 ties to a primary queue (Donkey Kong Bananza's second queue): the host executes every queue's submits in order on its one Vulkan queue, so the tie needs no work
NVN_NOPROTO(nvnQueueBuilderSetPrimaryQueue, void, NVNqueueBuilder *b, NVNqueue *primary) {
    /* r182 (03-5): idem; una primaria presente pero no viva tambien se dice. */
    queue_builder_t h; if (!qb_load_ro(b, &h)) LOG8("[RED] nvnQueueBuilderSetPrimaryQueue: the builder is not readable: primary queue not set");
    if (primary) { queue_t qh; if (plat_mem_read((uint64_t)(uintptr_t)primary, &qh, sizeof qh) || qh.magic != MAGIC('Q', 'U', 'E', 'U')) LOG8("[RED] nvnQueueBuilderSetPrimaryQueue: the primary queue is not live"); }
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueueBuilderSetPrimaryQueue: not supported on the host (queues run in order on one queue); later calls not logged"); }
// work the host finished on the CPU: the sync object counts as signalled at once (fence 0 is always complete)
int nvn_host_signal_sync(void *nvnsync) {
    sync_t *o = nvnsync;
    if (!o) return -1;
    pthread_mutex_lock(&g_sync_mu);
    sync_t h; if (!sync_load(o, &h)) { pthread_mutex_unlock(&g_sync_mu); return -1; }   /* r130 (03-7) */
    uint64_t free_now = sync_claim_gl(o);
    sync_publish_guest(o, 1, 0);
    sync_gen_bump(o);   /* r128 (03-4) */
    pthread_mutex_unlock(&g_sync_mu);
    if (free_now) nvn_gl_sync_free(free_now);
    return 0;
}
