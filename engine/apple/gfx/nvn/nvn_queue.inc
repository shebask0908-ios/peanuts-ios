/* r128 (02-4): guarda de inclusion unica; la segunda inclusion
 * aborta aqui y no en una cascada de redefiniciones. */
#ifdef DM_NVN_QUEUE_INC
#error "nvn_queue.inc: incluido dos veces (contrato: una sola vez en nvn_mtl.m)"
#endif
#define DM_NVN_QUEUE_INC
#include <limits.h>   /* r160 (02-7): UINT_MAX propio */
#include "nvn_capture.h"
#include "nvn_hmap.h"
int plat_mem_read(uint64_t addr, void *out, size_t len);   /* r124 (03-10): copia guest acotada (plat_apple.c) */
void *dm_gl_event(void);   /* r207 (02-5): hle_gl.m, el evento compartido GL/NVN; sin declaracion visible en este .inc */
int dm_gl_wait_serial(uint64_t serial, uint64_t timeout_ns);   /* r207 (02-5): idem */

void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *);

// Ready continuations of NVN queues share the renderer's one ordered Metal queue.
// An unresolved wait parks its queue, never the submitting CPU or another queue.
typedef struct nq_receipt { _Atomic unsigned refs; unsigned published, fenced; uint64_t fence, present, copy; } nq_receipt;   // present, copy: a present's display ticket and its snapshot copy (mtl_present)
typedef struct nq_signal { volatile uint32_t *event; unsigned mode; uint32_t value; } nq_signal;
typedef struct nq_node {
    struct nq_node *next;
    uint8_t *bytes; size_t length, capacity;
    unsigned kind, mode, closed, waiting, pending_wait, oom; volatile uint32_t *event; uint32_t value;
    uint64_t wait_fence, event_predecessor, wait_since; unsigned wait_kind, wait_said, wait_present; const sync_t *sync_source; nq_receipt *receipt, *next_receipt;
    nq_signal *signals; unsigned signal_count;   // NQ_COMMANDS: every event signal it records, in order (nq_event_issued at its commit)
    tex_t texture; double period; int crop[4]; unsigned present_flags;   // NQ_PRESENT: HDR and origin when the game queued the frame
    mtl_ubq *ubq;     // NQ_COMMANDS: submit-time uniform snapshots in pooled GPU buffers (mtl_ubq_take)
    mtl_b2tq *b2tq;   // NQ_COMMANDS: submit-time buffer-to-texture upload snapshots in pooled GPU buffers (mtl_b2tq_take)
    mtl_sbq *sbq;     // NQ_COMMANDS: submit-time read-only compute storage snapshots in pooled GPU buffers (mtl_sbq_take)
    uint64_t submit_rg;   // NQ_COMMANDS: g_reg_gen at publish time so replay does not re-fork pool tables for future frames' concurrent registrations
    size_t vis_last_off;  // NQ_COMMANDS: offset in bytes of last SAMPLES_PASSED reset/report for O(1) visibility pre-linking (SIZE_MAX when none)
    nq_receipt *wreceipt;   // NQ_COMMANDS with tracked GPU writes: published with this node's own fence when it is committed (nvn_queue_wait_range)
} nq_node;
// Compute program and storage bindings tracked per queue at submit for mtl_sbq_take and pending GPU write ranges.
typedef struct nq_cs { uint64_t prog; uint16_t ssbo_bound; p_bind_buf ssbo[16]; } nq_cs;
typedef struct nq_range { uint64_t lo, hi; nq_receipt *r; } nq_range;   // r: the receipt of the node that writes the range
typedef struct nq_write { uint64_t lo, hi; nq_receipt *receipt; } nq_write;
typedef struct nq_owned { struct nq_owned *next; unsigned kind; uint64_t data[]; } nq_owned;
// An empty open job stays at the head of its queue until more nodes arrive.
typedef struct nq_job { struct nq_job *next; nq_node *first, *last; nq_receipt *receipt; nq_owned *owned; nvn_hmap objects; uint64_t frame, submitted;
    nq_node *staged_first, *staged_last; int open, waits; nq_cs *cs; nq_range *writes; unsigned nwrites, cwrites;
    uint64_t last_obj_ptr; int last_obj_kind; nq_owned *last_obj;
    nq_node sink;   /* r149 (03-1): nodo sumidero si calloc de un nodo falla: se rellena y se descarta, no se enlaza */ } nq_job;
static pthread_mutex_t nq_mu;   /* definicion con inicializador mas abajo */
static void nq_put(nq_receipt *r); static void nq_publish(nq_receipt *r,uint64_t fence);
static void nq_job_free(nq_job *j) {
    /* r149 (03-1): el nodo sumidero nunca se enlazo ni lo proceso el
     * worker: sus recursos se sueltan aqui y su wreceipt se publica a
     * fence 0 para que ningun rango de escritura espere para siempre. */
    if(j->sink.ubq) mtl_ubq_release(j->sink.ubq,0);
    if(j->sink.b2tq) mtl_b2tq_release(j->sink.b2tq,0);
    if(j->sink.sbq) mtl_sbq_release(j->sink.sbq,0);
    free(j->sink.signals); free(j->sink.bytes);
    if(j->sink.receipt) nq_put(j->sink.receipt);
    if(j->sink.next_receipt) nq_put(j->sink.next_receipt);
    if(j->sink.wreceipt) { pthread_mutex_lock(&nq_mu); nq_publish(j->sink.wreceipt,0); pthread_mutex_unlock(&nq_mu); nq_put(j->sink.wreceipt); }
    for(nq_owned *o=j->owned,*next;o;o=next) { next=o->next; if(o->kind==CAP_K_PROG) mtl_prog_unpin((prog_t *)o->data); else if(o->kind==CAP_K_TEX) mtl_tex_unpin(((tex_t *)o->data)->serial); free(o); }
    free(j->writes); free(j->objects.keys); free(j->objects.vals); free(j);
}
static int nq_snapshot_address(void *ctx,uint64_t *field,uint64_t len,int writable) { (void)ctx;(void)field;(void)len;(void)writable;return 1; }
static int nq_snapshot_object(void *ctx,int kind,uint64_t *field,uint8_t *payload,uint32_t size) {
    (void)payload;(void)size; nq_job *j=ctx; uint64_t ptr=*field; if(!ptr || (kind!=CAP_K_PROG && kind!=CAP_K_TEX)) return 1;
    if(__builtin_expect(j->last_obj_ptr==ptr && j->last_obj_kind==kind && j->last_obj, 1)) { *field=(uintptr_t)j->last_obj->data; return 1; }
    uint64_t key[2]={ptr,(unsigned)kind}; nq_owned *o=nvn_hm_get(&j->objects,key);
    if(!o) {
        size_t bytes=kind==CAP_K_PROG?sizeof(prog_t):sizeof(tex_t); o=calloc(1,sizeof *o+bytes);
        if(!o) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para el snapshot de un descriptor; el record se descarta"); return 0; }   /* r149 (03-1): cap_rec_fields devuelve 0 y el llamante descarta el record, como el forjado de r144 */
        o->kind=kind; o->next=j->owned; j->owned=o;
        if(kind==CAP_K_PROG) {
            prog_t *copy=(prog_t *)o->data;
            const prog_t *source=(const prog_t *)(uintptr_t)ptr;
            if(j->open) mtl_prog_snapshot_pin(copy,source);
            else mtl_prog_snapshot(copy,source);
        } else {
            /* r144 (03-2): el puntero viene del record guest y se copiaba
             * en sitio: al borde de pagina tumbaba el host, y sin magic un
             * objeto forjado pineaba el serial de otra textura. Copia
             * acotada; ilegible o sin magic = snapshot a cero (invalido
             * para el replay, serial 0 no pinea). */
            if(plat_mem_read(ptr,o->data,bytes) || ((tex_t *)o->data)->magic!=MAGIC('T','E','X',0)) memset(o->data,0,bytes);
            else mtl_tex_pin(((tex_t *)o->data)->serial);
        }
        nvn_hm_put(&j->objects,key,o);
    }
    j->last_obj_ptr=ptr; j->last_obj_kind=kind; j->last_obj=o;
    *field=(uintptr_t)o->data;return 1;
}
static const cap_ops nq_snapshot_ops={nq_snapshot_address,nq_snapshot_object};
static void *nq_copy_cpu(nq_job *j,const void *src,uint64_t count,size_t stride) {
    if(!count)return NULL;
    /* r124 (03-10): count/punteros vienen del guest sin acotar y se
     * copiaban en sitio con memcpy: un array al borde de pagina o un
     * count enorme tumbaba el host (o reservaba sin fin) en el submit.
     * Tope de bytes y copia acotada.
     * r145 (03-1): ilegible/invalido/OOM era die() guest en el submit;
     * NULL y el llamante pone el conteo a cero (build/post descartado,
     * como el record forjado de r144), con linea roja acotada. */
    if(!src || !stride || count>(64u<<20)/stride) {
        static _Atomic unsigned said;
        if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8)
            LOG("[RED] queue: array de descriptores AS invalido (count %llu), descartado",(unsigned long long)count);
        return NULL;
    }
    size_t n=(size_t)count*stride;nq_owned *o=calloc(1,sizeof *o+n);
    if(!o) {
        static _Atomic unsigned said;
        if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8)
            LOG("[RED] queue: sin memoria para el snapshot AS de %zu bytes, descartado",n);
        return NULL;
    }
    if(plat_mem_read((uint64_t)(uintptr_t)src,o->data,n)) {
        free(o);
        static _Atomic unsigned said;
        if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8)
            LOG("[RED] queue: array de descriptores AS no legible entero, descartado");
        return NULL;
    }
    o->next=j->owned;j->owned=o;return o->data;
}
static void nq_as_snapshot(nq_job *j,p_as_build *p) {
    nvn_as_build *builds=nq_copy_cpu(j,p->builds,p->count,sizeof *builds);
    if(!builds && p->count) { p->builds=NULL; p->count=0; }
    else {
        p->builds=builds;
        for(uint64_t i=0;i<p->count;i++) {
            void *g=nq_copy_cpu(j,builds[i].geometries,builds[i].count,sizeof(nvn_as_geometry));
            builds[i].geometries=g;
            if(!g) builds[i].count=0;   /* r145 (03-1): geometrias ilegibles = build sin geometrias, no die() */
        }
    }
    void *post=nq_copy_cpu(j,p->post,p->post_count,sizeof(nvn_as_post));
    p->post=post;
    if(!post) p->post_count=0;
}
typedef struct nq_queue {
    struct nq_queue *next, *prev; uint64_t serial, physical, present, copy, wait_passed; int origin;   // wait_passed: guest ns a wait it held for passed (mtl_sub_ready)
    nq_job *first, *last; nq_receipt *tail; nq_cs cs;
} nq_queue;
static pthread_mutex_t nq_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t nq_cv = PTHREAD_COND_INITIALIZER;
static pthread_once_t nq_once = PTHREAD_ONCE_INIT;
static nq_queue *nq_queues, *nq_queues_tail;
static nq_queue nq_sink_queue; static int nq_sink_queue_linked;   /* r149 (03-1): cola sumidero si calloc de estado falla; el worker la procesa como una mas */
/* r149 (03-3): indice serial -> cola (hash abierto con semilla por
 * proceso y tumbas al olvidar); sin memoria para crecer se apaga y
 * nq_get vuelve al escaneo lineal de la lista, que se conserva. */
