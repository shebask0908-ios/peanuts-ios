// NVN commands and state objects: what a command buffer records, in the payload format of nvn_obj.h, for the replay at submit
#include "nvn_internal.h"
/* r121 (03-4/03-5/03-6): los punteros de entrada al grabar (rgba,
 * viewports, regiones, views, arrays de binds, data) apuntan a memoria
 * guest y se leian en sitio: uno al final de una pagina o ilegible
 * tumbaba el host en vez de descartar el comando. Copia acotada a
 * memoria host antes de grabar; si no se puede leer, no se graba. */
/* r144 (03-4): lineas rojas ante entrada guest invalida repetible sin
 * tope (flood de log por frame) y contadores planos con carrera entre
 * hilos que graban y desbordamiento tras ~2.147M de llamadas. Presupuesto
 * atomico por sitio que deja de contar al llegar al tope. */
static int rec_log_take(_Atomic int *n, int cap) {
    if (atomic_load_explicit(n, memory_order_relaxed) >= cap) return 0;
    return atomic_fetch_add_explicit(n, 1, memory_order_relaxed) < cap;
}
#define REC_LOG_N(cap, ...) do { static _Atomic int n_; if (rec_log_take(&n_, (cap))) LOG(__VA_ARGS__); } while (0)
/* r178 (03-3/03-4): floats no finitos (NaN/inf) se grababan crudos
 * en clears/depth-range/polygon/alpha/blend y el replay los leia
 * como estado imposible; el viewport ya los descarta (r177 03-4).
 * Solo finitud: un color HDR >1 o un depth-range invertido pasan. */
static int rec_finite(float x) { uint32_t b; memcpy(&b, &x, 4); return (b & 0x7f800000u) != 0x7f800000u; }
static int rec_read(const void *guest, void *out, size_t n) { return guest && !plat_mem_read((uint64_t)(uintptr_t)guest, out, n); }
static void rec_write(void *guest, const void *in, size_t n) { if (guest && plat_mem_write((uint64_t)(uintptr_t)guest, in, n)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] nvn state object is not writable: the change is not set"); } }   /* r121 (03-7): outs guest de los getters de estado; r160 (03-8): store mudo de setters/defaults de estado y DLSS */
/* r155 (03-2/03-3): los setters de state objects y de DLSS leian el
 * objeto guest entero, cambiaban un campo y lo reescribian sin
 * serializar (las familias que r154 dejo: texture/sampler/view,
 * program, pool/buffer, DLSS; aqui state + DLSS): dos setters
 * concurrentes se pisaban campos (lost update). Un mutex por familia
 * alrededor del RMW del host; la mutacion directa guest sigue TOCTOU
 * (parcial). El flag por hilo marca el RMW en curso: ST_LOAD/DL_LOAD
 * lo toman y ST_STORE/DL_STORE lo sueltan; un store sin load
 * (defaults) lo toma y suelta el mismo. */
static pthread_mutex_t g_st_mu = PTHREAD_MUTEX_INITIALIZER, g_dlss_mu = PTHREAD_MUTEX_INITIALIZER;
static __thread int t_st_held, t_dlss_held;
static int st_load_impl(const void *s_, void *h, size_t n) { pthread_mutex_lock(&g_st_mu); if (!s_ || !rec_read(s_, h, n)) { pthread_mutex_unlock(&g_st_mu); LOG8("[RED] nvn state object setter: the object is not readable: nothing set"); return 0; } t_st_held = 1; return 1; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
static int st_load_ro_impl(const void *s_, void *h, size_t n) { pthread_mutex_lock(&g_st_mu); int ok = s_ && rec_read(s_, h, n); pthread_mutex_unlock(&g_st_mu); if (!ok) LOG8("[RED] nvn state object getter: the object is not readable: answering the empty value / outs untouched"); return ok; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
static void st_store_impl(void *s_, const void *h, size_t n) { if (!s_) LOG8("[RED] nvn state object setter/defaults with no object: nothing set"); if (t_st_held) { t_st_held = 0; rec_write(s_, h, n); pthread_mutex_unlock(&g_st_mu); } else { pthread_mutex_lock(&g_st_mu); rec_write(s_, h, n); pthread_mutex_unlock(&g_st_mu); } } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
static int dl_load_impl(pthread_mutex_t *mu, int *held, const void *s_, void *h, size_t n) { pthread_mutex_lock(mu); if (!s_ || !rec_read(s_, h, n)) { pthread_mutex_unlock(mu); LOG8("[RED] nvn DLSS builder/parameters setter: the object is not readable: nothing set"); return 0; } *held = 1; return 1; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
static int dl_load_ro_impl(pthread_mutex_t *mu, const void *s_, void *h, size_t n) { pthread_mutex_lock(mu); int ok = s_ && rec_read(s_, h, n); pthread_mutex_unlock(mu); if (!ok) LOG8("[RED] nvn DLSS builder/parameters getter/Initialize: the object is not readable: answering the empty value / not initialized"); return ok; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
static void dl_store_impl(pthread_mutex_t *mu, int *held, void *s_, const void *h, size_t n) { if (!s_) LOG8("[RED] nvn DLSS builder/parameters setter/defaults with no object: nothing set"); if (*held) { *held = 0; rec_write(s_, h, n); pthread_mutex_unlock(mu); } else { pthread_mutex_lock(mu); rec_write(s_, h, n); pthread_mutex_unlock(mu); } } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
#include "nvn_vprange.h"   // the viewport range of SetViewports and SetViewportSwizzles
// ZCull data: the host does no ZCull, so there is nothing to save / restore
/* r182 (03-9): las tres ZCull eran mudas totales mientras su vecino
 * ResolveDepthBuffer se anuncia una vez. Log unico [nvn] por funcion. */
NVN(nvnCommandBufferRestoreZCullData, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n) { (void)c; (void)a; (void)n; ONCE_LOG("RestoreZCullData: nothing to restore on the host (no ZCull); later calls not logged"); }
NVN(nvnCommandBufferSaveZCullData, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n) { (void)c; (void)a; (void)n; ONCE_LOG("SaveZCullData: nothing to save on the host (no ZCull); later calls not logged"); }
// ResolveDepthBuffer: on the Switch the bound depth target is decompressed in place so it can be sampled (I: no public NVN text; inferred from the name and from
// Ys X: Nordics, which calls it about 2.6 times a second from the title on). The host keeps no compressed depth: a draw that samples a depth target is ordered after the
// pass that wrote it by the replay's barriers, so there is nothing to resolve. Before, a red "unimplemented" line each call (2,045 in an 11-minute run)
NVN(nvnCommandBufferResolveDepthBuffer, void, NVNcommandBuffer *c) { (void)c; static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[nvn] ResolveDepthBuffer: nothing to resolve on the host (no compressed depth); later calls not logged"); }
// The stencil test ZCull's stencil cull assumes (a stencil function, then its reference and mask): only a hint for culling ahead of the real stencil test, which the draws'
// depth-stencil state still does. The host does no ZCull, so there is nothing to set (Donkey Kong Bananza: EQUAL, 0xff)
NVN_NOPROTO(nvnCommandBufferSetStencilCullCriteria, void, NVNcommandBuffer *c, int func, int ref) { (void)c; (void)func; (void)ref; ONCE_LOG("SetStencilCullCriteria: nothing to set on the host (no ZCull); later calls not logged"); }   /* r182 (03-9) */

NVN(nvnCommandBufferSignalEvent, void, NVNcommandBuffer *c, const NVNevent *e, NVNeventSignalMode m, NVNeventSignalLocation loc, int flags, uint32_t v) {
    (void)loc; (void)flags;
    /* r121 (03-7): e nulo/finalizado desreferenciaba (WaitEvent ya se
     * arreglo en r118, SignalEvent no) y grababa val de un objeto muerto. */
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    /* r170 (03-4): un modo inventado se grababa y el replay lo
     * trataba como WRITE; la via CPU (nvn_sync) solo senala con
     * ADD/WRITE. Sin modo conocido no hay senal que grabar. */
    if (m != NVN_EVENT_SIGNAL_MODE_ADD && m != NVN_EVENT_SIGNAL_MODE_WRITE) { REC_LOG_N(8, "[RED] SignalEvent mode %d: dropped", (int)m); return; }
    ev_t evh;   /* r131 (03-2): magic/val del evento guest en sitio */
    if (!e || plat_mem_read((uint64_t)(uintptr_t)e, &evh, sizeof evh) || !nvn_ev_live_guest(&evh)) { ONCE_LOG("[RED] SignalEvent on an event that is not initialized: no signal recorded"); return; }   /* r132 (03-10) */
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_SIGNAL_EVENT, 24);
    volatile uint32_t *val = evh.val; uint32_t mm = m;
    memcpy(p + 8, &val, 8); memcpy(p + 16, &mm, 4); memcpy(p + 20, &v, 4);
}
// CopyCommands and CallCommands only take existing recordings. Until an API records a
// fence or wait, there is nothing for the Vulkan submitter to look up in any list.
static _Atomic int g_recorded_cmd_sync;
void nvn_note_recorded_cmd_sync(void) { atomic_store_explicit(&g_recorded_cmd_sync, 1, memory_order_release); }
int nvn_recorded_cmd_sync(void) { return atomic_load_explicit(&g_recorded_cmd_sync, memory_order_acquire); }
// A fence recorded in a command buffer: the replay fences the sync with the submission that reaches this point (OP_FENCE_SYNC). Unreal Engine's NVN RHI fences its command buffers this way (Octopath Traveler 0); Pokémon Legends: Z-A fences once a frame this way and waits on it
NVN(nvnCommandBufferFenceSync, void, NVNcommandBuffer *c, NVNsync *s, NVNsyncCondition cond, int flags) {
    (void)cond; (void)flags;
    /* r122 (03-1): ni el command buffer ni el sync se comprobaban:
     * un sync nulo/finalizado quedaba grabado para el replay y la
     * marca global se ponia aunque nada se grabara. */
    if (!cmd_ok(c)) return;
    if (!nvn_magic_ok(s, MAGIC('S', 'Y', 'N', 'C'))) { ONCE_LOG("[RED] FenceSync on a sync that is not initialized: no fence recorded"); return; }   /* r131 (03-2) */
    uint8_t *p = cmd_alloc(CB(c), 16); put_hdr(p, OP_FENCE_SYNC, 16); memcpy(p + 8, &s, 8);
    nvn_note_recorded_cmd_sync();
}
NVN(nvnCommandBufferResetCounter, void, NVNcommandBuffer *c, NVNcounterType t) {
    if (!cmd_ok(c)) return;   /* r125 (03-9): como ReportCounter */
    if (t != NVN_COUNTER_TYPE_SAMPLES_PASSED) REC_LOG_N(8, "[RED] ResetCounter type %d: only samples-passed is served on the host, this reset does nothing", (int)t);   /* r206 (03-7): tipo no servido grabado en silencio */
    uint8_t *p = cmd_alloc(CB(c), 16); put_hdr(p, OP_RESET_COUNTER, 16); uint64_t tt = t; memcpy(p + 8, &tt, 8);
}
NVN(nvnCommandBufferReportCounter, void, NVNcommandBuffer *c, NVNcounterType t, NVNbufferAddress a) {
    if (!cmd_ok(c)) return;   /* r122 (03-1): sin efectos laterales */
    if (t != NVN_COUNTER_TYPE_SAMPLES_PASSED) REC_LOG_N(8, "[RED] ReportCounter type %d: only samples-passed is served on the host, no count is reported", (int)t);   /* r206 (03-7) */
    shp_bind(SHK_REPORT, a, 16);
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_REPORT_COUNTER, 24); uint64_t tt = t; memcpy(p + 8, &tt, 8); memcpy(p + 16, &a, 8);
}
NVN(nvnCommandBufferCopyBufferToBuffer, void, NVNcommandBuffer *c, NVNbufferAddress src, NVNbufferAddress dst, size_t n, int flags) {
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    (void)flags; shp_bind(SHK_COPY, src, n); shp_bind(SHK_COPY, dst, n);
    uint8_t *p = cmd_alloc(CB(c), 32); put_hdr(p, OP_COPY_B2B, 32); uint64_t nn = n;
    memcpy(p + 8, &src, 8); memcpy(p + 16, &dst, 8); memcpy(p + 24, &nn, 8);
}
// uniform update: the data is copied into command memory at record time (NVN semantics: the caller may modify the original data after recording) and written into the buffer at submit
NVN(nvnCommandBufferUpdateUniformBuffer, void, NVNcommandBuffer *c, NVNbufferAddress buf, size_t bufsz, ptrdiff_t off, size_t n, const void *data) {
    // Guest hostil (r19): n se truncaba a uint32 al dimensionar el registro y el memcpy copiaba n entero
    // sobre memoria de comandos mucho menor. NVN limita la actualización a 64 KiB (nvn_cmdmem.c); fuera de
    // eso, o con offset negativo / que sale del buffer declarado, se descarta sin grabar.
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    /* r178 (03-1): con bufsz==0 no se acotaba off y buf+off
     * envolvia en uint64 a memoria baja valida: el update
     * aterrizaba en otro buffer. Sin sitio para buf+off+n, fuera. */
    if (!data || off < 0 || n > (64u << 10) || (uint64_t)off > UINT64_MAX - buf || (uint64_t)n > UINT64_MAX - buf - (uint64_t)off || (bufsz && ((uint64_t)off > bufsz || n > bufsz - (uint64_t)off))) {
        REC_LOG_N(8, "[RED] UpdateUniformBuffer off %td n %zu bufsz %zu: dropped", off, n, bufsz);
        return;
    }
    /* r121 (03-4): data guest se copiaba en sitio tras acotar n. */
    uint8_t stack_data[4096], *heap_data = NULL, *host_data = stack_data;
    if (n > sizeof stack_data) { heap_data = malloc(n); if (!heap_data) { REC_LOG_N(8, "[RED] UpdateUniformBuffer: %zu bytes do not fit host memory: dropped", n); return; } host_data = heap_data; }
    if (n && !rec_read(data, host_data, n)) { REC_LOG_N(8, "[RED] UpdateUniformBuffer data at %p is not readable: dropped", data); free(heap_data); return; }
    shp_bind(SHK_UPDATE, buf + (uint64_t)off, n);
    uint32_t sz = (uint32_t)(24 + n);
    uint8_t *p = cmd_alloc(CB(c), sz); put_hdr(p, OP_UPDATE_UB, (sz + 7) & ~7u);
    uint64_t dst = buf + (uint64_t)off, nn = n; memcpy(p + 8, &dst, 8); memcpy(p + 16, &nn, 8); memcpy(p + 24, host_data, n); free(heap_data);
}

// ---------- Render commands: parameters are recorded into command memory in the payload format of nvn_obj.h; for replay see nvn_mtl.m ----------
static void *rec(NVNcommandBuffer *c, uint32_t op, size_t payload) {
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7);
    uint8_t *p = cmd_alloc(CB(c), sz); put_hdr(p, op, sz);
    memset(p + 8, 0, sz - 8);
    return p + 8;
}
#define REC(c, OP, T) ((T *)rec((c), (OP), sizeof(T)))
// Binding records with arrays are allocated by the actual count: prefix fields + n elements (the replay side reads only the first n). Previously they were recorded at fixed length for the maximum count (bind vertex buffers 272 bytes, bind textures / samplers 280 bytes,
// while there are usually only 1 to 2 in practice), and the empty tail took 40 to 50% of the command bytes per frame; the advanced stats page of the level 88 sorceress recorded 12.5 MB per frame, using up the game's own command memory pool (about 105 segments x 128 KB per frame)
#define RECN(c, OP, T, ARR, N) ((T *)rec((c), (OP), offsetof(T, ARR) + sizeof(((T *)0)->ARR[0]) * (size_t)(N)))
// Draws carry the indirect / multi-draw fields (ind onwards) only when they use them: a plain indexed draw record is 0x28 bytes instead of 0x40 (nvn_obj.h draw_rec)
// Whether the game has recorded a mesh draw yet (vka_exec.c memu_before_draw: no look-ahead for mesh draws before one exists, vka_memu_ahead.h)
static _Atomic int g_mesh_recorded;
int nvn_mesh_recorded(void) { return atomic_load_explicit(&g_mesh_recorded, memory_order_acquire); }
static void rec_draw(NVNcommandBuffer *c, p_draw d) {
    if (!cmd_ok(c)) return;   /* r122 (03-1): ni marca mesh ni shp_bind */
    /* r206 (03-1): el dominio no acaba en 10: el replay lee 11/13
     * (line/triangle strip con adyacencia, nvn_geometry.h) y 14
     * (patches, nvn_tess.inc), y el tope r173 los descartaba al
     * grabar, dejando esas rutas muertas. NVN 0..14 + mesh interna. */
    if ((unsigned)d.prim > 14 && d.prim != NVN_PRIM_MESH) { REC_LOG_N(8, "[RED] DrawArrays primitive %d: dropped", (int)d.prim); return; }
    if (d.first < 0 || d.count < 0 || d.instances < 0 || d.base_instance < 0) { REC_LOG_N(8, "[RED] DrawArrays first/count/instances/base_instance %d/%d/%d/%d: dropped", d.first, d.count, d.instances, d.base_instance); return; }   /* r175 (03-9): negativos se grababan crudos y el replay los leia como conteos enormes */
    if (d.prim == NVN_PRIM_MESH && !atomic_load_explicit(&g_mesh_recorded, memory_order_relaxed)) atomic_store_explicit(&g_mesh_recorded, 1, memory_order_release);
    shp_bind(SHK_IND, d.ind, 16); shp_bind(SHK_IND, d.mdi_cnt, 4); size_t n = d.ind || d.mdi_cnt ? sizeof d : offsetof(p_draw, ind); memcpy(rec(c, OP_DRAW, n), &d, n); }
static void rec_draw_idx(NVNcommandBuffer *c, p_draw_idx d) {
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    /* r171 (03-9): itype solo conoce 0/1/2 (1/2/4 bytes, el ternario
     * de abajo); otro valor se grababa crudo y shp_bind lo trataba
     * como 4 bytes, un draw que NVN no tiene. */
    if ((unsigned)d.itype > 2) { REC_LOG_N(8, "[RED] DrawElements index type %d: dropped", (int)d.itype); return; }
    if ((unsigned)d.prim > 14) { REC_LOG_N(8, "[RED] DrawElements primitive %d: dropped", (int)d.prim); return; }   /* r173 (03-4) */
    if (d.count < 0 || d.instances < 0 || d.base_instance < 0) { REC_LOG_N(8, "[RED] DrawElements count/instances/base_instance %d/%d/%d: dropped", d.count, d.instances, d.base_instance); return; }   /* r175 (03-9): idem; base_vertex si puede ser negativo */
    shp_bind(SHK_IBUF, d.ibuf, d.ind || d.count <= 0 ? 0 : (uint64_t)d.count << (d.itype == 0 ? 0 : d.itype == 1 ? 1 : 2)); shp_bind(SHK_IND, d.ind, 20); shp_bind(SHK_IND, d.mdi_cnt, 4);
    size_t n = d.ind || d.mdi_cnt ? sizeof d : offsetof(p_draw_idx, ind); memcpy(rec(c, OP_DRAW_IDX, n), &d, n); }
// NVN2 mesh draw: count task workgroups (or mesh workgroups when the program has no task shader) from first, with the bound program's task and mesh shaders. A draw like the
// others (it opens and joins render passes the same way); the Vulkan replay draws it with vkCmdDrawMeshTasksEXT (vka_draw.c). The signature is the game's calls' (switch2mac
// hle_nvn.c, MIT: x1 = 0, x2 = workgroups in Mario Kart World). Indirect draw: arguments (groupCountX, Y, Z) read from ind by GPU. The 3D and multi-draw variants keep the unimplemented stub.
NVN_NOPROTO(nvnCommandBufferDrawMeshTasks, void, NVNcommandBuffer *c, int first, int count) { rec_draw(c, (p_draw){NVN_PRIM_MESH, first, count, 1, 0, 0}); }
NVN_NOPROTO(nvnCommandBufferDrawMeshTasksIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind) { rec_draw(c, (p_draw){NVN_PRIM_MESH, 0, 0, 1, 0, ind}); }
static int copy_view(view_t *dst, uint8_t *has, const NVNtextureView *v) {   /* r121 (03-5): la view guest, acotada; 0 si no se puede leer */
    *has = v != NULL; if (!v) return 1;
    if (!rec_read(v, dst, sizeof *dst)) { *has = 0; return 0; }
    view_sanitize(dst);   /* r220 (03-4) */
    return 1;
}
// Records with textures snapshot the texture objects (0x80 bytes each, after the record struct) and replay reads the snapshots: an NVN command no longer depends on the API object once recorded, and the game may finalize, free or reuse it before submitting.
// Unity (Engage) does so when it changes scenes; only the object pointer used to be recorded, and replay read other data (a texture 1869367126 high, a Metal assertion abort).
#define SNAP_OFF(T) ((sizeof(T) + 7) & ~(size_t)7)
#define REC_SNAP(c, OP, T, K) ((T *)rec((c), (OP), SNAP_OFF(T) + (size_t)(K) * sizeof(tex_t)))
static const tex_t *tex_snap(void *rec_, size_t off, int k, const NVNtexture *t, uint64_t ra) {
    if (!t) return NULL;
    tex_t *s = (tex_t *)((uint8_t *)rec_ + off) + k;
    if (!rec_read(t, s, sizeof *s)) return (const tex_t *)t;   /* r121 (03-6): objeto ilegible al grabar: como el invalido, se relee al submit */
    // The object is invalid at record time (Unity finalizes and re-initializes the same render target object between recording and submitting): keep the object pointer as before and read it at submit, when it is usually valid again; replay still checks the magic
    if (s->magic != MAGIC('T', 'E', 'X', 0)) {
        static _Atomic int red;
        if (rec_log_take(&red, 4)) {   // the first 4 log the call site and the start of the object, to tell what the game passed
            module_t *m = module_of((void *)ra); const uint64_t *q = (const uint64_t *)s;   /* r121 (03-6): el log leia q[0..5] guest en sitio */
            LOG("[RED] texture object invalid while recording (uninitialized or already finalized): %p index %d, call site %s+%#llx, object start %llx %llx %llx %llx %llx %llx; read again at submit", (const void *)t, k,
                m ? m->name : "?", m ? (unsigned long long)(ra - (uint64_t)m->base) : (unsigned long long)ra,
                (unsigned long long)q[0], (unsigned long long)q[1], (unsigned long long)q[2], (unsigned long long)q[3], (unsigned long long)q[4], (unsigned long long)q[5]);
        }
        return (const tex_t *)t;
    }
    return s;
}
NVN(nvnCommandBufferSetRenderTargets, void, NVNcommandBuffer *c, int n, const NVNtexture *const *ct, const NVNtextureView *const *cv,
    const NVNtexture *dt, const NVNtextureView *dv) {
    if (n < 0 || n > 8) { REC_LOG_N(8, "[RED] SetRenderTargets count %d", n); n = n < 0 ? 0 : 8; }
    /* r121 (03-6): los arrays ct/cv guest se leian en sitio. */
    const NVNtexture *host_ct[8] = {0}; const NVNtextureView *host_cv[8] = {0};
    if (n && ((ct && !rec_read(ct, host_ct, (size_t)n * sizeof *ct)) || (cv && !rec_read(cv, host_cv, (size_t)n * sizeof *cv)))) {
        ONCE_LOG("[RED] SetRenderTargets target/view array is not readable: dropped"); return;
    }
    /* r244 (03-2): copy_view sin comprobar convertia una view
     * ilegible en «sin view» (textura entera/nivel por defecto) en
     * silencio, al contrario que los comandos hermanos (copias y
     * clears descartan con log). Views a temporales antes de
     * grabar; si alguna no se lee, se descarta el comando. */
    view_t host_cview[8] = {0}; uint8_t host_has_cview[8] = {0}; view_t host_dview = {0}; uint8_t host_has_dview = 0;
    for (int i = 0; i < n; i++) if (!copy_view(&host_cview[i], &host_has_cview[i], cv ? host_cv[i] : NULL)) {
        ONCE_LOG("[RED] SetRenderTargets colour view is not readable: dropped"); return;
    }
    if (!copy_view(&host_dview, &host_has_dview, dv)) {
        ONCE_LOG("[RED] SetRenderTargets depth view is not readable: dropped"); return;
    }
    p_set_rt *r = REC_SNAP(c, OP_SET_RT, p_set_rt, n + 1); r->n = n;
    for (int i = 0; i < n; i++) { r->color[i] = ct ? tex_snap(r, SNAP_OFF(p_set_rt), i, host_ct[i], (uint64_t)__builtin_return_address(0)) : NULL; r->cview[i] = host_cview[i]; r->has_cview[i] = host_has_cview[i]; }
    r->depth = tex_snap(r, SNAP_OFF(p_set_rt), n, dt, (uint64_t)__builtin_return_address(0)); r->dview = host_dview; r->has_dview = host_has_dview;
}
NVN(nvnCommandBufferClearColor, void, NVNcommandBuffer *c, int index, const float *rgba, int mask) {
    /* r170 (03-3): el indice se grababa crudo; hay 8 targets
     * (SetRenderTargets acota a 8 y el blend target a 0..7). */
    if (index < 0 || index > 7) { REC_LOG_N(8, "[RED] ClearColor index %d: dropped", index); return; }
    float host[4]; if (!rec_read(rgba, host, sizeof host)) { ONCE_LOG("[RED] ClearColor colour is not readable: dropped"); return; }   /* r121 (03-4): rgba nulo/ilegible */
    if (!rec_finite(host[0]) || !rec_finite(host[1]) || !rec_finite(host[2]) || !rec_finite(host[3])) { REC_LOG_N(8, "[RED] ClearColor colour is not finite: dropped"); return; }   /* r178 (03-3) */
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask & 0xf; memcpy(r->rgba, host, 16);   /* r177 (03-3): mascara de canales cruda, solo hay 4 canales (chmask 4b/target) */
}
// Clears of integer targets (Paper Mario: The Thousand-Year Door): recorded as floats, which both replay paths convert to the attachment's integer type (the load action's MTLClearColor,
// clear_color_tri); exact up to 2^24 in magnitude, and 0xffffffff rounds to 2^32, which converts back to it
NVN(nvnCommandBufferClearColori, void, NVNcommandBuffer *c, int index, const int *rgba, int mask) {
    /* r170 (03-3): el indice se grababa crudo; hay 8 targets
     * (SetRenderTargets acota a 8 y el blend target a 0..7). */
    if (index < 0 || index > 7) { REC_LOG_N(8, "[RED] ClearColori index %d: dropped", index); return; }
    int host[4]; if (!rec_read(rgba, host, sizeof host)) { ONCE_LOG("[RED] ClearColori colour is not readable: dropped"); return; }   /* r121 (03-4) */
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask & 0xf; for (int i = 0; i < 4; i++) r->rgba[i] = (float)host[i];   /* r177 (03-3) */
}
NVN(nvnCommandBufferClearColorui, void, NVNcommandBuffer *c, int index, const uint32_t *rgba, int mask) {
    /* r170 (03-3): el indice se grababa crudo; hay 8 targets
     * (SetRenderTargets acota a 8 y el blend target a 0..7). */
    if (index < 0 || index > 7) { REC_LOG_N(8, "[RED] ClearColorui index %d: dropped", index); return; }
    uint32_t host[4]; if (!rec_read(rgba, host, sizeof host)) { ONCE_LOG("[RED] ClearColorui colour is not readable: dropped"); return; }   /* r121 (03-4) */
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask & 0xf; for (int i = 0; i < 4; i++) r->rgba[i] = (float)host[i];   /* r177 (03-3) */
}
NVN(nvnCommandBufferClearDepthStencil, void, NVNcommandBuffer *c, float depth, uint32_t dmask, int stencil, int smask) {
    /* r176 (03-3): stencil/smask crudos (dmask ya iba por B()): un
     * valor fuera del byte se grababa tal cual y el replay lo leia
     * como otra mascara/valor. Normalizados como dmask. */
    if (!rec_finite(depth)) { REC_LOG_N(8, "[RED] ClearDepthStencil depth is not finite: dropped"); return; }   /* r178 (03-3) */
    p_clear_ds *r = REC(c, OP_CLEAR_DS, p_clear_ds); *r = (p_clear_ds){depth, (int)B(dmask), (int)B((uint32_t)stencil), (int)B((uint32_t)smask)};
}
NVN(nvnCommandBufferSetViewports, void, NVNcommandBuffer *c, int first, int n, const float *v) {
    if (!nvn_vp_range_ok(first, n)) { REC_LOG_N(8, "[RED] SetViewports first=%d n=%d", first, n); return; }
    float host[16][4]; if (n && !rec_read(v, host, (size_t)n * 16)) { ONCE_LOG("[RED] SetViewports array is not readable: dropped"); return; }   /* r121 (03-4): v nulo/ilegible */
    /* r177 (03-4): w/h negativos o floats no finitos se grababan
     * crudos (el scissor negativo se cerro en r176) y el replay los
     * leia como extents imposibles. x/y si pueden ser negativos. */
    for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++) { uint32_t bits; memcpy(&bits, &host[i][k], 4);
        if ((bits & 0x7f800000u) == 0x7f800000u || (k >= 2 && host[i][k] < 0)) { REC_LOG_N(8, "[RED] SetViewports viewport %d component %d is not a finite extent: dropped", i, k); return; } }
    p_viewports *r = REC(c, OP_VIEWPORTS, p_viewports); r->first = first; r->n = n;
    for (int i = 0; i < n; i++) memcpy(r->v[i], host[i], 16);
}
NVN(nvnCommandBufferSetScissor, void, NVNcommandBuffer *c, int x, int y, int w, int h) {   // these two setters over two lines each, in the texture storage round (540d0cd6, 0.1.8)
    /* r176 (03-2): w/h negativos se grababan crudos (como los conteos
     * de draw de r175) y el replay los leia como extents enormes.
     * x/y si pueden ser negativos (offset). Descartado. */
    if (w < 0 || h < 0) { REC_LOG_N(8, "[RED] SetScissor size %dx%d: dropped", w, h); return; }
    *REC(c, OP_SCISSOR, p_scissor) = (p_scissor){x, y, w, h}; }
NVN(nvnCommandBufferSetDepthRange, void, NVNcommandBuffer *c, float n, float f) {
    if (!rec_finite(n) || !rec_finite(f)) { REC_LOG_N(8, "[RED] SetDepthRange is not finite: dropped"); return; }   /* r178 (03-4) */
    *REC(c, OP_DEPTH_RANGE, p_depth_range) = (p_depth_range){n, f}; }
// The record binds a copy of the program and its keys (nvn_progsnap.h): the game may finalize the program and reuse its memory before the replay reads the record.
// The copy is the host's, one per program serial (ps_bind), and the record is 16 bytes: a copy inside the record took the game's command memory, and DRAGON QUEST XI S's
// pipeline command buffer, a fixed block whose memory callback asserts, ran out ("PSO CommandMemory OOM Event")
static pthread_mutex_t g_ps_mu = PTHREAD_MUTEX_INITIALIZER; static plat_ptrmap_t *g_ps; static prog_snap_chunk *g_ps_chunks; static unsigned g_ps_n;
static const prog_t *ps_bind(const prog_t *g) {
    /* r131 (03-3): magic/serial/sd del programa guest se leian en
     * sitio y g se pasaba a pk_copy/snap_same/snap, que lo
     * desreferencian: foto host entera y todo sobre la foto (el
     * serial y los sd son los mismos campos). Ilegible = se graba
     * la identidad, como un programa no inicializado. */
    prog_t gh;
    if (!g || plat_mem_read((uint64_t)(uintptr_t)g, &gh, sizeof gh) || gh.magic != PROG_MAGIC) return g;
    uint8_t key[6][8]; uint8_t ok = pk_copy(&gh, key); const uint8_t (*kp)[8] = ok ? (const uint8_t (*)[8])key : NULL;
    pthread_mutex_lock(&g_ps_mu);
    if (!g_ps) g_ps = plat_ptrmap_create();
    prog_snap_t *s = (prog_snap_t *)plat_ptrmap_get(g_ps, nvn_pk_id(gh.serial)); unsigned n = 0;
    if (!s || !nvn_prog_snap_same(s, &gh, kp, ok)) {
        /* r149 (03-8): el serial es guest y las copias nunca se
         * liberan (un record puede reproducirse mucho despues):
         * seriales artesanales sin fin fugaban memoria host sin
         * tope, y un plat_ptrmap_set descartado por OOM hacia crear
         * otra copia en cada bind. Tope holgado de copias; pasado,
         * se graba la identidad guest como un programa no
         * inicializado (el replay salta sus draws si se finaliza o
         * reutiliza: degradacion declarada) y el descarte del indice
         * se dice. */
        if (g_ps_n >= (1u << 18)) {
            static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] BindProgram: %u program copies kept; later programs are recorded as is", g_ps_n);
            s = NULL;
        } else if ((s = nvn_prog_snap_new(&g_ps_chunks))) {
            nvn_prog_snap(s, &gh, kp, ok); plat_ptrmap_set(g_ps, nvn_pk_id(gh.serial), s); n = ++g_ps_n;
            if (plat_ptrmap_get(g_ps, nvn_pk_id(gh.serial)) != s) {
                static _Atomic int said; if (!atomic_exchange(&said, 1)) LOG("[RED] BindProgram: no host memory to index a program copy; later binds copy it again up to the cap");
            }
        }
    }
    pthread_mutex_unlock(&g_ps_mu);
    if (n && (n & (n - 1)) == 0 && n >= 4096) LOG("[nvn] program copies for BindProgram records: %u so far (%.1f MiB)", n, n * sizeof(prog_snap_t) / 1048576.0);
    return s ? &s->p : g;
}
NVN(nvnCommandBufferBindProgram, void, NVNcommandBuffer *c, const NVNprogram *p, int stages) {
    if (!cmd_ok(c)) return;   /* r122 (03-1): ps_bind no corre para un record descartado */
    p_bind_program *r = REC(c, OP_BIND_PROGRAM, p_bind_program);
    const prog_t *g = (const prog_t *)p;
    r->prog = ps_bind(g); r->stages = stages;
    if (g && r->prog == g) { static _Atomic int red; uint32_t mg = 0; (void)plat_mem_read((uint64_t)(uintptr_t)g, &mg, sizeof mg);   /* r131 (03-3): magic guest en sitio en el log */
        if (rec_log_take(&red, 4)) LOG("[RED] BindProgram of an object that is no initialized program (magic %08x): recorded as is; the replay skips its draws while it is not one", mg); }
}
static void bind_state(NVNcommandBuffer *c, int kind, const void *st, size_t n) {   // only the state's own bytes (nvn_obj.h p_bind_state)
    uint8_t host[0x18]; pthread_mutex_lock(&g_st_mu); int st_ok = n <= sizeof host && rec_read(st, host, n); pthread_mutex_unlock(&g_st_mu);   /* r155 (03-3): foto contra el RMW de un setter */
    if (!st_ok) { ONCE_LOG("[RED] Bind*State object is not readable: dropped"); return; }   /* r121 (03-7): st nulo/ilegible */
    /* r220 (03-5): ms_st son bytes sueltos, no bitfields: el objeto
     * mutado a mano grababa samples/raster fuera de {0,1,2,4,8},
     * cov2color_out > 7 y booleanos > 1 que los setters nunca
     * dejan. Mismo dominio al grabar; cov_mod no se toca (su
     * dominio completo no consta, el setter acepta 0..255). El
     * blend adv (6 bits) si tiene maximo nombrado en el setter. */
    if (kind == 3 && n >= sizeof(ms_st)) {
        ms_st ms; memcpy(&ms, host, sizeof ms);
        if (ms.samples != 0 && ms.samples != 1 && ms.samples != 2 && ms.samples != 4 && ms.samples != 8) ms.samples = 0;
        if (ms.raster_samples != 0 && ms.raster_samples != 1 && ms.raster_samples != 2 && ms.raster_samples != 4 && ms.raster_samples != 8) ms.raster_samples = 0;
        if (ms.cov2color_out > 7) ms.cov2color_out = 0;
        ms.enable = !!ms.enable; ms.a2c = !!ms.a2c; ms.a2c_dither = !!ms.a2c_dither;
        ms.cov2color_en = !!ms.cov2color_en; ms.sl_en = !!ms.sl_en; ms.sl_grid = !!ms.sl_grid;
        memcpy(host, &ms, sizeof ms);
    } else if (kind == 0 && n >= sizeof(blend_st)) {
        blend_st bl; memcpy(&bl, host, sizeof bl);
        if (bl.adv > NVN_BLEND_ADVANCED_MODE_HSL_LUMINOSITY) { bl.adv = 0; memcpy(host, &bl, sizeof bl); }
    }
    p_bind_state *r = rec(c, OP_BIND_STATE, offsetof(p_bind_state, bytes) + n); r->kind = kind; memcpy(r->bytes, host, n);
}
NVN(nvnCommandBufferBindBlendState, void, NVNcommandBuffer *c, const NVNblendState *st) { bind_state(c, 0, st, sizeof(blend_st)); }
NVN(nvnCommandBufferBindColorState, void, NVNcommandBuffer *c, const NVNcolorState *st) { bind_state(c, 1, st, sizeof(color_st)); }
NVN(nvnCommandBufferBindChannelMaskState, void, NVNcommandBuffer *c, const NVNchannelMaskState *st) { bind_state(c, 2, st, sizeof(chmask_st)); }
NVN(nvnCommandBufferBindMultisampleState, void, NVNcommandBuffer *c, const NVNmultisampleState *st) { bind_state(c, 3, st, sizeof(ms_st)); }
NVN(nvnCommandBufferBindPolygonState, void, NVNcommandBuffer *c, const NVNpolygonState *st) { bind_state(c, 4, st, sizeof(poly_st)); }
NVN(nvnCommandBufferBindDepthStencilState, void, NVNcommandBuffer *c, const NVNdepthStencilState *st) { bind_state(c, 5, st, sizeof(ds_st)); }
NVN(nvnCommandBufferBindVertexAttribState, void, NVNcommandBuffer *c, int n, const NVNvertexAttribState *st) {
    if (n < 0 || n > 16) { REC_LOG_N(8, "[RED] BindVertexAttribState n=%d", n); return; }
    uint32_t host[16]; if (n && !rec_read(st, host, 4 * (size_t)n)) { ONCE_LOG("[RED] BindVertexAttribState array is not readable: dropped"); return; }   /* r121 (03-6) */
    p_bind_vattr *r = RECN(c, OP_BIND_VATTR, p_bind_vattr, st, n); r->first = 0; r->n = n; memcpy(r->st, host, 4 * n);
}
NVN(nvnCommandBufferBindVertexStreamState, void, NVNcommandBuffer *c, int n, const NVNvertexStreamState *st) {
    if (n < 0 || n > 16) { REC_LOG_N(8, "[RED] BindVertexStreamState n=%d", n); return; }
    vs_st host[16]; if (n && !rec_read(st, host, 8 * (size_t)n)) { ONCE_LOG("[RED] BindVertexStreamState array is not readable: dropped"); return; }   /* r121 (03-6) */
    p_bind_vstream *r = RECN(c, OP_BIND_VSTREAM, p_bind_vstream, st, n); r->first = 0; r->n = n; memcpy(r->st, host, 8 * n);
}
NVN(nvnCommandBufferBindVertexBuffers, void, NVNcommandBuffer *c, int first, int n, const NVNbufferRange *rg) {
    if (!cmd_ok(c)) return;   /* r155 (03-1): shp_bind colocaba rangos de un record descartado (CB muerto/ajeno) */
    // NVN has 16 streams. Mario Tennis Fever clears 32 before each model (first = 16 to 31 with a null range, thousands of times a run): nothing can read those, so only a real range past the limit is wrong
    if (n > 0 && !rg) return;
    if (n == 0) return;
    /* r121 (03-6): rg guest se leia en sitio ya en las comprobaciones
     * de rangos nulos 16..31. Copia de lo que se va a mirar (<=16). */
    NVNbufferRange host[16]; int host_n = n < 0 ? 0 : n > 16 ? 16 : n;
    if (host_n && !rec_read(rg, host, (size_t)host_n * sizeof *rg)) { ONCE_LOG("[RED] BindVertexBuffers range array is not readable: dropped"); return; }
    rg = host;
    if (first >= 16 && n == 1 && !rg[0].address && !rg[0].size) return;
    /* r20: clamp a la parte válida como BindUniform/StorageBuffers, no
     * rechazo total: un título que limpia 0..31 en una llamada perdía
     * también los binds válidos 0..15 (quedaban los del modelo
     * anterior). Y la limpieza en bloque de 16..31 con rangos nulos se
     * tolera igual que la de uno en uno (acotada a 16 rangos). */
    if (first >= 16 && n > 0 && n <= 16) {
        int todo_nulo = 1;
        for (int i = 0; i < n; i++) if (rg[i].address || rg[i].size) { todo_nulo = 0; break; }
        if (todo_nulo) return;
    }
    if (n < 0 || first < 0 || first >= 16) { REC_LOG_N(8, "[RED] BindVertexBuffers first=%d n=%d", first, n); return; }
    if (n > 16 - first) n = 16 - first;
    for (int i = 0; i < n; i++) shp_bind(SHK_VBUF, rg[i].address, rg[i].size);
    if (n == 1 && (unsigned)first < 16 && rg[0].size <= UINT32_MAX) {
        *REC(c, OP_BIND_VBUF1, p_bind_vbuf1) = (p_bind_vbuf1){(uint32_t)first, (uint32_t)rg[0].size, rg[0].address}; return;
    }
    p_bind_vbuf *r = RECN(c, OP_BIND_VBUF, p_bind_vbuf, r, n); r->first = first; r->n = n; memcpy(r->r, rg, sizeof *rg * n);
}
NVN(nvnCommandBufferBindUniformBuffer, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNbufferAddress a, size_t n) {
    if (!cmd_ok(c)) return;   /* r155 (03-1) */
    /* r169 (03-1): stage/slot fuera de rango caian en el record
     * grande con los valores crudos (y shp_bind colocaba el rango
     * igual): el replay recibia un bind que NVN no tiene. Solo el
     * tamano > UINT32_MAX usa el record grande; lo demas se
     * descarta, como bind_handles. */
    if ((unsigned)st >= 6 || (unsigned)i >= 16) { REC_LOG_N(8, "[RED] uniform buffer bound at slot %d of stage %d: dropped", i, st); return; }
    shp_bind(SHK_UBO, a, n);
    if (n <= UINT32_MAX) {
        *REC(c, OP_BIND_UBO_SMALL, p_bind_ubo_small) = (p_bind_ubo_small){(uint16_t)st, (uint16_t)i, (uint32_t)n, a}; return;
    }
    *REC(c, OP_BIND_UBO, p_bind_buf) = (p_bind_buf){st, i, a, n};
}
NVN(nvnCommandBufferBindUniformBuffers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNbufferRange *rg) {
    // Guest hostil (r19): n sin cota leía rg[] fuera del buffer del guest y grababa registros sin fin.
    // NVN tiene 16 slots UBO por etapa: lo que sale de ahí no se puede bindear en el replay.
    if (!cmd_ok(c) || n <= 0 || !rg || first < 0 || first >= 16) return;   /* r155 (03-1) */
    if ((unsigned)st >= 6) { REC_LOG_N(8, "[RED] uniform buffers bound at stage %d: dropped", st); return; }   /* r169 (03-1) */
    if (n > 16 - first) n = 16 - first;
    NVNbufferRange host[16]; if (!rec_read(rg, host, (size_t)n * sizeof *rg)) { ONCE_LOG("[RED] BindUniformBuffers range array is not readable: dropped"); return; }   /* r121 (03-6) */
    for (int i = 0; i < n; i++) h_nvnCommandBufferBindUniformBuffer(c, st, first + i, host[i].address, host[i].size);
}
/* r169 (03-2): el check decia «the bind is dropped» pero el bind
 * se grababa igual (y un slot negativo o un stage fuera de 0..5
 * ni se miraban). Descartar de verdad, como el log anuncia. */
static int ssbo_slot_ok(int st, int i) {   // the replay keeps 16 storage buffer slots a stage (NVN's limit); a higher one is not bound
    if ((unsigned)st < 6 && (unsigned)i < 16) return 1;
    REC_LOG_N(8, "[RED] storage buffer bound at slot %d of stage %d: the host keeps 16 a stage, the bind is dropped", i, st);
    return 0;
}
NVN(nvnCommandBufferBindStorageBuffer, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNbufferAddress a, size_t n) {
    if (!cmd_ok(c) || !ssbo_slot_ok(st, i)) return;   /* r155 (03-1); r169 (03-2) */
    shp_bind(SHK_SSBO, a, n);
    *REC(c, OP_BIND_SSBO, p_bind_buf) = (p_bind_buf){st, i, a, n};
}
NVN(nvnCommandBufferBindStorageBuffers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNbufferRange *rg) {
    if (!cmd_ok(c) || n <= 0 || !rg || first < 0 || first >= 16) return;   // r19: como BindUniformBuffers, 16 slots por etapa; r155 (03-1)
    if ((unsigned)st >= 6) { REC_LOG_N(8, "[RED] storage buffers bound at stage %d: dropped", st); return; }   /* r169 (03-2) */
    if (n > 16 - first) n = 16 - first;
    NVNbufferRange host[16]; if (!rec_read(rg, host, (size_t)n * sizeof *rg)) { ONCE_LOG("[RED] BindStorageBuffers range array is not readable: dropped"); return; }   /* r121 (03-6) */
    for (int i = 0; i < n; i++) { shp_bind(SHK_SSBO, host[i].address, host[i].size); *REC(c, OP_BIND_SSBO, p_bind_buf) = (p_bind_buf){st, first + i, host[i].address, host[i].size}; }
}
static p_bind_handles *bind_handles_defer(NVNcommandBuffer *c, int op, int st, int first, int n, const uint64_t *h, int defer) {
    if (n < 0 || (n && !h)) { REC_LOG_N(8, "[RED] bind handle count %d", n); return NULL; }   /* r83: h NULL con n>0 desreferenciaba en el bucle */
    /* r107 (03-5): stage y primer slot sin validar fuera de
     * separate-textures (r83): un first negativo/enorme o un stage
     * fuera de 0..5 se grababa y la parte valida de un bind que
     * cruzaba el limite se perdia entera en el replay. Misma
     * acotacion y recorte que BindSeparateTextures y los binds de
     * buffers: texturas hasta el fin de la tabla separate, imagenes
     * y samplers separados 32 por etapa. */
    int slots = op == OP_BIND_TEX ? NVN_SEPTEX_SLOT0 + 128 : 32;
    if (st < 0 || st > 5 || first < 0 || first >= slots) { REC_LOG_N(8, "[RED] bind handles stage %d first %d: dropped", st, first); return NULL; }
    if (n > slots - first) n = slots - first;
    /* r178 (03-9): h+done envolvia el puntero guest cerca del fin
     * del espacio y el trozo siguiente (y el src deferred que el
     * replay relee) apuntaba a memoria baja ajena. */
    if (n > 0 && (uint64_t)(uintptr_t)h > UINT64_MAX - (uint64_t)n * sizeof(uint64_t)) { REC_LOG_N(8, "[RED] bind handle array wraps the guest address space: dropped"); return NULL; }
    /* r121 (03-3): el record guarda 32 handles y n>32 se rechazaba
     * entero, pero BindSeparateTextures/BindTextures admiten 128 slots:
     * un bind valido de 33..128 se perdia completo. Se trocea en
     * records de <=32 avanzando first y h; en deferred cada trozo
     * lleva su propio src (h + desplazamiento) para la lectura fresca
     * del replay. r121 (03-6): h guest se copia acotado por trozo. */
    p_bind_handles *first_rec = NULL;
    for (int done = 0; done < n; ) {
        int k = n - done > 32 ? 32 : n - done;
        uint64_t host[32];
        if (!rec_read(h + done, host, (size_t)k * sizeof *h)) { ONCE_LOG("[RED] bind handle array is not readable: dropped"); return first_rec; }
        p_bind_handles *r = RECN(c, op, p_bind_handles, h, k); r->stage = st; r->first = first + done; r->n = k;
        r->defer = defer != 0; r->src = defer ? (uint64_t)(uintptr_t)(h + done) : 0;
        if (!first_rec) first_rec = r;
        // The driver writes each handle into the c2 table as a 32-bit word (texture ID in bits 0-19, sampler ID in bits 20-31), so the GPU never sees the upper half of the 64-bit handle.
        // EA SPORTS FC 27 binds separate textures with bit 32 set (0x1000001d1): read whole, its sampler ID was 4096, beyond any pool, where the GPU reads sampler 0
        for (int i = 0; i < k; i++) r->h[i] = (uint32_t)host[i];
        done += k;
    }
    if (!n) {   /* un bind de 0 handles grababa un record vacio: igual */
        p_bind_handles *r = RECN(c, op, p_bind_handles, h, 0); r->stage = st; r->first = first; r->n = 0; r->defer = defer != 0; r->src = defer ? (uint64_t)(uintptr_t)h : 0;
        first_rec = r;
    }
    // no pool bases are added here: Vulkan resolves the original handles against the queue's pools at replay
    return first_rec;
}
static p_bind_handles *bind_handles(NVNcommandBuffer *c, int op, int st, int first, int n, const uint64_t *h) {
    return bind_handles_defer(c, op, st, first, n, h, 0);
}
// Image (writable texture): handle = texture pool index (GetImageHandle returns it as-is; RegisterImage writes the same table as RegisterTexture)
NVN(nvnCommandBufferBindImages, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNimageHandle *h) {
    bind_handles(c, OP_BIND_IMG, st, first, n, (const uint64_t *)h);
}
// Separate texture binds: on hardware they fill their own handle table (c2 0x168 + 8 slot), apart from BindTexture's, so they go to slots 128 + n (NVN_SEPTEX_SLOT0)
NVN(nvnCommandBufferBindSeparateTextures, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNseparateTextureHandle *h) {
    if (first < 0 || first >= 128) return;   /* r83: 128+first desbordaba int (UB) y el replay descartaba también la parte válida */
    if (n > 128 - first) n = 128 - first;
    bind_handles(c, OP_BIND_TEX, st, NVN_SEPTEX_SLOT0 + first, n, (const uint64_t *)h);
}
NVN(nvnCommandBufferBindSeparateTexture, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNseparateTextureHandle h) { if (i < 0 || i >= 128) return; uint64_t v; memcpy(&v, &h, 8); bind_handles(c, OP_BIND_TEX, st, NVN_SEPTEX_SLOT0 + i, 1, &v); }   /* r83: idem */   // single (Engage): as the plural version
NVN(nvnCommandBufferBindSeparateSamplers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNseparateSamplerHandle *h) {
    bind_handles(c, OP_BIND_SAMP, st, first, n, (const uint64_t *)h);
}
NVN(nvnCommandBufferBindSeparateSampler, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNseparateSamplerHandle h) {
    bind_handles(c, OP_BIND_SAMP, st, i, 1, &h.value);
}
/* r171 (03-7): face se grababa cruda; NVNface es 0..3 (el cull de
 * polygon ya lo acota) y el replay mira los bits FRONT/BACK: un
 * -1 ponia ambas caras y un 4 ninguna, en silencio. */
static int stencil_face_ok(NVNface f) { if ((int)f >= 0 && (int)f <= 3) return 1; REC_LOG_N(8, "[RED] SetStencil face %d: dropped", (int)f); return 0; }
NVN(nvnCommandBufferSetStencilValueMask, void, NVNcommandBuffer *c, NVNface f, int m) { if (stencil_face_ok(f)) *REC(c, OP_STENCIL, p_stencil) = (p_stencil){f, (int)B((uint32_t)m), 0, 0, 0}; }   /* r177 (03-2): mascara/ref fuera del byte crudas, como ClearDepthStencil r176 */
NVN(nvnCommandBufferSetStencilMask, void, NVNcommandBuffer *c, NVNface f, int m) { if (stencil_face_ok(f)) *REC(c, OP_STENCIL, p_stencil) = (p_stencil){f, 0, (int)B((uint32_t)m), 0, 1}; }   /* r177 (03-2) */
NVN(nvnCommandBufferSetStencilRef, void, NVNcommandBuffer *c, NVNface f, int v) { if (stencil_face_ok(f)) *REC(c, OP_STENCIL, p_stencil) = (p_stencil){f, 0, 0, (int)B((uint32_t)v), 2}; }   /* r177 (03-2) */
NVN(nvnCommandBufferSetPolygonOffsetClamp, void, NVNcommandBuffer *c, float fa, float un, float cl) {
    if (!rec_finite(fa) || !rec_finite(un) || !rec_finite(cl)) { REC_LOG_N(8, "[RED] SetPolygonOffsetClamp is not finite: dropped"); return; }   /* r178 (03-4) */
    *REC(c, OP_POLY_OFFSET, p_poly_offset) = (p_poly_offset){fa, un, cl};
}
NVN(nvnCommandBufferDrawArrays, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, int first, int n) { rec_draw(c, (p_draw){pr, first, n, 1, 0, 0}); }
// Indirect: the {count, instances, first, base instance} record at ind is usually written by the GPU earlier in the frame (Hyrule Warriors: Age of Calamity's first battle), so the replay
// issues a Vulkan indirect draw from the pool buffer instead of reading it at record or replay time (vka_draw.c)
NVN(nvnCommandBufferDrawArraysIndirect, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNbufferAddress ind) { rec_draw(c, (p_draw){pr, 0, 0, 1, 0, ind}); }
NVN(nvnCommandBufferDrawElementsInstanced, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib,
    int bv, int bi, int inst) {
    rec_draw_idx(c, (p_draw_idx){pr, it, n, bv, bi, inst, ib});
}
NVN(nvnCommandBufferDispatchCompute, void, NVNcommandBuffer *c, int x, int y, int z) {
    if (x < 0 || y < 0 || z < 0) { REC_LOG_N(8, "[RED] DispatchCompute groups %d/%d/%d: dropped", x, y, z); return; }   /* r175 (03-10): negativos se grababan crudos y el replay los leia como workgroups enormes */
    // The thunk is a tail jump (br), so the return address here is the call site in the game
    *REC(c, OP_DISPATCH, p_dispatch) = (p_dispatch){x, y, z, (uint64_t)__builtin_return_address(0)};
}
// Indirect: the three group counts at ind are read by the GPU when the dispatch runs (nvn_mtl.m dispatch)
NVN(nvnCommandBufferDispatchComputeIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind) {
    if (!cmd_ok(c)) return;   /* r155 (03-1) */
    shp_bind(SHK_IND, ind, 12);
    *REC(c, OP_DISPATCH, p_dispatch) = (p_dispatch){0, 0, 0, (uint64_t)__builtin_return_address(0), ind};
}
NVN(nvnCommandBufferBarrier, void, NVNcommandBuffer *c, int bits) { *(int32_t *)rec(c, OP_BARRIER, 8) = bits; }
NVN(nvnCommandBufferSetTexturePool, void, NVNcommandBuffer *c, const NVNtexturePool *p) { if (!cmd_ok(c)) return; REC(c, OP_SET_TEX_POOL, p_set_pool)->pool = (const dpool_t *)p; CB(c)->tex_base = dpool_base(&g_tpt, p); }   /* r122 (03-1) */
NVN(nvnCommandBufferSetSamplerPool, void, NVNcommandBuffer *c, const NVNsamplerPool *p) { if (!cmd_ok(c)) return; REC(c, OP_SET_SAMP_POOL, p_set_pool)->pool = (const dpool_t *)p; CB(c)->samp_base = dpool_base(&g_spt, p); }   /* r122 (03-1) */

// the bytes a buffer ↔ texture copy reads or writes in its buffer, as the replay computes them (vka_exec.c copy_bt): rows SetCopyRowStride apart (tightly packed
// without it), layers or slices SetCopyImageStride apart. The copy used to name its address with no length, which a shader-code pool reads as the rest of the pool:
// LEGO CITY UNDERCOVER's 1 MiB texture uploads from its 2 GiB pool asked for 272 MiB across 13 parts, more than one join takes (DM_VK_PLACE_JOIN_MB), so every copy that
// crossed two parts failed ("buffer → texture copy source … is not in placed guest RAM") and the game drew black. 0 when the format is not known (the rest of the pool, as before)
/* r177 (03-5): dimensiones de region negativas se grababan crudas
 * (copy_span las trata como 0 pero el record llegaba al replay) y
 * strides de copia negativos igual (copy_span solo usa >0). Los
 * offsets x/y/z no se tocan: sin fuente de que no puedan recortar. */
static int copy_region_ok(const NVNcopyRegion *r, const char *what) {
    if (r->width >= 0 && r->height >= 0 && r->depth >= 0) return 1;
    REC_LOG_N(8, "[RED] %s region %dx%dx%d: dropped", what, r->width, r->height, r->depth); return 0;
}
static uint64_t copy_span(const NVNcommandBuffer *c, const NVNtexture *t, const NVNcopyRegion *r) {
    tex_t th; int bw, bh, bpb = t && !plat_mem_read((uint64_t)(uintptr_t)t, &th, sizeof th) && th.magic == MAGIC('T', 'E', 'X', 0) ? nvn_fmt_bpb(th.d.format, &bw, &bh) : 0;   /* r131 (03-3): d.format guest en sitio */
    if (bpb <= 0 || !r || r->width <= 0 || r->height <= 0) return 0;
    uint64_t wb = ((uint64_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw * (uint64_t)bpb, rows = ((uint64_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh, nz = r->depth > 0 ? (uint64_t)r->depth : 1;
    uint64_t row = cmd_ok(c) && CB(c)->copy_row > 0 ? (uint64_t)CB(c)->copy_row : wb;   /* r122 (03-1) */
    /* r107 (03-3): la multiplicacion envolvia con una region/stride
     * enorme del guest y shp_bind colocaba casi nada de la fuente.
     * Aritmetica saturada: si envuelve, 0 (el resto del pool, el
     * fallback de formato desconocido). */
    __uint128_t img = cmd_ok(c) && CB(c)->copy_img > 0 ? (__uint128_t)(uint64_t)CB(c)->copy_img : (__uint128_t)row * rows;   /* r122 (03-1) */
    __uint128_t span = img * (nz - 1) + (__uint128_t)row * (rows - 1) + wb;
    return span > UINT64_MAX ? 0 : (uint64_t)span;
}

// LEGO CITY UNDERCOVER moves texture storage with GPU buffer copies, so a buffer -> texture copy is mirrored into the texture's storage on the GPU (vka_tex_sync.c
// vka_tex_b2t_mirror, DM_VK_B2T_MIRROR). A lazily placed pool (vka_mem.c) places only what a command names, and the copy names its source buffer alone: the destination's storage is asked for
// here, in one piece (gpb_pool_need joins parts), so the replay finds it placed. Only for what the mirror takes (block-linear, 2D-like, CPU-accessible pool)
static void b2t_need(const tex_t *og) {
    /* r131 (03-3): la textura y su pool guest se leian en sitio
     * (mem, pool, L.size, d.*, pool->flags): fotos host de ambos.
     * r207 (03-1): el comentario se cerraba en «d.* /» y el resto
     * («pool->flags): fotos...») quedaba como codigo: no compilaba. */
    tex_t th; if (!og || plat_mem_read((uint64_t)(uintptr_t)og, &th, sizeof th) || th.magic != MAGIC('T', 'E', 'X', 0)) return;
    const tex_t *o = &th; pool_t ph; uint32_t pool_flags = 0;
    /* r151 (03-5): flags de la foto guest sin pool vivo: mutar
     * CPU_NO_ACCESS/VIRTUAL anunciaba el storage de una textura de
     * un pool finalizado o que no debia anunciarse. */
    if (o->pool && !plat_mem_read((uint64_t)(uintptr_t)o->pool, &ph, sizeof ph) && ph.magic == MAGIC('P', 'O', 'O', 'L') && nvn_pool_registered(o->pool, &ph.mem, &ph.size, &ph.flags)) pool_flags = ph.flags;
    else if (o->pool) return;
    /* r120 (03-6): idem sparse3d: atoi UB/"0junk" y static con
     * carrera entre hilos que graban. Solo "0" exacto apaga. */
    static _Atomic int on = -1;
    /* r136 (03-5): idem sparse3d: "false"/basura encendian en
     * silencio. Bool exacto con rojo; defecto encendido. */
    if (atomic_load_explicit(&on, memory_order_acquire) < 0) { const char *e = getenv("DM_VK_B2T_MIRROR"); int v = nvn_env_vacio(e) || nvn_env_es(e, "1") ? 1 : nvn_env_es(e, "0") ? 0 : -1;   /* r142 (03-10) */ if (v < 0) { LOG("[RED] DM_VK_B2T_MIRROR: want 0 or 1; keeping the default (on)"); v = 1; } atomic_store_explicit(&on, v, memory_order_release); }
    if (!on || !o->mem || !o->pool || !o->L.size || o->d.samples > 1 || (pool_flags & (NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_VIRTUAL))
        || (o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET | NVN_TEXTURE_FLAGS_SPARSE | NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE))
        || (o->d.target != NVN_TEXTURE_TARGET_2D && o->d.target != NVN_TEXTURE_TARGET_2D_ARRAY && o->d.target != NVN_TEXTURE_TARGET_CUBEMAP && o->d.target != NVN_TEXTURE_TARGET_CUBEMAP_ARRAY)) return;
    /* r152 (03-5): r151 acoto los flags al pool registrado pero el
     * anuncio seguia con o->mem/L.size de la foto guest: una textura
     * mutada anunciaba un rango forjado o pasado el pool a
     * gpb_pool_need. Rango registrado, acotado al resto del pool. */
    if (!ph.mem || o->off < 0 || (uint64_t)o->off > ph.size) return;
    { uint64_t need = o->L.size < ph.size - (uint64_t)o->off ? o->L.size : ph.size - (uint64_t)o->off;
      if (need) gpb_pool_need(ph.mem + o->off, need, nvn_fmt_why(o->d.format, "the storage of a buffer -> texture copy's destination", "the storage of a buffer -> texture copy's destination, block-compressed")); }
}
NVN(nvnCommandBufferCopyBufferToTexture, void, NVNcommandBuffer *c, NVNbufferAddress src, const NVNtexture *t, const NVNtextureView *v,
    const NVNcopyRegion *r, int flags) {
    if (!cmd_ok(c)) return;   /* r155 (03-1): ni shp_bind ni b2t_need para un record descartado */
    NVNcopyRegion host_r; view_t host_v; uint8_t has_v;   /* r121 (03-5): region/view guest en sitio */
    if (!rec_read(r, &host_r, sizeof host_r) || !copy_view(&host_v, &has_v, v)) { ONCE_LOG("[RED] CopyBufferToTexture region/view is not readable: dropped"); return; }
    if (!copy_region_ok(&host_r, "CopyBufferToTexture")) return;   /* r177 (03-5) */
    shp_bind(SHK_COPY, src, copy_span(c, t, &host_r));   // the bytes it reads (copy_span)
    b2t_need(CTX(t));   // the destination's storage placed for the mirror (b2t_need)
    p_copy_b2t *o = REC_SNAP(c, OP_COPY_B2T, p_copy_b2t, 1); o->src = src; o->tex = tex_snap(o, SNAP_OFF(p_copy_b2t), 0, t, (uint64_t)__builtin_return_address(0)); o->view = host_v; o->has_view = has_v; o->r = host_r; o->flags = flags;
}
NVN(nvnCommandBufferCopyTextureToBuffer, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r,
    NVNbufferAddress dst, int flags) {
    if (!cmd_ok(c)) return;   /* r155 (03-1) */
    NVNcopyRegion host_r; view_t host_v; uint8_t has_v;   /* r121 (03-5) */
    if (!rec_read(r, &host_r, sizeof host_r) || !copy_view(&host_v, &has_v, v)) { ONCE_LOG("[RED] CopyTextureToBuffer region/view is not readable: dropped"); return; }
    if (!copy_region_ok(&host_r, "CopyTextureToBuffer")) return;   /* r177 (03-5) */
    shp_bind(SHK_COPY, dst, copy_span(c, t, &host_r));   // the bytes it writes (copy_span)
    p_copy_b2t *o = REC_SNAP(c, OP_COPY_T2B, p_copy_b2t, 1); o->src = dst; o->tex = tex_snap(o, SNAP_OFF(p_copy_b2t), 0, t, (uint64_t)__builtin_return_address(0)); o->view = host_v; o->has_view = has_v; o->r = host_r; o->flags = flags;
}
// Clear a texture region with the given value (float / unsigned integer versions; mask = channel write mask)
NVN(nvnCommandBufferClearTexture, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const float *rgba, int mask) {
    NVNcopyRegion host_r; view_t host_v; uint8_t has_v; float host_c[4];   /* r121 (03-5) */
    if (!rec_read(r, &host_r, sizeof host_r) || !rec_read(rgba, host_c, sizeof host_c) || !copy_view(&host_v, &has_v, v)) { ONCE_LOG("[RED] ClearTexture region/colour/view is not readable: dropped"); return; }
    if (!copy_region_ok(&host_r, "ClearTexture")) return;   /* r177 (03-5) */
    /* r181 (03-2): el color float se grababa crudo (NaN/Inf al
     * replay); ClearColor/ClearDepthStencil/SetBlendColor ya
     * descartan no finitos (r178). Misma guarda. */
    if (!rec_finite(host_c[0]) || !rec_finite(host_c[1]) || !rec_finite(host_c[2]) || !rec_finite(host_c[3])) { REC_LOG_N(8, "[RED] ClearTexture colour is not finite: dropped"); return; }
    p_clear_tex *o = REC_SNAP(c, OP_CLEAR_TEX, p_clear_tex, 1); o->tex = tex_snap(o, SNAP_OFF(p_clear_tex), 0, t, (uint64_t)__builtin_return_address(0)); o->view = host_v; o->has_view = has_v; o->r = host_r; o->mask = mask & 0xf; o->is_uint = 0;   /* r177 (03-3) */ memcpy(o->c.f, host_c, 16);
}
NVN(nvnCommandBufferClearTextureui, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const uint32_t *rgba, int mask) {
    NVNcopyRegion host_r; view_t host_v; uint8_t has_v; uint32_t host_c[4];   /* r121 (03-5) */
    if (!rec_read(r, &host_r, sizeof host_r) || !rec_read(rgba, host_c, sizeof host_c) || !copy_view(&host_v, &has_v, v)) { ONCE_LOG("[RED] ClearTextureui region/colour/view is not readable: dropped"); return; }
    if (!copy_region_ok(&host_r, "ClearTextureui")) return;   /* r177 (03-5) */
    p_clear_tex *o = REC_SNAP(c, OP_CLEAR_TEX, p_clear_tex, 1); o->tex = tex_snap(o, SNAP_OFF(p_clear_tex), 0, t, (uint64_t)__builtin_return_address(0)); o->view = host_v; o->has_view = has_v; o->r = host_r; o->mask = mask & 0xf; o->is_uint = 1;   /* r177 (03-3) */ memcpy(o->c.u, host_c, 16);
}
NVN(nvnCommandBufferCopyTextureToTexture, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNcopyRegion *sr,
    const NVNtexture *d, const NVNtextureView *dv, const NVNcopyRegion *dr, int flags) {
    NVNcopyRegion host_sr, host_dr; view_t host_sv, host_dv; uint8_t has_sv, has_dv;   /* r121 (03-5) */
    if (!rec_read(sr, &host_sr, sizeof host_sr) || !rec_read(dr, &host_dr, sizeof host_dr) ||
        !copy_view(&host_sv, &has_sv, sv) || !copy_view(&host_dv, &has_dv, dv)) { ONCE_LOG("[RED] CopyTextureToTexture region/view is not readable: dropped"); return; }
    if (!copy_region_ok(&host_sr, "CopyTextureToTexture source") || !copy_region_ok(&host_dr, "CopyTextureToTexture destination")) return;   /* r177 (03-5) */
    p_copy_t2t *o = REC_SNAP(c, OP_COPY_T2T, p_copy_t2t, 2); o->src = tex_snap(o, SNAP_OFF(p_copy_t2t), 0, s, (uint64_t)__builtin_return_address(0)); o->dst = tex_snap(o, SNAP_OFF(p_copy_t2t), 1, d, (uint64_t)__builtin_return_address(0));
    o->sv = host_sv; o->has_sv = has_sv; o->dv = host_dv; o->has_dv = has_dv; o->sr = host_sr; o->dr = host_dr; o->flags = flags;
}
// A textured rectangle into the bound colour targets, replayed as draw_tex (nvn_mtl.m), using the pools active at execution. Only the handle's lower 32 bits reach the GPU.
// Streets of Rage 4 draws its movie frames into its scene target this way, from a second texture pool. The handle stays pool-relative (as in nxnative and
// bind_handles): baking CB(c)->tex_base/samp_base in here and resolving again at replay (bound_handle) added the base twice with a second pool.
NVN(nvnCommandBufferDrawTexture, void, NVNcommandBuffer *c, NVNtextureHandle h, const NVNdrawTextureRegion *d, const NVNdrawTextureRegion *s) {
    NVNdrawTextureRegion host_d, host_s;   /* r121 (03-5) */
    if (!rec_read(d, &host_d, sizeof host_d) || !rec_read(s, &host_s, sizeof host_s)) { ONCE_LOG("[RED] DrawTexture region is not readable: dropped"); return; }
    *REC(c, OP_DRAW_TEX, p_draw_tex) = (p_draw_tex){(uint32_t)h, host_d, host_s};
}
NVN(nvnCommandBufferSetCopyRowStride, void, NVNcommandBuffer *c, ptrdiff_t st) { if (!cmd_ok(c)) return; if (st < 0) { REC_LOG_N(8, "[RED] SetCopyRowStride %td: dropped", st); return; } p_copy_stride *o = REC(c, OP_COPY_STRIDE, p_copy_stride); o->stride = st; o->image = 0; CB(c)->copy_row = st; }   // copy_row /* r122 (03-1); r177 (03-5): negativo crudo, 0 = empaquetado */
NVN(nvnCommandBufferSetCopyImageStride, void, NVNcommandBuffer *c, ptrdiff_t st) { if (!cmd_ok(c)) return; if (st < 0) { REC_LOG_N(8, "[RED] SetCopyImageStride %td: dropped", st); return; } p_copy_stride *o = REC(c, OP_COPY_STRIDE, p_copy_stride); o->stride = st; o->image = 1; CB(c)->copy_img = st; }   // Link's Awakening; copy_img /* r122 (03-1); r177 (03-5) */
NVN(nvnCommandBufferSetBlendColor, void, NVNcommandBuffer *c, const float *v) {   /* r121 (03-4): v guest en sitio */
    float host[4]; if (!rec_read(v, host, sizeof host)) { ONCE_LOG("[RED] SetBlendColor colour is not readable: dropped"); return; }
    if (!rec_finite(host[0]) || !rec_finite(host[1]) || !rec_finite(host[2]) || !rec_finite(host[3])) { REC_LOG_N(8, "[RED] SetBlendColor colour is not finite: dropped"); return; }   /* r178 (03-3) */
    memcpy(REC(c, OP_BLEND_COLOR, p_blend_color)->rgba, host, 16);
}

// ---------- State objects: packed in place (nvn_obj.h) ----------
/* r130 (03-8): setters/getters/defaults de los state objects
 * (blend/color/channel-mask/multisample/polygon/depth-stencil/
 * vertex-attrib/vertex-stream) guest en sitio, residual r129 para
 * multisample y gemelos para el resto: un objeto corto/solo-lectura/
 * al borde de pagina tumbaba el host. Snapshot host acotado y
 * entrega acotada en todos. */
#define ST_LOAD(T, s, h) st_load_impl(s, h, sizeof *(h))   /* r155 (03-3): toma g_st_mu, ST_STORE lo suelta */
#define ST_LOAD_RO(T, s, h) st_load_ro_impl(s, h, sizeof *(h))
#define ST_STORE(s, h) st_store_impl(s, h, sizeof *(h))
NVN(nvnBlendStateSetDefaults, void, NVNblendState *s) { blend_st h = {0, NVN_BLEND_FUNC_ONE, NVN_BLEND_FUNC_ZERO, NVN_BLEND_FUNC_ONE, NVN_BLEND_FUNC_ZERO, NVN_BLEND_EQUATION_ADD, NVN_BLEND_EQUATION_ADD}; ST_STORE(s, &h); }
NVN(nvnBlendStateSetBlendTarget, void, NVNblendState *s, int t) { blend_st h; if (t < 0 || t > 7) { REC_LOG_N(8, "[RED] BlendState target %d: dropped", t); return; } if (ST_LOAD(blend_st, s, &h)) { h.target = t; ST_STORE(s, &h); } }   /* r155 (03-4): 3 bits truncaban a otro target */
/* r168 (03-7): r155 acoto los numericos de los state objects
 * pero los enums se guardaban en bitfields estrechos: blend
 * func 128 o -1 truncaba a otro func, equation 8 a ADD,
 * overlap se enmascaraba con &3. Setter descartado si algun
 * valor no cabe en su campo. */
NVN(nvnBlendStateSetBlendFunc, void, NVNblendState *s, NVNblendFunc sr, NVNblendFunc dr, NVNblendFunc sa, NVNblendFunc da) { blend_st h; if ((int)sr < 0 || (int)sr > 127 || (int)dr < 0 || (int)dr > 127 || (int)sa < 0 || (int)sa > 127 || (int)da < 0 || (int)da > 127) { REC_LOG_N(8, "[RED] BlendState func %d/%d/%d/%d does not fit: dropped", (int)sr, (int)dr, (int)sa, (int)da); return; } if (ST_LOAD(blend_st, s, &h)) { h.src_rgb = sr; h.dst_rgb = dr; h.src_a = sa; h.dst_a = da; ST_STORE(s, &h); } }
NVN(nvnBlendStateSetBlendEquation, void, NVNblendState *s, NVNblendEquation er, NVNblendEquation ea) { blend_st h; if ((int)er < 0 || (int)er > 7 || (int)ea < 0 || (int)ea > 7) { REC_LOG_N(8, "[RED] BlendState equation %d/%d does not fit: dropped", (int)er, (int)ea); return; } if (ST_LOAD(blend_st, s, &h)) { h.eq_rgb = er; h.eq_a = ea; ST_STORE(s, &h); } }   /* r168 (03-7) */
NVN(nvnBlendStateSetAdvancedMode, void, NVNblendState *s, NVNblendAdvancedMode mode) { blend_st h; if ((unsigned)mode > NVN_BLEND_ADVANCED_MODE_HSL_LUMINOSITY) { REC_LOG_N(8, "[RED] BlendState advanced mode %d: dropped", (int)mode); return; } if (ST_LOAD(blend_st, s, &h)) { h.adv = mode; ST_STORE(s, &h); } }   /* r177 (03-8): un modo inventado pisaba el anterior con 0; los demas setters descartan */
NVN(nvnBlendStateSetAdvancedPremultipliedSrc, void, NVNblendState *s, uint32_t pm) { blend_st h; if (ST_LOAD(blend_st, s, &h)) { h.adv_npm = !B(pm); ST_STORE(s, &h); } }
NVN(nvnBlendStateSetAdvancedOverlap, void, NVNblendState *s, NVNblendAdvancedOverlap o) { blend_st h; if ((int)o < 0 || (int)o > 3) { REC_LOG_N(8, "[RED] BlendState advanced overlap %d does not fit: dropped", (int)o); return; } if (ST_LOAD(blend_st, s, &h)) { h.adv_ovl = (unsigned)o & 3; ST_STORE(s, &h); } }   /* r168 (03-7) */
NVN(nvnColorStateSetDefaults, void, NVNcolorState *s) { color_st h = {0, NVN_LOGIC_OP_COPY, NVN_ALPHA_FUNC_ALWAYS}; ST_STORE(s, &h); }
NVN(nvnColorStateSetBlendEnable, void, NVNcolorState *s, int i, uint32_t en) { color_st h; if (i < 0 || i > 7) { REC_LOG_N(8, "[RED] ColorState blend target %d: dropped", i); return; } if (!ST_LOAD(color_st, s, &h)) return; /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */ h.blend_en = B(en) ? (h.blend_en | 1u << i) : (h.blend_en & ~(1u << i)); ST_STORE(s, &h); }
NVN(nvnChannelMaskStateSetDefaults, void, NVNchannelMaskState *s) { chmask_st h = {0xffffffffu}; ST_STORE(s, &h); }   /* r155 (03-5): exigia leer el objeto, como ningun otro defaults: uno corto/solo-escritura quedaba sin defaults */
NVN(nvnChannelMaskStateSetChannelMask, void, NVNchannelMaskState *s, int i, uint32_t r, uint32_t g, uint32_t b, uint32_t a) {
    chmask_st h; if (i < 0 || i > 7) { REC_LOG_N(8, "[RED] ChannelMaskState target %d: dropped", i); return; } if (!ST_LOAD(chmask_st, s, &h)) return; /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
    uint32_t m = (B(r) ? 1 : 0) | (B(g) ? 2 : 0) | (B(b) ? 4 : 0) | (B(a) ? 8 : 0);
    h.mask = (h.mask & ~(0xfu << (4 * i))) | m << (4 * i); ST_STORE(s, &h);
}
NVN(nvnMultisampleStateSetDefaults, void, NVNmultisampleState *s) { ms_st h = {0}; h.enable = 1; ST_STORE(s, &h); }   /* r155 (03-5): plat directo fuera del mutex de familia */
NVN(nvnMultisampleStateSetMultisampleEnable, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.enable = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnMultisampleStateSetSamples, void, NVNmultisampleState *s, int n) { ms_st h; if (n != 0 && n != 1 && n != 2 && n != 4 && n != 8) { REC_LOG_N(8, "[RED] MultisampleState samples %d: dropped", n); return; }   /* r177 (03-10): 0..255 crudo; el dominio interno es {0,1,2,4,8} (TextureBuilderSetSamples) */ if (ST_LOAD(ms_st, s, &h)) { h.samples = (uint8_t)n; ST_STORE(s, &h); } }   /* r155 (03-4) */
NVN(nvnMultisampleStateSetAlphaToCoverageEnable, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.a2c = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnMultisampleStateSetSampleLocationsEnable, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.sl_en = B(e) != 0; ST_STORE(s, &h); } }
/* r181 (03-7): no-op mudo total: el juego creia puestas sus
 * posiciones de muestra y la imagen salia con las de defecto sin
 * rastro. Se anuncia una vez; el replay no las aplica (parcial). */
NVN(nvnMultisampleStateSetSampleLocations, void, NVNmultisampleState *s, int start, int n, const float *v) { (void)s; (void)start; (void)n; (void)v; ONCE_LOG("[RED] MultisampleStateSetSampleLocations: sample locations are not supported on the host; the defaults stand"); }
NVN(nvnMultisampleStateGetSamples, int, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.samples : 0; }
NVN(nvnMultisampleStateGetMultisampleEnable, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.enable : 0; }
NVN(nvnPolygonStateSetDefaults, void, NVNpolygonState *s) { poly_st h = {NVN_FACE_NONE, NVN_FRONT_FACE_CCW, NVN_POLYGON_MODE_FILL, 0}; ST_STORE(s, &h); }
/* r168 (03-8): idem 03-7 en polygon (cull 2b, front 1b, mode
 * 2b, offset enables 3b), depth/stencil (funcs y ops 4b),
 * color (alpha func y logic op 4b) y el fmt de vertex attrib
 * (8b; su offset ya lo acoto r155). */
NVN(nvnPolygonStateSetCullFace, void, NVNpolygonState *s, NVNface f) { poly_st h; if ((int)f < 0 || (int)f > 3) { REC_LOG_N(8, "[RED] PolygonState cull face %d does not fit: dropped", (int)f); return; } if (ST_LOAD(poly_st, s, &h)) { h.cull = f; ST_STORE(s, &h); } }
NVN(nvnPolygonStateSetFrontFace, void, NVNpolygonState *s, NVNfrontFace f) { poly_st h; if ((int)f < 0 || (int)f > 1) { REC_LOG_N(8, "[RED] PolygonState front face %d does not fit: dropped", (int)f); return; } if (ST_LOAD(poly_st, s, &h)) { h.front = f; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnPolygonStateSetPolygonMode, void, NVNpolygonState *s, NVNpolygonMode m) { poly_st h; if ((int)m < 0 || (int)m > 3) { REC_LOG_N(8, "[RED] PolygonState mode %d does not fit: dropped", (int)m); return; } if (ST_LOAD(poly_st, s, &h)) { h.mode = m; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnPolygonStateSetPolygonOffsetEnables, void, NVNpolygonState *s, int e) { poly_st h; if (e < 0 || e > 7) { REC_LOG_N(8, "[RED] PolygonState offset enables %d does not fit: dropped", e); return; } if (ST_LOAD(poly_st, s, &h)) { h.offset_en = e; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnDepthStencilStateSetDefaults, void, NVNdepthStencilState *s) {
    ds_st h = {0, 1, NVN_DEPTH_FUNC_LESS, 0, NVN_STENCIL_FUNC_ALWAYS, NVN_STENCIL_FUNC_ALWAYS,
               NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP};
    ST_STORE(s, &h);
}
NVN(nvnDepthStencilStateSetDepthTestEnable, void, NVNdepthStencilState *s, uint32_t e) { ds_st h; if (ST_LOAD(ds_st, s, &h)) { h.dt = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnDepthStencilStateSetDepthWriteEnable, void, NVNdepthStencilState *s, uint32_t e) { ds_st h; if (ST_LOAD(ds_st, s, &h)) { h.dw = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnDepthStencilStateSetDepthFunc, void, NVNdepthStencilState *s, NVNdepthFunc f) { ds_st h; if ((int)f < 0 || (int)f > 15) { REC_LOG_N(8, "[RED] DepthStencilState depth func %d does not fit: dropped", (int)f); return; } if (ST_LOAD(ds_st, s, &h)) { h.df = f; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnDepthStencilStateSetStencilTestEnable, void, NVNdepthStencilState *s, uint32_t e) { ds_st h; if (ST_LOAD(ds_st, s, &h)) { h.st = B(e) != 0; ST_STORE(s, &h); } }
/* r172 (03-1): la cara de estado no se validaba (r171 solo cerro
 * los setters del command buffer): -1 ponia ambas caras y 4
 * ninguna pero guardaba igual. Fuera de 0..3, descartado. */
NVN(nvnDepthStencilStateSetStencilFunc, void, NVNdepthStencilState *s, NVNface f, NVNstencilFunc fn) { ds_st h; if ((int)f < 0 || (int)f > 3) { REC_LOG_N(8, "[RED] DepthStencilState stencil face %d: dropped", (int)f); return; } if ((int)fn < 0 || (int)fn > 15) { REC_LOG_N(8, "[RED] DepthStencilState stencil func %d does not fit: dropped", (int)fn); return; } if (!ST_LOAD(ds_st, s, &h)) return; if (f & NVN_FACE_FRONT) h.sf_f = fn; if (f & NVN_FACE_BACK) h.sf_b = fn; ST_STORE(s, &h); }   /* r168 (03-8) */
NVN(nvnDepthStencilStateSetStencilOp, void, NVNdepthStencilState *s, NVNface f, NVNstencilOp fail, NVNstencilOp zfail, NVNstencilOp zpass) {
    ds_st h; if ((int)f < 0 || (int)f > 3) { REC_LOG_N(8, "[RED] DepthStencilState stencil face %d: dropped", (int)f); return; }   /* r172 (03-1) */
    if ((int)fail < 0 || (int)fail > 15 || (int)zfail < 0 || (int)zfail > 15 || (int)zpass < 0 || (int)zpass > 15) { REC_LOG_N(8, "[RED] DepthStencilState stencil op %d/%d/%d does not fit: dropped", (int)fail, (int)zfail, (int)zpass); return; }   /* r168 (03-8) */
    if (!ST_LOAD(ds_st, s, &h)) return;
    if (f & NVN_FACE_FRONT) { h.fail_f = fail; h.zfail_f = zfail; h.zpass_f = zpass; }
    if (f & NVN_FACE_BACK) { h.fail_b = fail; h.zfail_b = zfail; h.zpass_b = zpass; }
    ST_STORE(s, &h);
}
NVN(nvnVertexAttribStateSetDefaults, void, NVNvertexAttribState *s) { va_st h = {0, 0, 0}; ST_STORE(s, &h); }
NVN(nvnVertexAttribStateSetFormat, void, NVNvertexAttribState *s, NVNformat f, ptrdiff_t off) { va_st h;
    /* r155 (03-4): fuera de rango se logueaba y se guardaba igual,
     * truncado a 19 bits (un offset negativo volvia como uno enorme
     * pequeno): el estado queda como estaba. */
    if (off < 0 || off >= (1 << 19)) { REC_LOG_N(8, "[RED] vertex attribute offset %td exceeds the packed range: dropped", off); return; }
    if ((int)f < 0 || (int)f > 255) { REC_LOG_N(8, "[RED] vertex attribute format %d does not fit: dropped", (int)f); return; }   /* r168 (03-8) */
    { int nvn_fmt_bpb(int, int *, int *); if ((int)f && !nvn_fmt_bpb((int)f, NULL, NULL)) REC_LOG_N(8, "[RED] vertex attribute format %#x is not a known format: kept as given, the backend has no size for it", (unsigned)f); }   /* r206 (03-4): como TextureBuilder r188, aqui se guardaba mudo */
    if (!ST_LOAD(va_st, s, &h)) return;
    h.fmt = f; h.offset = (uint32_t)off; ST_STORE(s, &h);
}
NVN(nvnVertexAttribStateSetStreamIndex, void, NVNvertexAttribState *s, int i) { va_st h; if (i < 0 || i > 31) { REC_LOG_N(8, "[RED] vertex attribute stream %d: dropped", i); return; } if (ST_LOAD(va_st, s, &h)) { h.stream = i; ST_STORE(s, &h); } }   /* r155 (03-4): 5 bits */
NVN(nvnVertexStreamStateSetDefaults, void, NVNvertexStreamState *s) { vs_st h = {0, 0}; ST_STORE(s, &h); }
NVN(nvnVertexStreamStateSetStride, void, NVNvertexStreamState *s, ptrdiff_t st) { vs_st h; if (st < 0 || st > 0xffffffffLL) { REC_LOG_N(8, "[RED] vertex stream stride %td: dropped", st); return; } if (ST_LOAD(vs_st, s, &h)) { h.stride = (uint32_t)st; ST_STORE(s, &h); } }   /* r155 (03-4): negativo -> stride enorme */
NVN(nvnVertexStreamStateSetDivisor, void, NVNvertexStreamState *s, int d) { vs_st h; if (d < 0) { REC_LOG_N(8, "[RED] vertex stream divisor %d: dropped", d); return; } if (ST_LOAD(vs_st, s, &h)) { h.divisor = d; ST_STORE(s, &h); } }   /* r155 (03-4) */
NVN(nvnVertexStreamStateGetStride, ptrdiff_t, const NVNvertexStreamState *s) { vs_st h; return ST_LOAD_RO(vs_st, s, &h) ? (ptrdiff_t)h.stride : 0; }
NVN(nvnVertexStreamStateGetDivisor, int, const NVNvertexStreamState *s) { vs_st h; return ST_LOAD_RO(vs_st, s, &h) ? h.divisor : 0; }
NVN(nvnVertexAttribStateGetFormat, void, const NVNvertexAttribState *s, NVNformat *f, ptrdiff_t *off) {
    va_st h; if (!ST_LOAD_RO(va_st, s, &h)) return; NVNformat hf = (NVNformat)h.fmt; ptrdiff_t ho = (ptrdiff_t)h.offset;
    rec_write(f, &hf, sizeof hf); rec_write(off, &ho, sizeof ho);
}
NVN(nvnVertexAttribStateGetStreamIndex, int, const NVNvertexAttribState *s) { va_st h; return ST_LOAD_RO(va_st, s, &h) ? h.stream : 0; }
NVN(nvnColorStateSetAlphaTest, void, NVNcolorState *s, NVNalphaFunc f) { color_st h; if ((int)f < 0 || (int)f > 15) { REC_LOG_N(8, "[RED] ColorState alpha func %d does not fit: dropped", (int)f); return; } if (ST_LOAD(color_st, s, &h)) { h.alpha_func = (uint32_t)f; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnColorStateSetLogicOp, void, NVNcolorState *s, NVNlogicOp op) { color_st h; if ((int)op < 0 || (int)op > 15) { REC_LOG_N(8, "[RED] ColorState logic op %d does not fit: dropped", (int)op); return; } if (ST_LOAD(color_st, s, &h)) { h.logic_op = (uint32_t)op; ST_STORE(s, &h); } }   /* r168 (03-8) */
NVN(nvnColorStateGetBlendEnable, NVNboolean, const NVNcolorState *s, int i) { color_st h; if (i < 0 || i >= 8) { REC_LOG_N(8, "[RED] ColorStateGetBlendEnable target %d: answering false anyway", i); return 0; } return ST_LOAD_RO(color_st, s, &h) && (h.blend_en >> i & 1); } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
NVN(nvnColorStateGetAlphaTest, NVNalphaFunc, const NVNcolorState *s) { color_st h; return ST_LOAD_RO(color_st, s, &h) ? (NVNalphaFunc)h.alpha_func : 0; }
NVN(nvnColorStateGetLogicOp, NVNlogicOp, const NVNcolorState *s) { color_st h; return ST_LOAD_RO(color_st, s, &h) ? (NVNlogicOp)h.logic_op : 0; }
NVN(nvnChannelMaskStateGetChannelMask, void, const NVNchannelMaskState *s, int i, NVNboolean *r, NVNboolean *g, NVNboolean *b, NVNboolean *a) {
    chmask_st h; if (i < 0 || i >= 8) REC_LOG_N(8, "[RED] ChannelMaskStateGetChannelMask target %d: answering no channels anyway", i); uint32_t m = ST_LOAD_RO(chmask_st, s, &h) && i >= 0 && i < 8 ? h.mask >> (4 * i) & 0xf : 0; /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */
    NVNboolean hr = (m & 1) != 0, hg = (m & 2) != 0, hb = (m & 4) != 0, ha = (m & 8) != 0;
    rec_write(r, &hr, sizeof hr); rec_write(g, &hg, sizeof hg); rec_write(b, &hb, sizeof hb); rec_write(a, &ha, sizeof ha);
}
NVN(nvnBlendStateGetBlendTarget, int, const NVNblendState *s) { blend_st h; return ST_LOAD_RO(blend_st, s, &h) ? (int)h.target : 0; }
NVN(nvnBlendStateGetBlendFunc, void, const NVNblendState *s, NVNblendFunc *sr, NVNblendFunc *dr, NVNblendFunc *sa, NVNblendFunc *da) {
    blend_st h; if (!ST_LOAD_RO(blend_st, s, &h)) return;
    NVNblendFunc hsr = (NVNblendFunc)h.src_rgb, hdr = (NVNblendFunc)h.dst_rgb, hsa = (NVNblendFunc)h.src_a, hda = (NVNblendFunc)h.dst_a;
    rec_write(sr, &hsr, sizeof hsr); rec_write(dr, &hdr, sizeof hdr); rec_write(sa, &hsa, sizeof hsa); rec_write(da, &hda, sizeof hda);
}
NVN(nvnBlendStateGetBlendEquation, void, const NVNblendState *s, NVNblendEquation *er, NVNblendEquation *ea) {
    blend_st h; if (!ST_LOAD_RO(blend_st, s, &h)) return;
    NVNblendEquation her = (NVNblendEquation)h.eq_rgb, hea = (NVNblendEquation)h.eq_a;
    rec_write(er, &her, sizeof her); rec_write(ea, &hea, sizeof hea);
}
NVN(nvnBlendStateGetAdvancedMode, NVNblendAdvancedMode, const NVNblendState *s) { blend_st h; return ST_LOAD_RO(blend_st, s, &h) ? (NVNblendAdvancedMode)h.adv : 0; }
NVN(nvnBlendStateGetAdvancedPremultipliedSrc, NVNboolean, const NVNblendState *s) { blend_st h; return ST_LOAD_RO(blend_st, s, &h) ? !h.adv_npm : 0; }
NVN(nvnBlendStateGetAdvancedOverlap, NVNblendAdvancedOverlap, const NVNblendState *s) { blend_st h; return ST_LOAD_RO(blend_st, s, &h) ? (NVNblendAdvancedOverlap)h.adv_ovl : 0; }
NVN(nvnPolygonStateGetCullFace, NVNface, const NVNpolygonState *s) { poly_st h; return ST_LOAD_RO(poly_st, s, &h) ? (NVNface)h.cull : 0; }
NVN(nvnPolygonStateGetFrontFace, NVNfrontFace, const NVNpolygonState *s) { poly_st h; return ST_LOAD_RO(poly_st, s, &h) ? (NVNfrontFace)h.front : 0; }
NVN(nvnPolygonStateGetPolygonMode, NVNpolygonMode, const NVNpolygonState *s) { poly_st h; return ST_LOAD_RO(poly_st, s, &h) ? (NVNpolygonMode)h.mode : 0; }
NVN(nvnPolygonStateGetPolygonOffsetEnables, NVNpolygonOffsetEnable, const NVNpolygonState *s) { poly_st h; return ST_LOAD_RO(poly_st, s, &h) ? (NVNpolygonOffsetEnable)h.offset_en : 0; }
NVN(nvnDepthStencilStateGetDepthTestEnable, NVNboolean, const NVNdepthStencilState *s) { ds_st h; return ST_LOAD_RO(ds_st, s, &h) ? h.dt : 0; }
NVN(nvnDepthStencilStateGetDepthWriteEnable, NVNboolean, const NVNdepthStencilState *s) { ds_st h; return ST_LOAD_RO(ds_st, s, &h) ? h.dw : 0; }
NVN(nvnDepthStencilStateGetDepthFunc, NVNdepthFunc, const NVNdepthStencilState *s) { ds_st h; return ST_LOAD_RO(ds_st, s, &h) ? (NVNdepthFunc)h.df : 0; }
NVN(nvnDepthStencilStateGetStencilTestEnable, NVNboolean, const NVNdepthStencilState *s) { ds_st h; return ST_LOAD_RO(ds_st, s, &h) ? h.st : 0; }
NVN(nvnDepthStencilStateGetStencilFunc, NVNstencilFunc, const NVNdepthStencilState *s, NVNface f) { ds_st h; if ((int)f <= 0 || (int)f > 3) { REC_LOG_N(8, "[RED] DepthStencilStateGetStencilFunc face %d: answering 0 anyway", (int)f); return 0; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */ return ST_LOAD_RO(ds_st, s, &h) ? (NVNstencilFunc)(f == NVN_FACE_BACK ? h.sf_b : h.sf_f) : 0; }   /* r177 (03-7): cara inventada aliasaba front; los setters descartan fuera de 0..3 (r172) */
NVN(nvnDepthStencilStateGetStencilOp, void, const NVNdepthStencilState *s, NVNface f, NVNstencilOp *fail, NVNstencilOp *zfail, NVNstencilOp *zpass) {
    ds_st h; if ((int)f <= 0 || (int)f > 3) { REC_LOG_N(8, "[RED] DepthStencilStateGetStencilOp face %d: the outs are left untouched", (int)f); return; } /* r187 (03-9): rechazo/respuesta muda, ver ronda-187 */   /* r177 (03-7) */
    if (!ST_LOAD_RO(ds_st, s, &h)) return; int b = f == NVN_FACE_BACK;
    NVNstencilOp hfail = (NVNstencilOp)(b ? h.fail_b : h.fail_f), hzfail = (NVNstencilOp)(b ? h.zfail_b : h.zfail_f), hzpass = (NVNstencilOp)(b ? h.zpass_b : h.zpass_f);
    rec_write(fail, &hfail, sizeof hfail); rec_write(zfail, &hzfail, sizeof hzfail); rec_write(zpass, &hzpass, sizeof hzpass);
}
NVN(nvnMultisampleStateSetAlphaToCoverageDither, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.a2c_dither = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnMultisampleStateSetRasterSamples, void, NVNmultisampleState *s, int n) { ms_st h; if (n != 0 && n != 1 && n != 2 && n != 4 && n != 8) { REC_LOG_N(8, "[RED] MultisampleState raster samples %d: dropped", n); return; }   /* r177 (03-10) */ if (ST_LOAD(ms_st, s, &h)) { h.raster_samples = (uint8_t)n; ST_STORE(s, &h); } }   /* r155 (03-4) */
NVN(nvnMultisampleStateSetCoverageModulationMode, void, NVNmultisampleState *s, NVNcoverageModulationMode m) { ms_st h; if ((int)m < 0 || (int)m > 255) { REC_LOG_N(8, "[RED] MultisampleState coverage modulation mode %d: dropped", (int)m); return; } if (ST_LOAD(ms_st, s, &h)) { h.cov_mod = (uint8_t)m; ST_STORE(s, &h); } }   /* r155 (03-4) */
NVN(nvnMultisampleStateSetCoverageToColorEnable, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.cov2color_en = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnMultisampleStateSetCoverageToColorOutput, void, NVNmultisampleState *s, int i) { ms_st h; if (i < 0 || i > 7) { REC_LOG_N(8, "[RED] MultisampleState coverage-to-colour output %d: dropped", i); return; }   /* r177 (03-10): hay 8 targets */ if (ST_LOAD(ms_st, s, &h)) { h.cov2color_out = (uint8_t)i; ST_STORE(s, &h); } }   /* r155 (03-4) */
NVN(nvnMultisampleStateSetSampleLocationsGridEnable, void, NVNmultisampleState *s, uint32_t e) { ms_st h; if (ST_LOAD(ms_st, s, &h)) { h.sl_grid = B(e) != 0; ST_STORE(s, &h); } }
NVN(nvnMultisampleStateGetAlphaToCoverageEnable, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.a2c : 0; }
NVN(nvnMultisampleStateGetAlphaToCoverageDither, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.a2c_dither : 0; }
NVN(nvnMultisampleStateGetRasterSamples, int, NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.raster_samples : 0; }
NVN(nvnMultisampleStateGetCoverageModulationMode, NVNcoverageModulationMode, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? (NVNcoverageModulationMode)h.cov_mod : 0; }
NVN(nvnMultisampleStateGetCoverageToColorEnable, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.cov2color_en : 0; }
NVN(nvnMultisampleStateGetCoverageToColorOutput, int, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.cov2color_out : 0; }
NVN(nvnMultisampleStateGetSampleLocationsEnable, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.sl_en : 0; }
NVN(nvnMultisampleStateGetSampleLocationsGridEnable, NVNboolean, const NVNmultisampleState *s) { ms_st h; return ST_LOAD_RO(ms_st, s, &h) ? h.sl_grid : 0; }
// Transform feedback (vertex outputs captured into buffers): Pokémon Legends: Z-A skins its characters this way. A vertex-only program writes skinned positions and packed normals / tangents
// under rasterizer discard, and the character draws read those buffers as vertex streams. Recorded here and run at replay by the shader's main0_tf entry point, a vertex function that stores the
// captured outputs into the bound buffers (dmsh_build.py vs_tf, the layout from the program's control section; nvn_mtl.m tf_* for the replay)
NVN(nvnCommandBufferBindTransformFeedbackBuffer, void, NVNcommandBuffer *c, int i, NVNbufferAddress a, size_t n) {
    /* r170 (03-2): la forma plural acota a los 4 buffers TF y la
     * singular grababa i crudo (y hacia shp_bind igual). */
    if (!cmd_ok(c)) return;
    if (i < 0 || i >= 4) { REC_LOG_N(8, "[RED] BindTransformFeedbackBuffer index %d: dropped", i); return; }
    shp_bind(SHK_XFB, a, n); *REC(c, OP_TF_BIND, p_tf_bind) = (p_tf_bind){i, 0, a, n};
}
NVN(nvnCommandBufferBindTransformFeedbackBuffers, void, NVNcommandBuffer *c, int first, int n, const NVNbufferRange *r) {
    if (!cmd_ok(c) || n <= 0 || !r || first < 0 || first >= 4) return;   // r19: n sin cota leía r[] fuera; TF tiene 4 buffers; r125 (03-9)
    if (n > 4 - first) n = 4 - first;
    NVNbufferRange host[4]; if (!rec_read(r, host, (size_t)n * sizeof *r)) { ONCE_LOG("[RED] BindTransformFeedbackBuffers range array is not readable: dropped"); return; }   /* r121 (03-6) */
    for (int i = 0; i < n; i++) { shp_bind(SHK_XFB, host[i].address, host[i].size); *REC(c, OP_TF_BIND, p_tf_bind) = (p_tf_bind){first + i, 0, host[i].address, host[i].size}; }
}
NVN(nvnCommandBufferBeginTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { if (!cmd_ok(c)) return; shp_bind(SHK_XFB, a, 0); *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){0, 0, a}; }
NVN(nvnCommandBufferEndTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { if (!cmd_ok(c)) return; shp_bind(SHK_XFB, a, 0); *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){1, 0, a}; }
NVN(nvnCommandBufferPauseTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { if (!cmd_ok(c)) return; shp_bind(SHK_XFB, a, 0); *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){2, 0, a}; }
NVN(nvnCommandBufferResumeTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { if (!cmd_ok(c)) return; shp_bind(SHK_XFB, a, 0); *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){3, 0, a}; }
NVN(nvnCommandBufferDrawTransformFeedback, void, NVNcommandBuffer *c, NVNdrawPrimitive m, NVNbufferAddress a) {
    /* r177 (03-1): grababa OP_DRAW directo saltando rec_draw: prim
     * cruda sin el rango 0..10 de r173, ind=a+16 envolvia cerca de
     * UINT64_MAX y shp_bind corria antes de validar. */
    if (!cmd_ok(c)) return;
    if ((unsigned)m > 10 || a > UINT64_MAX - 16) { REC_LOG_N(8, "[RED] DrawTransformFeedback primitive %d at %#llx: dropped", (int)m, (unsigned long long)a); return; }
    shp_bind(SHK_XFB, a, 0);
    rec_draw(c, (p_draw){.prim=m,.instances=1,.ind=a+16});
}

// NVN2's Z-cull compression hint for 32-bit float depth: the host's depth buffers keep their own compression, so there is nothing to set (Fire Emblem Fortune's Weave)
NVN_NOPROTO(nvnCommandBufferSetZCullZF32CompressionEnable, void, NVNcommandBuffer *c, uint32_t on) { (void)c; if (on & 0xff) ONCE_LOG("SetZCullZF32CompressionEnable on: the host depth buffers keep their own compression; later calls not logged"); }   /* r183 (03-10) */

// ---------- NVN2's DLSS ----------
// A Switch 2 game calls DLSS through NVN itself (Fire Emblem Fortune's Weave's gfxa::TaskDLSS: main+0x1913b48 makes the network, main+0xb70f00 evaluates it): a neural network on NVIDIA's GPU, with
// no counterpart here. The replay draws a stand-in from the same things (colour, depth, motion vectors at the input's size, the jitter, a history reset): on Vulkan, vka_exec.c dlss_eval; upstream's Mac host, MetalFX
// The builder and the parameters are packed in place: the game's builder is 0x108 bytes of its stack frame, and the parameters hold no more than the driver's own, which keeps the same fields for
// its getters. The network's texture IDs and storage are the driver's own needs, which the scaler does not have, so they are taken and dropped
typedef struct { int32_t w, h, method, preset; uint32_t flags; } dlss_builder_t;
typedef dlss_builder_t dlss_net_t;   // the network keeps what it was built with: the game gives it 0x800 bytes
typedef struct { const NVNtexture *tex[DLSS_TEXTURES]; int32_t iw, ih, base[DLSS_TEXTURES][2]; float mv[2], jitter[2], pre_exposure; uint32_t reset; } dlss_params_t;
static inline int dlss_ceil_div(int v, int d) { return v / d + (v % d != 0); }   /* r118 (03-8): v+d-1 envolvia int con v cerca de INT_MAX */
// The output is this many times the input, by the builder's method (read from the game's choice at main+0x1913c24: output / input of 2 and under is 0, 3 is 1, 1 is 2)
static int dlss_factor(int method) { return method == 1 ? 3 : method == 2 ? 1 : 2; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetDefaults, void, dlss_builder_t *b) { dlss_builder_t h = {0}; dlb_store(b, &h); }   /* r155 (03-2): defaults bajo el mismo mutex */   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
/* r181 (03-9): el device se ignoraba en silencio (el stand-in no
 * lo usa); se dice una vez en vez de fingir que quedo guardado. */
NVN_NOPROTO(nvnDlssNetworkBuilderSetDevice, void, dlss_builder_t *b, NVNdevice *d) { (void)b; (void)d; ONCE_LOG("[RED] DlssNetworkBuilderSetDevice: the device is not kept (the DLSS stand-in needs none)"); }
/* r130 (03-9): builder/parametros/network DLSS guest en sitio
 * (residual r129; ParametersSetDefaults ni entro en r129).
 * Snapshot host acotado y entrega acotada en todos. */
static int dlb_load(const dlss_builder_t *b, dlss_builder_t *h) { return dl_load_impl(&g_dlss_mu, &t_dlss_held, b, h, sizeof *h); }   /* r155 (03-2) */
static int dlb_load_ro(const dlss_builder_t *b, dlss_builder_t *h) { return dl_load_ro_impl(&g_dlss_mu, b, h, sizeof *h); }
static void dlb_store(dlss_builder_t *b, const dlss_builder_t *h) { dl_store_impl(&g_dlss_mu, &t_dlss_held, b, h, sizeof *h); }
NVN_NOPROTO(nvnDlssNetworkBuilderSetOutputResolution, void, dlss_builder_t *b, int w, int h) { dlss_builder_t x; if (dlb_load(b, &x)) { x.w = w; x.h = h; dlb_store(b, &x); } }
NVN_NOPROTO(nvnDlssNetworkBuilderSetMethod, void, dlss_builder_t *b, int m) { dlss_builder_t x; if (dlb_load(b, &x)) { x.method = m; dlb_store(b, &x); } }
NVN_NOPROTO(nvnDlssNetworkBuilderSetPreset, void, dlss_builder_t *b, int p) { dlss_builder_t x; if (dlb_load(b, &x)) { x.preset = p; dlb_store(b, &x); } }
NVN_NOPROTO(nvnDlssNetworkBuilderSetFlags, void, dlss_builder_t *b, uint32_t f) { dlss_builder_t x; if (dlb_load(b, &x)) { x.flags = f; dlb_store(b, &x); } }
NVN_NOPROTO(nvnDlssNetworkBuilderSetMaxEvaluationEntries, void, dlss_builder_t *b, int n) { (void)b; (void)n; ONCE_LOG("[RED] DlssNetworkBuilderSetMaxEvaluationEntries: not kept (the DLSS stand-in needs none); later calls not logged"); }   /* r183 (03-4): mudos, a diferencia de SetDevice (r181) */
NVN_NOPROTO(nvnDlssNetworkBuilderSetTextureIDs, void, dlss_builder_t *b, const void *pool, const int *ids, int n) { (void)b; (void)pool; (void)ids; (void)n; ONCE_LOG("[RED] DlssNetworkBuilderSetTextureIDs: not kept (the DLSS stand-in needs none); later calls not logged"); }   /* r183 (03-4) */
NVN_NOPROTO(nvnDlssNetworkBuilderSetStorage, void, dlss_builder_t *b, void *mem, size_t n) { (void)b; (void)mem; (void)n; ONCE_LOG("[RED] DlssNetworkBuilderSetStorage: not kept (the DLSS stand-in keeps its own memory); later calls not logged"); }   /* r183 (03-4) */
/* r181 (03-9): respondia 0x1000 incluso con builder nulo/ilegible,
 * sin cargarlo como los demas getters DLSS: un builder roto recibia
 * un tamano plausible. Sin builder legible, 0. */
NVN_NOPROTO(nvnDlssNetworkBuilderGetStorageSize, size_t, const dlss_builder_t *b) { dlss_builder_t x; return dlb_load_ro(b, &x) ? 0x1000 : 0; }   // the stand-in keeps its memory on the host's side; a page, for a game that allocates what it is told
// The argument order is NGX's NGX_DLSS_GET_OPTIMAL_SETTINGS: optimal, largest and smallest input, sharpness (the game stores them so at main+0x1913cfc). One input size per method: no dynamic range
/* r180 (03-4): los outs se escribian uno a uno y un fallo a mitad
 * devolvia 0 con los primeros ya cambiados. Prevalidar que cada
 * out no nulo cae entero en una region escribible antes de
 * escribir ninguno (la carrera de desmapeo sigue siendo parcial). */
static int dlss_out_ok(const void *p) {
    if (!p) return 1;
    uint64_t a = (uint64_t)(uintptr_t)p, at, sz; int prot;
    return !plat_mem_region(a, &at, &sz, &prot) && at <= a && a - at <= sz && sz - (a - at) >= 4 && (prot & PROT_WRITE);
}
NVN_NOPROTO(nvnDlssNetworkBuilderGetOptimalSettings, NVNboolean, const dlss_builder_t *b, int *ow, int *oh, int *maxw, int *maxh, int *minw, int *minh, float *sharp) {
    /* r118 (03-8): b nulo desreferenciaba, dimensiones <=0 se
     * entregaban como optimos negativos y los outs guest se
     * escribian en sitio. */
    dlss_builder_t bh; if (!dlb_load_ro(b, &bh) || bh.w <= 0 || bh.h <= 0) return 0;   /* r130 (03-9); r155 (03-2) foto sin retener */
    /* r180 (03-3): un method fuera de los 0/1/2 observados caia en
     * el factor 2 inventado de dlss_factor. Sin metodo conocido, 0. */
    if (bh.method < 0 || bh.method > 2) { REC_LOG_N(8, "[RED] DLSS optimal settings method %d: refused", bh.method); return 0; }
    if (!dlss_out_ok(ow) || !dlss_out_ok(oh) || !dlss_out_ok(maxw) || !dlss_out_ok(maxh) || !dlss_out_ok(minw) || !dlss_out_ok(minh) || !dlss_out_ok(sharp)) return 0;   /* r180 (03-4) */
    int f = dlss_factor(bh.method), w = dlss_ceil_div(bh.w, f), h = dlss_ceil_div(bh.h, f);
    int *outs[6] = {ow, oh, maxw, maxh, minw, minh}; int vals[6] = {w, h, w, h, w, h};
    for (int i = 0; i < 6; i++) if (outs[i] && plat_mem_write((uint64_t)(uintptr_t)outs[i], &vals[i], sizeof vals[i])) return 0;
    if (sharp) { float z = 0; if (plat_mem_write((uint64_t)(uintptr_t)sharp, &z, sizeof z)) return 0; }
    return 1;
}
NVN_NOPROTO(nvnDlssNetworkInitialize, NVNboolean, dlss_net_t *n, const dlss_builder_t *b) {
    dlss_builder_t bh; if (!n || !dlb_load_ro(b, &bh)) return 0;   /* r130 (03-9); r155 (03-2) */
    if (bh.w < 0 || bh.h < 0) { REC_LOG_N(8, "[RED] DLSS network initialize size %dx%d: refused", bh.w, bh.h); return 0; }   /* r177 (03-6): negativo tenia exito; el 0 (sin poner) sigue, como Evaluate r176 */
    if (bh.method < 0 || bh.method > 2) { REC_LOG_N(8, "[RED] DLSS network initialize method %d: refused", bh.method); return 0; }   /* r180 (03-3) */
    pthread_mutex_lock(&g_dlss_mu); int wr = plat_mem_write((uint64_t)(uintptr_t)n, &bh, sizeof bh); pthread_mutex_unlock(&g_dlss_mu);
    if (wr) return 0;
    REC_LOG_N(8, "[nvn] DLSS network %dx%d, method %d (input 1/%d), preset %d, flags %#x: the Vulkan stand-in draws it (vka_exec.c dlss_eval)", bh.w, bh.h, bh.method, dlss_factor(bh.method), bh.preset, bh.flags);
    return 1;
}
NVN_NOPROTO(nvnDlssNetworkFinalize, void, dlss_net_t *n) {
    /* r180 (03-2): Finalize era no-op y un Evaluate posterior
     * grababa la red finalizada como viva. Sin magic en el objeto,
     * el centinela es el tamano negativo que Evaluate ya descarta
     * (r176) y Resize rechaza; solo sobre una red legible y con
     * tamano no negativo, y Initialize lo sobrescribe entero. */
    dlss_net_t bh; if (!n || !dlb_load_ro(n, &bh) || bh.w < 0 || bh.h < 0) return;
    bh.w = bh.h = -1;
    pthread_mutex_lock(&g_dlss_mu); int wr = plat_mem_write((uint64_t)(uintptr_t)n, &bh, sizeof bh); pthread_mutex_unlock(&g_dlss_mu);
    if (wr) REC_LOG_N(8, "[RED] DLSS network finalize: the network object is not writable: it stays live");   /* r226 (03-1): el centinela no aterrizaba y Evaluate la grababa viva sin aviso */
}
// Star Fox calls this once at start with 768x432, the size of its 3D targets. The replay takes the input size from each evaluation's parameters (SetInputSubrectangleSize) and the output from its texture, so the network keeps nothing of it
NVN_NOPROTO(nvnDlssNetworkResize, NVNboolean, dlss_net_t *n, int w, int h) {
    /* r177 (03-6): exito con red nula o tamano no positivo explicito
     * (GetOptimalSettings ya rechaza w/h <= 0). */
    if (!n || w <= 0 || h <= 0) { REC_LOG_N(8, "[RED] DLSS network resize %dx%d: refused", w, h); return 0; }
    /* r180 (03-1): Resize tenia exito sin tocar la red, pero
     * Evaluate graba ow/oh desde host_n.w/h: la evaluacion salia
     * con el tamano de Initialize, no el redimensionado. Guardar
     * el tamano nuevo en la red (una finalizada, tamano negativo
     * de r180 03-2, no se redimensiona). */
    dlss_net_t bh; if (!dlb_load_ro(n, &bh) || bh.w < 0 || bh.h < 0) { REC_LOG_N(8, "[RED] DLSS network resize on a network that is not live: refused"); return 0; }
    bh.w = w; bh.h = h;
    pthread_mutex_lock(&g_dlss_mu); int wr = plat_mem_write((uint64_t)(uintptr_t)n, &bh, sizeof bh); pthread_mutex_unlock(&g_dlss_mu);
    if (wr) { REC_LOG_N(8, "[RED] DLSS network resize: the network object is not writable: refused"); return 0; }
    REC_LOG_N(1, "[nvn] DLSS network resized to %dx%d", w, h);
    return 1;
}
static void dlp_store(dlss_params_t *p, const dlss_params_t *h) { dl_store_impl(&g_dlss_mu, &t_dlss_held, p, h, sizeof *h); }   /* r155 (03-2) */
NVN_NOPROTO(nvnDlssParametersSetDefaults, void, dlss_params_t *p) { dlss_params_t h = {0}; h.pre_exposure = 1; h.mv[0] = h.mv[1] = 1; dlp_store(p, &h); }   /* r130 (03-9) */
static int dlp_load(const dlss_params_t *p, dlss_params_t *h) { return dl_load_impl(&g_dlss_mu, &t_dlss_held, p, h, sizeof *h); }
static void dlss_set_tex(dlss_params_t *p, int k, const NVNtexture *t, const NVNtextureView *v) {
    dlss_params_t h; if (!dlp_load(p, &h)) return;
    h.tex[k] = t; dlp_store(p, &h);
    if (v) ONCE_LOG("[RED] DLSS parameter %d given a texture view: the whole texture is used", k);
}
NVN_NOPROTO(nvnDlssParametersSetInputColor, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_COLOR, t, v); }
NVN_NOPROTO(nvnDlssParametersSetDepth, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_DEPTH, t, v); }
NVN_NOPROTO(nvnDlssParametersSetMotionVectors, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_MOTION, t, v); }
NVN_NOPROTO(nvnDlssParametersSetOutputColor, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_OUTPUT, t, v); }
NVN_NOPROTO(nvnDlssParametersSetBiasCurrentColorMask, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_BIAS, t, v); }
NVN_NOPROTO(nvnDlssParametersSetExposureTexture, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_EXPOSURE, t, v); }
NVN_NOPROTO(nvnDlssParametersSetInputSubrectangleSize, void, dlss_params_t *p, int w, int h) { dlss_params_t x; if (dlp_load(p, &x)) { x.iw = w; x.ih = h; dlp_store(p, &x); } }
NVN_NOPROTO(nvnDlssParametersSetInputColorSubrectangleBase, void, dlss_params_t *p, int x, int y) { dlss_params_t h; if (dlp_load(p, &h)) { h.base[DLSS_COLOR][0] = x; h.base[DLSS_COLOR][1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetDepthSubrectangleBase, void, dlss_params_t *p, int x, int y) { dlss_params_t h; if (dlp_load(p, &h)) { h.base[DLSS_DEPTH][0] = x; h.base[DLSS_DEPTH][1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetMotionVectorSubrectangleBase, void, dlss_params_t *p, int x, int y) { dlss_params_t h; if (dlp_load(p, &h)) { h.base[DLSS_MOTION][0] = x; h.base[DLSS_MOTION][1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetOutputSubrectangleBase, void, dlss_params_t *p, int x, int y) { dlss_params_t h; if (dlp_load(p, &h)) { h.base[DLSS_OUTPUT][0] = x; h.base[DLSS_OUTPUT][1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetBiasCurrentColorSubrectangleBase, void, dlss_params_t *p, int x, int y) { dlss_params_t h; if (dlp_load(p, &h)) { h.base[DLSS_BIAS][0] = x; h.base[DLSS_BIAS][1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetMotionVectorScale, void, dlss_params_t *p, float x, float y) { dlss_params_t h; if (dlp_load(p, &h)) { h.mv[0] = x; h.mv[1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetJitterOffset, void, dlss_params_t *p, float x, float y) { dlss_params_t h; if (dlp_load(p, &h)) { h.jitter[0] = x; h.jitter[1] = y; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetPreExposure, void, dlss_params_t *p, float e) { dlss_params_t h; if (dlp_load(p, &h)) { h.pre_exposure = e; dlp_store(p, &h); } }
NVN_NOPROTO(nvnDlssParametersSetHistoryReset, void, dlss_params_t *p, uint32_t on) { dlss_params_t h; if (dlp_load(p, &h)) { h.reset = on & 0xff; dlp_store(p, &h); } }   // an NVNboolean: only its low 8 bits are the guest's
NVN_NOPROTO(nvnDlssParametersSetEvaluationIndex, void, dlss_params_t *p, int i) { (void)p;
    /* r184 (03-7): el indice se descartaba mudo, a diferencia de los
     * setters DLSS vecinos (r181/r183). Solo se anuncia un indice
     * distinto de 0, para que el 0 por defecto no consuma el aviso. */
    if (i) ONCE_LOG("[RED] DlssParametersSetEvaluationIndex %d: not kept (the replay runs evaluations in order); later calls not logged", i); }   // which of the network's frames in flight: the replay runs them in order
NVN_NOPROTO(nvnCommandBufferEvaluateDlss, void, NVNcommandBuffer *c, const dlss_net_t *n, const dlss_params_t *p) {
    if (!cmd_ok(c) || !n || !p) return;   /* r155 (03-1): tex_snap copiaba texturas para un record descartado */   /* r118 (03-8): n/p nulos desreferenciaban al grabar */
    dlss_params_t host_p; dlss_net_t host_n;   /* r121 (03-5): p/n guest se leian en sitio */
    pthread_mutex_lock(&g_dlss_mu); int dl_ok = rec_read(p, &host_p, sizeof host_p) && rec_read(n, &host_n, sizeof host_n); pthread_mutex_unlock(&g_dlss_mu);   /* r155 (03-2): foto contra el RMW de un setter */
    if (!dl_ok) { ONCE_LOG("[RED] EvaluateDlss parameters/network are not readable: dropped"); return; }
    /* r176 (03-10): dimensiones negativas (builder/params crudos) se
     * grababan y el replay las leia como extents enormes, como los
     * conteos de r175. El 0 (sin poner) sigue valiendo. */
    if (host_p.iw < 0 || host_p.ih < 0 || host_n.w < 0 || host_n.h < 0) { REC_LOG_N(8, "[RED] EvaluateDlss size %dx%d -> %dx%d: dropped", host_p.iw, host_p.ih, host_n.w, host_n.h); return; }
    /* r177 (03-6): bases de subrectangulo negativas y mv/jitter/
     * pre_exposure no finitos se grababan crudos tras cerrar las
     * dimensiones en r176. */
    for (int k = 0; k < DLSS_TEXTURES; k++) if (host_p.base[k][0] < 0 || host_p.base[k][1] < 0) { REC_LOG_N(8, "[RED] EvaluateDlss base %d at %d,%d: dropped", k, host_p.base[k][0], host_p.base[k][1]); return; }
    { float fs[5] = {host_p.mv[0], host_p.mv[1], host_p.jitter[0], host_p.jitter[1], host_p.pre_exposure};
      for (int k = 0; k < 5; k++) { uint32_t bits; memcpy(&bits, &fs[k], 4);
          if ((bits & 0x7f800000u) == 0x7f800000u) { REC_LOG_N(8, "[RED] EvaluateDlss float %d is not finite: dropped", k); return; } } }
    p_dlss *o = REC_SNAP(c, OP_DLSS, p_dlss, DLSS_TEXTURES);
    for (int k = 0; k < DLSS_TEXTURES; k++) {
        o->tex[k] = tex_snap(o, SNAP_OFF(p_dlss), k, host_p.tex[k], (uint64_t)__builtin_return_address(0));
        memcpy(o->base[k], host_p.base[k], sizeof o->base[k]);
    }
    o->net = (uint64_t)(uintptr_t)n; o->iw = host_p.iw; o->ih = host_p.ih; o->ow = host_n.w; o->oh = host_n.h; o->flags = host_n.flags;
    memcpy(o->mv, host_p.mv, sizeof o->mv); memcpy(o->jitter, host_p.jitter, sizeof o->jitter); o->pre_exposure = host_p.pre_exposure; o->reset = host_p.reset != 0;
}

// NVN2 push constants: (command buffer, a word seen 0, byte offset, size, data). The bytes form a constant block of the graphics stages or of compute, which their shaders read
// as c[24] (DMSH_PUSH_BANK; NVN2 compute's own c0 layout starts with them, which the translator maps there). Donkey Kong Bananza's upscaler pushes (1 / w, 1 / h, w, h) of its
// target for its graphics passes, and two integer rectangles (source, destination) for its compute network
static void push_const(NVNcommandBuffer *c, int compute, uint64_t w, uint64_t off, uint64_t n, const void *data) {
    if (!cmd_ok(c)) return;   /* r155 (03-1): ni leer data guest para un record descartado */
    if (w) { REC_LOG_N(1, "[RED] push constants with the word before the offset %#llx: its meaning is not known", (unsigned long long)w); }
    if (!data || off > DMSH_PUSH_SIZE || n > DMSH_PUSH_SIZE - off) /* r19: off+n envolvía */ { REC_LOG_N(8, "[RED] push constants at %#llx + %#llx: beyond the host's %#x-byte block, dropped", (unsigned long long)off, (unsigned long long)n, DMSH_PUSH_SIZE); return; }
    uint8_t host[DMSH_PUSH_SIZE]; if (n && !rec_read(data, host, (size_t)n)) { ONCE_LOG("[RED] push constants data is not readable: dropped"); return; }   /* r121 (03-4): data guest en sitio */
    p_push_const *r = RECN(c, OP_PUSH_CONST, p_push_const, data, n); r->compute = (uint16_t)compute; r->offset = (uint16_t)off; r->size = (uint32_t)n; memcpy(r->data, host, n);
}
NVN_NOPROTO(nvnCommandBufferPushGraphicsConstants, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const(c, 0, w, off, n, data); }
NVN_NOPROTO(nvnCommandBufferPushComputeConstants, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const(c, 1, w, off, n, data); }
// NVN2 command buffer modes Donkey Kong Bananza sets on every command buffer it begins: they tune how the GPU's front end runs the commands (whether compute may overlap the next
// work, how geometry is processed, how commands are recorded), not what they produce. The host records and replays every command in order on Vulkan, so none changes its result.
// Logged once each with the first value; open: what the values select on the console
NVN_NOPROTO(nvnCommandBufferSetRecordingMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetRecordingMode %d: the host records every command buffer alike", mode); }
NVN_NOPROTO(nvnCommandBufferSetGeometryProcessingMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetGeometryProcessingMode %d: no effect on Metal", mode); }
NVN_NOPROTO(nvnCommandBufferSetComputeOverlapMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetComputeOverlapMode %d: the host runs compute in submission order", mode); }
// Combined texture handle (texture id | sampler id << 20) is recorded into the texture slot as is: the replay layer takes the texture from the low 20 bits and the sampler from the high bits (nvn_mtl.m NVN_RB_SAMPT)
// One combined handle: recorded as the hardware lays the command out, the handle 16 bytes in, where Luigi's Mansion 3 patches it after recording (nvn_obj.h p_bind_tex1)
NVN(nvnCommandBufferBindTexture, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNtextureHandle h) {
    if ((int)st < 0 || (int)st > 5 || i < 0 || i >= NVN_SEPTEX_SLOT0 + 128) { REC_LOG_N(8, "[RED] BindTexture stage %d slot %d: dropped", st, i); return; }   /* r107 (03-5): el singular, como bind_handles */
    p_bind_tex1 *r = rec(c, OP_BIND_TEX1, offsetof(p_bind_tex1, tbase)); r->stage = st | BIND_TEX1_NOBASE; r->slot = i; r->h = (uint64_t)h;   // no bases: the record ends after h
}
_Static_assert(offsetof(p_bind_tex1, h) == 8, "a single texture bind keeps its handle 16 bytes into the record (8 of header)");
NVN(nvnCommandBufferBindTextures, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNtextureHandle *h) { bind_handles(c, OP_BIND_TEX, st, first, n, (const uint64_t *)h); }
// "Deferred" binding: the GPU reads the handles h points to when it executes this command, not at recording. The per-texture binding of The Legend of Zelda: Breath of the Wild's engine (main+0xec2e64) always uses it,
//   passing the address of the handle field in the texture sampler object with a count of 1; command blocks are recorded once and submitted repeatedly, and the handle is written / replaced afterwards. The host used to copy the handles at recording (mostly 0),
//   so every texture of the deferred lighting composite became the dummy texture 0 and the whole 3D picture was black. The address is recorded and the replay layer reads it when it reads the record (bh_fresh)
NVN_NOPROTO(nvnCommandBufferBindTexturesDeferred, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNtextureHandle *h) {
    bind_handles_defer(c, OP_BIND_TEX, st, first, n, (const uint64_t *)h, 1);   /* r121 (03-3): defer/src por trozo */
}
NVN(nvnCommandBufferBindImage, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNimageHandle h) { uint64_t v = (uint64_t)h; bind_handles(c, OP_BIND_IMG, st, i, 1, &v); }
NVN(nvnCommandBufferBindVertexBuffer, void, NVNcommandBuffer *c, int i, NVNbufferAddress a, size_t n) { NVNbufferRange r = {a, n}; h_nvnCommandBufferBindVertexBuffers(c, i, 1, &r); }

// Draws
NVN(nvnCommandBufferDrawElements, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib) { h_nvnCommandBufferDrawElementsInstanced(c, pr, it, n, ib, 0, 0, 1); }
NVN(nvnCommandBufferDrawElementsBaseVertex, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib, int bv) { h_nvnCommandBufferDrawElementsInstanced(c, pr, it, n, ib, bv, 0, 1); }
NVN(nvnCommandBufferDrawArraysInstanced, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, int first, int n, int bi, int inst) {
    rec_draw(c, (p_draw){pr, first, n, inst, bi});
}
// Indirect, as DrawArraysIndirect: the record at ind is read by the GPU (vka_draw.c)
// Indirect-count multi-draws (Monster Hunter Rise's GPU-driven scene: compute culling writes the draw records and a u32 count, then up to max draws are made from them; 1 to 49 per call,
// stride 20, the records and counts in its sparse virtual pool). Each multi-draw is recorded as max ordinary indirect draws that carry the count's address
// and their index. Both used to be empty, and the whole scene stayed undrawn. Each record also carries
// the multi-draw's size and stride: the Vulkan replay makes the whole multi-draw at its first record with the count read by the GPU (vkCmdDraw*IndirectCount, vka_draw.c)
enum { MDI_MAX = 1024 };
NVN(nvnCommandBufferMultiDrawElementsIndirectCount, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, NVNbufferAddress ib, NVNbufferAddress ind, NVNbufferAddress cnt, int max, ptrdiff_t stride) {
    if (stride < 0) { ONCE_LOG("[RED] indirect-count multi-draw with negative stride %td, not recorded", stride); return; }   /* r96: ind+i·(uint64)stride envolvía a direcciones lejanas */
    /* r178 (03-2): max<0 no grababa nada en silencio y un stride
     * >0xffff se grababa como st=0 (stride por defecto en el
     * replay: argumentos indirectos de otro sitio). El record
     * guarda el stride en u16; sin representacion, no se graba. */
    if (max < 0 || stride > 0xFFFF) { REC_LOG_N(8, "[RED] indirect-count multi-draw max %d stride %td: not recorded", max, stride); return; }
    if (max > MDI_MAX) { ONCE_LOG("[RED] indirect-count multi-draw of up to %d draws: only the first %d are made", max, MDI_MAX); max = MDI_MAX; }
    /* r176 (03-1): un stride enorme (cerca de PTRDIFF_MAX) con max>1
     * envolvia ind+i*stride en uint64 a direcciones bajas que el
     * replay leia como argumentos indirectos. Sin sitio, no se graba. */
    if (max > 1 && (uint64_t)stride > (UINT64_MAX - ind) / (uint64_t)(max - 1)) { ONCE_LOG("[RED] indirect-count multi-draw stride %td wraps the argument addresses: not recorded", stride); return; }
    uint16_t st = stride > 0 && stride <= 0xFFFF ? (uint16_t)stride : 0;   // (each record names the whole multi-draw: the Vulkan replay makes it at its first record, the count read by the GPU)
    for (int i = 0; i < max; i++) rec_draw_idx(c, (p_draw_idx){pr, it, 0, 0, 0, 1, ib, ind + (uint64_t)i * (uint64_t)stride, cnt, i, (uint16_t)max, st});
}
NVN(nvnCommandBufferMultiDrawArraysIndirectCount, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNbufferAddress ind, NVNbufferAddress cnt, int max, ptrdiff_t stride) {
    if (stride < 0) { ONCE_LOG("[RED] indirect-count multi-draw with negative stride %td, not recorded", stride); return; }   /* r96: idem */
    if (max < 0 || stride > 0xFFFF) { REC_LOG_N(8, "[RED] indirect-count multi-draw max %d stride %td: not recorded", max, stride); return; }   /* r178 (03-2): idem */
    if (max > MDI_MAX) { ONCE_LOG("[RED] indirect-count multi-draw of up to %d draws: only the first %d are made", max, MDI_MAX); max = MDI_MAX; }
    if (max > 1 && (uint64_t)stride > (UINT64_MAX - ind) / (uint64_t)(max - 1)) { ONCE_LOG("[RED] indirect-count multi-draw stride %td wraps the argument addresses: not recorded", stride); return; }   /* r176 (03-1): idem */
    uint16_t st = stride > 0 && stride <= 0xFFFF ? (uint16_t)stride : 0;
    for (int i = 0; i < max; i++) rec_draw(c, (p_draw){pr, 0, 0, 1, 0, ind + (uint64_t)i * (uint64_t)stride, cnt, i, (uint16_t)max, st});
}
NVN(nvnCommandBufferDrawElementsIndirect, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, NVNbufferAddress ib, NVNbufferAddress ind) {
    rec_draw_idx(c, (p_draw_idx){pr, it, 0, 0, 0, 1, ib, ind});
}

// Viewport / scissor / depth range: single and multiple forms
NVN(nvnCommandBufferSetViewport, void, NVNcommandBuffer *c, int x, int y, int w, int h) { float v[4] = {(float)x, (float)y, (float)w, (float)h}; h_nvnCommandBufferSetViewports(c, 0, 1, v); }
NVN(nvnCommandBufferSetScissors, void, NVNcommandBuffer *c, int first, int n, const int *r) {
    if (first == 0 && n >= 1) { int host[4]; if (!rec_read(r, host, sizeof host)) return; h_nvnCommandBufferSetScissor(c, host[0], host[1], host[2], host[3]); }   /* r121 (03-4): r guest en sitio */
    if ((int64_t)first + n > 1) ONCE_LOG("SetScissors first=%d n=%d: the host uses only index 0", first, n);   /* r118 (03-7): first+n envolvia int */
}
NVN(nvnCommandBufferSetDepthRanges, void, NVNcommandBuffer *c, int first, int n, const float *r) {
    if (first == 0 && n >= 1) { float host[2]; if (!rec_read(r, host, sizeof host)) return; h_nvnCommandBufferSetDepthRange(c, host[0], host[1]); }   /* r121 (03-4) */
    if ((int64_t)first + n > 1) ONCE_LOG("SetDepthRanges first=%d n=%d: the host uses only index 0", first, n);   /* r118 (03-7) */
}

// GPU waits: the commands after one run once the event holds the value (EQUAL, or GEQUAL_WRAP: (uint32_t)(event - value) < 0x80000000) or the sync is reached. Recorded; the
// Android replay parks the waiting queue's work until the producer on another queue has been replayed (vk_android/vka_qsched.h).
// Before 2026-11-09 both were empty implementations: Ocarina of Time's ambient-cache pass (queue 5) waits for its SH lighting producer (queue 1), which it submits later
NVN(nvnCommandBufferWaitEvent, void, NVNcommandBuffer *c, const NVNevent *e, NVNeventWaitMode m, uint32_t v) {
    /* r118 (03-7): e nulo desreferenciaba; un evento finalizado
     * grababa una espera sobre val=NULL y uno ajeno sobre un puntero
     * arbitrario. Solo un EVNT vivo con val graba la espera. */
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    /* r170 (03-5): p_wait_event.mode solo conoce 0 EQUAL y 1
     * GEQUAL_WRAP (nvn_obj.h); otro modo se grababa crudo y el
     * replay lo leia como una de las dos. */
    if ((unsigned)m > 1) { REC_LOG_N(8, "[RED] WaitEvent mode %d: dropped", (int)m); return; }
    ev_t evh;   /* r131 (03-2): magic/val del evento guest en sitio */
    if (!e || plat_mem_read((uint64_t)(uintptr_t)e, &evh, sizeof evh) || !nvn_ev_live_guest(&evh)) { ONCE_LOG("[RED] WaitEvent on an event that is not initialized: no wait recorded"); return; }   /* r132 (03-10) */
    *REC(c, OP_WAIT_EVENT, p_wait_event) = (p_wait_event){evh.val, (uint32_t)m, v};
    nvn_note_recorded_cmd_sync();
}
NVN(nvnCommandBufferWaitSync, void, NVNcommandBuffer *c, const NVNsync *s) {
    /* r118 (03-7): un sync nulo/finalizado grababa su puntero tal
     * cual y el replay esperaba sobre un objeto muerto. */
    if (!cmd_ok(c)) return;   /* r122 (03-1) */
    if (!nvn_magic_ok(s, MAGIC('S', 'Y', 'N', 'C'))) { ONCE_LOG("[RED] WaitSync on a sync that is not initialized: no wait recorded"); return; }   /* r131 (03-2) */
    *REC(c, OP_WAIT_SYNC, p_wait_sync) = (p_wait_sync){(const sync_t *)s};
    nvn_note_recorded_cmd_sync();
}
// GPU value write: ReportValue = write a 32-bit value to the address when this point is reached (the replay layer's event write, applied on completion)
NVN(nvnCommandBufferReportValue, void, NVNcommandBuffer *c, uint32_t v, NVNbufferAddress a) {
    if (!cmd_ok(c)) return;   /* r125 (03-9): ni ReportCounter ni shp_bind para un record descartado */
    // DM_NVN_REPORT_VALUE_TS=1 (off by default; nvn_gpu_ts.h): a 16-byte report, the GPU time at +8 under the value at +0, for a game that times its GPU work
    // from +8 of two value reports. A timestamp counter report at the same address first, then the value written over its +0 (both replays apply them in order)
    static _Atomic int rvts = -1;   /* r125 (03-9): cache plana entre hilos que graban */
    if (atomic_load_explicit(&rvts, memory_order_acquire) < 0) {
        int v = nvn_report_value_ts(getenv("DM_NVN_REPORT_VALUE_TS")), exp = -1;
        if (atomic_compare_exchange_strong_explicit(&rvts, &exp, v, memory_order_acq_rel, memory_order_acquire) && v)
            LOG("[nvn] value reports carry the GPU time at +8 (DM_NVN_REPORT_VALUE_TS)");
    }
    if (atomic_load_explicit(&rvts, memory_order_acquire) > 0) h_nvnCommandBufferReportCounter(c, NVN_COUNTER_TYPE_TIMESTAMP, a);
    shp_bind(SHK_REPORT, a, 4);
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_SIGNAL_EVENT, 24);
    volatile uint32_t *val = (volatile uint32_t *)(uintptr_t)a; uint32_t mm = NVN_EVENT_SIGNAL_MODE_WRITE;
    memcpy(p + 8, &val, 8); memcpy(p + 16, &mm, 4); memcpy(p + 20, &v, 4);
}
// Clear a buffer to a 32-bit value: one OP_CLEAR_BUF record, filled in order within the submission at replay (fillBuffer when all bytes match, otherwise copied from a pattern buffer)
NVN(nvnCommandBufferClearBuffer, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n, uint32_t v) { if (!cmd_ok(c)) return; shp_bind(SHK_CLEAR, a, n); *REC(c, OP_CLEAR_BUF, p_clear_buf) = (p_clear_buf){a, n, v, 0}; }

// State the replay layer does not have yet: logged once (conditional rendering is treated as "always draw")
// Render enable (profile render_cond, see OP_RENDER_COND in nvn_mtl.m): recorded and evaluated at replay; without the key everything draws, as before
NVN(nvnCommandBufferSetRenderEnable, void, NVNcommandBuffer *c, uint32_t en) {
    if (DM_GAME_RENDER_COND) *REC(c, OP_RENDER_COND, p_render_cond) = (p_render_cond){(en & 0xff) ? 2 : 3, 0, 0};
    else if (!(en & 0xff)) ONCE_LOG("[RED] SetRenderEnable(false): the host draws anyway for now");
}
NVN(nvnCommandBufferSetRenderEnableConditional, void, NVNcommandBuffer *c, NVNconditionalRenderMode m, NVNbufferAddress a) {
    if (!cmd_ok(c)) return;   /* r125 (03-9) */
    /* r171 (03-8): mode solo conoce 0/1 (nvn_obj.h p_render_cond) y
     * el &1 aliasaba un 2/-1 a una de las dos comparaciones. */
    if ((unsigned)m > 1) { REC_LOG_N(8, "[RED] SetRenderEnableConditional mode %d: dropped", (int)m); return; }
    shp_bind(SHK_COND, a, 0);
    if (DM_GAME_RENDER_COND) *REC(c, OP_RENDER_COND, p_render_cond) = (p_render_cond){(int)m, 0, a};
    else ONCE_LOG("[RED] SetRenderEnableConditional: the host draws anyway for now");
}
// Fire Emblem: Three Houses turns depth clamp on for its scenes; ignored, the ground right under its close-up battle cameras was clipped away and the lighting pass painted the sky's fog colour there
NVN(nvnCommandBufferSetDepthClamp, void, NVNcommandBuffer *c, uint32_t en) { REC(c, OP_DEPTH_CLAMP, p_depth_clamp)->on = (en & 0xff) != 0; }
// Absolum (FNA3D's NVN driver) keeps the lower-left window origin and sets viewport 0's swizzle every frame (NEGATIVE_Y: clip y negated, how a GL-heritage renderer flips its picture).
// Ignored, its whole picture came out upside down. The replay applies it to the viewport (draw in nvn_mtl.m)
NVN(nvnCommandBufferSetViewportSwizzles, void, NVNcommandBuffer *c, int first, int n, const NVNviewportSwizzle *s) {
    if (!nvn_vp_range_ok(first, n) || !s) { REC_LOG_N(8, "[RED] SetViewportSwizzles first=%d n=%d", first, n); return; }   /* r118 (03-7): s nulo tras validar el rango */
    NVNviewportSwizzle host[16][4]; if (n && !rec_read(s, host, (size_t)n * sizeof host[0])) { ONCE_LOG("[RED] SetViewportSwizzles array is not readable: dropped"); return; }   /* r121 (03-4) */
    /* r169 (03-3): cada canal se enmascaraba con &7 tras el xor:
     * un valor fuera de 0..7 (8, -1) aliasaba otro swizzle en
     * silencio, como los de textura/vista antes de r168 (03-6).
     * Setter entero descartado si algun canal no cabe. */
    for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++)
        if ((int)host[i][k] < 0 || (int)host[i][k] > 7) { REC_LOG_N(8, "[RED] SetViewportSwizzles channel %d out of range: dropped", (int)host[i][k]); return; }
    p_vp_swizzle *r = REC(c, OP_VP_SWIZZLE, p_vp_swizzle); r->first = first; r->n = n;
    for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++) r->sw[i][k] = (uint8_t)((host[i][k] ^ 2 * k) & 7);
}
NVN(nvnCommandBufferSetAlphaRef, void, NVNcommandBuffer *c, float r) { if (!rec_finite(r)) { REC_LOG_N(8, "[RED] SetAlphaRef is not finite: dropped"); return; } REC(c, OP_ALPHA_REF, p_alpha_ref)->ref = r; }   /* r178 (03-4) */
NVN(nvnCommandBufferSetLineWidth, void, NVNcommandBuffer *c, float w) { (void)c; if (w != 1.0f) ONCE_LOG("SetLineWidth %.2f: Metal has only 1-pixel lines", w); }
NVN(nvnCommandBufferSetPointSize, void, NVNcommandBuffer *c, float s) { (void)c; (void)s; ONCE_LOG("SetPointSize: the point size comes from the shader"); }
/* r172 (03-2): el tamano de patch se grababa crudo y el replay
 * tess solo conoce 1..32 (puntos de control): fuera de rango se
 * descartaba alli en silencio y quedaba el anterior sin decirlo
 * aqui. Descartado al grabar, como los demas setters invalidos. */
NVN(nvnCommandBufferSetPatchSize, void, NVNcommandBuffer *c, int n) { if (n < 1 || n > 32) { REC_LOG_N(8, "[RED] SetPatchSize %d: dropped", n); return; } REC(c, OP_PATCH_SIZE, p_patch_size)->size = n; }   // Vulkan's tessellated draws (vka_draw.c)
NVN(nvnCommandBufferSetPrimitiveRestart, void, NVNcommandBuffer *c, uint32_t en, int idx) { *REC(c, OP_PRIM_RESTART, p_prim_restart) = (p_prim_restart){(en & 0xff) != 0, (uint32_t)idx}; }
// Rasterizer discard: draws run their vertex stage only (with transform feedback, the capture); recorded, and at replay such a draw rasterizes nothing (nvn_mtl.m)
NVN(nvnCommandBufferSetRasterizerDiscard, void, NVNcommandBuffer *c, uint32_t en) { REC(c, OP_RAST_DISCARD, p_rast_discard)->on = (en & 0xff) != 0; }
NVN(nvnCommandBufferSetSampleMask, void, NVNcommandBuffer *c, int m) { (void)c; if ((m & 0xffff) != 0xffff) ONCE_LOG("SetSampleMask %#x: ignored by the host for now", m); }
NVN(nvnCommandBufferSetConservativeRasterEnable, void, NVNcommandBuffer *c, uint32_t en) { (void)c; if (en & 0xff) ONCE_LOG("SetConservativeRasterEnable on: ignored by the host for now"); }
NVN(nvnCommandBufferSetTiledCacheAction, void, NVNcommandBuffer *c, NVNtiledCacheAction a) { (void)c; (void)a; ONCE_LOG("SetTiledCacheAction: Tegra tiled cache hint, no host equivalent; later calls not logged"); }   /* r183 (03-6): hints mudos, a diferencia de SetSampleMask/SetLineWidth vecinos */
// A bound target's contents may be discarded: they are undefined afterwards, so keeping them is correct (The Great Ace Attorney Chronicles discards colour target 0)
NVN(nvnCommandBufferDiscardColor, void, NVNcommandBuffer *c, int i) { (void)c; (void)i; ONCE_LOG("DiscardColor: contents kept on the host (undefined after a discard, so keeping them is correct); later calls not logged"); }   /* r183 (03-5): mudo total */
NVN(nvnCommandBufferDiscardDepthStencil, void, NVNcommandBuffer *c) { (void)c; ONCE_LOG("DiscardDepthStencil: contents kept on the host (undefined after a discard, so keeping them is correct); later calls not logged"); }   /* r183 (03-5) */
NVN(nvnCommandBufferSetTiledCacheTileSize, void, NVNcommandBuffer *c, int w, int h) { (void)c; (void)w; (void)h; ONCE_LOG("SetTiledCacheTileSize: Tegra tiled cache hint, no host equivalent; later calls not logged"); }   /* r183 (03-6) */
NVN_NOPROTO(nvnCommandBufferSetColorReductionEnable, void, NVNcommandBuffer *c, uint32_t en) { (void)c; if (en & 0xff) ONCE_LOG("SetColorReductionEnable on: colour compression hint, no host equivalent; later calls not logged"); }   /* r183 (03-6) */
NVN_NOPROTO(nvnCommandBufferSetColorReductionThresholds, void, NVNcommandBuffer *c, int cls, const int *t) { (void)c; (void)cls; (void)t; ONCE_LOG("SetColorReductionThresholds: colour compression hint, no host equivalent; later calls not logged"); }   /* r183 (03-6) */
// Resolve a multisample texture into a single-sample one (whole texture): recorded as a texture copy with DM_COPY_RESOLVE; replay uses Vulkan's multisample resolve (vkCmdResolveImage, vka_exec.c)
/* r148 (03-4): tex_snap devuelve el puntero guest tal cual si el
 * objeto es ilegible o invalido al grabar (se relee al submit), y
 * aqui se desreferenciaba en sitio para las dimensiones: una
 * textura corta/desmapeada/forjada tumbaba el host al grabar. La
 * foto host se lee directa; el puntero guest solo por copia
 * acotada y con magic TEX, si no la region queda a cero (el replay
 * revalida la textura al submit como hasta ahora). */
/* r219 (03-1): width/height son uint32 y el setter los satura a
 * 0xffffffff (tex_dim); el cast a int de la region los volvia -1 y
 * el record nacia con una region negativa que el walk de captura
 * rechaza (cap_region_ok) y el replay lee como extent imposible.
 * Saturar a INT_MAX, como tex_dim_out en los getters. */
static int rec_dim_i32(uint32_t v) { return v > 0x7fffffffu ? 0x7fffffff : (int)v; }
static void rec_downsample_region(const tex_t *snap, const NVNtexture *t, NVNcopyRegion *r) {
    if (!snap) return;
    if (snap != (const tex_t *)t) { *r = (NVNcopyRegion){0, 0, 0, rec_dim_i32(snap->d.width), rec_dim_i32(snap->d.height), 1}; return; }
    tex_t h;
    if (rec_read(t, &h, sizeof h) && h.magic == MAGIC('T', 'E', 'X', 0))
        *r = (NVNcopyRegion){0, 0, 0, rec_dim_i32(h.d.width), rec_dim_i32(h.d.height), 1};
}
static void rec_downsample(NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNtexture *d, const NVNtextureView *dv, uint64_t ra) {
    /* r244 (03-2): idem SetRenderTargets; una view ilegible no se
     * convierte en «sin view» en silencio. */
    view_t host_sv = {0}, host_dv = {0}; uint8_t has_sv = 0, has_dv = 0;
    if (!copy_view(&host_sv, &has_sv, sv) || !copy_view(&host_dv, &has_dv, dv)) {
        ONCE_LOG("[RED] Downsample view is not readable: dropped"); return;
    }
    p_copy_t2t *o = REC_SNAP(c, OP_COPY_T2T, p_copy_t2t, 2);
    o->src = tex_snap(o, SNAP_OFF(p_copy_t2t), 0, s, ra); o->dst = tex_snap(o, SNAP_OFF(p_copy_t2t), 1, d, ra);
    o->sv = host_sv; o->has_sv = has_sv; o->dv = host_dv; o->has_dv = has_dv;
    rec_downsample_region(o->src, s, &o->sr);
    rec_downsample_region(o->dst, d, &o->dr);
    o->flags = DM_COPY_RESOLVE;
}
NVN(nvnCommandBufferDownsample, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtexture *d) { rec_downsample(c, s, NULL, d, NULL, (uint64_t)__builtin_return_address(0)); }
NVN(nvnCommandBufferDownsampleTextureView, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNtexture *d, const NVNtextureView *dv) {
    rec_downsample(c, s, sv, d, dv, (uint64_t)__builtin_return_address(0));
}