static uint64_t *nq_qhash_keys; static nq_queue **nq_qhash_vals; static size_t nq_qhash_cap, nq_qhash_used; static int nq_qhash_off; static uint64_t nq_qhash_seed;
static _Atomic unsigned nq_pending_events;   // published NQ_EVENT or NVN_SYNC_GL waits not yet completed: while > 0, CPU/GL may still write uniforms for later submits before signaling
enum { NQ_BPOOL_N = 8, NQ_BPOOL_MAX = 8u << 20 };
static struct { uint8_t *p; size_t cap; } g_nq_bpool[NQ_BPOOL_N];
static int g_nq_bpool_n;
static void nq_buf_give_locked(uint8_t *p, size_t cap) {
    if (!p) return;
    if (cap >= 4096 && cap <= NQ_BPOOL_MAX) {
        if (g_nq_bpool_n < NQ_BPOOL_N) {
            g_nq_bpool[g_nq_bpool_n].p = p; g_nq_bpool[g_nq_bpool_n].cap = cap; g_nq_bpool_n++;
            return;
        }
        int sm = 0;
        for (int i = 1; i < NQ_BPOOL_N; i++) if (g_nq_bpool[i].cap < g_nq_bpool[sm].cap) sm = i;
        if (cap > g_nq_bpool[sm].cap) { free(g_nq_bpool[sm].p); g_nq_bpool[sm].p = p; g_nq_bpool[sm].cap = cap; return; }
    }
    free(p);
}
static void nq_buf_take(nq_node *n) {
    pthread_mutex_lock(&nq_mu);
    if (g_nq_bpool_n > 0) {
        int pick = 0;
        for (int i = 1; i < g_nq_bpool_n; i++) if (g_nq_bpool[i].cap > g_nq_bpool[pick].cap) pick = i;
        n->bytes = g_nq_bpool[pick].p; n->capacity = g_nq_bpool[pick].cap;
        g_nq_bpool[pick] = g_nq_bpool[--g_nq_bpool_n];
    }
    pthread_mutex_unlock(&nq_mu);
}
static int nq_test_held;   // nvn_queue_test_hold: replay takes no queued work while set (unit tests only)
static int nq_parked_cpu;  // 1 only while nq_worker is idle with every non-empty queue waiting on a CPU-signaled event
// Pending GPU-written guest address ranges [lo, hi) paired with their writing node's receipt.
// Opt-in via profile key invalidate_wait (DM_NVN_INVALIDATE_WAIT overrides): in NVN, InvalidateMappedRange is a
// non-blocking CPU cache invalidate, so waiting is off by default and enabled only for games whose unsynchronized
// readbacks race nq_worker translation (Donkey Kong Bananza #4049).
static int nq_invalidate_wait_on(void) {
    static _Atomic int on = -1;
    int v = atomic_load_explicit(&on, memory_order_relaxed);
    if (__builtin_expect(v < 0, 0)) {
        const char *e = getenv("DM_NVN_INVALIDATE_WAIT");
        /* r121 (03-9): atoi enorme UB y "0junk" encendia la espera que
         * se queria apagar. Bool exacto; basura = el valor del perfil.
         * r140 (02-5): con recorte de env.txt (" 1" caia al perfil). */
        if (e && strnlen(e, 257) > 256) e = "largo";   /* r197 (03-10): recorte/strlen escaneaban un env enorme entero por un bool corto; pasado eso, el valor del perfil como la basura */
        if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r144 (02-1): idem */
        size_t en = e ? strlen(e) : 0;
        while (en && (e[en - 1] == ' ' || e[en - 1] == '\t'
                      || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
        #define NQ_ES(v) (en == sizeof(v) - 1 && !strncmp(e, v, en))
        v = !en ? DM_GAME_INVALIDATE_WAIT
          : NQ_ES("1") || NQ_ES("true") || NQ_ES("on") ? 1
          : NQ_ES("0") || NQ_ES("false") || NQ_ES("off") ? 0 : DM_GAME_INVALIDATE_WAIT;
        #undef NQ_ES
        atomic_store_explicit(&on, v, memory_order_relaxed);
    }
    return v;
}
static nq_write *nq_writes;
static unsigned nq_writes_len, nq_writes_cap;
static _Atomic unsigned nq_writes_n;
// The last GPU write of each event word not yet landed: its submission's fence, and for a WRITE signal the value it leaves (exact). A wait the queued value satisfies needs no
// completion: its continuation is encoded after the writer's on the one ordered Metal queue, as the next submission of one NVN queue is, and memory the writer's completion lands
// on the CPU (reports, render-target readbacks) is that same in-flight case. An ADD's result depends on the writes landing before it, so such a wait still waits for them
typedef struct nq_event_write { volatile uint32_t *word; uint64_t fence; uint32_t value; int exact; } nq_event_write;
/* r149 (03-2): era una lista enlazada escaneada por cada wait,
 * publish e issued bajo nq_mu: k palabras de evento guest distintas
 * sin aterrizar hacian O(k^2). Hash abierto por palabra con semilla
 * por proceso (las direcciones son guest y precalculables) y tumbas
 * al podar en nvn_queue_gpu_progress. Los punteros devueltos solo
 * viven bajo nq_mu y ningun llamante los guarda a traves de un
 * nq_event_issued (que puede rehashear). */
static nq_event_write *nq_ew_tab; static size_t nq_ew_cap, nq_ew_used, nq_ew_live; static uint64_t nq_ew_seed;
static size_t nq_ew_slot(volatile uint32_t *word) {
    uint64_t x=(uint64_t)(uintptr_t)word ^ nq_ew_seed;
    x^=x>>30; x*=0xbf58476d1ce4e5b9ull; x^=x>>27; x*=0x94d049bb133111ebull; x^=x>>31;
    return (size_t)x & (nq_ew_cap-1);
}
static nq_event_write *nq_event_write_of(volatile uint32_t *word) {
    if(!nq_ew_cap) return NULL;
    size_t i=nq_ew_slot(word);
    for(size_t k=0;k<nq_ew_cap;k++) { nq_event_write *w=&nq_ew_tab[i];
        if(w->word==word) return w;
        if(!w->word) return NULL;
        i=(i+1)&(nq_ew_cap-1); }
    return NULL;
}
static uint64_t nq_event_pending(volatile uint32_t *word) { nq_event_write *w=nq_event_write_of(word); return w?w->fence:0; }
static int nq_event_landed(const nq_event_write *w) { return !w || w->fence<=mtl_completed_fence(); }
static int nq_ew_grow(void) {
    /* r266 (03-4): duplicar tambien con la tabla llena de tumbas y
     * pocos vivos hacia crecer la capacidad sin cota en ciclos de
     * alta y poda. Con pocos vivos se rehashea a igual capacidad. */
    size_t ncap=!nq_ew_cap?64:(nq_ew_live+1)*20<nq_ew_cap*7?nq_ew_cap:nq_ew_cap*2;
    nq_event_write *nt=calloc(ncap,sizeof *nt); if(!nt) return 0;
    if(!nq_ew_seed) arc4random_buf(&nq_ew_seed,sizeof nq_ew_seed);
    nq_event_write *ot=nq_ew_tab; size_t ocap=nq_ew_cap;
    nq_ew_tab=nt; nq_ew_cap=ncap; nq_ew_used=nq_ew_live;
    for(size_t k=0;k<ocap;k++) if(ot[k].word && ot[k].word!=(volatile uint32_t *)(uintptr_t)1) {
        size_t i=nq_ew_slot(ot[k].word); while(nq_ew_tab[i].word) i=(i+1)&(nq_ew_cap-1); nq_ew_tab[i]=ot[k]; }
    free(ot); return 1;
}
static void nq_event_issued(volatile uint32_t *word,uint64_t fence,unsigned mode,uint32_t value) {
    nq_event_write *w=nq_event_write_of(word);
    if(!w) {
        if(!nq_ew_cap || (nq_ew_used+1)*10>=nq_ew_cap*7) nq_ew_grow();
        if(!nq_ew_cap) { static _Atomic int said;   /* r161 (02-4): exchange/fetch_add por repeticion en la cola (6 exchange, 15 fetch<8), cargar primero */ if(!atomic_load(&said) && !atomic_exchange(&said,1)) LOG("[RED] queue: sin memoria para el orden de eventos; esa senal no se sigue"); return; }
        size_t i=nq_ew_slot(word), tomb=SIZE_MAX;
        for(size_t k=0;k<nq_ew_cap;k++) { volatile uint32_t *kw=nq_ew_tab[i].word;
            if(kw==word) { w=&nq_ew_tab[i]; break; }
            if(kw==(volatile uint32_t *)(uintptr_t)1) { if(tomb==SIZE_MAX) tomb=i; }
            else if(!kw) { size_t at=tomb!=SIZE_MAX?tomb:i; w=&nq_ew_tab[at]; if(tomb==SIZE_MAX) nq_ew_used++; break; }
            i=(i+1)&(nq_ew_cap-1); }
        if(!w && tomb!=SIZE_MAX) w=&nq_ew_tab[tomb];
        if(!w) { static _Atomic int said; if(!atomic_load(&said) && !atomic_exchange(&said,1)) LOG("[RED] queue: tabla de eventos llena sin memoria para crecer; esa senal no se sigue"); return; }
        if(w->word!=word) { w->word=word; w->fence=0; w->value=0; w->exact=0; nq_ew_live++; }
    }
    /* r108: valor/exact solo con la fence que avanza (o la primera
     * emision): una emision vieja que llega despues no pisa el valor
     * exacto de la nueva dejando fence nueva con valor viejo. */
    if(fence>=w->fence) { w->fence=fence; w->value=value; w->exact=mode==0; }   /* igual fence = misma submission: la ultima senal manda */
}

enum { NQ_COMMANDS, NQ_EVENT, NQ_SYNC, NQ_FENCE, NQ_PRESENT };
/* r149 (03-1): sin memoria para un receipt se devuelve uno de
 * emergencia compartido y nunca liberado: las esperas sobre el
 * pueden pasar antes de tiempo o leer la fence/present de otro job
 * (degradacion declarada), pero el host no aborta por OOM guest. */
static nq_receipt nq_emergency_receipt = { 1u<<30, 0, 0, 0, 0, 0 };
static nq_receipt *nq_new(void) { nq_receipt *r=calloc(1,sizeof *r);
    if(!r) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para un receipt; se usa el de emergencia compartido"); return &nq_emergency_receipt; }
    r->refs=1; return r; }
static void nq_put(nq_receipt *r) { if(r && r!=&nq_emergency_receipt && !--r->refs) free(r); }
static void nq_drop_sync_state(unsigned fenced, uint64_t fence) {
    if (fenced == 3) nq_put((nq_receipt *)(uintptr_t)fence);
    else if (fenced == 4) { uint64_t nx, tk = nvn_acq_unref_take_ticket(fence, &nx); if (tk) nq_put((nq_receipt *)(uintptr_t)tk); if (nx) nq_put((nq_receipt *)(uintptr_t)nx); }
}
static void nq_release_sync_locked(sync_t *s) {
    unsigned old_fenced = s->fenced; uint64_t old_fence = s->fence;
    s->fenced = 0; s->fence = 0;
    nq_drop_sync_state(old_fenced, old_fence);
}
static void nq_set_sync(sync_t *s,nq_receipt *r) {
    unsigned old_fenced = s->fenced; uint64_t old_fence = s->fence;
    r->refs++;
    s->fence = (uintptr_t)r;
    atomic_thread_fence(memory_order_release);
    s->fenced = 3;
    nq_drop_sync_state(old_fenced, old_fence);
}
/* r108: sync/evento nulo del guest o de un record corrupto
 * desreferenciaba dentro de nq_mu (y dejaba el mutex tomado si el
 * fallo se recuperaba). No-op con línea roja, como gpu_point. */
static void nq_null_red(const char *que) {
    static _Atomic unsigned dicho;
    unsigned bit = que[4] == 's' ? 1u : 2u;   /* "nvn_sync…" / "nvn_event…" */
    if (!(atomic_fetch_or_explicit(&dicho, bit, memory_order_relaxed) & bit))
        LOG("[RED] queue: %s con puntero nulo, ignorado", que);
}
void nvn_sync_release(sync_t *s) { if (!s) { nq_null_red("nvn_sync_release"); return; } pthread_mutex_lock(&nq_mu); nq_release_sync_locked(s); pthread_mutex_unlock(&nq_mu); }
void nvn_sync_record(sync_t *s) {
    if (!s) { nq_null_red("nvn_sync_record"); return; }
    pthread_mutex_lock(&nq_mu);
    unsigned old_fenced = s->fenced; uint64_t old_fence = s->fence;
    s->magic = MAGIC('S', 'Y', 'N', 'C');
    s->fenced = NVN_SYNC_RECORDED;
    atomic_thread_fence(memory_order_release);
    s->fence = 0;
    nq_drop_sync_state(old_fenced, old_fence);
    pthread_mutex_unlock(&nq_mu);
}
void nvn_sync_set_acq(sync_t *s, uint64_t handle) { if (!s) { nq_null_red("nvn_sync_set_acq"); return; } pthread_mutex_lock(&nq_mu); nq_release_sync_locked(s); s->fence = handle; s->fenced = 4; pthread_mutex_unlock(&nq_mu); }
void nvn_sync_set_acq_fence(sync_t *s, uint64_t fence) { if (!s) { nq_null_red("nvn_sync_set_acq_fence"); return; } pthread_mutex_lock(&nq_mu); nq_release_sync_locked(s); s->fence = fence; s->fenced = 2; pthread_mutex_unlock(&nq_mu); }
uint64_t nvn_sync_ref_acq(const sync_t *s) {
    if (!s) { nq_null_red("nvn_sync_ref_acq"); return 0; }
    pthread_mutex_lock(&nq_mu);
    uint64_t h = s->fenced == 4 ? s->fence : 0;
    if (h) nvn_acq_ref(h);
    pthread_mutex_unlock(&nq_mu);
    return h;
}
static size_t nq_qhash_slot(uint64_t serial) {
    uint64_t x=serial ^ nq_qhash_seed;
    x^=x>>30; x*=0xbf58476d1ce4e5b9ull; x^=x>>27; x*=0x94d049bb133111ebull; x^=x>>31;
    return (size_t)x & (nq_qhash_cap-1);
}
static void nq_qhash_insert(nq_queue *p) {
    if(nq_qhash_off) return;
    if(!nq_qhash_cap || (nq_qhash_used+1)*10>=nq_qhash_cap*7) {
        size_t vivos=0; for(size_t k=0;k<nq_qhash_cap;k++) vivos+=nq_qhash_vals[k] && nq_qhash_vals[k]!=(nq_queue *)(uintptr_t)1;   /* r266 (03-4): idem eventos */
        size_t ncap=!nq_qhash_cap?64:(vivos+1)*20<nq_qhash_cap*7?nq_qhash_cap:nq_qhash_cap*2;
        uint64_t *nk=calloc(ncap,sizeof *nk); nq_queue **nv=calloc(ncap,sizeof *nv);
        if(!nk || !nv) { free(nk); free(nv); nq_qhash_off=1; return; }   /* sin indice: nq_get escanea la lista */
        if(!nq_qhash_seed) arc4random_buf(&nq_qhash_seed,sizeof nq_qhash_seed);
        uint64_t *ok=nq_qhash_keys; nq_queue **ov=nq_qhash_vals; size_t ocap=nq_qhash_cap, live=0;
        nq_qhash_keys=nk; nq_qhash_vals=nv; nq_qhash_cap=ncap;
        for(size_t k=0;k<ocap;k++) if(ov[k] && ov[k]!=(nq_queue *)(uintptr_t)1) {
            size_t i=nq_qhash_slot(ok[k]); while(nq_qhash_vals[i]) i=(i+1)&(nq_qhash_cap-1);
            nq_qhash_keys[i]=ok[k]; nq_qhash_vals[i]=ov[k]; live++; }
        nq_qhash_used=live; free(ok); free(ov);
    }
    size_t i=nq_qhash_slot(p->serial), tomb=SIZE_MAX;
    for(size_t k=0;k<nq_qhash_cap;k++) {
        if(nq_qhash_vals[i]==(nq_queue *)(uintptr_t)1) { if(tomb==SIZE_MAX) tomb=i; }
        else if(!nq_qhash_vals[i]) { size_t at=tomb!=SIZE_MAX?tomb:i; nq_qhash_keys[at]=p->serial; nq_qhash_vals[at]=p; if(tomb==SIZE_MAX) nq_qhash_used++; return; }
        else if(nq_qhash_keys[i]==p->serial) { nq_qhash_vals[i]=p; return; }
        i=(i+1)&(nq_qhash_cap-1);
    }
    if(tomb!=SIZE_MAX) { nq_qhash_keys[tomb]=p->serial; nq_qhash_vals[tomb]=p; }
    else nq_qhash_off=1;
}
static nq_queue *nq_get(queue_t *q) {   /* caller holds nq_mu */
    if(!nq_qhash_off && nq_qhash_cap) {
        size_t i=nq_qhash_slot(q->serial);
        for(size_t k=0;k<nq_qhash_cap;k++) {
            if(!nq_qhash_vals[i]) break;
            if(nq_qhash_vals[i]!=(nq_queue *)(uintptr_t)1 && nq_qhash_keys[i]==q->serial) return nq_qhash_vals[i];
            i=(i+1)&(nq_qhash_cap-1);
        }
    } else {
        for(nq_queue *p=nq_queues;p;p=p->next) if(p->serial==q->serial) return p;
    }
    nq_queue *p=calloc(1,sizeof *p);
    if(!p) {   /* r149 (03-1): cola sumidero compartida en vez de die() */
        static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para el estado de una cola; se comparte la sumidero");
        p=&nq_sink_queue;
        if(!nq_sink_queue_linked) {
            p->serial=q->serial; p->origin=q->origin_ll;
            p->next=nq_queues; p->prev=NULL; if(nq_queues) nq_queues->prev=p; else nq_queues_tail=p; nq_queues=p;
            nq_sink_queue_linked=1; nq_qhash_insert(p);
        }
        return p;
    }
    p->serial=q->serial; p->origin=q->origin_ll;
    p->next=nq_queues; p->prev=NULL; if(nq_queues) nq_queues->prev=p; else nq_queues_tail=p; nq_queues=p;
    nq_qhash_insert(p);
    return p;
}
static void nq_publish(nq_receipt *r,uint64_t fence) { r->fence=fence; r->published=1; pthread_cond_broadcast(&nq_cv); }
static int nq_predicate(uint32_t current,unsigned mode,uint32_t target) { return mode==0 ? current==target : (uint32_t)(current-target)<0x80000000u; }
static int nq_sync_encoded(const sync_t *s,uint64_t *fence) {
    if(s->fenced==3) { nq_receipt *r=(nq_receipt *)(uintptr_t)s->fence; if(!r->published) return 0; *fence=r->fence; return 1; }
    if(!s->fenced || s->fenced==NVN_SYNC_RECORDED) return 0; *fence=s->fence; return 1;
}
static int nvn_sync_gpu_point(const sync_t *s, uint64_t *serial, int *from_nvn) {
    if (!s) return 0;
    pthread_mutex_lock(&nq_mu);
    unsigned kind = s->magic == MAGIC('S', 'Y', 'N', 'C') ? s->fenced : 0;
    nq_receipt *receipt = kind == 3 ? (nq_receipt *)(uintptr_t)s->fence : NULL;
    if (receipt) {
        receipt->refs++;
        while (!receipt->published) pthread_cond_wait(&nq_cv, &nq_mu);
        *serial = receipt->fence;
        nq_put(receipt);
    } else if (kind == 1 || kind == 2 || kind == NVN_SYNC_GL) *serial = s->fence;
    *from_nvn = kind != NVN_SYNC_GL;
    pthread_mutex_unlock(&nq_mu);
    return kind == 1 || kind == 2 || kind == 3 || kind == NVN_SYNC_GL;
}
void nvn_queue_gpu_progress(void) {
    pthread_mutex_lock(&nq_mu);
    for(size_t i=0;i<nq_ew_cap;i++) { nq_event_write *w=&nq_ew_tab[i];
        if(w->word && w->word!=(volatile uint32_t *)(uintptr_t)1 && nq_event_landed(w)) { w->word=(volatile uint32_t *)(uintptr_t)1; nq_ew_live--; } }   /* r149 (03-2): poda sobre la tabla hash */
    nq_parked_cpu = 0;
    pthread_cond_broadcast(&nq_cv); pthread_mutex_unlock(&nq_mu);
}
// During post_run(gpu_fence), post_complete has already run every earlier fence on the queue
// and has not raised g_done yet, so treat <= gpu_fence as landed.
static inline int nq_fence_done_at(uint64_t f, uint64_t gpu_fence) {
    return !f || f <= gpu_fence || f <= mtl_completed_fence();
}
static int nq_gpu_landed(uint64_t gpu_fence,uint64_t predecessor) {
    return gpu_fence>=predecessor && nq_fence_done_at(predecessor,gpu_fence);
}
static void nq_event_publish(volatile uint32_t *word,unsigned mode,uint32_t value,uint64_t gpu_fence) {
    if (!word) { nq_null_red("nvn_event_publish"); return; }   /* r108 */
    pthread_mutex_lock(&nq_mu);
    if(mode==1) atomic_fetch_add_explicit((_Atomic uint32_t *)word,value,memory_order_release);
    else atomic_store_explicit((_Atomic uint32_t *)word,value,memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
    // Latch waits already reached: a subsequent signal must not erase a release.
    for(nq_queue *q=nq_queues;q;q=q->next) if(q->first && q->first->first) {
        nq_node *n=q->first->first;
        if(n->kind==NQ_EVENT && n->waiting && n->event==word && (gpu_fence ? nq_gpu_landed(gpu_fence,n->event_predecessor) : nq_event_landed(nq_event_write_of(word))) && nq_predicate(atomic_load_explicit((_Atomic uint32_t *)word,memory_order_acquire),n->mode,n->value)) { n->event=NULL; n->wait_fence=gpu_fence; }
    }
    nq_parked_cpu = 0;
    pthread_cond_broadcast(&nq_cv); pthread_mutex_unlock(&nq_mu);
}
void nvn_event_publish(volatile uint32_t *word,unsigned mode,uint32_t value) { nq_event_publish(word,mode,value,0); }
void nvn_event_publish_gpu(volatile uint32_t *word,unsigned mode,uint32_t value,uint64_t fence) { nq_event_publish(word,mode,value,fence); }
static void nq_snapshot_sync(nq_node *n,const sync_t *s) {
    if(s->fenced==NVN_SYNC_RECORDED) { n->wait_kind=0; n->wait_fence=0; n->wait_present=0; return; }
    n->wait_kind=s->fenced; n->wait_fence=s->fence; n->wait_present=0;
    if(s->fenced==3) { n->wait_fence=0; n->receipt=(nq_receipt *)(uintptr_t)s->fence; n->receipt->refs++; }
    else if(s->fenced==4) {
        uint64_t tk=0, nx=0; nvn_acq_snapshot(s->fence,&tk,&nx);
        n->wait_fence=0;
        if(tk) { n->receipt=(nq_receipt *)(uintptr_t)tk; n->receipt->refs++; n->wait_present=1; }
        if(nx) { n->next_receipt=(nq_receipt *)(uintptr_t)nx; n->next_receipt->refs++; }
    }
}
static _Atomic int nq_prepared;
typedef struct { uint64_t wall, cpu, instr, cycles; int detailed; } nq_cost;
static nq_cost nq_cost_begin(void) {
    nq_cost c = {.wall = now_ns(), .detailed = frame_rec()};
    if (__builtin_expect(c.detailed, 0)) {
        c.cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        thr_counts(&c.instr, &c.cycles);
    }
    return c;
}
static void nq_cost_end(nq_cost c) {
    uint64_t dw = now_ns() - c.wall;
    atomic_fetch_add_explicit(&g_nvn_ns, dw, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_sub_wall_ns, dw, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_cum_sub_wall_ns, dw, memory_order_relaxed);
    if (__builtin_expect(c.detailed, 0)) {
        uint64_t dc = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c.cpu, ins, cyc;
        thr_counts(&ins, &cyc);
        atomic_fetch_add_explicit(&g_sub_cpu_ns, dc, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_cum_sub_cpu_ns, dc, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_sub_instr, ins - c.instr, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_cum_sub_instr, ins - c.instr, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_cum_sub_cyc, cyc - c.cycles, memory_order_relaxed);
    }
}
// Sample the dedicated replay thread's cumulative CPU/instructions/cycles/kernel-time once per frame
// instead of calling Mach thread_info + thread_selfcounts twice on every submission.
static void nq_worker_sample_frame(int detailed) {
    static int init;
    static uint64_t p_cpu, p_ins, p_cyc, p_sys;
    uint64_t sys = thr_sys_ns();
    uint64_t cpu = detailed ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    uint64_t ins = 0, cyc = 0;
    if (!detailed) thr_counts(&ins, &cyc);
    if (!init) {
        init = 1;
        p_sys = sys; p_cpu = cpu; p_ins = ins; p_cyc = cyc;
        return;
    }
    if (sys > p_sys) atomic_fetch_add_explicit(&g_cum_sub_sys_ns, sys - p_sys, memory_order_relaxed);
    p_sys = sys;
    if (!detailed) {
        if (cpu > p_cpu) atomic_fetch_add_explicit(&g_cum_sub_cpu_ns, cpu - p_cpu, memory_order_relaxed);
        if (ins > p_ins) atomic_fetch_add_explicit(&g_cum_sub_instr, ins - p_ins, memory_order_relaxed);
        if (cyc > p_cyc) atomic_fetch_add_explicit(&g_cum_sub_cyc, cyc - p_cyc, memory_order_relaxed);
        p_cpu = cpu; p_ins = ins; p_cyc = cyc;
    } else {
        p_cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        thr_counts(&p_ins, &p_cyc);
    }
}
static void *nq_worker(void *unused) {
    (void)unused; pthread_setname_np("NVN queue replay"); { void mtl_pc_claim(void); mtl_pc_claim(); }   // its address-to-pool cache needs no thread-local lookup (nvn_mtl.m pc_tab)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE,0);
    void *rt=nvn_rt_join("queue replay thread");   // it carries the frame's submissions: it declares the frame's deadline too (hle_nvn.c rt_tick)
    uint64_t frame=UINT64_MAX;
    for(;;) {
        pthread_mutex_lock(&nq_mu); nq_queue *q=NULL; nq_node *n=NULL; nq_job *j=NULL;
        for(;;) {
        scan_again:;
            if(nq_test_held) { pthread_cond_wait(&nq_cv,&nq_mu); continue; }
            int mapped_event_wait=0, gpu_event_wait=0, open_job=0;
            for(q=nq_queues;q;q=q->next) {
                j=q->first; if(!j) continue; n=j->first;
                if(!n && j->open) { open_job=1; continue; }   // a streamed submission still being copied: its next node is not published yet
                if(!n) { nq_publish(j->receipt,q->physical); q->first=j->next; if(!q->first) q->last=NULL; nq_put(j->receipt);
                    pthread_mutex_unlock(&nq_mu); pthread_mutex_lock(&g_sub_mu); void *pool=objc_autoreleasePoolPush(); nq_job_free(j); objc_autoreleasePoolPop(pool); pthread_mutex_unlock(&g_sub_mu); pthread_mutex_lock(&nq_mu); goto scan_again; }
                if(n->kind==NQ_EVENT && n->event) {
                    uint64_t predecessor=nq_event_pending(n->event);
                    if(!n->waiting) n->event_predecessor=predecessor;
                    // The queued GPU write satisfies the wait: the GPU runs this continuation after it (nq_event_write). Ocarina of Time waits on about 25 events a frame; each wait
                    // for the writer's completion left the GPU idle while the host encoded the next submission, 2 ms of its 14.5 ms frame, which its dynamic resolution read as work
                    nq_event_write *pw=nq_event_write_of(n->event), *queued=!nq_event_landed(pw) ? pw : NULL;
                    // The writer's fence goes with the wait (q->physical below): a fence right behind it waits for the writer
                    if(queued && queued->exact && nq_predicate(queued->value,n->mode,n->value)) { n->wait_fence=queued->fence; break; }
                    if(!nq_event_landed(pw) || !nq_predicate(atomic_load_explicit((_Atomic uint32_t *)n->event,memory_order_acquire),n->mode,n->value)) {
                        // A queue held more than 5 s by one event wait: what it waits for, since the game's own GPU watchdog acts on the fences behind it (PRAGMATA aborts after 15 s)
                        uint64_t t=now_ns(); if(!n->wait_since) n->wait_since=t;
                        else if(t-n->wait_since>5000000000ull && !n->wait_said) { static _Atomic int said; n->wait_said=1; if(atomic_load(&said)<8 && atomic_fetch_add(&said,1)<8)   /* r161 (02-4) */
                            LOG("[RED] queue %llu: an event wait has held it %.1f s: word %p is %#x, waiting for %s %#x; a GPU write of it is %s",(unsigned long long)q->serial,(t-n->wait_since)/1e9,(void *)n->event,
                                atomic_load_explicit((_Atomic uint32_t *)n->event,memory_order_acquire),n->mode==0?"equal to":"at least",n->value,!nq_event_landed(pw)?"queued, not completed":"not queued"); }
                        n->waiting=1; mapped_event_wait=1; if(!nq_event_landed(pw)) gpu_event_wait=1; continue; }
                }
                if(n->kind==NQ_SYNC) {
                    nq_receipt *pending=(n->receipt && !n->receipt->published)?n->receipt:(n->next_receipt && !n->next_receipt->published)?n->next_receipt:NULL;
                    if(pending) {
                        uint64_t t=now_ns(); if(!n->wait_since) n->wait_since=t;
                        else if(t-n->wait_since>5000000000ull && !n->wait_said) { static _Atomic int said; n->wait_said=1; if(atomic_load(&said)<8 && atomic_fetch_add(&said,1)<8)   /* r161 (02-4) */
                            LOG("[RED] queue %llu: a sync wait has held it %.1f s: the fence it waits for (receipt %p) is not published yet",(unsigned long long)q->serial,(t-n->wait_since)/1e9,(void *)pending); }
                        continue; }
                    // Targets are immutable snapshots. One Metal queue orders an encoded producer before this continuation. A sync not yet fenced when the wait was submitted
                    // (wait_kind 0) is a snapshot of nothing to wait for, and the wait passes. Sparking! ZERO, on one NVN queue, waits on a sync before that queue's own first
                    // fence of it at its first load, which runs on the console; parked here, the fence behind the wait never published and its SyncWait stalled the game (#1808)
                }
                break;
            }
            if(q) { nq_parked_cpu=0; break; }
            // NVN events can also be changed by plain stores through mapped pool memory.
            // A bounded notification poll only while such a word is awaited complements API/callback wakes.
            if(mapped_event_wait) {
                if(!gpu_event_wait && !open_job && !nq_parked_cpu) { nq_parked_cpu=1; pthread_cond_broadcast(&nq_cv); }
                struct timespec tick={0,1000000}; pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&tick);
                nq_parked_cpu=0;
            }
            else { nq_parked_cpu=0; pthread_cond_wait(&nq_cv,&nq_mu); }
        }
        j->first=n->next; if(!j->first) j->last=NULL;
        // Round-robin ready queues: a continually fed independent producer cannot starve another queue.
        if(q->next) { if(q->prev) q->prev->next=q->next; else nq_queues=q->next; q->next->prev=q->prev; q->prev=nq_queues_tail; q->next=NULL; if(nq_queues_tail) nq_queues_tail->next=q; nq_queues_tail=q; }   /* r149 (03-3): doble enlace, mover al final O(1) */
        uint64_t wait_phys=0, wait_copy=0;
        unsigned nkind = n->kind;   /* r176 (02-9): n->kind releido en cada rama del nodo listo, por nodo de cola */
        int gl_fence = nkind == NQ_SYNC && n->wait_kind == NVN_SYNC_GL;
        int wait_gl = gl_fence && !dm_gl_wait_serial(n->wait_fence, 0);
        if(nkind==NQ_SYNC || nkind==NQ_EVENT) {
            if(nkind==NQ_SYNC && n->wait_present && n->receipt) { wait_phys=n->receipt->present; wait_copy=n->receipt->copy; }
            uint64_t f=n->wait_fence;
            if(n->receipt && n->receipt->fence>f) f=n->receipt->fence;
            if(n->next_receipt && n->next_receipt->fence>f) f=n->next_receipt->fence;
            if(!gl_fence && f>q->physical) q->physical=f;
        }
        if((nkind==NQ_SYNC || nkind==NQ_EVENT) && n->wait_since) q->wait_passed=guest_ns();   // the GPU could not start what follows before this either; r176 (02-9)
        if(nkind==NQ_FENCE) nq_publish(n->receipt,q->physical);
        pthread_mutex_unlock(&nq_mu);
        if(wait_phys || wait_copy) mtl_present_wait_texture(wait_phys,wait_copy);
        uint64_t fence=0, present=0, copy=0;
        nq_node *b_head=n, *b_tail=n; n->next=NULL;
        nq_job *j_head=NULL, *j_tail=NULL;
        if(nkind==NQ_COMMANDS || nkind==NQ_PRESENT || wait_gl) {   /* r176 (02-9) */
            nvn_rt_tick(rt);
            dm_host_mutex_lock(&g_sub_mu); void *pool=objc_autoreleasePoolPush();
            if(!atomic_load_explicit(&nq_prepared,memory_order_acquire)) { dm_host_work++; mtl_prepare(); dm_host_work--; atomic_store_explicit(&nq_prepared,1,memory_order_release); }
            gfx_enter(); nq_cost cost=nq_cost_begin();
            if(frame!=j->frame) { frame=j->frame; mtl_set_frame(frame); nq_worker_sample_frame(cost.detailed); }
            mtl_queue_activate(q->serial); mtl_set_queue_origin_lower_left(q->origin);
            if (wait_gl) {
                mtl_wait_gl_event(dm_gl_event(), n->wait_fence);
                mtl_sub_begin();
                mtl_exec_rest(NULL, 0);
                fence = mtl_sub_commit();
            } else if(nkind==NQ_COMMANDS) {   /* r176 (02-9) */
                // Coalesce consecutive already-queued NQ_COMMANDS nodes on the same queue and frame into one Metal
                // submission so games that submit one draw per nvnQueueSubmitCommands (e.g. Wii U GX2 ports like
                // Pikmin 3 Deluxe, ~1,850 submits/frame) keep a single open render pass instead of splitting and
                // reloading/storing attachments on every submit.
                /* r123 (03-8): la presencia de la env apagaba la
                 * coalescencia para siempre, incluso con una spec
                 * malformada o tras capturar el frame. Lo que
                 * importa es si la captura sigue activa. */
                int cap_on = nvn_cap_enabled();
                uint64_t handle=(uintptr_t)n->bytes;
                nvn_cap_submit(1,&handle);
                mtl_sub_begin(); mtl_sub_ready(j->submitted>q->wait_passed?j->submitted:q->wait_passed); nvn_ft_poll();
                uint64_t sub_rg = mtl_reg_gen_now(); mtl_sub_set_reg_gen(sub_rg);
                mtl_exec_rest(NULL,0);
                for (nq_node *cur = n; ; ) {
                    mtl_ubq_set(cur->ubq); mtl_b2tq_set(cur->b2tq, cur->bytes); mtl_sbq_set(cur->sbq);
                    mtl_exec(cur->bytes);
                    mtl_sbq_set(NULL); mtl_b2tq_set(NULL, NULL); mtl_ubq_set(NULL);
                    if (cap_on || cur->signal_count || !mtl_sub_can_coalesce(cur->wreceipt != NULL)) break;
                    nq_node *nx = NULL;
                    pthread_mutex_lock(&nq_mu);
                    int fenced = 0;
                    while (q->first && !q->first->first && !q->first->open) {
                        nq_job *ej = q->first; q->first = ej->next; if (!q->first) q->last = NULL;
                        if (ej->receipt->fenced) fenced = 1;
                        ej->next = NULL; if (j_tail) j_tail->next = ej; else j_head = ej; j_tail = ej;
                    }
                    int other_ready = 0;
                    for (nq_queue *oq = nq_queues; oq; oq = oq->next) if (oq != q && oq->first && oq->first->first) { other_ready = 1; break; }
                    if (!fenced && !nq_test_held && !other_ready && q->first && q->first->first && q->first->first->kind == NQ_COMMANDS && q->first->frame == frame) {
                        nx = q->first->first; q->first->first = nx->next; if (!q->first->first) q->first->last = NULL;
                        nx->next = NULL; b_tail->next = nx; b_tail = nx;
                    }
                    pthread_mutex_unlock(&nq_mu);
                    if (!nx) break;
                    mtl_sub_coalesce_step();
                    if (nx->submit_rg > sub_rg) { sub_rg = mtl_reg_gen_now(); mtl_sub_set_reg_gen(sub_rg); }
                    cur = nx;
                }
                fence=mtl_sub_commit();
                mtl_sub_set_reg_gen(0);
            } else {
                nvn_cap_present(&n->texture,n->crop);
                present=mtl_present(&n->texture,n->period,n->crop,n->present_flags,&copy); mtl_tex_unpin(n->texture.serial);
                { void dm_vi_frame_ticket(uint64_t,uint64_t); dm_vi_frame_ticket(j->frame+1,present); }
            }
            nq_cost_end(cost); gfx_leave(); objc_autoreleasePoolPop(pool); pthread_mutex_unlock(&g_sub_mu);
        }
        for (nq_node *cur = b_head; cur; cur = cur->next) {
            if(cur->ubq) { mtl_ubq_release(cur->ubq, fence); cur->ubq=NULL; }
            if(cur->b2tq) { mtl_b2tq_release(cur->b2tq, fence); cur->b2tq=NULL; }
            if(cur->sbq) { mtl_sbq_release(cur->sbq, fence); cur->sbq=NULL; }
        }
        pthread_mutex_lock(&nq_mu);
        if(nkind==NQ_PRESENT) { q->present=present; q->copy=copy; j->receipt->present=present; j->receipt->copy=copy; }   /* r176 (02-9) */
        if(fence) q->physical=fence;
        for (nq_node *cur = b_head, *nx; cur; cur = nx) {
            nx = cur->next;
            if(cur->pending_wait) atomic_fetch_sub_explicit(&nq_pending_events,1,memory_order_release);
            if(cur->wreceipt) { nq_publish(cur->wreceipt,q->physical); nq_put(cur->wreceipt); cur->wreceipt=NULL; }
            if(fence) for(unsigned i=0;i<cur->signal_count;i++) nq_event_issued(cur->signals[i].event,fence,cur->signals[i].mode,cur->signals[i].value);
            if(cur->receipt) nq_put(cur->receipt);
            if(cur->next_receipt) nq_put(cur->next_receipt);
            free(cur->signals); nq_buf_give_locked(cur->bytes, cur->capacity); free(cur);
        }
        while (q->first && !q->first->first && !q->first->open) {
            nq_job *ej = q->first; q->first = ej->next; if (!q->first) q->last = NULL;
            ej->next = NULL; if (j_tail) j_tail->next = ej; else j_head = ej; j_tail = ej;
        }
        for (nq_job *ej = j_head; ej; ej = ej->next) { nq_publish(ej->receipt, q->physical); nq_put(ej->receipt); }
        pthread_cond_broadcast(&nq_cv); pthread_mutex_unlock(&nq_mu);
        if (j_head) {
            pthread_mutex_lock(&g_sub_mu); void *pool=objc_autoreleasePoolPush();
            for (nq_job *ej = j_head, *nx; ej; ej = nx) { nx = ej->next; nq_job_free(ej); }
            objc_autoreleasePoolPop(pool); pthread_mutex_unlock(&g_sub_mu);
        }
    }
    return NULL;
}
static void nq_start(void) { pthread_t t; if(pthread_create(&t,NULL,nq_worker,NULL)) die("NVN queue worker failed"); if(pthread_detach(t)) LOG("[RED] queue: the worker thread could not be detached; it runs, its exit state is kept"); }   /* r200 (03-8): detach sin comprobar */
// Only the producer touches the staged list. The worker takes nodes from first / last.
static void nq_sink_clean(nq_job *j) {   /* deja el sumidero listo para reusar, conservando sus buffers */
    nq_node *n=&j->sink; uint8_t *bytes=n->bytes; size_t cap=n->capacity; nq_signal *sig=n->signals;
    if(n->ubq) mtl_ubq_release(n->ubq,0);
    if(n->b2tq) mtl_b2tq_release(n->b2tq,0);
    if(n->sbq) mtl_sbq_release(n->sbq,0);
    if(n->receipt) nq_put(n->receipt);
    if(n->next_receipt) nq_put(n->next_receipt);
    if(n->wreceipt) { pthread_mutex_lock(&nq_mu); nq_publish(n->wreceipt,0); pthread_mutex_unlock(&nq_mu); nq_put(n->wreceipt); }
    memset(n,0,sizeof *n); n->bytes=bytes; n->capacity=cap; n->signals=sig;
}
static nq_node *nq_append(nq_job *j,unsigned kind) {
    nq_node *n=calloc(1,sizeof *n);
    if(!n) {   /* r149 (03-1): nodo sumidero no enlazado: ese wait/fence/present/comandos se pierde, sin die() */
        static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para un nodo; ese tramo de la submission se descarta");
        nq_sink_clean(j); n=&j->sink; n->kind=kind; n->vis_last_off=SIZE_MAX;
        j->waits|=kind==NQ_EVENT || kind==NQ_SYNC;
        return n;
    }
    n->kind=kind;
    n->vis_last_off=SIZE_MAX;
    if(kind==NQ_COMMANDS) nq_buf_take(n);
    if(j->staged_last) j->staged_last->next=n; else j->staged_first=n;
    j->staged_last=n;
    j->waits|=kind==NQ_EVENT || kind==NQ_SYNC;
    return n;
}
// Under nq_mu at a wait/fence boundary or at end of input: snapshot the syncs in
// command order before the worker can take any of these completed nodes.
static void nq_publish_staged(nq_job *j) {
    if(!j->staged_first) return;
    uint64_t pub_rg = mtl_reg_gen_now();
    for(nq_node *n=j->staged_first;n;n=n->next) {
        if(n->kind==NQ_COMMANDS) n->submit_rg=pub_rg;
        if(n->sync_source) {
            if(n->kind==NQ_FENCE) nq_set_sync((sync_t *)n->sync_source,n->receipt);
            else nq_snapshot_sync(n,n->sync_source);
            n->sync_source=NULL;
        }
        if(n->kind==NQ_EVENT || (n->kind==NQ_SYNC && n->wait_kind==NVN_SYNC_GL)) {
            n->pending_wait=1; atomic_fetch_add_explicit(&nq_pending_events,1,memory_order_release);
        }
    }
    if(j->last) j->last->next=j->staged_first; else j->first=j->staged_first;
    j->last=j->staged_last;
    j->staged_first=j->staged_last=NULL;
    nq_parked_cpu=0;
}
// Grow geometrically so flattening a large submission does not reallocate its command records at every page.
static __attribute__((noinline, cold)) void nq_grow(nq_node *n, size_t want) {
    size_t cap = n->capacity <= SIZE_MAX / 2 ? 2 * n->capacity : want;
    cap = cap < want ? want : cap;
    if (cap < 4096) cap = 4096;
    void *grown = realloc(n->bytes, cap);
    if (!grown) {   /* r149 (03-1): el nodo queda marcado y lo que sigue se descarta; lo ya copiado se ejecuta */
        n->oom=1; static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para los comandos de un nodo; el resto del nodo se descarta"); return; }
    n->bytes = grown;
    n->capacity = cap;
}
static inline void nq_reserve(nq_node *n, size_t extra) {
    if (__builtin_expect(extra > SIZE_MAX - n->length, 0)) { n->oom=1; return; }   /* r149 (03-1) */
    size_t want = n->length + extra;
    if (__builtin_expect(want > n->capacity, 0)) nq_grow(n, want);
}
static inline void nq_bytes(nq_node *n, const void *bytes, size_t length) {
    if(n->oom) return;   /* r149 (03-1) */
    nq_reserve(n, length);
    if(n->oom) return;
    memcpy(n->bytes + n->length, bytes, length);
    n->length += length;
}
// Ops that need special handling in nq_record_one (control-flow rejection, wait/fence node cuts, event signals, AS descriptor snapshots, or CAP_K_PROG/CAP_K_TEX object snapshotting in cap_rec_fields).
// All other canonical ops carry no snapshotted objects and can be copied in bulk during nq_flatten.
_Static_assert(OP_COUNT_ == 66, "nvn_queue.inc: update NQ_SPECIAL_MASK for new ops");
static const uint64_t NQ_SPECIAL_MASK =
    (1ull << OP_END) | (1ull << OP_JUMP) | (1ull << OP_CALL) |
    (1ull << OP_WAIT_EVENT) | (1ull << OP_WAIT_SYNC) | (1ull << OP_FENCE_SYNC) |
    (1ull << OP_SIGNAL_EVENT) |
    (1ull << OP_AS_BUILD) | (1ull << OP_AS_COPY) | (1ull << OP_BIND_AS) | (1ull << OP_RT_DISPATCH) |
    (1ull << OP_SET_RT) | (1ull << OP_BIND_PROGRAM) |
    (1ull << OP_COPY_B2T) | (1ull << OP_COPY_T2B) | (1ull << OP_COPY_T2T) |
    (1ull << OP_CLEAR_TEX) | (1ull << OP_DLSS);
static inline int nq_is_plain_op(uint32_t op) {
    return op < 64 ? !((NQ_SPECIAL_MASK >> op) & 1u) : (op == OP_DEPTH_BOUNDS || op == OP_REPORT_VALUE);
}
static void nq_signal_add(nq_node *n,nq_signal s) {
    if(n->oom) return;   /* r149 (03-1): el record se descarto; no seguir una senal que no se ejecutara */
    if(n->signal_count>=(1u<<28)) { static _Atomic int said; if(!atomic_load(&said) && !atomic_exchange(&said,1)) LOG("[RED] queue: demasiadas senales en un nodo; el resto no se sigue"); return; }
    if(!(n->signal_count&(n->signal_count-1))) {
        nq_signal *grown=realloc(n->signals,(n->signal_count?2*(size_t)n->signal_count:1)*sizeof *n->signals);
        if(!grown) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para las senales de un nodo; esa senal no se sigue"); return; }   /* r149 (03-1): antes die() y el realloc fallido perdia el puntero */
        n->signals=grown;
    }
    n->signals[n->signal_count++]=s;
}
static void nq_end(nq_job *j) { if(j->staged_last && j->staged_last->kind==NQ_COMMANDS && !j->staged_last->closed) { op_hdr end={OP_END,8}; nq_bytes(j->staged_last,&end,8); if(j->staged_last->ubq) mtl_ubq_seal(j->staged_last->ubq); if(j->staged_last->b2tq) mtl_b2tq_seal(j->staged_last->b2tq); if(j->staged_last->sbq) mtl_sbq_seal(j->staged_last->sbq); j->staged_last->closed=1; } }
static inline void nq_ubq_rec(nq_node *n, const uint8_t *p, op_hdr h) {
    uint64_t addr, size;
    if (h.op == OP_BIND_UBO_SMALL && h.size >= 8 + sizeof(p_bind_ubo_small)) {
        p_bind_ubo_small b; memcpy(&b, p + 8, sizeof b); addr = b.addr; size = b.size;
    } else if (h.op == OP_BIND_UBO && h.size >= 8 + sizeof(p_bind_buf)) {
        p_bind_buf b; memcpy(&b, p + 8, sizeof b); addr = b.addr; size = b.size;
    } else return;
    if (!addr || !size || size > 4096) return;
    if (!n->ubq && !(n->ubq = mtl_ubq_begin())) return;
    mtl_ubq_take(n->ubq, addr, size);
}
static const uint64_t NQ_WRITE_MASK =
    (1ull << OP_COPY_B2B) | (1ull << OP_CLEAR_BUF) | (1ull << OP_UPDATE_UB) |
    (1ull << OP_REPORT_COUNTER) | (1ull << OP_TF_BIND) |
    (1ull << OP_BIND_SSBO) | (1ull << OP_DISPATCH);
static const uint64_t NQ_VIS_MASK = (1ull << OP_RESET_COUNTER) | (1ull << OP_REPORT_COUNTER);
static inline int nq_is_write_op(uint32_t op) {
    return op < 64 ? (int)((NQ_WRITE_MASK >> op) & 1u) : (op == OP_REPORT_VALUE);
}
// Pre-link consecutive NVN_COUNTER_TYPE_SAMPLES_PASSED reset/report ops inside one flattened NQ_COMMANDS buffer using bits 62..63 of
// the flattened copy's uint64_t type field: 1 = next in this node is RESET (g_vis_need = 0), 2 = next is REPORT (g_vis_need = 1),
// 0 = last in node / unlinked (replay falls back to vis_need_scan across g_rest).
static inline void nq_vis_link(nq_node *n, uint32_t op, size_t off) {
    if (n->oom || off + 16 > n->length) { n->vis_last_off = SIZE_MAX; return; }   /* r149 (03-1): el record no llego al nodo */
    if (n->vis_last_off != SIZE_MAX && n->vis_last_off + 16 <= n->length) {
        uint64_t prev_t;
        memcpy(&prev_t, n->bytes + n->vis_last_off + 8, 8);
        prev_t = (prev_t & ~(3ull << 62)) | ((uint64_t)(op == OP_REPORT_COUNTER ? 2u : 1u) << 62);
        memcpy(n->bytes + n->vis_last_off + 8, &prev_t, 8);
    }
    n->vis_last_off = off;
}
// A write belongs to the node (Metal command buffer) that performs it, not to the whole submission: a reader waits for that node's commit and
// its fence, not for the job's last node. Donkey Kong Bananza reads back a buffer its GPU wrote every frame (readSelectedCells, #4049): with
// the job's receipt each read waited 8-11 ms for the rest of the writer's submission to be translated and 4-5 ms for it to run, with the
// node's 3-5 ms and about 1 ms. Only the producer touches the open node, so its receipt is made and referenced here without the lock.
static void nq_write_add(nq_job *j, nq_node *n, uint64_t addr, uint64_t size) {
    if (!addr || !n) return;
    uint64_t lo = addr, hi;
    if (size) {
        hi = size > UINT64_MAX - lo ? UINT64_MAX : lo + size;
    } else {
        uint64_t plo = 0, phi = 0;
        hi = (mtl_pool_span(lo, &plo, &phi) && phi > lo) ? phi : UINT64_MAX;
    }
    if (hi <= lo) return;
    if (!n->wreceipt) n->wreceipt = nq_new();
    /* r176 (02-10): j->nwrites/j->writes[i] y n->wreceipt releidos
     * en el barrido hacia atras, por rango de escritura anotado;
     * el realloc de abajo sigue con los campos de j. */
    unsigned jn = j->nwrites; nq_range *jw = j->writes; nq_receipt *wr = n->wreceipt;
    if (jn) {
        nq_range *last = &jw[jn - 1];
        if (last->r == wr && lo <= last->hi && last->lo <= hi) {
            if (lo < last->lo) last->lo = lo;
            if (hi > last->hi) last->hi = hi;
            return;
        }
    }
    for (unsigned i = jn; i-- > 0; ) { nq_range *e = &jw[i];
        if (e->r != wr) break;   // earlier entries belong to previous closed nodes' receipts
        if (e->lo <= lo && e->hi >= hi) return;
        if (lo <= e->hi && e->lo <= hi) {
            if (lo < e->lo) e->lo = lo;
            if (hi > e->hi) e->hi = hi;
            return;
        }
    }
    if (j->nwrites == j->cwrites) {
        /* r160 (02-7): doblados unsigned sin guarda en la cola;
         * envolver dejaba capacidad corta y la insercion
         * escribia fuera. Sin sitio: el rango no se sigue. */
        if (j->cwrites > UINT_MAX / 2) { static _Atomic int said; if (!atomic_load(&said) && !atomic_exchange(&said, 1)) LOG("[RED] queue: sin memoria para los rangos de escritura; ese rango no se sigue"); return; }
        unsigned nc = j->cwrites ? j->cwrites * 2 : 8;
        nq_range *nw = realloc(j->writes, (size_t)nc * sizeof *nw);
        if (!nw) { static _Atomic int said; if (!atomic_load(&said) && !atomic_exchange(&said, 1)) LOG("[RED] queue: sin memoria para los rangos de escritura; ese rango no se sigue"); return; }   /* r146 (03-6) */
        j->writes = nw; j->cwrites = nc;
    }
    wr->refs++;   /* r176 (02-10) */
    j->writes[j->nwrites++] = (nq_range){lo, hi, wr};
}
static void nq_writes_prune_locked(uint64_t done) {
    unsigned i = 0;
    while (i < nq_writes_len) {
        nq_receipt *r = nq_writes[i].receipt;
        if (r->published && r->fence <= done) {
            nq_put(r);
            nq_writes[i] = nq_writes[--nq_writes_len];
        } else i++;
    }
    atomic_store_explicit(&nq_writes_n, nq_writes_len, memory_order_release);
}
static void nq_writes_publish_locked(nq_job *j) {
    unsigned jn = j->nwrites;   /* r175 (02-10): j->nwrites/j->writes releidos en cada cota y bucle al publicar, por submission */
    if (!jn) return;
    nq_writes_prune_locked(mtl_completed_fence());
    if (jn > UINT_MAX - nq_writes_len || nq_writes_len + jn > nq_writes_cap) {   /* r160 (02-7): la suma tambien envolvia */
        unsigned need = jn > UINT_MAX - nq_writes_len ? UINT_MAX : nq_writes_len + jn;
        unsigned nc = nq_writes_cap ? nq_writes_cap : 32;
        while (nc < need) { if (nc > UINT_MAX / 2) { nc = need; break; } nc *= 2; }
        nq_write *nw = realloc(nq_writes, (size_t)nc * sizeof *nw);
        if (!nw) {   /* r146 (03-6): sin publicar; las referencias de los rangos se sueltan aqui */
            static _Atomic int said; if (!atomic_load(&said) && !atomic_exchange(&said, 1)) LOG("[RED] queue: sin memoria para la tabla de escrituras; esos rangos no se siguen");
            for (unsigned i = 0; i < jn; i++) nq_put(j->writes[i].r);   /* r175 (02-10) */
            free(j->writes); j->writes = NULL; j->nwrites = j->cwrites = 0;
            return;
        }
        nq_writes = nw; nq_writes_cap = nc;
    }
    nq_range *jw = j->writes;   /* r175 (02-10) */
    for (unsigned i = 0; i < jn; i++)   // the range's reference to its node's receipt moves to the table
        nq_writes[nq_writes_len++] = (nq_write){jw[i].lo, jw[i].hi, jw[i].r};
    atomic_store_explicit(&nq_writes_n, nq_writes_len, memory_order_release);
    free(j->writes); j->writes = NULL; j->nwrites = j->cwrites = 0;
}
static inline void nq_track_rec(nq_job *j, nq_node *n, const uint8_t *p, op_hdr h, int sbq, int track_w) {
    if (h.op == OP_BIND_SSBO) {
        if (!j->cs || h.size < 8 + sizeof(p_bind_buf)) return;
        p_bind_buf b; memcpy(&b, p + 8, sizeof b);
        if (b.stage == 5 && (unsigned)b.index < 16) {
            unsigned bidx = (unsigned)b.index; uint16_t bbit = (uint16_t)(1u << bidx);   /* r166 (02-1): b.index y 1u<<index repetidos por bind */
            j->cs->ssbo[bidx] = b;
            if (b.addr) j->cs->ssbo_bound |= bbit;
            else j->cs->ssbo_bound &= (uint16_t)~bbit;
        }
    } else if (h.op == OP_DISPATCH) {
        if (!j->cs || h.size < 8 + sizeof(p_dispatch)) return;
        p_dispatch dp; memcpy(&dp, p + 8, sizeof dp);
        if (!dp.ind && (!dp.x || !dp.y || !dp.z)) return;
        if (!j->cs->ssbo_bound) return;
        int do_sbq = sbq && !j->waits;
        if (!do_sbq && !track_w) return;
        uint32_t ro = 0, wr = 0;
        mtl_cs_sb_masks(j->cs->prog, &ro, &wr);
        if (do_sbq) {
            for (uint32_t m = ro & j->cs->ssbo_bound; m; m &= m - 1) {
                const p_bind_buf *b = &j->cs->ssbo[__builtin_ctz(m)];
                if (!b->addr || !b->size) continue;
                if (!n->sbq && !(n->sbq = mtl_sbq_begin())) break;
                mtl_sbq_take(n->sbq, b->addr, b->size);
            }
        }
        if (track_w) {
            for (uint32_t wm = (uint32_t)j->cs->ssbo_bound & wr; wm; wm &= wm - 1) {
                const p_bind_buf *b = &j->cs->ssbo[__builtin_ctz(wm)];
                if (b->addr) nq_write_add(j, n, b->addr, b->size);
            }
        }
    } else if (!track_w) {
        return;
    } else if (h.op == OP_COPY_B2B) {
        if (h.size < 32) return;
        uint64_t dst, sz; memcpy(&dst, p + 16, 8); memcpy(&sz, p + 24, 8);
        if (sz) nq_write_add(j, n, dst, sz);
    } else if (h.op == OP_CLEAR_BUF) {
        if (h.size < 8 + sizeof(p_clear_buf)) return;
        p_clear_buf cb; memcpy(&cb, p + 8, sizeof cb);
        if (cb.size) nq_write_add(j, n, cb.addr, cb.size);
    } else if (h.op == OP_UPDATE_UB) {
        if (h.size < 24) return;
        uint64_t dst, sz; memcpy(&dst, p + 8, 8); memcpy(&sz, p + 16, 8);
        if (sz) nq_write_add(j, n, dst, sz);
    } else if (h.op == OP_REPORT_COUNTER) {
        if (h.size < 24) return;
        uint64_t dst; memcpy(&dst, p + 16, 8);
        nq_write_add(j, n, dst, 16);
    } else if (h.op == OP_REPORT_VALUE) {
        if (h.size < 8 + sizeof(p_report_value)) return;
        p_report_value rv; memcpy(&rv, p + 8, sizeof rv);
        nq_write_add(j, n, rv.addr, 16);
    } else if (h.op == OP_TF_BIND) {
        if (h.size < 8 + sizeof(p_tf_bind)) return;
        p_tf_bind tf; memcpy(&tf, p + 8, sizeof tf);
        if (tf.addr) nq_write_add(j, n, tf.addr, tf.size);
    }
}
// One record of a recording, copied into the job (its object pointers snapshotted); waits and fences cut the job. A signal does not: its value is published when the commands
// it is among complete (mtl_sub_event), and a wait on it is ordered by that value or, while it is in flight, by the fence of those commands (nq_event_write), so the node keeps
// every signal it records. Each node is a Metal command buffer of its own, so a cut ends the open render pass: BioShock Infinite signals an event per occlusion query, and a cut
// at each took its title screen from 88 to 189 passes a frame and from 734 MB to 2.58 GB of attachment loads (issue #2112)
/* r144 (03-3): record especial truncado/forjado en la cmdmem guest:
 * se descarta con linea roja acotada, no die() ni lectura pasado el
 * record (los campos se leian de a/a+8/a+12 antes del walk). */
static void nq_bad_record(uint32_t op,uint32_t size) {
    static _Atomic unsigned said;
    if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8)
        LOG("[RED] queue: record op %u de %u bytes truncado o forjado, descartado",op,size);
}
static void nq_record_one(nq_job *j,const uint8_t *p,op_hdr h) {
    const uint8_t *a=p+8;
    uint32_t op=h.op, size=h.size;   /* r166 (02-2): h.op/h.size recomparados en cada rama por record */
    if(op==OP_END || op==OP_JUMP || op==OP_CALL) { nq_bad_record(op,size); return; }
    if((op==OP_WAIT_EVENT && size<24) || ((op==OP_WAIT_SYNC || op==OP_FENCE_SYNC) && size<16) ||
       (op==OP_SIGNAL_EVENT && size<24)) { nq_bad_record(op,size); return; }
    if(op==OP_WAIT_EVENT || op==OP_WAIT_SYNC || op==OP_FENCE_SYNC) {
        nq_end(j); nq_node *n=nq_append(j,op==OP_WAIT_EVENT?NQ_EVENT:op==OP_WAIT_SYNC?NQ_SYNC:NQ_FENCE);
        if(op==OP_WAIT_EVENT) { memcpy(&n->event,a,8); memcpy(&n->mode,a+8,4); memcpy(&n->value,a+12,4); }
        else { memcpy(&n->sync_source,a,8); if(op==OP_FENCE_SYNC) n->receipt=nq_new(); }
        if(j->open) {
            pthread_mutex_lock(&nq_mu);
            nq_publish_staged(j);
            pthread_cond_broadcast(&nq_cv);
            pthread_mutex_unlock(&nq_mu);
        }
    } else {
        nq_node *n=j->staged_last; if(!n || n->kind!=NQ_COMMANDS || n->closed) n=nq_append(j,NQ_COMMANDS);
        size_t offset=n->length; nq_bytes(n,p,size);   /* r166 (02-2) */
        if(n->oom || n->length<offset+size) { n->length=offset; return; }   /* r149 (03-1): record descartado por OOM, sin die() */
        uint8_t *rec=n->bytes+offset+8;   /* r166 (02-2): n->bytes+offset+8 rehecho por rama; nq_bytes pudo realojar, se lee tras el */
        if(op==OP_AS_BUILD) {
            if(size<8+sizeof(p_as_build)) { n->length=offset; nq_bad_record(op,size); return; }   /* r144 (03-3) */
            nq_as_snapshot(j,(p_as_build *)rec);
        }
        if(!cap_rec_fields(op,rec,size,&nq_snapshot_ops,j)) { n->length=offset; nq_bad_record(op,size); return; }   /* r144 (03-3): truncado/desconocido no tumba el host */
        if(op==OP_BIND_PROGRAM && j->cs) {
            const p_bind_program *b=(const p_bind_program *)rec;
            if(b->stages & 0x20) j->cs->prog = b->prog ? b->prog->serial : 0;
        }
        if(op==OP_COPY_B2T && !j->waits && mtl_b2t_snap_on() && offset<=UINT32_MAX) {
            const p_copy_b2t *copy=(const p_copy_b2t *)rec;
            if(!n->b2tq) n->b2tq=mtl_b2tq_begin();
            if(n->b2tq) mtl_b2tq_take(n->b2tq, copy, size, (uint32_t)offset);
        }
        if(op==OP_COPY_T2B && nq_invalidate_wait_on() && size>=8+sizeof(p_copy_b2t)) {
            const p_copy_b2t *c=(const p_copy_b2t *)rec;
            if(c->src) nq_write_add(j, n, c->src, 0);
        }
        if(op==OP_SIGNAL_EVENT) {
            nq_signal sig; memcpy(&sig.event,a,8); memcpy(&sig.mode,a+8,4); memcpy(&sig.value,a+12,4); nq_signal_add(n,sig);
        }
    }
}
// A handle is the recording's control list (nvn_obj.h ctl_e): its pieces of records, its links to more control memory. Calls were copied in when they were recorded.
// A piece runs what its command memory holds at submit, as the GPU runs a command set's bytes: the records that fit in it (nvn_piece_record). A game may record over a called
// recording before the list that calls it is submitted (docs/reference/nvn-objects.md, "A called recording recorded over before its caller is submitted")
static void nq_flatten(nq_job *j,const uint8_t *list) {
    const int ubq = mtl_ub_snap_mode() >= 2, sbq = j->cs && mtl_sb_snap_on(), track_w = nq_invalidate_wait_on();
    for(const uint8_t *e=list;;e+=8) {
        uint64_t v; memcpy(&v,e,8); unsigned k=ctl_kind(v);
        if(k==CTL_LINK) { e=ctl_addr(v)-8; continue; }
        if(k==CTL_SYNC) {
            uint8_t rec[16]; op_hdr h={ctl_len(v)==CTL_SYNC_WAIT ? OP_WAIT_SYNC : OP_FENCE_SYNC, 16};
            const void *s=ctl_addr(v);
            memcpy(rec,&h,8); memcpy(rec+8,&s,8);
            nq_record_one(j,rec,h);
            if(v&CTL_LAST) return;
            continue;
        }
        if(k!=CTL_CHUNK) { nq_bad_record(0xffffffffu,8); return; }   /* r144 (03-3): entrada de control forjada: fuera, sin die */
        const uint8_t *p=ctl_addr(v),*pe=p+ctl_chunk_bytes(v); op_hdr h;
        nq_node *cur = (j->staged_last && j->staged_last->kind == NQ_COMMANDS && !j->staged_last->closed) ? j->staged_last : NULL;
        for(int have = nvn_piece_record(list,v,p,pe,&h); have; ) {
            if(nq_is_plain_op(h.op)) {
                if(!cur) cur = nq_append(j, NQ_COMMANDS);
                const uint8_t *run = p;
                size_t run_base = cur->length;
                const int snap = ubq && !j->waits && !cur->oom;   /* r149 (03-1): nodo descartado, sin snapshots de lo que no se ejecuta */
                const uint64_t watch_mask = (snap ? ((1ull << OP_BIND_UBO_SMALL) | (1ull << OP_BIND_UBO)) : 0ull)
                                          | ((track_w || sbq) ? NQ_WRITE_MASK : 0ull) | NQ_VIS_MASK;
                struct { size_t off; uint32_t op; } vis_rec[64];
                unsigned nvis = 0;
                do {
                    if(__builtin_expect(h.op < 64 ? ((watch_mask >> h.op) & 1u) : (track_w && h.op == OP_REPORT_VALUE), 0)) {
                        if(snap && (h.op == OP_BIND_UBO_SMALL || h.op == OP_BIND_UBO)) nq_ubq_rec(cur, p, h);
                        else {
                            if((track_w || sbq) && nq_is_write_op(h.op)) nq_track_rec(j, cur, p, h, sbq, track_w);
                            if((h.op == OP_RESET_COUNTER || h.op == OP_REPORT_COUNTER) && h.size >= 16) {
                                uint64_t ctype; memcpy(&ctype, p + 8, 8);
                                if((ctype & ~(3ull << 62)) == NVN_COUNTER_TYPE_SAMPLES_PASSED) {
                                    if(nvis == 64) {
                                        nq_bytes(cur, run, (size_t)(p - run));
                                        for(unsigned vi = 0; vi < nvis; vi++) nq_vis_link(cur, vis_rec[vi].op, vis_rec[vi].off);
                                        nvis = 0; run = p; run_base = cur->length;
                                    }
                                    vis_rec[nvis].off = run_base + (size_t)(p - run);
                                    vis_rec[nvis].op = h.op;
                                    nvis++;
                                }
                            }
                        }
                    }
                    p += h.size;
                    have = nvn_piece_record(list,v,p,pe,&h);
                } while(have && nq_is_plain_op(h.op));
                nq_bytes(cur, run, (size_t)(p - run));
                for(unsigned vi = 0; vi < nvis; vi++) nq_vis_link(cur, vis_rec[vi].op, vis_rec[vi].off);
            } else if(rec_compact(h.op)) {
                if(!cur) cur = nq_append(j, NQ_COMMANDS);
                const int snap = ubq && !j->waits;
                uint8_t *base = cur->bytes, *dst = base ? base + cur->length : NULL, *dend = base ? base + cur->capacity : NULL;
                int compact_oom = cur->oom;   /* r149 (03-1) */
                do {
                    if(compact_oom) break;
                    if(__builtin_expect(!base || (size_t)(dend - dst) < REC_EXPAND_MAX, 0)) {
                        cur->length = base ? (size_t)(dst - base) : 0;
                        nq_reserve(cur, REC_EXPAND_MAX);
                        if(cur->oom) { compact_oom = 1; break; }
                        base = cur->bytes;
                        dst = base + cur->length; dend = base + cur->capacity;
                    }
                    uint32_t opc = h.op & 0xff;
                    int want_ubq = snap && (opc == OPC_UBO || (opc == OPC_BUFS && ((h.op >> 8) & 0x3f) == OP_BIND_UBO_SMALL));
                    int want_ssbo = (sbq || track_w) && opc == OPC_BUFS && ((h.op >> 8) & 0x3f) == OP_BIND_SSBO;
                    uint8_t *d0 = dst;
                    dst += rec_expand_h(h, p, dst);
                    if(want_ubq) for(uint8_t *q = d0; q + 8 <= dst; ) { op_hdr x; memcpy(&x, q, 8); if(x.size < 8) break; nq_ubq_rec(cur, q, x); q += x.size; }
                    else if(want_ssbo) for(uint8_t *q = d0; q + 8 <= dst; ) { op_hdr x; memcpy(&x, q, 8); if(x.size < 8) break; if(x.op == OP_BIND_SSBO) nq_track_rec(j, cur, q, x, sbq, track_w); q += x.size; }
                    p += h.size;
                    have = nvn_piece_record(list,v,p,pe,&h);
                } while(have && rec_compact(h.op));
                if(compact_oom) while(have && rec_compact(h.op)) { p += h.size; have = nvn_piece_record(list,v,p,pe,&h); }   /* r149 (03-1): saltar el resto compacto descartado */
                cur->length = base ? (size_t)(dst - base) : 0;
            } else {
                nq_record_one(j,p,h);
                p += h.size;
                cur = (j->staged_last && j->staged_last->kind == NQ_COMMANDS && !j->staged_last->closed) ? j->staged_last : NULL;
                have = nvn_piece_record(list,v,p,pe,&h);
            }
        }
        if(v&CTL_LAST) return;
    }
}
static void nq_enqueue(nq_queue *q,nq_job *j) { if(q->last) q->last->next=j; else q->first=j; q->last=j; nq_put(q->tail); q->tail=j->receipt; q->tail->refs++; nq_parked_cpu=0; pthread_cond_broadcast(&nq_cv); }
// Publish the job before copying so the worker can replay closed nodes while
// the game thread still owns the recording and copies its remaining commands.
void nvn_queue_submit(queue_t *q,int count,const uint64_t *handles) {
    if (!q || count < 0 || (count && !handles)) return;   /* r123 (03-8) */
    pthread_once(&nq_once,nq_start); nq_job *j=calloc(1,sizeof *j);
    if(!j) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para una submission; se descarta entera"); return; }   /* r149 (03-1) */
    j->receipt=nq_new();
    j->objects.klen=16; j->frame=dm_nvn_frame_count(); j->submitted=guest_ns();
    if (atomic_load_explicit(&nq_pending_events, memory_order_acquire)) j->waits = 1;   // an unresolved WaitEvent / GL sync ahead lets CPU/GL write uniforms before signaling
    // Once mtl_prepare() has completed, streaming submissions (DM_NVN_SUB_STREAM=1) skip g_sub_mu so the game thread
    // can enqueue and flatten commands concurrently with nq_worker instead of stalling behind Metal encoding.
    int stream=mtl_sub_stream_on();
    int need_lock=!stream || !atomic_load_explicit(&nq_prepared,memory_order_acquire);
    if(need_lock) dm_host_mutex_lock(&g_sub_mu);
    void *pool=objc_autoreleasePoolPush();
    if(need_lock) { dm_host_work++; mtl_prepare(); dm_host_work--; atomic_store_explicit(&nq_prepared,1,memory_order_release); }
    nq_cost cost=nq_cost_begin();
    if(stream) {
        j->open=1;
        pthread_mutex_lock(&nq_mu); nq_queue *nq=nq_get(q); j->cs=&nq->cs; nq_enqueue(nq,j); pthread_mutex_unlock(&nq_mu);
        if(need_lock) pthread_mutex_unlock(&g_sub_mu);
    } else {
        pthread_mutex_lock(&nq_mu); j->cs=&nq_get(q)->cs; pthread_mutex_unlock(&nq_mu);
    }
    for(int i=0;i<count;i++) nq_flatten(j,(const uint8_t *)(uintptr_t)handles[i]); nq_end(j);
    nq_cost_end(cost); objc_autoreleasePoolPop(pool);
    nvn_cap_queue(q->serial,j->waits);
    pthread_mutex_lock(&nq_mu); nq_writes_publish_locked(j); nq_publish_staged(j);
    if(stream) { j->open=0; pthread_cond_broadcast(&nq_cv); }
    else nq_enqueue(nq_get(q),j);
    pthread_mutex_unlock(&nq_mu);
    if(!stream) pthread_mutex_unlock(&g_sub_mu);
}
// The window retains this logical receipt until it reacquires or finalizes that image.
// Only replay turns it into a physical display ticket; present never waits on the guest thread.
uint64_t nvn_queue_present(queue_t *q,const tex_t *t,double period,const int crop[4],int origin_ll) {
    if (!q || !t) return 0;   /* r123 (03-8) */
    if (!(period >= 0)) period = 0;   /* NaN/negativo: sin pacing pedido */
    nvn_cap_queue(q->serial,0);
    pthread_once(&nq_once,nq_start); nq_job *j=calloc(1,sizeof *j);
    if(!j) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para un present; se descarta"); return 0; }   /* r149 (03-1) */
    j->receipt=nq_new(); j->frame=dm_nvn_frame_count(); { void mtl_present_recorded(uint64_t); mtl_present_recorded(j->frame); }   // the game's own present count, for the screen wait (nvn_mtl.m)
    nq_node *n=nq_append(j,NQ_PRESENT);
    n->texture=*t; mtl_tex_pin(t->serial); if(n==&j->sink) mtl_tex_unpin(t->serial);   /* r149 (03-1): present sumidero no se procesa ni despinea */
    n->period=period; if(crop) memcpy(n->crop,crop,sizeof n->crop);
    n->present_flags=(mtl_hdr_vi_answer() ? PRESENT_VI_HDR : 0) | (origin_ll ? PRESENT_ORIGIN_LL : 0);
    pthread_mutex_lock(&nq_mu); nq_publish_staged(j); j->receipt->refs++; uint64_t ticket=(uintptr_t)j->receipt;
    nq_enqueue(nq_get(q),j); pthread_mutex_unlock(&nq_mu); return ticket;
}
void nvn_queue_test_hold(int on) { pthread_mutex_lock(&nq_mu); nq_test_held=on; nq_parked_cpu=0; pthread_cond_broadcast(&nq_cv); pthread_mutex_unlock(&nq_mu); }
// What InvalidateMappedRange's wait costs the calling (game) thread, for the 300-frame summary:
// calls, calls that waited for a writer to be translated, calls that waited for the GPU to run it,
// nanoseconds in each wait, and the longest single call (reset at each read).
static _Atomic uint64_t nq_wr_calls, nq_wr_pub_n, nq_wr_gpu_n, nq_wr_pub_ns, nq_wr_gpu_ns, nq_wr_max_ns;
static void nq_wait_range_stats(uint64_t v[6]) {
    v[0] = atomic_load_explicit(&nq_wr_calls, memory_order_relaxed);
    v[1] = atomic_load_explicit(&nq_wr_pub_n, memory_order_relaxed);
    v[2] = atomic_load_explicit(&nq_wr_gpu_n, memory_order_relaxed);
    v[3] = atomic_load_explicit(&nq_wr_pub_ns, memory_order_relaxed);
    v[4] = atomic_load_explicit(&nq_wr_gpu_ns, memory_order_relaxed);
    v[5] = atomic_exchange_explicit(&nq_wr_max_ns, 0, memory_order_relaxed);
}
static void nq_wr_note_max(uint64_t ns) {
    uint64_t m = atomic_load_explicit(&nq_wr_max_ns, memory_order_relaxed);
    while (ns > m && !atomic_compare_exchange_weak_explicit(&nq_wr_max_ns, &m, ns, memory_order_relaxed, memory_order_relaxed)) {}
}
// Wait for any queued or in-flight GPU writes overlapping [lo, hi) so the CPU observes them
// after InvalidateMappedRange. Waits only on the specific writer receipts (never unrelated later
// work) and yields immediately if every non-empty queue is parked on an unsignaled CPU event.
static int nq_receipt_ptr_cmp(const void *a, const void *b) { uintptr_t x = (uintptr_t)*(nq_receipt *const *)a, y = (uintptr_t)*(nq_receipt *const *)b; return x < y ? -1 : x > y; }   /* r151 (03-9) */
void nvn_queue_wait_range(uint64_t lo, uint64_t hi) {
    if (!nq_invalidate_wait_on()) return;
    atomic_fetch_add_explicit(&nq_wr_calls, 1, memory_order_relaxed);
    if (hi <= lo || !atomic_load_explicit(&nq_writes_n, memory_order_acquire)) return;
    uint64_t t0 = now_ns();
    nq_receipt *need_buf[16];
    nq_receipt **need = need_buf;
    unsigned nneed = 0, cneed = 16;
    uint64_t maxf = 0;
    pthread_mutex_lock(&nq_mu);
    uint64_t done = mtl_completed_fence();
    nq_writes_prune_locked(done);
    for (unsigned i = 0; i < nq_writes_len; i++) {
        if (nq_writes[i].lo >= hi || lo >= nq_writes[i].hi) continue;
        nq_receipt *r = nq_writes[i].receipt;
        if (r->published) {
            if (r->fence > maxf) maxf = r->fence;
        } else {
            /* r151 (03-9): deduplicar escaneando need por escritor
             * era O(k^2) bajo nq_mu con k escritores sin publicar
             * solapando el rango (sin tope en nq_writes). Recoger
             * con refs y deduplicar ordenando tras el bucle. */
            if (nneed == cneed) {
                if (cneed > UINT_MAX / 2) { static _Atomic int said; if (!atomic_load(&said) && !atomic_exchange(&said, 1)) LOG("[RED] queue: sin memoria para recoger escritores; la espera cubre solo una parte"); break; }   /* r160 (02-7) */
                unsigned nc = cneed * 2;
                nq_receipt **nn = need == need_buf ? malloc((size_t)nc * sizeof *nn) : realloc(need, (size_t)nc * sizeof *nn);
                if (!nn) {   /* r146 (03-6): se espera a los ya recogidos; el resto no se sigue, no die() en InvalidateMappedRange guest */
                    static _Atomic int said; if (!atomic_load(&said) && !atomic_exchange(&said, 1)) LOG("[RED] queue: sin memoria para recoger escritores; la espera cubre solo una parte");
                    break;
                }
                if (need == need_buf) memcpy(nn, need_buf, nneed * sizeof *nn);
                need = nn; cneed = nc;
            }
            r->refs++;
            need[nneed++] = r;
        }
    }
    if (nneed > 1) {   /* r151 (03-9): ordenar y soltar refs duplicadas */
        qsort(need, nneed, sizeof *need, nq_receipt_ptr_cmp);
        unsigned w = 1;
        for (unsigned i = 1; i < nneed; i++) { if (need[i] == need[w - 1]) nq_put(need[i]); else need[w++] = need[i]; }
        nneed = w;
    }
    int aborted = 0;
    for (unsigned i = 0; i < nneed; i++) {
        nq_receipt *r = need[i];
        while (!r->published) {
            if (nq_parked_cpu && !nq_test_held) { aborted = 1; break; }
            pthread_cond_wait(&nq_cv, &nq_mu);
        }
        if (r->published && r->fence > maxf) maxf = r->fence;
        nq_put(r);
        if (aborted) {
            for (unsigned k = i + 1; k < nneed; k++) {
                if (need[k]->published && need[k]->fence > maxf) maxf = need[k]->fence;
                nq_put(need[k]);
            }
            break;
        }
    }
    pthread_mutex_unlock(&nq_mu);
    if (need != need_buf) free(need);
    uint64_t t1 = now_ns(), t2 = t1;
    if (nneed) {
        atomic_fetch_add_explicit(&nq_wr_pub_n, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&nq_wr_pub_ns, t1 - t0, memory_order_relaxed);
    }
    if (maxf && maxf > mtl_completed_fence()) {
        mtl_wait(maxf, UINT64_MAX);
        t2 = now_ns();
        atomic_fetch_add_explicit(&nq_wr_gpu_n, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&nq_wr_gpu_ns, t2 - t1, memory_order_relaxed);
    }
    nq_wr_note_max(t2 - t0);
}
void nvn_queue_present_ref(uint64_t ticket) {
    if(!ticket) return; pthread_mutex_lock(&nq_mu); ((nq_receipt *)(uintptr_t)ticket)->refs++; pthread_mutex_unlock(&nq_mu);
}
void nvn_queue_present_release(uint64_t ticket) {
    if(!ticket) return; pthread_mutex_lock(&nq_mu); nq_put((nq_receipt *)(uintptr_t)ticket); pthread_mutex_unlock(&nq_mu);
}
static int nq_receipt_wait_published(nq_receipt *r, uint64_t timeout_ns) {
    pthread_mutex_lock(&nq_mu);
    if(r->published) { pthread_mutex_unlock(&nq_mu); return 1; }
    if(!timeout_ns) { pthread_mutex_unlock(&nq_mu); return 0; }
    uint64_t start=timeout_ns==UINT64_MAX?0:now_ns();
    while(!r->published) {
        if(timeout_ns==UINT64_MAX) pthread_cond_wait(&nq_cv,&nq_mu);
        else {
            uint64_t el=now_ns()-start; if(el>=timeout_ns) { pthread_mutex_unlock(&nq_mu); return 0; }
            uint64_t left=timeout_ns-el; struct timespec ts={(time_t)(left/1000000000ull),(long)(left%1000000000ull)};
            pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&ts);
        }
    }
    pthread_mutex_unlock(&nq_mu); return 1;
}
void nvn_queue_present_wait(uint64_t ticket) {
    if(!ticket) return; nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu); while(!r->published) pthread_cond_wait(&nq_cv,&nq_mu); uint64_t physical=r->present, copy=r->copy; pthread_mutex_unlock(&nq_mu);
    if(physical || copy) mtl_present_wait_texture(physical,copy);   // a snapshot can outlive its dropped display ticket
}
int nvn_queue_present_ready(uint64_t ticket) {
    if(!ticket) return 1; nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu); int pub=r->published; uint64_t physical=r->present, copy=r->copy; pthread_mutex_unlock(&nq_mu);
    return pub && mtl_present_texture_ready(physical,copy);
}
int nvn_queue_present_wait_timeout(uint64_t ticket, uint64_t timeout_ns) {
    if(!ticket) return 1;
    if(timeout_ns==UINT64_MAX) { nvn_queue_present_wait(ticket); return 1; }
    if(!timeout_ns) return nvn_queue_present_ready(ticket);
    uint64_t start=now_ns(); nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu);
    while(!r->published) {
        uint64_t el=now_ns()-start; if(el>=timeout_ns) { pthread_mutex_unlock(&nq_mu); return 0; }
        uint64_t left=timeout_ns-el; struct timespec ts={(time_t)(left/1000000000ull),(long)(left%1000000000ull)};
        pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&ts);
    }
    uint64_t physical=r->present, copy=r->copy; pthread_mutex_unlock(&nq_mu);
    if(!physical && !copy) return 1;
    for(;;) {
        if(mtl_present_texture_ready(physical,copy)) return 1;
        uint64_t el=now_ns()-start; if(el>=timeout_ns) return 0;
        uint64_t left=timeout_ns-el, sl=left<1000000ull?left:1000000ull;
        sleep_until_ns(now_ns()+sl);
    }
}
int nvn_queue_present_gpu_ready(uint64_t ticket, int wait_tex) {
    if(!ticket) return 1; nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu); int pub=r->published; uint64_t physical=r->present, copy=r->copy, f=r->fence; pthread_mutex_unlock(&nq_mu);
    if(!pub) return 0;
    if(wait_tex && !mtl_present_texture_ready(physical,copy)) return 0;
    return !f || mtl_wait_acq(f,0);
}
// A present's GPU work done: its job replayed (the receipt published), optionally its texture release (wait_tex: the image's own present), and the GPU past the fence it ended at
int nvn_queue_present_gpu_wait_timeout(uint64_t ticket, uint64_t timeout_ns, int wait_tex) {
    if(!ticket) return 1;
    if(!timeout_ns) return nvn_queue_present_gpu_ready(ticket,wait_tex);
    uint64_t start=timeout_ns==UINT64_MAX?0:now_ns();
    if(wait_tex) { if(!nvn_queue_present_wait_timeout(ticket,timeout_ns)) return 0; }
    else { if(!nq_receipt_wait_published((nq_receipt *)(uintptr_t)ticket,timeout_ns)) return 0; }
    nq_receipt *r=(nq_receipt *)(uintptr_t)ticket;
    pthread_mutex_lock(&nq_mu); uint64_t f=r->fence; pthread_mutex_unlock(&nq_mu);
    if(!f) return 1;
    uint64_t el=timeout_ns==UINT64_MAX?0:now_ns()-start;
    uint64_t rem=timeout_ns==UINT64_MAX?UINT64_MAX:el>=timeout_ns?0:timeout_ns-el;
    return mtl_wait_acq(f,rem);
}
void nvn_queue_fence(queue_t *q,sync_t *s) {
    if (!q || !s) return;   /* r123 (03-8) */
    pthread_mutex_lock(&nq_mu); nq_queue *p=nq_get(q);
    if(p->tail) { p->tail->fenced = 1; nq_set_sync(s,p->tail); }
    else { nq_release_sync_locked(s); s->fenced=1; s->fence=p->physical; }
    // A new queue fence replaces the previous sync state. Storm 4 finalizes
    // the old state before fencing and exporting the same slot to OpenGL.
    s->magic = MAGIC('S', 'Y', 'N', 'C');
    pthread_mutex_unlock(&nq_mu);
}
int nvn_sync_wait(const sync_t *s,uint64_t timeout) {
    if (!s) return 0;   /* r123 (03-8) */
    uint64_t start=now_ns(),fence=0; pthread_mutex_lock(&nq_mu);
    while(!nq_sync_encoded(s,&fence)) {
        uint64_t elapsed=now_ns()-start; if(timeout!=UINT64_MAX && elapsed>=timeout) { pthread_mutex_unlock(&nq_mu); return 0; }
        if(timeout==UINT64_MAX) pthread_cond_wait(&nq_cv,&nq_mu);
        else { uint64_t left=timeout-elapsed; struct timespec ts={(time_t)(left/1000000000ull),(long)(left%1000000000ull)}; pthread_cond_timedwait_relative_np(&nq_cv,&nq_mu,&ts); }
    }
    pthread_mutex_unlock(&nq_mu);
    if(!fence) return 1;
    uint64_t elapsed=now_ns()-start;
    return mtl_wait(fence,timeout==UINT64_MAX?timeout:elapsed>=timeout?0:timeout-elapsed);
}
void nvn_queue_wait_sync(queue_t *q,const sync_t *s) {
    if (!q || !s) return;   /* r123 (03-8) */
    nvn_cap_queue(q->serial,1);
    pthread_once(&nq_once,nq_start); nq_job *j=calloc(1,sizeof *j);
    if(!j) { static _Atomic unsigned said; if(atomic_load_explicit(&said,memory_order_relaxed)<8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8) LOG("[RED] queue: sin memoria para una espera de cola; se descarta"); return; }   /* r149 (03-1) */
    j->receipt=nq_new();
    pthread_mutex_lock(&nq_mu); nq_snapshot_sync(nq_append(j,NQ_SYNC),s); nq_publish_staged(j); nq_enqueue(nq_get(q),j); pthread_mutex_unlock(&nq_mu);
}
void nvn_queue_finish(queue_t *q) { if (!q) return; sync_t s={0};   /* r123 (03-8) */ nvn_queue_fence(q,&s); nvn_sync_wait(&s,UINT64_MAX); nvn_sync_release(&s);
    pthread_mutex_lock(&nq_mu); nq_queue *p=nq_get(q); uint64_t present=p->present, copy=p->copy; pthread_mutex_unlock(&nq_mu);
    if(present || copy) mtl_present_wait_texture(present,copy);   // a snapshot present: its copy has run, not the screen (the display link would pace a game that finishes every frame)
}
void nvn_queue_forget(queue_t *q) { if (!q) return; nvn_queue_finish(q);   /* r123 (03-8) */
    pthread_mutex_lock(&nq_mu);
    nq_queue *old=NULL;
    for(nq_queue *p=nq_queues;p;p=p->next) if(p->serial==q->serial) { old=p; break; }
    if(old) {
        if(!nq_qhash_off && nq_qhash_cap) { size_t i=nq_qhash_slot(old->serial);
            for(size_t k=0;k<nq_qhash_cap;k++) { if(!nq_qhash_vals[i]) break;
                if(nq_qhash_vals[i]==old) { nq_qhash_vals[i]=(nq_queue *)(uintptr_t)1; break; }
                i=(i+1)&(nq_qhash_cap-1); } }
        if(old->prev) old->prev->next=old->next; else nq_queues=old->next;
        if(old->next) old->next->prev=old->prev; else nq_queues_tail=old->prev;
        nq_put(old->tail);
        if(old==&nq_sink_queue) { nq_sink_queue_linked=0; old->next=old->prev=NULL; old->first=old->last=NULL; old->tail=NULL; old->serial=0; }   /* r149 (03-1): la sumidero no se libera */
        else free(old);
    }
    pthread_mutex_unlock(&nq_mu); }
