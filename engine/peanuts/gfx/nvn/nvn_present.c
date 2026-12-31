// NVN submit and present: the suspend gate, the window, acquire, present pacing, the frame step and thermal cap, per-frame timing and long-frame logs
#include "nvn_internal.h"
pthread_mutex_t g_sub_mu = PTHREAD_MUTEX_INITIALIZER;

static _Atomic uint64_t g_sub_wall_ns, g_sub_cpu_ns;   // Wall clock / this thread's CPU time for submit (excluding present) (taken away per frame)
static _Atomic uint64_t g_cum_sub_cpu_ns;   // Cumulative CPU time of submit (the "translation" summary row every 300 frames takes the difference: submit CPU per frame)
static int frame_rec(void);
static _Atomic uint64_t g_nvn_ns;   // Host time spent in submit / present this frame (replay encoding + present), used by the timing instrumentation

// ---------- Lifecycle: dm_gfx_suspend (called before iOS goes to the background; equivalent to Switch suspend) ----------
// on=1: subsequent submits / presents block until on=0; before returning, wait for in-progress submit / present calls to exit and for all in-flight GPU work to complete (iOS requires no GPU work in the background).
static pthread_mutex_t g_susp_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_acq_mu = PTHREAD_MUTEX_INITIALIZER;   /* r253 (02-3): definidos aqui para WindowFinalize; uso en acquire (r252 (02-5)) */
static pthread_mutex_t g_pres_mu = PTHREAD_MUTEX_INITIALIZER;   /* r253 (02-3): idem present (r150 (03-7)) */
static pthread_cond_t g_susp_cv = PTHREAD_COND_INITIALIZER;
static int g_susp, g_inflight_api;
static int g_drain_pendiente;   /* r263 (02-2): drenaje de este episodio de suspension, bajo g_susp_mu */
__thread _Atomic int dm_host_work;   // see dm.h (defined here: the graphics unit tests compile this file but not hle_thread.c)
static void gfx_enter(void) { pthread_mutex_lock(&g_susp_mu); while (g_susp) pthread_cond_wait(&g_susp_cv, &g_susp_mu); g_inflight_api++; pthread_mutex_unlock(&g_susp_mu); dm_host_work++; }
static void gfx_leave(void) { dm_host_work--; pthread_mutex_lock(&g_susp_mu); g_inflight_api--; pthread_cond_broadcast(&g_susp_cv); pthread_mutex_unlock(&g_susp_mu); }
void dm_gfx_enter(void) { gfx_enter(); }   // the same gate for the Vulkan layer's submits and presents (engine/gfx/vk)
void dm_gfx_leave(void) { gfx_leave(); }
__attribute__((weak)) void dm_keys_stop(void) {}   // hle_hid.c: drop the remaining DM_KEYS steps (DM_MARK_KEYS_STOP; the graphics unit tests have no scripted input)
void gpb_drain(void);   // gpb_metal_shim.c
void gpb_gfx_suspendido(int on); void gpb_gfx_resumed(void);   /* r246 (02-1/02-2): nivel de suspension del shim de esperas */
void dm_fstep_settle(void);   /* r246 (02-3): definido abajo, junto a fstep_tick */
void dm_gfx_suspend(int on) {
    /* r81: contador, no booleano: hay varios dueños (front iOS background, oe foco/
       ExecuteProgram, lifecycle) y el resume de uno abría la puerta con otro aún
       suspendido -> command buffers en background */
    /* r252 (02-3): el nivel de pausa del shim se mueve bajo
     * g_susp_mu, con el contador. Fuera, dos secuencias lo
     * dejaban al reves: resume soltaba el cerrojo y otro
     * suspend ponia la pausa antes de que el resume la
     * quitara (poll y esperas reproducian en fondo con la
     * puerta cerrada), y un suspend esperando inflight
     * drenaba y reponia la pausa aunque un resume ya hubiera
     * abierto la puerta entretanto. Dentro, pausa y contador
     * cambian en el mismo orden en que se toman, y el
     * drenaje solo corre si al despertar sigue suspendido. */
    pthread_mutex_lock(&g_susp_mu);
    if (on) {
        if (!g_susp) g_drain_pendiente = 1;   /* r263 (02-2) */
        g_susp++;
        gpb_gfx_suspendido(1);   /* r246 (02-2): antes de que la puerta cierre del todo, que ninguna espera fuerce aparcadas entre el cierre y el drenaje */
        while (g_inflight_api) pthread_cond_wait(&g_susp_cv, &g_susp_mu);
    } else if (g_susp > 0 && --g_susp == 0) {
        gpb_gfx_resumed();   /* r252 (02-3): antes de despertar a quien espera la puerta */
        pthread_cond_broadcast(&g_susp_cv);
    }
    int held = g_susp;
    /* r263 (02-2): cada dueno que suspendia drenaba otra
     * vez, y el drenaje fuerza lo aparcado: un segundo
     * dueno ya en fondo (salida, applet) podia reproducir
     * y commitear GPU en segundo plano si el primer
     * drenaje no pudo forzar por el cerrojo de sumision.
     * Un drenaje por episodio, reclamado por el primer
     * suspend que despierta con la puerta aun cerrada;
     * lo aparcado que quede espera a la reanudacion, como
     * ya declara el drenaje sin cerrojo. */
    int drenar = on && held && g_drain_pendiente;
    if (drenar) g_drain_pendiente = 0;
    pthread_mutex_unlock(&g_susp_mu);
    if (drenar) { gpb_drain(); LOG8("[nvn] graphics suspended: in-flight GPU work drained"); }   /* r163 (03-5): log por llamada sin acotar */
    else if (!on && !held) { dm_fstep_settle(); LOG8("[nvn] graphics resumed"); }   /* r163 (03-5); r246 (02-2/02-3) */
}
// One submission at a time: the replay keeps one command buffer for the submission in progress (vka_exec.c g_cb). Fire Emblem: Three Houses initializes two queues and
// submits on both from two threads; the second submission arrived while the first was replaying and the host stopped with "submit re-entered" at the ninth frame. NVN orders work on different queues only
// through syncs, so replaying the two queues' submissions in lock order is one valid order.
// The first submission's prepare step (gpb_prepare: the prewarm and the pipeline prebuild) loads shaders and builds pipelines and submits no GPU work, so it runs under the lock but outside the
// graphics gate: inside it, going to the background meanwhile (dm_gfx_suspend, on the main thread) waited for it, minutes on a first start. It stays host work for the guest scheduler. The lock
// comes before the gate: a second submission waiting for it must not count as in flight, or the suspend waits for it while the first waits to enter the closed gate holding the lock
NVN(nvnQueueSubmitCommands, void, NVNqueue *q, int n, const NVNcommandHandle *h) {
    if (!q || n < 0 || (n > 0 && !h)) { LOG8("[RED] QueueSubmitCommands refused (%s): dropped", !q ? "no queue" : n < 0 ? "negative handle count" : "no handles"); return; }   /* r98; r190 (03-9): rechazo mudo */
    /* r149 (03-9): n guest sin tope pedia hasta ~16 GiB de copia host
     * antes de validar que el array fuera legible: presion OOM por
     * entrada artesanal. Tope holgado de handles por submit. */
    if (n > (1 << 20)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said,1,memory_order_relaxed)<8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] QueueSubmitCommands: %d command handles, dropped", n); return; }
    /* r118 (03-2): una queue finalizada/ajena enviaba con su serial
     * rancio, y el array de handles guest se leia en sitio en
     * capture/exec (un array corto o al borde de pagina tumbaba el
     * host, y mutarlo a mitad cambiaba lo enviado). Magic QUEU y
     * copia host acotada del array entero antes de enviar nada. */
    if (!nvn_magic_ok(q, MAGIC('Q', 'U', 'E', 'U'))) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] QueueSubmitCommands on a queue that is not initialized: dropped"); return; }   /* r131 (03-2); r159 (03-8): log por llamada guest */
    uint64_t *hc = NULL;
    if (n > 0) {
        hc = malloc((size_t)n * sizeof *hc);
        if (!hc || plat_mem_read((uint64_t)(uintptr_t)h, hc, (size_t)n * sizeof *hc)) {
            { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] QueueSubmitCommands: %d command handles at %p are not readable whole: dropped", n, (const void *)h); }   /* r159 (03-8) */
            free(hc); return;
        }
        h = (const NVNcommandHandle *)hc;
    }
    dm_host_mutex_lock(&g_sub_mu);
    /* r126 (03-3): el magic se comprobaba antes de tomar g_sub_mu y
     * QueueFinalize (que toma ese mutex, limpia el magic y olvida el
     * serial) podia intercalarse entre la comprobacion y el lock:
     * se enviaba con un serial ya olvidado sobre una queue muerta.
     * Revalidar bajo el mutex, antes de tocar la queue. */
    if (!nvn_magic_ok(q, MAGIC('Q', 'U', 'E', 'U'))) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] QueueSubmitCommands: the queue was finalized while waiting to submit: dropped"); free(hc); pthread_mutex_unlock(&g_sub_mu); return; }   /* r131 (03-2); r159 (03-8) */
    /* r132 (03-2): la queue se mutaba/leia en sitio tras el magic
     * (submits++/serial/origin_ll): desmapeada a mitad tumbaba el
     * host. Foto entera bajo g_sub_mu y writeback acotado de
     * submits; si no aterriza se sigue con la foto (antes: crash).
     * r242 (02-3): la foto y el serial van antes de gpb_prepare
     * y de contar el submit: una queue muerta/forjada disparaba
     * la precarga de pipelines y sumaba un submit que se
     * descartaba despues. Bajo g_sub_mu la foto no cambia
     * entre validar y enviar (finalize toma el mismo mutex). */
    queue_t qh;
    if (plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) || qh.magic != MAGIC('Q', 'U', 'E', 'U')) {
        { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] QueueSubmitCommands: the queue went away while waiting to submit: dropped"); }   /* r159 (03-8) */
        free(hc); pthread_mutex_unlock(&g_sub_mu); return; }
    if (!nvn_queue_serial_ok(q, qh.serial)) { LOG8("[RED] QueueSubmitCommands: the serial is not the one Initialize gave this queue: dropped"); free(hc); pthread_mutex_unlock(&g_sub_mu); return; }   /* r221 (03-3) */
    dm_host_work++; gpb_prepare(); dm_host_work--;
    gfx_enter();
    uint64_t t0 = now_ns(), c0 = plat_clock_ns(CLOCK_THREAD_CPUTIME_ID);
    if (qh.submits < UINT64_MAX) qh.submits++;   /* r219 (03-2): un submits guest en UINT64_MAX envolvia a 0 al enviar */
    if (plat_mem_write((uint64_t)(uintptr_t)q + offsetof(queue_t, submits), &qh.submits, sizeof qh.submits)) LOG8("[RED] QueueSubmitCommands: the submits writeback is not writable");   /* r161 (03-1) */
    gpb_queue_activate(qh.serial);
    gpb_set_queue_origin_lower_left(qh.origin_ll);
    nvn_cap_submit(n, (const uint64_t *)h);   // DM_NVN_CAPTURE (nvn_capture.inc)
    gpb_sub_begin();
    gpb_sub_index((const uint64_t *)h, n);
    for (int i = 0; i < n; i++) { gpb_exec_rest((const uint64_t *)h + i + 1, n - i - 1); gpb_exec((const uint8_t *)h[i]); }
    gpb_exec_rest(NULL, 0);
    gpb_sub_commit();
    free(hc);   /* r118 (03-2) */
    pthread_mutex_unlock(&g_sub_mu);
    uint64_t dw = now_ns() - t0;
    atomic_fetch_add(&g_nvn_ns, dw); atomic_fetch_add(&g_sub_wall_ns, dw);
    uint64_t dc = plat_clock_ns(CLOCK_THREAD_CPUTIME_ID) - c0;
    atomic_fetch_add(&g_sub_cpu_ns, dc); atomic_fetch_add(&g_cum_sub_cpu_ns, dc);
    gfx_leave();
}

// ---------- Window / present ----------
#define WB(b) ((win_builder_t *)(b))
/* r154 (03-4): los setters de builder de ventana/queue leian la foto
 * guest y reescribian el struct entero sin serializar: dos setters
 * concurrentes (device/texturas/intervalo) se pisaban (lost update).
 * wb_load toma el mutex y wb_store lo suelta; getters/Initialize usan
 * wb_load_ro. Parcial: pool/buffer builders siguen la misma clase
 * sin serializar (texture/sampler/view/program/native: r166). */
static pthread_mutex_t g_wb_mu = PTHREAD_MUTEX_INITIALIZER;
NVN(nvnWindowBuilderSetDefaults, void, NVNwindowBuilder *b) { if (!b) { LOG8("[RED] WindowBuilderSetDefaults with no builder: defaults not set"); return; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */ pthread_mutex_lock(&g_wb_mu); win_builder_t h = {0}; (void)plat_mem_read((uint64_t)(uintptr_t)b, &h, sizeof h); NVNdevice *dev = h.dev; memset(&h, 0, sizeof h); h.dev = dev; h.interval = 1; if (plat_mem_write((uint64_t)(uintptr_t)b, &h, sizeof h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnWindowBuilderSetDefaults: the builder is not writable: defaults not set"); } pthread_mutex_unlock(&g_wb_mu);   /* r159 (03-7): store mudo */ }   /* r129 (03-3): defaults compuestos en host y entregados acotados; el memset guest en sitio tumbaba el host con un builder corto/solo-lectura/al borde de pagina */
/* r130 (03-3): setters/getter del builder de ventana guest en sitio
 * (residual r129). Snapshot host acotado y entrega acotada; si una
 * textura del array no se lee, el builder queda sin texturas. */
static int wb_load_ro(const NVNwindowBuilder *b, win_builder_t *h) { pthread_mutex_lock(&g_wb_mu); int ok = b && !plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h); pthread_mutex_unlock(&g_wb_mu); if (!ok) LOG8("[RED] nvnWindowBuilder getter/Initialize: the builder is not readable: answering the default / not initialized"); return ok; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r166 (03-8): sin el mutex, getter/Initialize veian la foto a medio reescribir por un setter */
static int wb_load(const NVNwindowBuilder *b, win_builder_t *h) { if (!b) { LOG8("[RED] nvnWindowBuilder setter with no builder: nothing set"); return 0; } pthread_mutex_lock(&g_wb_mu); if (plat_mem_read((uint64_t)(uintptr_t)b, h, sizeof *h)) { pthread_mutex_unlock(&g_wb_mu); LOG8("[RED] nvnWindowBuilder setter: the builder is not readable: nothing set"); return 0; } return 1; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r154 (03-4): el lock se suelta en wb_store */
static void wb_store(NVNwindowBuilder *b, const win_builder_t *h) { if (!b) LOG8("[RED] nvnWindowBuilder setter/defaults with no builder: nothing set"); else if (plat_mem_write((uint64_t)(uintptr_t)b, h, sizeof *h)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvn window builder is not writable: the change is not set"); } pthread_mutex_unlock(&g_wb_mu); }   /* r159 (03-7) */
NVN(nvnWindowBuilderSetDevice, void, NVNwindowBuilder *b, NVNdevice *d) { win_builder_t h; if (wb_load(b, &h)) { h.dev = d; wb_store(b, &h); } }
NVN(nvnWindowBuilderSetNativeWindow, void, NVNwindowBuilder *b, NVNnativeWindow w) { win_builder_t h; if (wb_load(b, &h)) { h.native = w; wb_store(b, &h); } }
NVN(nvnWindowBuilderSetTextures, void, NVNwindowBuilder *b, int n, NVNtexture *const *t) {
    win_builder_t h; if (!wb_load(b, &h)) return;
    if (n < 0 || n > 4 || (n > 0 && !t)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] WindowBuilderSetTextures count %d", n); n = n < 0 || !t ? 0 : 4; }   /* r159 (03-9): log por llamada guest */
    h.ntex = n; for (int i = 0; i < n; i++) { NVNtexture *tx = NULL;
        if (plat_mem_read((uint64_t)(uintptr_t)(t + i), &tx, sizeof tx)) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] WindowBuilderSetTextures: texture %d at %p is not readable: no textures", i, (const void *)(t + i)); h.ntex = 0; wb_store(b, &h); return; }   /* r159 (03-9) */
        h.tex[i] = tx; }
    wb_store(b, &h);
}
// FPSLocker's interval mode changes the window state as well as presentation pacing.
static int fpslocker_window_interval(void) { return nvn_env_es(getenv("DM_FPSLOCKER_INTERVAL"), "1"); }   /* r142 (03-10) */
NVN(nvnWindowBuilderSetPresentInterval, void, NVNwindowBuilder *b, int v) { if (v < 0) LOG8("[RED] WindowBuilderSetPresentInterval %d: a negative interval is stored as set", v);   /* r185 (03-10): intervalo negativo guardado y devuelto por el getter en silencio */
    win_builder_t h; if (wb_load(b, &h)) { h.interval = fpslocker_window_interval()?1:v; wb_store(b, &h); } }
NVN(nvnWindowBuilderGetPresentInterval, int, const NVNwindowBuilder *b) { win_builder_t h; return wb_load_ro(b, &h) ? h.interval : 1; }   // what SetPresentInterval stored (SetDefaults: 1), which is already 1 when an FPSLocker row owns the interval, as nvnWindowGetPresentInterval answers. Professor Layton and the New World of Steam reads it back before building its window
// a window keeps the origin the device had when it was initialized, for the orientation of its presents, as a queue keeps it for its raster flip
// (nvnQueueInitialize). Brotato (Godot 3.6.1's NVN renderer) initializes its window under NVN's default lower-left origin and switches the device to upper-left right
// after; its draws then follow upper-left and its presents lower-left (bottom row first). Presented by the device's current origin, the logos and the menu were upside
// down on the phone: a present-only flip turned both right, where switching the whole origin turned only the logos (two draws to the window) and not the menu (three).
// The present (vka_present.c) takes it through gpb_set_present_origin_lower_left (nvn_gpu.h; vka_exec.c)
/* r115 (03-8): un hueco nulo o un puntero sin magic TEX en la
 * swapchain se desreferenciaba al inicializar/presentar. */
/* r130 (03-4): builder/objeto ventana, textura y device guest en
 * sitio en Initialize/Finalize/interval/crop. Snapshot acotado;
 * Initialize compone en host y solo devuelve 1 si aterriza entero
 * (acquire/present siguen mutando el objeto ya probado escribible). */
static int win_tex_snap(const NVNtexture *t, tex_t *h) { return t && !plat_mem_read((uint64_t)(uintptr_t)t, h, sizeof *h) && h->magic == MAGIC('T', 'E', 'X', 0); }
static int win_tex_ok(const NVNtexture *t) { tex_t h; return win_tex_snap(t, &h) && nvn_tex_storage_ok(&h); }   /* r153 (03-3): magic TEX no bastaba: una textura forjada/finalizada entraba en la swapchain y el present la pasaba al backend con mem/serial arbitrarios; storage registrado de pool vivo (GL sin pool vale). El llamante de present mantiene nvn_pool_use */
static int win_snap(const NVNwindow *w, win_t *h) { return w && !plat_mem_read((uint64_t)(uintptr_t)w, h, sizeof *h) && h->magic == MAGIC('W', 'I', 'N', 'D'); }
NVN(nvnWindowInitialize, NVNboolean, NVNwindow *w, const NVNwindowBuilder *b) {
    win_builder_t sb; if (!w || !wb_load_ro(b, &sb)) { if (!w) LOG8("[RED] WindowInitialize with no window: not initialized"); return 0; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */
    const win_builder_t *s = &sb; win_t oh = {0}; win_t *o = &oh;
    o->magic = MAGIC('W', 'I', 'N', 'D'); o->native = s->native; o->ntex = s->ntex < 0 ? 0 : s->ntex > 4 ? 4 : s->ntex; o->interval = fpslocker_window_interval()?1:s->interval;
    for (int i = 0; i < o->ntex; i++) o->tex[i] = win_tex_ok(s->tex[i]) ? s->tex[i] : NULL;
    dev_t_ dh; int dev_ok = s->dev && !plat_mem_read((uint64_t)(uintptr_t)s->dev, &dh, sizeof dh) && dh.magic == MAGIC('D', 'E', 'V', 0);
    /* r218 (03-8): sin device vivo se publicaba la ventana con
     * exito y origen lower-left inventado, en silencio; Program/
     * Sync/QueueInitialize rechazan ese caso. No consta si el
     * original tolera un builder sin device, asi que el resultado
     * no cambia: solo se dice en rojo. */
    if (!dev_ok) LOG8("[RED] WindowInitialize without a live device: window published anyway with lower-left origin");
    o->origin_ll = !dev_ok || dh.origin == NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT;
    tex_t th; int tex0 = o->ntex && win_tex_snap(o->tex[0], &th);
    /* r259 (02-1): la escritura entera iba sin los cerrojos de
     * present/acquire/finalize: un present en curso escribia
     * despues sus ticket/avail/presents sobre la ventana nueva
     * y un acquire en espera (fuera de cerrojo) entregaba su
     * indice reservado sobre la encarnacion siguiente, sin
     * reservar su next. Publicar bajo pres->acq, como
     * WindowFinalize, con encarnacion nueva que el acquire
     * comprueba al entregar. */
    static _Atomic uint32_t g_win_gen;
    o->encarnacion = atomic_fetch_add_explicit(&g_win_gen, 1, memory_order_relaxed) + 1;
    if (!o->encarnacion) o->encarnacion = atomic_fetch_add_explicit(&g_win_gen, 1, memory_order_relaxed) + 1;
    pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu);
    int landed = !plat_mem_write((uint64_t)(uintptr_t)w, o, sizeof *o);
    pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu);
    if (!landed) { LOG8("[RED] WindowInitialize: the window object is not writable: not initialized"); return 0; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */
    LOG8("[nvn] WindowInitialize swap chain %d textures, interval %d, first %dx%d format %#x", o->ntex, o->interval,   /* r161 (03-10): log por Initialize sin acotar */
        tex0 ? (int)th.d.width : 0, tex0 ? (int)th.d.height : 0, tex0 ? th.d.format : 0);
    return 1;
}
/* r118 (03-5): WindowFinalize era un nop (nvn_slots.c) y el magic
 * WIND no se comprobaba en ningun sitio: una ventana finalizada (o
 * nunca inicializada) seguia adquiriendo/presentando con su
 * swapchain rancia. Finalize limpia el magic y cada entrada lo exige. */
/* r253 (02-3): finalizar no tomaba ningun cerrojo de los que
 * serializan present (g_pres_mu) y la reserva de acquire
 * (g_acq_mu): un present/acquire concurrente ya habia pasado
 * su foto con magic y seguia presentando/entregando la
 * swapchain de una ventana finalizada, con writebacks sobre
 * el objeto muerto. Finalizar bajo los dos (present y
 * acquire nunca toman el otro, no hay inversion) y el
 * acquire re-comprueba tras su espera fuera de cerrojo. */
NVN(nvnWindowFinalize, void, NVNwindow *w) { pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu); win_t h; if (!win_snap(w, &h)) LOG8("[RED] WindowFinalize on a window that is not live: nothing finalized"); else { uint32_t z = 0; if (plat_mem_write((uint64_t)(uintptr_t)w, &z, sizeof z)) LOG8("[RED] nvnWindowFinalize: the magic clear is not writable: the window stays live"); } pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu); }   /* r161 (03-2) */   /* r130 (03-4) */
/* r261 (02-1): win_ok estatico sin llamante (cada entrada hace su win_snap bajo cerrojo): fuera. */
NVN(nvnWindowGetPresentInterval, int, const NVNwindow *w) { win_t h; pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu); int live = win_snap(w, &h); pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu); if (!live) { LOG8("[RED] WindowGetPresentInterval on a window that is not live: answering 1 anyway"); return 1; } return fpslocker_window_interval() ? 1 : h.interval; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187; r259 (02-1): foto bajo pres->acq, como el setter */
NVN(nvnWindowSetPresentInterval, void, NVNwindow *w, int v) {
    if (v < 0) LOG8("[RED] WindowSetPresentInterval %d: a negative interval is stored as set", v);   /* r185 (03-10) */
    if (fpslocker_window_interval()) v=1;
    /* r259 (02-1): foto+escritura sin cerrojo contra finalize/
     * initialize/present: el intervalo de la encarnacion vieja
     * aterrizaba en la nueva. Bajo pres->acq, como finalize. */
    pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu);
    win_t h; int live = win_snap(w, &h);
    /* r159 (03-10): si la escritura no aterrizaba se callaba y el log
     * de cambio se repetia en cada llamada (el intervalo guardado
     * nunca cambiaba). Escribir primero; log solo si aterriza. */
    int landed = live && !plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, interval), &v, sizeof v);
    pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu);
    if (!live) { LOG8("[RED] WindowSetPresentInterval on a window that is not live: interval not set"); return; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-4) */
    if (!landed) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-4): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnWindowSetPresentInterval: the window is not writable: interval not set"); return; }
    if (h.interval != v) { module_t *m = module_of(__builtin_return_address(0));
        LOG8("[nvn] the game sets present interval %d → %d (from %s+%#llx)", h.interval, v, m ? m->name : "?", m ? (unsigned long long)((uint64_t)__builtin_return_address(0) - (uint64_t)m->base) : 0ULL); }   /* r162 (03-6): solo-al-cambiar se inunda alternando valores */
}
NVN(nvnWindowSetCrop, void, NVNwindow *w, int x, int y, int ww, int hh) {
    /* r259 (02-1): idem intervalo; el crop son 4 enteros y la
     * foto de present/getter podia mezclar dos crops. */
    /* r185 (03-9): un rectangulo invalido (origen negativo o tamano
     * no positivo sin ser el todo-cero) se guardaba en silencio:
     * GetCrop lo enmascaraba como textura entera y present_crop lo
     * pasaba al backend si ww/hh no eran cero. Se dice y se guarda
     * como antes. */
    if ((x < 0 || y < 0 || ww < 0 || hh < 0 || ((ww == 0) != (hh == 0))) && (x || y || ww || hh)) LOG8("[RED] WindowSetCrop %d,%d %dx%d: not a valid crop rectangle, stored as set", x, y, ww, hh);
    int v[4] = {x, y, ww, hh};
    pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu);   /* r259 (02-1) */
    win_t h; int live = win_snap(w, &h);
    /* r159 (03-10): idem intervalo: escritura muda + log repetido. */
    int landed = live && !plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, crop), v, sizeof v);
    pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu);
    if (!live) { LOG8("[RED] WindowSetCrop on a window that is not live: crop not set"); return; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-4) */
    if (!landed) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-4): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnWindowSetCrop: the window is not writable: crop not set"); return; }
    if (memcmp(h.crop, v, sizeof v)) LOG8("[nvn] WindowCrop %d,%d %dx%d", x, y, ww, hh);   /* r162 (03-6) */
}
NVN(nvnWindowGetCrop, void, const NVNwindow *w, NVNrectangle *r) { win_t hs; pthread_mutex_lock(&g_pres_mu); pthread_mutex_lock(&g_acq_mu); int live = win_snap(w, &hs); if (!live || !r) { pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu); LOG8("[RED] WindowGetCrop refused (%s): the out rectangle is left untouched", r ? "window not live" : "no out rectangle"); return; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r130 (03-4); r259 (02-1): foto+out bajo pres->acq */
    const win_t *o = &hs;
    NVNrectangle out = {0};   /* r118 (03-5): out guest compuesto en host y copiado acotado */
    if (o->crop[2] > 0 && o->crop[3] > 0) { out.x = o->crop[0]; out.y = o->crop[1]; out.width = o->crop[2]; out.height = o->crop[3]; }
    else { tex_t th; int ok = o->ntex && win_tex_snap(o->tex[0], &th); out.width = ok ? (int)th.d.width : 0; out.height = ok ? (int)th.d.height : 0; }   /* r130 (03-4) */
    int landed = !plat_mem_write((uint64_t)(uintptr_t)r, &out, sizeof out);
    pthread_mutex_unlock(&g_acq_mu); pthread_mutex_unlock(&g_pres_mu);   /* r259 (02-1) */
    if (!landed) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (03-4): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] nvnWindowGetCrop: the out rectangle is not writable"); }   /* r159 (03-10) */
}
static void trow(uint64_t f, const char *name, double v);
static void set_time_constraint(uint64_t period_ns);
static void sleep_until_ns(uint64_t dl);
/* r247 (02-2): weak_import en Apple, como el shim gpb: weak a
 * secas no es referencia debil en Mach-O y un simbolo ausente
 * tumbaba el enlace en vez de valer NULL en el if de abajo. */
#if defined(__APPLE__)
#define PN_DEBIL_DECL __attribute__((weak_import))
#else
#define PN_DEBIL_DECL __attribute__((weak))
#endif
PN_DEBIL_DECL void dm_thread_native_wait(int entering);   // hle_thread.c; absent in the graphics unit tests, which have no game threads
static uint64_t present_period(const win_t *o);
static uint64_t rt_period_ns(const win_t *o, uint64_t period);
static int present_itv(const win_t *o);
__attribute__((weak)) uint32_t dm_guest_work_qos(unsigned *count) { if (count) *count = 0; return PLAT_QOS_UNSPECIFIED; }
__attribute__((weak)) void dm_yield_top(char *out, size_t n) { if (out && n) snprintf(out, n, "-"); }   /* r261 (02-3): n>0 con out NULL desreferenciaba en el debil, como gpb_frame_extra ya guardaba */   // hle_thread.c: the threads that yielded most since the last call; none in graphics unit tests
/* r154 (03-5): g_frame/g_acq_wait_ns/g_pq_wait_ns/g_fs_* planos entre
 * acquire (suma/lee), present (lee/resetea/incrementa en dump_frame)
 * y dm_nvn_frame_count (vi/queue/RT): carrera de datos y el reseteo
 * de las esperas perdia lo acumulado por un acquire concurrente. */
static _Atomic uint64_t g_frame;
static _Atomic uint64_t g_acq_wait_ns, g_pq_wait_ns;   // Accumulated display-link wait / wait for the present queue to return inside acquire, recorded per frame at present (there can be several acquires within one frame)
static _Atomic uint64_t g_fs_start, g_fs_wait;   // frame step (fstep_tick): when the first acquire after a present returned (the frame's start, 0 = none yet), and its pacing wait
static pthread_mutex_t g_fs_mu = PTHREAD_MUTEX_INITIALIZER;   /* r252 (02-4): start y wait se publican/consumen como pareja */
uint64_t dm_nvn_frame_count(void) { return atomic_load_explicit(&g_frame, memory_order_relaxed); }
extern uint64_t g_t0_ns;   // Host process start point (main.c; same base as the UIMSG timestamps)
/* r252 (02-5): la reserva de textura (foto de next y su
 * writeback) no estaba serializada: dos acquires
 * concurrentes leian el mismo next y entregaban la misma
 * textura a dos hilos, como los presents concurrentes de
 * r150 (03-7) antes de g_pres_mu. Solo la reserva va bajo
 * cerrojo; la espera de pacing sigue fuera, en paralelo. */
NVN(nvnWindowAcquireTexture, NVNwindowAcquireTextureResult, NVNwindow *w, NVNsync *s, int *idx) {
    win_t hs;
    pthread_mutex_lock(&g_acq_mu);   /* r252 (02-5) */
    if (!win_snap(w, &hs) || !idx) { pthread_mutex_unlock(&g_acq_mu); LOG8("[RED] WindowAcquireTexture refused (%s): native error", idx ? "window not live" : "no index out"); return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_NATIVE_ERROR; } /* r187 (03-5): rechazo/respuesta muda, ver ronda-187 */   /* r98; r118 (03-5): magic WIND; r132 (03-3): foto, no objeto guest en sitio */
    win_t *o = &hs;
    int ntex = o->ntex < 0 ? 0 : o->ntex > 4 ? 4 : o->ntex;
    /* r126 (03-10): sin texturas se devolvia SUCCESS con indice 0
     * (una textura que no existe) y, si el out no aterrizaba, ya se
     * habia consumido la textura y publicado el fence. Sin swapchain
     * no hay acquire; el indice se escribe antes de esperar/publicar
     * nada, y solo se consume si aterriza. */
    if (!ntex) { pthread_mutex_unlock(&g_acq_mu); LOG8("[RED] WindowAcquireTexture: the window has no swapchain textures: native error"); return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_NATIVE_ERROR; }   /* r190 (03-9): rechazo mudo */
    { int probe = o->next < 0 || o->next >= 0x3fffffff ? 0 : o->next % ntex;
      if (plat_mem_write((uint64_t)(uintptr_t)idx, &probe, sizeof probe)) { pthread_mutex_unlock(&g_acq_mu); LOG8("[RED] WindowAcquireTexture: the index out is not writable: native error"); return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_NATIVE_ERROR; } }   /* r190 (03-9) */
    if (o->next < 0 || o->next >= 0x3fffffff) o->next = 0;   /* r118 (03-5): next++ envolvia int tras 2^31 acquires */
    int got = ntex ? o->next++ % ntex : 0;   /* r118 (03-5): got guest se escribe acotado al final, no en sitio */
    if (plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, next), &o->next, sizeof o->next)) LOG8("[RED] nvnWindowAcquireTexture: the next writeback is not writable: the same texture is acquired again");   /* r161 (03-3) */   /* r132 (03-3): consumo de next acotado */
    uint32_t enc = o->encarnacion;   /* r259 (02-1): la espera va fuera de cerrojo; la entrega exige esta encarnacion */
    pthread_mutex_unlock(&g_acq_mu);   /* r252 (02-5): reserva hecha, la espera va fuera */
    // Vsync blocks here (real-device NVN: when all textures in the swapchain are waiting for display, wait for the next one to be released), not in present -- the game often calls present while holding a lock
    uint64_t at = got < 4 ? o->avail[got] : 0, now = dm_detclock_enabled() ? guest_ns() : now_ns(), wait = at > now ? at - now : 0, pace_ns = 0;
    if (!dm_detclock_enabled()) {   // Register the acquire thread as a time-constraint thread (no longer registered only when it "arrived early": it must also declare itself when it is constantly behind in the hot state)
        uint64_t period = present_period(o), rtp = rt_period_ns(o, period);
        /* r241 (02-1): solo al cambiar el periodo, rt_acquire
         * (nvn_rt_apple.c) no volvia a verse: su seen_ns quedaba
         * viejo y el timer de stall retiraba el hilo acquire a
         * los 250 ms (politica estandar) para siempre, aunque
         * siguiera adquiriendo cada frame; y un hilo acquire
         * nuevo con el mismo periodo nunca se registraba. El
         * contrato de rt_acquire es por acquire (muestra por
         * frame y declara solo si el periodo/necesidad se
         * mueve): llamar siempre. */
        if (rtp) set_time_constraint(rtp);
        uint64_t p0 = now_ns();
        if (wait) sleep_until_ns(at);
        pace_ns = now_ns() - p0;
    } else {   // DM_DETCLOCK_PACE=1 (used by the screenshot gate): while the guest clock advances per frame, each frame's wall clock is no shorter than one step -- frame count and in-game time are deterministic, and the background loading thread has at least one step of wall clock available per frame;
               // When the machine is fully loaded frames only get slower and the background only gets more wall clock, so the picture captured at "the Nth frame after the message" is independent of load
        static _Atomic int pace = -1; static _Atomic uint64_t step, last;   /* r174 (03-10): pace/step/last planos entre acquires concurrentes */
        if (atomic_load_explicit(&pace, memory_order_acquire) < 0) { const char *e = getenv("DM_DETCLOCK_PACE"); uint64_t st = dm_detclock_step(); int pc = nvn_env_es(e, "1") && st; atomic_store_explicit(&step, st, memory_order_relaxed); int exp = -1; atomic_compare_exchange_strong_explicit(&pace, &exp, pc, memory_order_acq_rel, memory_order_acquire); }   /* r142 (03-10) */   /* r118 (04-6): paso validado de hle_os, no un strtoull laxo propio; PACE solo "1" */
        if (atomic_load_explicit(&pace, memory_order_acquire) > 0) { uint64_t st = atomic_load_explicit(&step, memory_order_relaxed), la = atomic_load_explicit(&last, memory_order_relaxed);
            /* r259 (02-4): dos acquires concurrentes leian el
             * mismo last, dormian hasta el mismo plazo y el
             * paso determinista se contaba una vez para dos
             * fotogramas. Reclamar el hueco por CAS: cada
             * acquire se queda su slot y duerme hasta el. */
            for (;;) { uint64_t now = now_ns(), slot = la && la + st > now ? la + st : now;
                if (atomic_compare_exchange_weak_explicit(&last, &la, slot, memory_order_relaxed, memory_order_relaxed)) { if (slot > now) sleep_until_ns(slot); break; } } }
    }
    if (dm_thread_native_wait) dm_thread_native_wait(1);   // the wait below (the present queue's return of this texture) is a native wait too, see sleep_until_ns
    /* r267 (02-4): en detclock wait/at van en reloj guest y no se durmio: sumarlo y restarle now_ns (host) envolvia @late_ms. Solo stats del camino real. */
    if (!dm_detclock_enabled()) { atomic_fetch_add_explicit(&g_acq_wait_ns, wait, memory_order_relaxed); trow(atomic_load_explicit(&g_frame, memory_order_relaxed), "@late_ms", wait ? (now_ns() - at) / 1e6 : 0); }
    // The previous present of this texture has not yet been processed by the present thread (display cannot keep up, a whole swapchain round behind): wait for it to be returned, then hand it to the game to draw
    /* r132 (03-3): ticket/pfence se releen acotados tras la espera
     * (un present concurrente pudo actualizarlos; la foto inicial
     * seria rancia) y el sync se publica acotado, no con atomicos
     * directos sobre el guest tras el magic (TOCTOU).
     * r257 (02-1): avail tambien se relee y se espera su plazo.
     * r258 (02-1): pero ticket/pfence no se releian tras esa
     * segunda espera: un present de esta textura intercalado
     * ponia ticket/pfence/avail nuevos y se publicaba el pfence
     * viejo, ya completado, con el present nuevo aun sin volver.
     * Esperar y comprobar como una triple: foto, espera de
     * ticket y de avail, y bajo g_acq_mu la misma triple o se
     * repite con la vigente (cada repeticion es un present real
     * de esta textura; sin present nuevo no hay otra vuelta).
     * r255 (02-4): finalizar toma g_acq_mu, asi que comprobar y
     * publicar bajo el mismo cerrojo lo serializa (la espera de
     * pacing sigue fuera, como r252 (02-5)). Present publica su
     * triple bajo el mismo cerrojo (r258 (02-4)). */
    for (;;) {
        win_t hs2; int viva = win_snap(w, &hs2) && hs2.encarnacion == enc;   /* r253 (02-3): finalizada durante la espera de pacing, no se entrega su textura; r259 (02-1): ni reinicializada, su next/triple son de otra encarnacion */
        if (!viva) break;
        uint64_t tk = hs2.ticket[got], pf = hs2.pfence[got], av = hs2.avail[got];
        if (tk) { uint64_t w0 = now_ns(); gpb_present_wait(tk); uint64_t pq = now_ns() - w0; atomic_fetch_add_explicit(&g_pq_wait_ns, pq, memory_order_relaxed);
            /* r257 (02-2): esta espera es pacing (la textura no
             * vuelve), no coste del fotograma: sin sumarla a
             * pace_ns, fstep_tick la contaba como CPU y subia
             * el hold por esperar al host. */
            if (!dm_detclock_enabled()) pace_ns += pq; }
        if (!dm_detclock_enabled() && av > now_ns()) { uint64_t p0 = now_ns(); sleep_until_ns(av); uint64_t segunda = now_ns() - p0; pace_ns += segunda; atomic_fetch_add_explicit(&g_acq_wait_ns, segunda, memory_order_relaxed); }
        pthread_mutex_lock(&g_acq_mu);
        win_t hs3; viva = win_snap(w, &hs3) && hs3.encarnacion == enc;   /* r259 (02-1) */
        if (!viva) { pthread_mutex_unlock(&g_acq_mu); break; }
        if (hs3.ticket[got] != tk || hs3.pfence[got] != pf || hs3.avail[got] != av) { pthread_mutex_unlock(&g_acq_mu); continue; }
        /* r258 (02-2): el sync y el frame step se publicaban
         * antes de escribir el indice final; si la escritura
         * fallaba tras la espera (la sonda inicial no la
         * garantiza), se devolvia error con el fence ya
         * publicado y el fotograma ya arrancado, contra r126
         * (03-10). Indice primero; solo si aterriza, publicar. */
        if (plat_mem_write((uint64_t)(uintptr_t)idx, &got, sizeof got)) { pthread_mutex_unlock(&g_acq_mu); if (dm_thread_native_wait) dm_thread_native_wait(0); LOG8("[RED] WindowAcquireTexture: the index out is not writable: native error"); return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_NATIVE_ERROR; }   /* r118 (03-5); r190 (03-9); r255 (02-4) */
        if (nvn_magic_ok(s, MAGIC('S', 'Y', 'N', 'C'))) nvn_sync_publish_guest((sync_t *)s, 2, gpb_acquire_fence(pf));   // The swapchain texture becomes available once the graphics layer says (gpb_acquire_fence) (fenced 2: an acquire sync, for the wait ledger); r118 (03-5): sync finalizado no recibe fence
        /* r252 (02-4): start se publicaba antes que wait; un
         * present concurrente consumia el start nuevo con el
         * wait del fotograma anterior y el coste salia de dos
         * fotogramas mezclados. Pareja bajo cerrojo, como se
         * consume en fstep_tick. */
        { pthread_mutex_lock(&g_fs_mu);
          if (!atomic_load_explicit(&g_fs_start, memory_order_relaxed)) {
              atomic_store_explicit(&g_fs_wait, pace_ns, memory_order_relaxed);
              atomic_store_explicit(&g_fs_start, now_ns(), memory_order_relaxed);
          }
          pthread_mutex_unlock(&g_fs_mu); }   // the frame starts when the first acquire after a present returns: on a display-link tick when on time
        pthread_mutex_unlock(&g_acq_mu);   /* r255 (02-4) */
        if (dm_thread_native_wait) dm_thread_native_wait(0);
        return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS;
    }
    if (dm_thread_native_wait) dm_thread_native_wait(0);
    LOG8("[RED] WindowAcquireTexture: the window was finalized or reinitialized while acquiring: native error");   /* r259 (02-1) */
    return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_NATIVE_ERROR;   /* r253 (02-3) */
}
// The older API (NVN 53, Super Mario 3D World + Bowser's Fury): the queue waits for the texture on the GPU and no sync object is handed out. The host replays in submission order, so later commands already come after earlier presents; the same as WindowAcquireTexture without a sync object
NVN(nvnQueueAcquireTexture, NVNqueueAcquireTextureResult, NVNqueue *q, NVNwindow *w, int *idx) {
    /* r122 (03-2): la queue se ignoraba; una finalizada/ajena adquiria igual.
     * r224 (03-1): solo el magic dejaba adquirir a una copia/forjada
     * con el serial de otra queue; el registro de r221 tambien aqui,
     * como submit/wait/finalize. */
    /* r260 (02-2): gemelo de r258 (02-3)/r259 (02-5): la
     * queue se validaba una vez y el acquire espera fuera de
     * cerrojo; finalizarla (o reinicializarla) durante la
     * espera entregaba la textura a una queue muerta/ajena.
     * Validar bajo g_sub_mu antes y revalidar el mismo
     * serial al entregar, como present revalida tras la
     * puerta; el indice ya escrito no se entrega. */
    pthread_mutex_lock(&g_sub_mu);
    queue_t qh; int queue_live = q && !plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) && qh.magic == MAGIC('Q', 'U', 'E', 'U') && nvn_queue_serial_ok(q, qh.serial);
    uint64_t serial = queue_live ? qh.serial : 0;
    pthread_mutex_unlock(&g_sub_mu);
    if (!queue_live) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueueAcquireTexture   /* r131 (03-2) */ on a queue that is not live"); return (NVNqueueAcquireTextureResult)1; }
    if (h_nvnWindowAcquireTexture(w, NULL, idx) != NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS) return (NVNqueueAcquireTextureResult)1;
    pthread_mutex_lock(&g_sub_mu);
    queue_live = !plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) && qh.magic == MAGIC('Q', 'U', 'E', 'U') && qh.serial == serial && nvn_queue_serial_ok(q, serial);
    pthread_mutex_unlock(&g_sub_mu);
    if (!queue_live) { LOG8("[RED] [nvn] QueueAcquireTexture: the queue was finalized while acquiring: no texture"); return (NVNqueueAcquireTextureResult)1; }   /* r260 (02-2) */
    return (NVNqueueAcquireTextureResult)0;
}

// Frame boundary: on each present, print / write to disk the call count of each NVN function for this frame
static uint64_t g_prev[NVN_NFUNC];
static FILE *g_tsv;
static pthread_mutex_t g_tsv_mu = PTHREAD_MUTEX_INITIALIZER;   /* r154 (03-6) */
/* r154 (03-6): cabecera/filas/fflush del TSV sin comprobar: con el
 * disco lleno el fichero quedaba truncado en silencio y se seguia
 * presentando como si el diagnostico estuviera completo. Al primer
 * fallo: log una vez, cerrar y no seguir escribiendo. Bajo g_tsv_mu
 * (trow tambien se llama desde acquire). */
static _Atomic int g_tsv_on;   /* r256 (02-2): trow sin cerrojo cuando no hay TSV ni slow */
static void tsv_fail_locked(void) { atomic_store_explicit(&g_tsv_on, 0, memory_order_relaxed); if (!g_tsv) return; fclose(g_tsv); g_tsv = NULL; LOG("[RED] DM_NVN_TSV: write failed (errno %d); TSV truncated and closed", errno); }
/* r120 (03-4): atoi/atol de estos env era UB con un valor enorme y
 * un negativo envolvia al comparar con g_frame (log de cada frame) o
 * rearmaba el watchdog. Digitos exactos con cota; basura = defecto. */
static long present_env_long(const char *name, long dflt, long hi) {
    const char *e = getenv(name); if (nvn_env_vacio(e)) return dflt;   /* r142 (03-10) */
    if (strnlen(e, 257) > 256) { LOG("[RED] %s: want plain digits; using %ld", name, dflt); return dflt; }   /* r197 (03-6): nvn_env_vacio acota a 257 pero el recorte/strlen/bucle de digitos escaneaban un env enorme entero */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r145 (03-8): CRLF inicial de env.txt caia al defecto; en DM_MEM_CAP_GB eso rearmaba/apagaba el watchdog _exit sin decirlo */
    long v = 0;
    /* r127 (03-6): el valor entero se ecoaba al log: controles/saltos
     * forjaban lineas [RED]. No se ecoa. */
    size_t en = strlen(e); while (en && (e[en - 1] == ' ' || e[en - 1] == '\t' || e[en - 1] == '\r' || e[en - 1] == '\n')) en--;
    for (size_t qi = 0; qi < en; qi++) { char q = e[qi]; if (q < '0' || q > '9') { LOG("[RED] %s: want plain digits; using %ld", name, dflt); return dflt; } if (v <= hi) v = v * 10 + (q - '0'); }
    /* r172 (03-3): pasado hi se recortaba en silencio (en
     * DM_MEM_CAP_GB/DM_FPS_TARGET el limite real no era el pedido
     * y nada lo decia), como el recorte de r171 (03-10). Rojo
     * acotado: dm_fps_target puede preguntar cada frame. */
    if (v > hi) { static _Atomic unsigned said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8) LOG("[RED] %s: over %ld; clamped to %ld", name, hi, hi); return hi; }
    return v;
}
/* r122 (03-4): bool env exacto de present: solo 1/true/on encienden
 * y 0/false/off apagan; basura mantiene el defecto y se dice. Antes
 * cualquier valor distinto de "0"/"off" encendia ("false", "00", ""). */
static int present_env_bool(const char *name, int dflt) {
    const char *e = getenv(name);
    if (nvn_env_vacio(e)) return dflt;   /* r142 (03-10) */
    if (nvn_env_es(e, "1") || nvn_env_es(e, "true") || nvn_env_es(e, "on")) return 1;
    if (nvn_env_es(e, "0") || nvn_env_es(e, "false") || nvn_env_es(e, "off")) return 0;
    LOG("[RED] %s: not a boolean; using %s", name, dflt ? "on" : "off");   /* r127 (03-6): sin ecoar el valor */
    return dflt;
}
static void dump_frame(void) {
    static int inited, nframes = 3, calls = 1;
    if (!inited) {
        inited = 1;
        nframes = (int)present_env_long("DM_NVN_FRAMES", 3, 1000000);
        calls = (int)present_env_long("DM_NVN_TSV_CALLS", 1, 1);   // 0 = write only the @ timing rows (pulling files from a real device has a size limit, and the call-count rows take about 2/3)
        /* r127 (03-6): fopen seguia un symlink plantado y truncaba su
         * destino, y el fallo logueaba la ruta entera (controles). Como
         * hle_count en r126: O_NOFOLLOW y fallo sin ruta. */
        const char *t = getenv("DM_NVN_TSV");
        /* r153 (03-6): la ruta no se recortaba: " ruta\r\n" de
         * env.txt abria otro fichero (o fallaba) y solo-espacios
         * intentaba abrir "   ". Copia recortada con cota. */
        char tbuf[1024]; const char *tp = NULL;
        if (t && strnlen(t, sizeof tbuf + 257) > sizeof tbuf + 256) { LOG("[RED] DM_NVN_TSV: path too long; no TSV"); t = NULL; }   /* r198 (03-8): recorte/strlen escaneaban un env enorme entero para rechazarlo por largo */
        if (t) { while (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n') t++; size_t tn = strlen(t);
            while (tn && (t[tn - 1] == ' ' || t[tn - 1] == '\t' || t[tn - 1] == '\r' || t[tn - 1] == '\n')) tn--;
            if (tn && tn < sizeof tbuf) { memcpy(tbuf, t, tn); tbuf[tn] = 0; tp = tbuf; }
            else if (tn) LOG("[RED] DM_NVN_TSV: path too long; no TSV"); }
        if (tp) { int fd = open(tp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r173 (03-2): un FIFO como DM_NVN_TSV colgaba el primer present sin lector */
            if (fd < 0 || !(g_tsv = fdopen(fd, "w"))) { if (fd >= 0) close(fd); LOG("[RED] DM_NVN_TSV: cannot open it for writing (errno %d); no TSV", errno); } }
        pthread_mutex_lock(&g_tsv_mu); if (g_tsv && fprintf(g_tsv, "# kind: nvn-per-frame  value = call count when name is an NVN function name; names starting with @ are timing probes (ms / count)\nframe\tname\tvalue\n") < 0) tsv_fail_locked(); else if (g_tsv) atomic_store_explicit(&g_tsv_on, 1, memory_order_release); pthread_mutex_unlock(&g_tsv_mu);   /* r256 (02-2) */
    }
    uint64_t gf = atomic_load_explicit(&g_frame, memory_order_relaxed);   /* r154 (03-5): foto coherente del frame */
    uint64_t total = 0; unsigned nfn = 0;
    char line[8192]; size_t o = 0; line[0] = 0;
    if (!nvn_counting()) { if (!gf) LOG("[nvn] call counts off (DM_NVN_TSV_CALLS=1 turns them on)"); atomic_fetch_add_explicit(&g_frame, 1, memory_order_relaxed); cs_dump(); goto counts_done; }
    for (unsigned i = 0; i < NVN_NFUNC; i++) {
        uint64_t c = atomic_load(&nvn_slot[i].cnt), d = c - g_prev[i];
        g_prev[i] = c;
        if (!d) continue;
        total += d; nfn++;
        if (calls) { pthread_mutex_lock(&g_tsv_mu); if (g_tsv && fprintf(g_tsv, "%llu\t%s\t%llu\n", (unsigned long long)gf, nvn_names[i], (unsigned long long)d) < 0) tsv_fail_locked(); pthread_mutex_unlock(&g_tsv_mu); }   /* r154 (03-6) */
        if (gf <= (uint64_t)nframes && o < sizeof line - 96) { int w = snprintf(line + o, sizeof line - o, " %s=%llu", nvn_names[i] + 3, d); if (w > 0) o += (size_t)w < sizeof line - o ? (size_t)w : sizeof line - o - 1; }   /* r165 (03-5): offset snprintf sin clamp */
    }
    pthread_mutex_lock(&g_tsv_mu); if (g_tsv && fflush(g_tsv)) tsv_fail_locked(); pthread_mutex_unlock(&g_tsv_mu);   /* r154 (03-6) */
    if (gf <= (uint64_t)nframes) LOG("[nvn] %s %llu: %u functions %llu calls |%s", gf ? "frame" : "init", (unsigned long long)gf, nfn, (unsigned long long)total, line);
    else if (gf % 300 == 0) LOG("[nvn] frame %llu: %u functions %llu calls", (unsigned long long)gf, nfn, (unsigned long long)total);
    atomic_fetch_add_explicit(&g_frame, 1, memory_order_relaxed); cs_dump();
counts_done:
    // Every 300 frames read resident memory and hand it to the graphics layer to print the memory readout line (low frequency, capped). Memory watchdog: when resident memory exceeds the cap, log a failure and exit on its own. On by default only on the Mac host (24 GB: runaway host memory
    // drags the whole machine into a kernel panic, which happened twice with other programs on the same machine), or set for tests with DM_MEM_CAP_GB=<integer>; the player's iOS app has no cap (exiting before the system kills it is pointless and only adds another kind of crash)
    { uint64_t gf2 = atomic_load_explicit(&g_frame, memory_order_relaxed); if (gf2 % 300 == 0) { int64_t foot = plat_footprint_bytes();
        if (foot >= 0) { unsigned long long mb = (unsigned long long)((uint64_t)foot >> 20);
            static long cap = -1; if (cap < 0) cap = present_env_long("DM_MEM_CAP_GB", DM_MEM_CAP_DEFAULT_GB, 1048576);   /* r120 (03-4) */
            if (cap > 0 && mb > (unsigned long long)cap * 1024) { LOG("[RED] memory watchdog: resident %llu MB over the limit of %ld GB (frame %llu), exiting", mb, cap, (unsigned long long)gf2); _exit(86); } } } }
    dm_guest_frame_tick();   // Deterministic guest clock (DM_DETCLOCK, host hle_os.c): each present advances a fixed step; a no-op when not enabled
    dm_cheats_present();   // Atmosphère cheat files (hle_cheats.c): enabled cheats apply once per presented frame; the ~60 Hz idle thread only covers gaps
}
// ---------- Timing instrumentation (per-frame rows written to DM_NVN_TSV: frame / @metric / value; every 300 frames a summary of p50 / p95 / max) ----------
#define TWIN 300
static double g_tw[6][TWIN]; static unsigned g_tn[6];
static double g_pres_iv[TWIN]; static unsigned g_presn;   // Present interval (ms; -1 = dropped by the system, 0 = no reading)
static double g_pres_exp[TWIN], g_pres_exp_last;   // how long that frame should have stayed on screen (ms, pres_expect_ms); the last one for slow_emit
// The hold (60 Hz vsyncs) each present was given, by present number. On-screen intervals are read 8 presents late, so each is judged against the holds of its own presents:
// with the frame step at 2 vsyncs every frame stays 33.3 ms, which is not a dropped frame
static uint8_t g_hold_ring[16];
static uint64_t g_pres_tk[16];   // the ticket (gpb_present) of each of the last 16 presents, by the window's count of presents; 0 = that present showed nothing
static double pres_expect_ms(uint64_t n) {   // the interval between presents n - 1 and n shows frame n - 1: the display link holds it for its own present's hold, the Mac pacer spaces present n by n's, so the larger of the two
    int k = g_hold_ring[n % 16] > g_hold_ring[(n - 1) % 16] ? g_hold_ring[n % 16] : g_hold_ring[(n - 1) % 16];
    double held = (k ? k : 1) * 1000.0 / 60, tgt = 1000.0 / gpb_fps_target();   // at least one frame period of the target (33.3 ms when the game itself asks for 30)
    return held > tgt ? held : tgt;
}
__attribute__((weak)) double dm_brightness_now(void) { return -1; }
uint64_t dm_nvn_sub_cpu_ns(void) { return atomic_load(&g_cum_sub_cpu_ns); }   // Cumulative CPU nanoseconds of submit (excluding present)
int dm_thermal_now(void);   // vka_perf.c
// Per-frame ring for the long-frame log (GPU time only arrives 8 frames late, so store first and judge later)
#define LFN 16
typedef struct { uint64_t f; double fr, nv, t_s, make_ms, up_mb, up_ms; unsigned pso, lib, up, rup, hy; char ex[1160]; } lf_rec;   // ex 900 -> 1100 (the pipelines fields of gpb_frame_extra) -> 1160 (its waits for give-backs); hy: draws with a hybrid (pulling) pipeline; ex: where the frame's time went (lf_attr)
// The [longframe] line's attribution (2026-11-03): what the frame's thread waited for and what else ran, so a long frame with no new pipeline, no upload and no GPU time
// names its cause. Generic part (lf_attr): the game's SyncWait on GPU fences, the acquire's waits (pacing, the present queue), this thread's CPU time and the process's, page
// faults (major: read from storage or swap), the host's file reads, the dirty tracker's write faults. The backend adds its own (vka_perf.c, below), and
// the GPU's at print time
void gpb_frame_extra(uint64_t f, char *out, size_t n);
void gpb_gpu_extra(uint64_t f, char *out, size_t n);
__attribute__((weak)) int dm_guest_wait_take(uint64_t *total_ns, uint64_t *max_ns, uint64_t *sleep_ns, uint64_t *native_ns, char *what, size_t n) { (void)total_ns; (void)max_ns; (void)sleep_ns; (void)native_ns; if (what && n) what[0] = 0; return 0; }   /* r261 (02-3): idem what NULL con n>0 */   // (the host's hle_thread.c: this thread's guest waits)
__attribute__((weak)) void dm_fs_time(uint64_t *open_ns, uint64_t *read_ns, uint64_t *read_bytes) { if (open_ns) *open_ns = 0; if (read_ns) *read_ns = 0; if (read_bytes) *read_bytes = 0; }   // (the host's hle_fs.c; graphics unit tests link without it)
static lf_rec g_lf[LFN];
__attribute__((weak)) void dm_longframe_note(const char *what) { LOG("[longframe] %s", what ? what : "?"); }   /* r261 (02-3): %s con NULL es UB en Darwin */   // Default (graphics unit tests); the strong definition in the host's diag.c adds scene context and writes perf.txt
extern void gpb_create_ns(uint64_t *lib_ns, uint64_t *pso_ns); extern void gpb_hybrid_stats(uint64_t *draws, uint64_t *made, uint64_t *none); extern uint64_t gpb_upload_bytes(void); extern void gpb_pkg_stats(uint64_t *uploads, uint64_t *reuploads);
static const char *const g_tname[6] = {"frame time", "frame work", "NVN submit+present", "GPU", "translation layer recording", "translation layer submit"};
static void tpush(int k, double v) { g_tw[k][g_tn[k]++ % TWIN] = v; }
static int dcmp(const void *a, const void *b) { uint64_t x, y; memcpy(&x, a, 8); memcpy(&y, b, 8); x ^= x >> 63 ? ~0ULL : 1ULL << 63; y ^= y >> 63 ? ~0ULL : 1ULL << 63; return (x > y) - (x < y); }   /* r83: orden total por bits (NaN); ver flt_cmp */
PN_DEBIL_DECL int nxhost_fps_limit_get(void);   /* r247 (02-2) */   // the host's frame limit (hle_fpslock.c), 0 without one
// the Android layer's panel-locked pacing (vka_present.c, vka_panel.h): a pacing period in whole refreshes of the panel as
// measured, and its line after the on-screen line. g_pace_nominal / g_pace_tick: the acquire pacer's period on the host's clock and the one it used at the last present
uint64_t vka_panel_tick(uint64_t period_ns);
void vka_panel_line(unsigned long long frame, const double *iv_ms, unsigned n, uint64_t nominal_ns, uint64_t tick_ns);
static uint64_t g_pace_nominal, g_pace_tick;
static void tsummary(uint64_t frame) {
    char line[1024] = ""; size_t o = 0;   /* r165 (03-5): sin muestras, line sin inicializar iba al %s */
    for (int k = 0; k < 6; k++) {
        unsigned n = g_tn[k] < TWIN ? g_tn[k] : TWIN; if (!n) continue;
        double v[TWIN]; memcpy(v, g_tw[k], n * sizeof *v); qsort(v, n, sizeof *v, dcmp);
        { int w = snprintf(line + o, sizeof line - o, " %s p50 %.2f / p95 %.2f / max %.2f ms (%u frames);", g_tname[k], v[n / 2], v[(n * 95) / 100 < n ? (n * 95) / 100 : n - 1], v[n - 1], n); if (w > 0) o += (size_t)w < sizeof line - o ? (size_t)w : sizeof line - o - 1; }   /* r165 (03-5): un %.2f enorme saltaba o fuera de line y el siguiente snprintf restaba en size_t */
    }
    LOG("[nvn] timing up to frame %llu:%s", frame, line);
    { void gpb_pso_line(char *, size_t); char pl[1024] = ""; gpb_pso_line(pl, sizeof pl);   /* r165 (03-5): si el relleno no escribe, %s leia basura */ LOG("[nvn] pipelines up to frame %llu: %s", frame, pl); }
    double tgt = 1000.0 / gpb_fps_target();   // milliseconds one frame should take: 16.7 at 60 fps, 33.3 when the game itself asks for 30 (the over-time / dropped-frame counts below use it)
    { unsigned n = g_tn[0] < TWIN ? g_tn[0] : TWIN, over = 0; double v[TWIN];   // frame interval gets its own line (M1 baseline): number of frames longer than one frame period in this window and p99
      if (n) { memcpy(v, g_tw[0], n * sizeof *v); qsort(v, n, sizeof *v, dcmp); for (unsigned i = 0; i < n; i++) over += v[i] > tgt;
        LOG("[nvn] frame interval up to frame %llu: >%.1fms %u / %u frames, p99 %.2f ms", frame, tgt, over, n, v[(n * 99) / 100 < n ? (n * 99) / 100 : n - 1]); } }
    { unsigned n = g_presn < TWIN ? g_presn : TWIN, k = 0, drop = 0, discard = 0; double v[TWIN];   // on-screen present: dropped frame = on screen longer than its hold × 1.5 (pres_expect_ms) or discarded
      for (unsigned i = 0; i < n; i++) { double x = g_pres_iv[i]; if (x < 0) { drop++; discard++; } else if (x > 0) { v[k++] = x; drop += x > g_pres_exp[i] * 1.5; } }
      // Paced by the host's frame limiter (hle_fpslock.c; presents on the display's own tick): a frame is held as long as the game takes, so the hold of one present
      // interval (pres_expect_ms) would call every frame under 60 fps dropped. There a frame counts as dropped when it took 1.5 times the limiter's period or this
      // window's median, whichever is longer: the hitches, not a steady 36 fps (pres_expect_ms itself stays: the frame step reads it)
      { int lim = &nxhost_fps_limit_get ? nxhost_fps_limit_get() : 0;
        if (lim > 0 && k) { double m[TWIN]; memcpy(m, v, k * sizeof *m); qsort(m, k, sizeof *m, dcmp); double e = m[k / 2] > 1000.0 / lim ? m[k / 2] : 1000.0 / lim;
          drop = discard; for (unsigned i = 0; i < k; i++) drop += v[i] > e * 1.5; } }
      int64_t foot = plat_footprint_bytes(); double fp = foot >= 0 ? foot / 1048576.0 : -1;
      double br = dm_brightness_now();   // footprint / brightness are carried on the on-screen present row: does not depend on the tick-entry observation gate (camp runs have it too)
      if (k) { qsort(v, k, sizeof *v, dcmp); LOG("[nvn] on-screen up to frame %llu: %u frames, dropped %u (discarded %u), p99 %.2f ms; footprint %.0f MiB; brightness %.2f; thermal %d", frame, k + discard, drop, discard, v[(k * 99) / 100 < k ? (k * 99) / 100 : k - 1], fp, br, dm_thermal_now()); }
      vka_panel_line(frame, g_pres_iv, n, g_pace_nominal, g_pace_tick);   // the panel's period, the pacer's source, on-screen intervals in refreshes
      g_presn = 0; }
    { static uint64_t pc, pd, pf; uint64_t cc = atomic_load(&g_cum_sub_cpu_ns), ps_, dr_; gpb_stats(&ps_, &dr_);   // translation layer
      if (pf && frame > pf && dr_ > pd) LOG("[nvn] translation up to frame %llu: submit per frame CPU %.3f ms, %.0f draws per frame", frame,
          (cc - pc) / 1e6 / (double)(frame - pf), (double)(dr_ - pd) / (double)(frame - pf));
      pc = cc; pd = dr_; pf = frame; }
    // the edge-skip and miss counters: the Vulkan replay keeps none, read as 0
    uint64_t up, re, es = 0, fa, pr, miss = 0; gpb_pkg_stats(&up, &re); nvn_dirty_stats(&fa, &pr);
    unsigned cpu_tex = gpb_cpu_tex_count();   // (read before LOG: its arguments are read with stderr's lock held, and this takes the replay's texture lock)
    uint64_t mpf; int mpe; nvn_dirty_mp_fail(&mpf, &mpe);
    LOG("[nvn] packaged textures: first uploads %llu, re-uploads on pool content change %llu, writes beside a texture only (not re-uploaded) %llu; write-protection faults %llu, pages unprotected before host writes %llu; missed %llu (cumulative); CPU-written textures alive %u; mprotect failures %llu (last errno %d)", up, re, es, fa, pr, miss, cpu_tex, (unsigned long long)mpf, mpe);
    vka_tex_follow_line(frame);   // (texture follow, while on or a profile key is)
    memset(g_tn, 0, sizeof g_tn);
}
// DM_SLOWFRAME=1 (test switch, read over the log port on a real device): per-frame timings are first stored in a ring of the last 16 frames; dropped frames are judged 8 frames late (GPU / on-screen present times are back by then),
// and only for dropped frames is one line "[slowframe]\t<frame number>\t@<name>=<value>..." written to the log, plus one denominator line every 300 frames. No per-frame file is written: the log tee fsyncs every line, and writing line by line would disturb the readings
#define SRN 16
static struct { uint64_t f; int n; const char *k[64]; double v[64]; } g_sr[SRN];
static _Atomic int g_slow = -1;   /* r122 (03-4): plano entre hilos de present */
static int slow_on(void) {
    int v = atomic_load_explicit(&g_slow, memory_order_acquire);
    if (v >= 0) return v;
    int on = present_env_bool("DM_SLOWFRAME", 0), exp = -1;
    if (atomic_compare_exchange_strong_explicit(&g_slow, &exp, on, memory_order_acq_rel, memory_order_acquire)) return on;
    return exp > 0;
}
static int frame_rec(void) { return atomic_load_explicit(&g_tsv_on, memory_order_acquire) || slow_on(); }   /* r154 (03-6); r256 (02-2): sin cerrojo por fotograma */
/* r253 (02-2): trow llega del acquire (@late_ms) y del
 * present (el resto) a la vez y el anillo slow iba sin
 * cerrojo: dos escritores sobre el mismo hueco se pisaban
 * f/n y el indice re-leido tras la guarda podia pasar de
 * 63 y escribir fuera de k/v; slow_emit leia el hueco
 * mientras el acquire lo reescribia. Un mutex hoja para
 * el anillo y sus contadores; el TSV ya tenia el suyo. */
static pthread_mutex_t g_sr_mu = PTHREAD_MUTEX_INITIALIZER;
static void trow(uint64_t f, const char *name, double v) {
    /* r256 (02-2): unas 20 filas por present tomaban
     * g_tsv_mu aunque no hubiera TSV ni slowframe (el caso
     * normal): cerrojo y rebote de cache en el hilo de
     * present por fotograma, para no escribir nada. */
    if (!atomic_load_explicit(&g_tsv_on, memory_order_acquire) && !slow_on()) return;
    pthread_mutex_lock(&g_tsv_mu); if (g_tsv && fprintf(g_tsv, "%llu\t%s\t%.3f\n", (unsigned long long)f, name, v) < 0) tsv_fail_locked(); pthread_mutex_unlock(&g_tsv_mu);   /* r154 (03-6) */
    if (slow_on()) { pthread_mutex_lock(&g_sr_mu); __typeof__(g_sr[0]) *r = &g_sr[f % SRN]; if (r->f != f) { r->f = f; r->n = 0; } if (r->n < 64) { r->k[r->n] = name; r->v[r->n++] = v; } pthread_mutex_unlock(&g_sr_mu); }
}
static double srow_locked(uint64_t f, const char *name, double dflt) {   /* r253 (02-2): g_sr_mu tomado */
    __typeof__(g_sr[0]) *r = &g_sr[f % SRN];
    if (r->f == f) for (int i = 0; i < r->n; i++) if (!strcmp(r->k[i], name)) return r->v[i];
    return dflt;
}
// Dropped-frame definition: on-screen present interval > the frame's hold (pres_expect_ms: 16.7 ms at 60 fps, 33.3 ms at 30 or with the frame step at 2 vsyncs) ×1.5 or −1; without a window (no on-screen present time) fall back to the present call interval
static void slow_emit(uint64_t f) {
    static uint64_t judged, slow;
    pthread_mutex_lock(&g_sr_mu);   /* r253 (02-2): foto y contadores contra el trow del acquire */
    double pm = srow_locked(f, "@presented_ms", 0), fr = srow_locked(f, "@frame_ms", 0), lim = (g_pres_exp_last > 0 ? g_pres_exp_last : 1000.0 / gpb_fps_target()) * 1.5;   // called right after that frame's interval was recorded
    int has = gpb_has_window(), bad = has ? (pm > lim || pm < 0) : fr > lim;
    if (has ? pm != 0 : fr != 0) judged++;
    if (bad) {
        slow++;
        char b[4096]; size_t o = snprintf(b, sizeof b, "[slowframe]\t%llu", f);
        __typeof__(g_sr[0]) *r = &g_sr[f % SRN];
        for (int i = 0; i < r->n && o < sizeof b - 64; i++) { int w = snprintf(b + o, sizeof b - o, "\t%s=%.3f", r->k[i], r->v[i]); if (w > 0) o += (size_t)w < sizeof b - o ? (size_t)w : sizeof b - o - 1; }   /* r165 (03-6): %.3f enorme saltaba o fuera de b y el snprintf final restaba en size_t */
        double m = 0; for (uint64_t p = f >= 3 ? f - 3 : 0; p < f; p++) { double x = srow_locked(p, "@frame_ms", 0); if (x > m) m = x; }
        snprintf(b + o, sizeof b - o, "\t@prev3_max_frame_ms=%.3f", m);
        fprintf(stderr, "%s\n", b);
    }
    if (f % 300 == 0) fprintf(stderr, "[slowframe]\t#\tup to frame %llu\tjudged=%llu\tslow=%llu\tcriterion=%s\n", f, judged, slow, has ? "on-screen interval" : "present call interval (no window)");
    pthread_mutex_unlock(&g_sr_mu);   /* r253 (02-2) */
}
// Declaration for the time-constraint (real-time) thread: period = present period (Android: the period of the ADPF session the thread joins).
// DM_RT=0 leaves the acquire thread on the standard policy (its QoS only), for power A/B: the real-time declaration is how the performance controller learns the frame deadline, and it may hold the clock up for it
static int rt_on(void) {   /* r122 (03-4): bool exacto y cache atomica */
    static _Atomic int v = -1;
    int cur = atomic_load_explicit(&v, memory_order_acquire);
    if (cur >= 0) return cur;
    int on = present_env_bool("DM_RT", 1), exp = -1;
    if (!on) LOG("[nvn] DM_RT=0: the present thread gets no time-constraint policy (QoS only)");
    if (atomic_compare_exchange_strong_explicit(&v, &exp, on, memory_order_acq_rel, memory_order_acquire)) return on;
    return exp > 0;
}
static void set_time_constraint(uint64_t period_ns) {
    if (!rt_on()) return;
    // Android: the thread joins the replay's ADPF performance hint session at display priority (engine/gfx/vk_android/vka_perf.c)
    void dm_perf_time_constraint(uint64_t period_ns);
    /* r245 (02-1): g_rt_period_ms se escribia aqui (desde
     * r241 en cada acquire, tambien con dos hilos acquire a
     * la vez: carrera sobre un double plano) y no lo leia
     * nadie en el arbol. Fuera; el periodo vive en el slot
     * RT (nvn_rt_apple.c period_ns). */
    dm_perf_time_constraint(period_ns);
    static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[nvn] present thread: ADPF performance hint session and display priority in place of the time-constraint policy (period %.3f ms)", period_ns / 1e6);
}
static void sleep_until_ns(uint64_t dl) {   // absolute time on the monotonic clock
    plat_timebase_t tb; plat_timebase(&tb);   /* r174 (03-9): tb estatico plano, dos acquires concurrentes lo inicializaban/leian a la vez; en local por llamada (solo ruta de espera) */
    uint64_t now = now_ns(); if (dl <= now) return;
    // a pacing sleep is a native wait of the game's thread (hle_thread.c dm_thread_native_wait), as an HLE's condition wait is: the thread cannot come back to
    // game code from it while a stop of all threads holds (dm_guest_stop_all), so the stop need not wait the sleep out. Unbracketed, a 30 fps game's 33 ms pacing sleep
    // outlasted the stop's 25 ms bound every time the companion wrote with the game stopped
    if (dm_thread_native_wait) dm_thread_native_wait(1);
    /* r169 (03-4): (dl - now) * denom envolvia uint64 con un dl
     * enorme (avail forjado en el objeto guest, intervalo
     * cercano a INT_MAX): la espera salia corta o arbitraria en
     * vez de larga. Dormir en trozos de 1 s recalculando now:
     * misma semantica, sin envolver ni inventar una cota. */
    while (dl > now) {
        uint64_t chunk = dl - now > 1000000000ull ? 1000000000ull : dl - now;
        /* r257 (02-5): truncar dejaba el destino antes del
         * plazo y el ultimo trozo (< numer/denom ns) convertia
         * a 0: vuelta de re-espera/spin hasta dl. Techo: el
         * destino nunca queda antes del plazo pedido. */
        plat_wait_until(plat_abs_time() + (chunk * tb.denom + tb.numer - 1) / tb.numer);
        now = now_ns();
    }
    if (dm_thread_native_wait) dm_thread_native_wait(0);
}
// Present is fixed at 60 Hz: the adaptive mechanism stepped down at frame 60 in 24/24 real-device logs and never came back up, so for this phase 60 fps is the hard floor.
// DM_PRESENT_HZ=0 (uncapped frame rate) serves only as an explicit performance profiling switch: some of the game's UI logic counts frames (with the same save, uncapped gives
// 4181 SaveIndicatorPanel entries and capped at 60 fps gives 0, which matches the ground truth), so uncapped is a semantically wrong way to run and must not be used as a criterion / cross-check / default. Unit tests set it directly with nvn_present_config
/* r115 (03-9): g_hz/g_display_mode eran int planos escritos la
 * primera vez sin lock mientras otros hilos los leian (present/
 * acquire/nvn_game_fps): se podia leer un hz ya puesto con el modo
 * aun sin decidir. Atomicos con publicacion al final (modo primero,
 * hz con release) y la inicializacion perezosa bajo mutex, una vez. */
static _Atomic int g_hz = -1, g_display_mode;
static pthread_mutex_t g_cfg_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_game_itv = 1;   // when pacing by the game's interval, the interval the game currently sets (in game mode 2 = 30 fps; nvn_game_fps reports it to the graphics layer, which sets the display link from it)
void nvn_present_config(int hz, int display_mode) {
    pthread_mutex_lock(&g_cfg_mu);
    atomic_store_explicit(&g_display_mode, display_mode, memory_order_relaxed);
    atomic_store_explicit(&g_hz, hz, memory_order_release);
    pthread_mutex_unlock(&g_cfg_mu);
}
static _Atomic uint64_t g_itv2_since;   // start of the game's current run of intervals >= 2 (now_ns; 0 = it is 1 now)
static pthread_mutex_t g_itv_mu = PTHREAD_MUTEX_INITIALIZER;   /* r257 (02-3): pareja itv/since, ver present_period */
// The frame rate the game itself asks for: 30 in game mode when the present interval has been >= 2 for a full second (the display link follows at 30 Hz, gpb_fps_target), otherwise 60; back to 60 at once when the interval returns to 1. Intervals of 3 or more (20 fps or less) have no matching display-link mode and run at 30.
// The one-second hold: Mario 1.2.1 picks the interval from the previous frame's time (main+0xcfd24), setting 2 for the frame after a slow one and then 1 again (123 times in two minutes on an iPhone). Following that frame by frame would flap the display-link mode;
//   a single interval-2 frame is instead kept on screen for its own period by the display-link callback, and the next acquire waited as many ticks (the Mac host's gpb_link_wait_tick, gone with it), without changing the mode
// Frame step (patch_nso.py FRAME_STEP: Tears of the Kingdom 1.4.3, Breath of the Wild 1.9.0): the game no longer picks an interval. The host hands it each frame's step in whole vsyncs
// (fstep_tick, nvn_fstep.h) and presents follow the hold k it decides with it
__attribute__((weak)) uint8_t *dm_fps_state;   // loader.c; graphics unit tests have no loader
__attribute__((weak)) void dm_fps_lock_tick(void) {}   // hle_fpslock.c: engine frame limits in game memory (Monster Hunter Rise); graphics unit tests have no host
static int g_engine_stub = 1;   // the weak dm_fps_lock_engine's answer, for graphics unit tests (t_nvn sets it)
__attribute__((weak)) int dm_fps_lock_engine(void) { return g_engine_stub; }   // hle_fpslock.c: the host writes fps_target into an engine limiter of this main
__attribute__((weak)) void dm_ue_cvar_tick(void) {}   // hle_uecvar.c: Unreal's texture streaming pool (profile ue_texture_pool)
__attribute__((weak)) int dm_movie_playing(void) { return 0; }   // hle_movie.c: a movie's pictures are being handed out; graphics unit tests have no movie decoder
// Thermal cap (iOS): while the device is thermally serious or worse (NSProcessInfo thermalState >= 2) the frame step holds 30 fps, and it goes back to the cap after the device
// has been fair or better for THERMAL_CALM_NS, so it does not flap. At "serious" iOS caps the GPU clock to about a third: Breath of the Wild's vistas (about 3,000 G-buffer draws)
// then took 17-26 ms a frame and dropped a frame in most windows; a steady 30 instead also lets the device cool
// on Android it is opt-in (DM_THERMAL_CAP=1, which the launcher sets for a profile with thermal_cap 1) and holds a frame limit above 30 as well (hle_fpslock.c limit_raw)
#define THERMAL_CALM_NS 30000000000ull
__attribute__((weak)) uint64_t dm_thermal_since_ns(void) { return 0; }   /* r256 (02-3): front_ios.m; sin el, la calma cuenta desde la primera muestra */
static int thermal_capped(void) {
    // Acquire, present and the display-link configuration can ask on different
    // threads. Serialize the sample and its recovery timer as one transition;
    // take the clock inside the lock so samples cannot arrive out of order.
    /* r256 (02-1): la pregunta llega unas 6 veces por acquire
     * y 9 por present (present_itv/fstep_on/rt_period se
     * llaman entre si) y cada una tomaba el mutex y el reloj,
     * con acquire/present/link rebotando la misma linea de
     * cache por fotograma. Con la muestra de hace menos de
     * 1 s vigente, la respuesta es la cacheada sin cerrojo;
     * el muestreo y la transicion siguen serializados. */
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static _Atomic int on = -1, capped; static _Atomic uint64_t last; static uint64_t calm_since;
    { int o = atomic_load_explicit(&on, memory_order_acquire);
      if (o == 0) return 0;
      if (o == 1) { uint64_t l = atomic_load_explicit(&last, memory_order_relaxed);
          if (l && plat_clock_ns(CLOCK_MONOTONIC) - l < 1000000000ull) return atomic_load_explicit(&capped, memory_order_relaxed); } }   /* r267 (02-1): continuo como el since del front; al volver de suspension se remuestrea y la calma ya corrio */
    pthread_mutex_lock(&mu);
    /* r243 (02-1): el defecto era 0 en todas partes y nadie en
     * iOS fija DM_THERMAL_CAP (Swift no fusiona ningun thermal
     * cap de perfil, contra lo que decia ArranqueHost): el cap
     * termico de iOS de arriba nunca actuaba y el log de abajo
     * («DM_THERMAL_CAP=0 turns this off») era falso. En Apple
     * encendido por defecto, como dice la cabecera; en Android
     * sigue opt-in del perfil. DM_THERMAL_CAP=0 lo apaga. */
#if defined(__APPLE__)
    if (atomic_load_explicit(&on, memory_order_relaxed) < 0) atomic_store_explicit(&on, present_env_bool("DM_THERMAL_CAP", 1), memory_order_release);   /* r256 (02-1) */
#else
    if (atomic_load_explicit(&on, memory_order_relaxed) < 0) atomic_store_explicit(&on, present_env_bool("DM_THERMAL_CAP", 0), memory_order_release);   /* r256 (02-1) */   /* r122 (03-4): bool exacto */   // opt-in on Android (a profile's thermal_cap 1 sets DM_THERMAL_CAP=1; vka_perf.c dm_thermal_now)
#endif
    if (atomic_load_explicit(&on, memory_order_relaxed)) {
        uint64_t now = plat_clock_ns(CLOCK_MONOTONIC);   /* r267 (02-1) */
        if (now - atomic_load_explicit(&last, memory_order_relaxed) >= 1000000000ull) {   // the thermal state is read once a second
            atomic_store_explicit(&last, now, memory_order_relaxed);   /* r256 (02-1) */
            int th = dm_thermal_now();
            if (th >= 2) { calm_since = 0; if (!atomic_load_explicit(&capped, memory_order_relaxed)) { atomic_store_explicit(&capped, 1, memory_order_relaxed); LOG("[nvn] thermal state %d: frame rates above 30 (the frame step, a frame limit) hold 30 fps until the device is fair again for %llu s (DM_THERMAL_CAP=0 turns this off)", th, THERMAL_CALM_NS / 1000000000ull); } }   // not only the frame step (hle_fpslock.c limit_raw)
            else if (atomic_load_explicit(&capped, memory_order_relaxed)) {
                /* r256 (02-3): la calma contaba desde la
                 * primera muestra tras volver a presentar:
                 * enfriado durante una pausa sin presents,
                 * el cap aguantaba otros 30 s a 30 fps ya
                 * frio. El front anota desde cuando vale el
                 * estado; la calma es ese tiempo (fair ->
                 * nominal no la reinicia: se queda el inicio
                 * mas viejo). Sin anotacion, como antes. */
                uint64_t since = dm_thermal_since_ns();
                /* r260 (01-4): th y since son dos lecturas con
                 * cerrojo propio (r259 (01-1) cerro la pareja
                 * dentro del front, no entre llamadas): un
                 * calentamiento entre ambas dejaba th=fair con
                 * el since del estado serious, y con el hilo
                 * parado ahi la calma podia levantar el cap ya
                 * caliente. Releer th tras since: si ya no es
                 * fair, no hay calma que contar. */
                if (dm_thermal_now() >= 2) { calm_since = 0; }
                else {
                since = dm_thermal_since_ns();   /* r260 (01-4): since ya con th fair confirmado tras el; un enfriamiento entre medias trae su since nuevo, no el del serious */
                uint64_t calm_start = since && since < now ? since : now;
                if (!calm_since || calm_start < calm_since) calm_since = calm_start;
                if (now - calm_since >= THERMAL_CALM_NS) { atomic_store_explicit(&capped, 0, memory_order_relaxed); calm_since = 0; LOG("[nvn] thermal state %d for %llu s: back to the frame rate cap", th, THERMAL_CALM_NS / 1000000000ull); } } }
        }
    }
    int result = atomic_load_explicit(&capped, memory_order_relaxed);   /* r256 (02-1) */
    pthread_mutex_unlock(&mu);
    return result;
}
int dm_thermal_capped(void) { return thermal_capped(); }   // hle_fpslock.c limit_raw (a frame limit above 30 holds 30 while capped), the cap status (input_android.c nxhost_fps_cap_status: held for heat)
__attribute__((weak)) int dm_fps_limit_step(void) { return 0; }   // hle_fpslock.c; graphics unit tests have no host
static int fps_step_cap(void) {
    // Elapsed-time hooks pace independently of whole steps.
    if (!dm_fps_state || dm_fps_elapsed_step()) return 0;
    uint32_t b = __atomic_load_n((uint32_t *)dm_fps_state, __ATOMIC_RELAXED); float t; memcpy(&t, &b, sizeof t);
    if (t <= 0) return 0;
    // Movies and a 30 fps target still need thermal samples: heat must reset the
    // calm interval, and cooling during those caps counts towards recovery.
    int thermal = thermal_capped();
    if (dm_movie_playing()) return 30;   // a movie: its player takes a picture per game frame, paced for the Switch's 30 (hle_movie.c)
    // The frame limit held by the frame step (hle_fpslock.c dm_fps_limit_step: 60, 30 or 20; the state page says 30 for 20, the rate the stubs know)
    int c = t <= 30 || thermal ? 30 : 60, l = dm_fps_limit_step();
    return l && l < c ? l : c;
}
static int fstep_on(void) { return fps_step_cap() != 0; }   // the host decides the steps in whole vsyncs
// Engine-native frame limiters have no frame-step state page. Their requested
// cap still governs presentation, even when the profile uses display pacing.
// Without a limiter the host writes (dm_fps_lock_engine) nothing makes the game
// follow the cap, so the game's own present interval stays: a fixed-step game
// presented at a cap it does not step by runs fast or slow.
// The cap can change while the game runs (hle_fpslock.c dm_fps_target_set: the Android launcher's in-game panel, DM_CTL "fps <n>"): it is read again when its generation moves.
// Presentation holds whole vsyncs only (60, 30, 20, 15); 40 and 45 are left to an engine limiter that paces itself, and the game's interval stays.
// An engine floor (sead's dynamic interval controller, hle_fpslock.c MIN_VSYNCS_I32) is not a fixed rate: dm_fps_lock_engine leaves it out and the game's own interval, at or above the floor, stays; so does a framework step count (STEPS_I32, a profile's fps_steps), whose interval the game sets to its steps a frame
__attribute__((weak)) int dm_fps_target(void) { return (int)present_env_long("DM_FPS_TARGET", DM_GAME_FPS_TARGET, 1000); }   /* r120 (03-5): atoi enorme era UB; hle_fpslock.c, graphics unit tests have no host */
__attribute__((weak)) int dm_fps_target_gen(void) { return 0; }
__attribute__((weak)) int dm_fps_lock_floor(void) { return 0; }
/* r122 (03-5): cap+gen planos: present/acquire y nvn_game_fps (la
 * capa grafica, otro hilo) podian recalcular a la vez y publicar una
 * pareja cap/gen incoherente o loguear dos veces. r115 hizo atomicos
 * hz/modo por esto mismo; el cap quedo fuera. Bajo mutex propio. */
static int g_present_cap = -1, g_present_gen;
/* r262 (02-1): sin frame step, cada present_itv/nvn_game_fps
 * (varias veces por acquire y present) tomaba este mutex
 * para comprobar que la generacion no habia cambiado,
 * rebotando la linea entre hilos por fotograma, como
 * thermal_capped antes de r256 (02-1). Pareja cap/gen
 * empaquetada atomica: si la generacion vigente casa, el
 * cap cacheado vale sin cerrojo; el recalculo y su log
 * siguen serializados bajo el mutex y publican la pareja
 * de una vez. */
static _Atomic uint64_t g_present_cap_gen;   // (gen << 8) | (cap + 1); 0 = sin publicar
static pthread_mutex_t g_present_cap_mu = PTHREAD_MUTEX_INITIALIZER;
static int fps_present_cap(void) {
    if (dm_fps_state) return fps_step_cap();
    { uint64_t pg = atomic_load_explicit(&g_present_cap_gen, memory_order_acquire);
      if (pg && (int)(pg >> 8) == dm_fps_target_gen()) return (int)(pg & 0xff) - 1; }
    pthread_mutex_lock(&g_present_cap_mu);
    int gen = dm_fps_target_gen();
    if (g_present_cap < 0 || gen != g_present_gen) {
        int t = dm_fps_target(), first = g_present_cap < 0; g_present_gen = gen;
        g_present_cap = t > 0 && t <= 60 && 60 % t == 0 ? t : 0;
        if (g_present_cap && !dm_fps_lock_engine()) {
            if (dm_fps_lock_floor()) LOG("[nvn] present cap %d fps: the game's frame-rate controller holds it (a floor or a step count the host writes, hle_fpslock.c), so presentation follows the interval the game sets", g_present_cap);
            else LOG("[nvn] present cap %d fps not applied: this main has neither a frame step nor an engine frame limit the host writes that fixes the rate, so the game's own present interval stays", g_present_cap);
            g_present_cap = 0;
        } else if (!first) LOG("[nvn] present cap now %d%s", g_present_cap, g_present_cap ? " fps" : " (the game's own interval)");
    }
    int cap = g_present_cap;
    atomic_store_explicit(&g_present_cap_gen, ((uint64_t)(uint32_t)g_present_gen << 8) | (uint64_t)(cap + 1), memory_order_release);   /* r262 (02-1) */
    pthread_mutex_unlock(&g_present_cap_mu);
    return cap;
}
static nvn_fstep g_fs;   // present thread only
/* r246 (02-3): dm_fstep_settle era el debil no-op de
 * front_adaptador.m y g_fs.settle no lo ponia nadie: el front
 * lo llamaba al cambiar el drawable y la cabecera de
 * nvn_fstep.h pide nombrar la interrupcion (foco recuperado,
 * graficos reanudados, ventana movida), pero una pausa corta
 * (< FSTEP_STALL, p. ej. Control Center) contaba como frame
 * tarde y deuda de la escena. Aviso atomico de cualquier hilo
 * (main al volver/mover la ventana, la reanudacion grafica),
 * consumido por fstep_tick en el hilo de present; la fuerte
 * gana al debil, que queda para enlaces sin esta unidad. */
static _Atomic int g_fs_settle;
void dm_fstep_settle(void) { atomic_store_explicit(&g_fs_settle, 1, memory_order_relaxed); }
static nvn_fgpu g_fg;   // the GPU time at kmin and at the current hold (nvn_fstep_gpu_slowed)
static _Atomic int g_fs_k;   // the hold presentation follows (0 = not decided yet)
// The display link runs at 30 Hz at a 30 cap, except while the game fixes its own step at 1 (BotW's VFR override)
int nvn_game_fps(void) {
    // A high present tick (DM_PRESENT_HZ=90/120, the launcher's 90/120 fps caps) is the rate the display link must follow: reporting 60 here kept the link at 60 Hz (nvn_mtl.m mtl_fps_target/link_sync) while presents paced at 90 and the vi vsync event fired at 90, so the screen showed 60 of the 90 frames (r22). The link runs at 120 and takes the newest frame each tick; 90 on a 120 Hz panel is inherently 1/2-tick holds
    int hz = atomic_load_explicit(&g_hz, memory_order_acquire);   /* r115 (03-9) */
    if (hz > 60) return hz > 120 ? 120 : hz;
    int c = fps_present_cap(); if (c) return c == 30 && atomic_load(&g_fs_k) == 1 && fstep_on() ? 60 : c; uint64_t s = atomic_load(&g_itv2_since); return hz > 0 && !atomic_load_explicit(&g_display_mode, memory_order_relaxed) && atomic_load(&g_game_itv) >= 2 && s && now_ns() - s >= 1000000000ull ? 30 : 60;   /* r257 (02-3): since sin itv>=2 no es una racha */
}
static void present_cfg(const win_t *o) {
    if (atomic_load_explicit(&g_hz, memory_order_acquire) >= 0) return;   /* r115 (03-9) */
    pthread_mutex_lock(&g_cfg_mu);
    if (atomic_load_explicit(&g_hz, memory_order_relaxed) >= 0) { pthread_mutex_unlock(&g_cfg_mu); return; }
    int hz, display_mode;
    // The interval mode comes from the game profile (present_interval, default game): whether frames follow the present interval the game sets depends on whether the game's logic counts frames, which differs per game. Environment variables override it, and can override the fixed 60 Hz.
    int scr = gpb_display_hz();
    const char *e = getenv("DM_PRESENT_HZ");
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (03-9): recorte de cabeza, strtol de digitos enormes y recorte de cola escaneaban un env enorme por un Hz corto; cae al [RED] de 60 como la basura */
    hz = 60;
    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++; }   /* r146 (03-8): recorte env.txt; solo-espacios = no puesto */
    if (e && *e) {   /* r21: vacío no es 0 Hz sin tope, es el defecto; r22: basura/negativo/enorme tampoco es sin tope en silencio */
        char *fin = NULL; long v = strtol(e, &fin, 10);
        while (fin && (*fin == ' ' || *fin == '\t' || *fin == '\r' || *fin == '\n')) fin++;
        if (fin && *fin == '\0' && v >= 0 && v <= 240) hz = (int)v;
        else LOG("[nvn] [RED] DM_PRESENT_HZ: want 0 (uncapped, profiling) or 15..240; pacing at 60 Hz");   /* r137 (03-6): sin ecoar el valor, como r127 */
        if (hz > 0 && hz < 15) { LOG("[nvn] [RED] DM_PRESENT_HZ=%d: below 15 Hz is not a present tick; pacing at 60 Hz", hz); hz = 60; }
    }
    if (scr > 0 && hz > scr) LOG("[nvn] [RED] DM_PRESENT_HZ=%d is above the screen's %d Hz: presents pace at %d and the screen shows the newest frame each refresh", hz, scr, hz);
    if (!hz) LOG("[nvn] [WARNING] DM_PRESENT_HZ=0: frame rate uncapped, frame pacing unlike the device, UI logic may drift (for profiling only, not for verdicts / cross-checks)");
    // Cut (intentional deviation from the original game's behavior): with DM_PRESENT_INTERVAL=display the present interval set by the game is not followed and one frame is presented per display-link tick,
    // with a fixed hard floor of 60 fps; the logic stays at 25 ticks, and the client's frame-counted UI logic is unaffected -
    // with the same save and the same input, the UI message streams of the two modes match message by message. Proof (before character select): r9 game / display 60 ×3 / display 120 ×2, 6 groups in total, uicmp consistent
    // (the save indicator is exempted as a timing race), and the timing differences of key messages are within game mode's own noise band; proof after entering a run is still missing, pending action script coverage
    const char *m = getenv("DM_PRESENT_INTERVAL");
    /* r122 (03-4): cualquier valor distinto de "display" caia en modo
     * game en silencio, incluida basura. Solo display/game valen. */
    if (!nvn_env_vacio(m) && !nvn_env_es(m, "display") && !nvn_env_es(m, "game")) LOG("[RED] DM_PRESENT_INTERVAL: want display or game; using the game profile mode");   /* r137 (03-6); r142 (03-10) recorte */
    display_mode = nvn_env_es(m, "display") ? 1 : nvn_env_es(m, "game") ? 0 : DM_GAME_PRESENT_DISPLAY;
    LOG("[nvn] present tick %d Hz, interval mode %s (%s; present interval set by the game %d; %s)", hz, display_mode ? "display (one frame per tick, a cut)" : "game (original semantics)",
        m ? "DM_PRESENT_INTERVAL" : "game profile present_interval", o->interval, scr > 0 ? "window, fixed 60 Hz" : "no window, fixed 60 Hz");
    atomic_store_explicit(&g_display_mode, display_mode, memory_order_relaxed);   /* r115 (03-9): publicar al final */
    atomic_store_explicit(&g_hz, hz, memory_order_release);
    pthread_mutex_unlock(&g_cfg_mu);
}
static int present_itv(const win_t *o) { int c = fps_present_cap(), k = atomic_load(&g_fs_k); return c ? (k && fstep_on() ? k : 60 / c) : atomic_load_explicit(&g_display_mode, memory_order_relaxed) ? 1 : o->interval > 0 ? o->interval : 1; }   // vsyncs per frame that presentation follows (r115 03-9: modo atomico)
static uint64_t present_period(const win_t *o) {
    present_cfg(o);
    /* r257 (02-3): acquire y present llaman aqui a la vez;
     * sin serializar, un want>=2 y un want<2 concurrentes
     * podian dejar since puesto con itv=1 (link a 30 para
     * siempre) o reiniciar la racha de 1 s en cada cruce.
     * La pareja cambia bajo cerrojo, como start/wait. */
    pthread_mutex_lock(&g_itv_mu);
    int was = atomic_load(&g_game_itv), want = o->interval > 0 ? o->interval : 1;
    if (want != was) {
        atomic_store(&g_game_itv, want);
        if (want < 2) atomic_store(&g_itv2_since, 0);
        else if (was < 2) atomic_store(&g_itv2_since, now_ns() | 1);   // | 1: the start is never 0
    }
    pthread_mutex_unlock(&g_itv_mu);
    int itv = present_itv(o), hz = atomic_load_explicit(&g_hz, memory_order_acquire);   /* r115 (03-9) */
    /* r257 (02-4): truncar acortaba cada periodo (60 Hz:
     * 16.666.666 ns, -0,67 ns/fotograma) y la fase del
     * pacer adelantaba al vsync sin cota; al mas cercano
     * el error por fotograma queda en medio ns. */
    return hz > 0 ? ((uint64_t)itv * 1000000000ull + (uint64_t)hz / 2) / (uint64_t)hz : 0;
}
// The period the acquire thread declares to the scheduler (set_time_constraint): the present period, except that a hold the frame step raised for late frames keeps the cap's deadline.
// Declaring the longer hold let the performance controller move the game to the efficiency cores at half the clock (TOTK on an iPhone: 3.4 → 1.5 GHz and 65% → 5% on performance
// cores within 10 frames of a step to 30), where 60 fps no longer fits and every trial back to it fails. A step the game fixes itself (BotW's VFR override) is declared as it is
static uint64_t rt_period_ns(const win_t *o, uint64_t period) {
    int c = fps_step_cap();
    if (!period || !c || !fstep_on() || __atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED)) return period;
    int kmin = 60 / c;
    int hz = atomic_load_explicit(&g_hz, memory_order_acquire);   /* r115 (03-9) */
    return hz > 0 && present_itv(o) > kmin ? ((uint64_t)kmin * 1000000000ull + (uint64_t)hz / 2) / (uint64_t)hz : period;   /* r257 (02-4): mismo redondeo que present_period */
}
// Whether late frames may raise the hold above the cap's vsyncs (profile fps_hold, DM_FPS_HOLD=on / off). Off for a game whose updates do not wait for the presents and step
// by the cap whatever the hold (Age of Calamity): holding frames there only paces the screen, and an iPhone lowers the GPU clock to the longer hold, so frames got slower and
// the hold never came back (battle GPU 10 → 41 ms at the same draws, 20 fps at thermal state 0); off, each frame is shown as soon as it is ready
PN_DEBIL_DECL int dm_fps_hold60(void);   /* r247 (02-2) */   // hle_fpslock.c (weak: the gfx tests link no host): the Android launcher's Hold 60 fps (DM_FPS_HOLD60, live from the in-game panel)
static int fstep_hold(void) {
    /* r122 (03-4): DM_FPS_HOLD documentado on/off pero cualquier valor
     * distinto de "off" encendia ("0", "false", basura); caches planas. */
    static _Atomic int h = -1, h60 = -1;
    int o = dm_fps_hold60 ? dm_fps_hold60() : 0;
    int was60 = atomic_load_explicit(&h60, memory_order_relaxed);
    if (o != was60 && atomic_compare_exchange_strong_explicit(&h60, &was60, o, memory_order_acq_rel, memory_order_relaxed)) {
        if (was60 >= 0 || o) LOG("[nvn] frame step: hold 60 fps %s: frames %s", o ? "on" : "off", o ? "are shown as soon as they are ready, late time paid back one extra step a frame" : "may be held longer than the cap's vsyncs again");
    }
    if (o) return 0;
    int cur = atomic_load_explicit(&h, memory_order_acquire);
    if (cur >= 0) return cur;
    const char *e = getenv("DM_FPS_HOLD");
    int on = present_env_bool("DM_FPS_HOLD", DM_GAME_FPS_HOLD), exp = -1;
    if (!on) LOG("[nvn] frame step: frames are not held longer than the cap's vsyncs (%s)", e ? "DM_FPS_HOLD" : "game profile fps_hold");
    if (atomic_compare_exchange_strong_explicit(&h, &exp, on, memory_order_acq_rel, memory_order_acquire)) return on;
    return exp > 0;
}
// Once per present, before this frame's period is taken: the time since the previous frame's start (shown) and the frame's cost decide this frame's hold and the next frame's step.
// Cost = max(CPU: the time between the frames' starts without the pacing wait, GPU: the latest finished frame's GPU time), in vsyncs
static void fstep_tick(const win_t *o, int c) {
    static uint64_t prev, t0, v0, fixed_sum, held[FSTEP_MAX + 1]; static int nlog;
    const double v = 1e9 / 60;
    pthread_mutex_lock(&g_fs_mu);   /* r252 (02-4) */
    uint64_t fs0 = atomic_exchange_explicit(&g_fs_start, 0, memory_order_relaxed), pw = atomic_exchange_explicit(&g_fs_wait, 0, memory_order_relaxed);
    pthread_mutex_unlock(&g_fs_mu);
    uint64_t st = fs0 ? fs0 : now_ns();   /* r154 (03-5) */
    double shown = prev ? (st - prev) / v : 0, gpu = 0; prev = st;
    { uint64_t gf = atomic_load_explicit(&g_frame, memory_order_relaxed); for (uint64_t f = gf; f-- > 0 && gf - f <= 8;) { double g = gpb_gpu_ms(f); if (g >= 0) { gpu = g * 1e6 / v; break; } } }
    double cpu = shown - pw / v, cost = cpu > gpu ? cpu : gpu;
    int kmin = 60 / c, kmax = !fstep_hold() ? kmin : kmin >= 2 ? 2 : FSTEP_MAX, k0 = g_fs.k, kmin0 = g_fs.kmin, probe0 = g_fs.probe;
    int fixed = (int)__atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED);
    uint64_t probes0 = g_fs.probes, failed0 = g_fs.failed;
    int gslow = nvn_fstep_gpu_slowed(&g_fg, gpu, k0 ? k0 : kmin, kmin, probe0) && dm_thermal_now() <= 1;   // not when hot
    if (atomic_exchange_explicit(&g_fs_settle, 0, memory_order_relaxed)) g_fs.settle = 1;   /* r246 (02-3) */
    int n = nvn_fstep_next(&g_fs, shown, cost, kmin, kmax, fixed, gslow);
    __atomic_store_n((uint32_t *)(dm_fps_state + 0x20), (uint32_t)n, __ATOMIC_RELAXED); atomic_store(&g_fs_k, g_fs.k);
    held[g_fs.k]++; if (fixed) fixed_sum += (uint64_t)n;   // the stubs count only the host's steps
    static int fixed_was, nfix;
    if (fixed != fixed_was && nfix < 40) { nfix++; if (fixed) LOG("[nvn] frame step: the game fixes its own step at %d vsyncs at present %llu", fixed, (unsigned long long)o->presents); else LOG("[nvn] frame step: the game hands the step back to the host at present %llu", (unsigned long long)o->presents); }
    fixed_was = fixed;
    if (k0 && g_fs.k != k0 && nlog < 40) {
        char why[160], held[48] = ""; int w = snprintf(why, sizeof why, "probe");
        if (gslow) { int x = snprintf(why + w, sizeof why - w, ", GPU %.2f× its time at hold %d", g_fg.cur / g_fg.ref, kmin); if (x > 0) w += x < (int)sizeof why - w ? x : (int)sizeof why - w - 1; }   /* r165 (03-7): ratio enorme saltaba w fuera de why y el siguiente snprintf restaba en size_t */
        if (nvn_fstep_same(&g_fs)) snprintf(why + w, sizeof why - w, ", cost %.2f× the cost that held hold %d", g_fs.ccur / g_fs.cref, kmin);
        if (g_fs.k > k0 && g_fs.cref > 0) snprintf(held, sizeof held, "; hold %d held at %.2f", kmin, g_fs.cref);   // what a probe compares the longer hold's cost with
        LOG("[nvn] frame step: hold %d → %d vsyncs at present %llu (%s; cost %.2f vsyncs, GPU %.2f%s)%s", k0, g_fs.k, (unsigned long long)o->presents,
            fixed ? "the game's own step" : kmin0 > FSTEP_MAX ? "the game's own step ended" : kmin != kmin0 ? "the cap changed" : g_fs.k > k0 ? "3 late frames" : g_fs.probes != probes0 ? why : "trial", cost, gpu, held, ++nlog == 40 ? "; further changes only counted below" : "");
    }
    if (probe0 == 1 && g_fs.probe != 1 && !fixed && nlog < 40)   // whether the controller raised the clock for the shorter deadline
        LOG("[nvn] frame step: the probe %s at present %llu%s", g_fs.probe == 2 ? "held" : "failed", (unsigned long long)o->presents, ++nlog == 40 ? "; further changes only counted below" : "");
    else if (probe0 == 2 && !g_fs.probe && g_fs.failed != failed0 && nlog < 40)
        LOG("[nvn] frame step: the run at hold %d after the probe lasted under %.0f s, counted as a failed probe%s", kmin, FSTEP_HOLD_MAX / 60, ++nlog == 40 ? "; further changes only counted below" : "");
    if (o->presents % 1800 == 0) {   // game time against real time (1.000 = normal speed; lower when a device cannot hold 20 fps or after long stalls)
        uint64_t vs = __atomic_load_n((uint64_t *)(dm_fps_state + 0x30), __ATOMIC_RELAXED) + fixed_sum, t = now_ns();
        if (t0) LOG("[nvn] frame step: game time %.2f s in %.2f s (%.3f of real time); held 1 / 2 / 3 vsyncs %llu / %llu / %llu frames, %llu late, %llu vsyncs paid back, %.0f dropped, %llu up / %llu down (%llu probes, %llu failed trials)",
                    (vs - v0) / 60.0, (t - t0) / 1e9, (vs - v0) / 60.0 / ((t - t0) / 1e9), (unsigned long long)held[1], (unsigned long long)held[2], (unsigned long long)held[3],
                    (unsigned long long)g_fs.late, (unsigned long long)g_fs.paid, g_fs.dropped, (unsigned long long)g_fs.ups, (unsigned long long)g_fs.downs, (unsigned long long)g_fs.probes, (unsigned long long)g_fs.failed);
        t0 = t; v0 = vs; memset(held, 0, sizeof held);
    }
}
// The crop a present shows: the window's own (nvnWindowSetCrop), else the vi layer's (vi::SetLayerCrop, hle_vi.c); on the Switch both become the crop of the buffer queued to the layer.
// Link's Awakening crops only its layer: in handheld mode it draws 1280x720 into its 1920x1080 window textures and crops the layer to that. A layer crop that does not fit the
// texture is reported once and the whole texture shown, as before the layer crop was read here. lc receives the layer crop
void dm_vi_layer_crop(int c[4]);   // hle_vi.c: x, y, w, h the game last cropped its layer to (all 0 = none)
static const int *present_crop(const int win[4], int tw, int th, int lc[4]) {
    if (win[2] || win[3]) return win;   // the window's own crop (present_crop_rect checks it)
    dm_vi_layer_crop(lc);
    if (!lc[2] && !lc[3]) return win;   // no layer crop either: the whole texture
    /* r115 (03-7): un x/y negativo, un ancho negativo o una suma que
     * envuelve en int pasaba como crop valido; exigir origen >= 0,
     * tamano > 0 y sumas en 64 bits dentro de la textura. */
    if (lc[0] < 0 || lc[1] < 0 || lc[2] <= 0 || lc[3] <= 0 ||
        (int64_t)lc[0] + lc[2] > tw || (int64_t)lc[1] + lc[3] > th) {
        static int once; if (!once++) LOG("[RED] vi layer crop %d,%d %dx%d does not fit the window texture %dx%d: the present shows the whole texture", lc[0], lc[1], lc[2], lc[3], tw, th);
        return win;
    }
    return lc;
}
/* r150 (03-7): submit se serializa con g_sub_mu desde que dos
 * colas/hilos lo reentraron, pero present no: dos presents
 * concurrentes corrian sobre los estaticos planos de pacing,
 * estadisticas y dump (prev_*, g_pres_*, tpush/tsummary,
 * dump_frame, fstep) con carreras y conteos mezclados. Un present
 * cada vez, con el mutex consciente del scheduler como submit. */
static void present_locked(NVNqueue *q, NVNwindow *w, int idx) {
    /* r122 (03-2): la queue se ignoraba; una finalizada/ajena presentaba igual.
     * r224 (03-1): registro de queue de r221 tambien al presentar. */
    queue_t qh; if (!q || plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) || qh.magic != MAGIC('Q', 'U', 'E', 'U') || !nvn_queue_serial_ok(q, qh.serial)) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] [nvn] QueuePresentTexture   /* r131 (03-2) */ on a queue that is not live: no present"); return; }
    win_t hs;
    if (!win_snap(w, &hs)) return;   /* r98; r118 (03-5): ventana finalizada no presenta; r132 (03-4): foto entera, writeback por campos */
    /* r258 (02-3): el preludio (presents++, ticks, fstep,
     * config, lag) corria antes de la puerta grafica: un
     * present ya suspendido contaba y consumia el frame step
     * antes de bloquearse, y la queue podia finalizarse
     * esperando la puerta (present no toma g_sub_mu) para
     * presentar al reanudar sobre una queue olvidada, con la
     * foto de ventana de antes de la pausa. Puerta primero y
     * revalidar queue y ventana tras ella; la ventana no
     * puede finalizar mientras tanto (g_pres_mu), la queue si.
     * La reanudacion no necesita g_pres_mu: no hay ciclo. */
    gfx_enter();
    if (plat_mem_read((uint64_t)(uintptr_t)q, &qh, sizeof qh) || qh.magic != MAGIC('Q', 'U', 'E', 'U') || !nvn_queue_serial_ok(q, qh.serial) || !win_snap(w, &hs)) { gfx_leave(); LOG8("[RED] QueuePresentTexture: the queue or window was finalized while waiting for the graphics gate: no present"); return; }
    win_t *o = &hs; o->presents++;
    if (plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, presents), &o->presents, sizeof o->presents)) LOG8("[RED] QueuePresentTexture: the presents writeback is not writable");   /* r161 (03-1) */
    if (o->presents == 1 || o->presents == 60 || o->presents == 300) pc_log(o->presents);
    shp_report(o->presents);   // (DM_MEM_FILEBACK; the per-pool lines stop at 8, then every 64th)
    dm_fps_lock_tick(); dm_ue_cvar_tick();
    if (dm_fps_state) __atomic_store_n((uint32_t *)(dm_fps_state + 4), (uint32_t)dm_movie_playing(), __ATOMIC_RELAXED);   // the stubs' copy of the movie state (hle.h)
    int c = fps_step_cap();
    if (dm_fps_state) { static int was; static unsigned cap_said; if (c != was) { if (cap_said < 8) { cap_said++; LOG("[nvn] frame step cap %d → %d fps at present %llu%s", was, c, (unsigned long long)o->presents, c == 30 && was == 60 ? (dm_movie_playing() ? " (movie playing)" : thermal_capped() ? " (thermal state serious)" : "") : ""); } was = c; } }   /* r163 (03-6): solo-al-cambiar inundable alternando el cap */
    if (c) fstep_tick(o, c);
    else atomic_store_explicit(&g_fs_settle, 0, memory_order_relaxed);   /* r246 (02-3): sin cap no hay tick que lo consuma y quedaria rancio para un cap posterior */
    static uint64_t prev_in, prev_out, prev_pass, prev_draw;
    present_cfg(o);
    {
        // Test switch DM_TEST_PRESENT_LAG=every N presents,milliseconds[,presents in a row][;…]: sleep that long before the Nth, 2Nth… present (and the ones after it in the run), imitating an occasional slow frame on a phone (Mario 1.2.1 then sets present interval 2; checks that the display link holds frames by interval),
        // or with a run of 3 a hitch that steps the frame step up ("1,10;1200,30,3": 10 ms more on every frame, and 30 more on three in a row every 1,200). Not set in the product
        static int lag_k = -1, lag_n[4], lag_ms[4], lag_run[4];
        if (lag_k < 0) {
            const char *e = getenv("DM_TEST_PRESENT_LAG"); lag_k = 0;
            /* r122 (03-4): sscanf %ld de un valor mayor que LONG_MAX es
             * UB y aceptaba basura tras los numeros ("10,5junk"), signos
             * y espacios; mas de 4 segmentos se ignoraban en silencio.
             * Digitos exactos por segmento; un segmento invalido o de
             * mas invalida el resto, dicho. */
            while (e && *e) {
                if (lag_k >= 4) { LOG("[RED] DM_TEST_PRESENT_LAG: more than 4 segments; ignoring the rest"); break; }   /* r137 (03-6) */
                long vals[3] = {0, 0, 1}; int c = 0, ok = 1;
                const char *p = e;
                for (;;) {
                    if (*p < '0' || *p > '9') { ok = 0; break; }
                    long v = 0;
                    while (*p >= '0' && *p <= '9') { v = v * 10 + (*p++ - '0'); if (v > 1000000) { ok = 0; break; } }
                    if (!ok || c >= 3) { ok = 0; break; }
                    vals[c++] = v;
                    if (*p == ',') { p++; continue; }
                    break;
                }
                if (!ok || c < 2 || vals[0] < 1 || vals[1] > 60000 || (c == 3 && vals[2] < 1) || (*p && *p != ';')) {
                    LOG("[RED] DM_TEST_PRESENT_LAG: want every,ms[,run] in range; ignoring the rest"); break;   /* r137 (03-6) */
                }
                int n = (int)vals[0], ms = (int)vals[1], r = (int)vals[2];
                lag_n[lag_k] = n; lag_ms[lag_k] = ms; lag_run[lag_k] = c == 3 && r > 1 ? r : 1;
                LOG("DM_TEST_PRESENT_LAG: every %d presents, sleep an extra %d ms (%d presents in a row)", n, ms, lag_run[lag_k]); lag_k++;
                e = *p == ';' ? p + 1 : NULL;
                if (e && !*e) { LOG("[RED] DM_TEST_PRESENT_LAG: empty segment at the end; ignoring it"); break; }
            }
        }
        int lag = 0; for (int i = 0; i < lag_k; i++) if (o->presents % (uint64_t)lag_n[i] < (uint64_t)lag_run[i]) lag += lag_ms[i];
        if (lag) usleep((useconds_t)lag * 1000);
    }
    uint64_t t0 = now_ns();
    nvn_pool_use(1);   /* r153 (03-3): validacion y present bajo el read lock; parcial: el backend corre bajo el */
    int encolado = 0;
    if (idx >= 0 && idx < o->ntex && idx < 4 && win_tex_ok(o->tex[idx])) {   // enqueue only, return immediately; r115 (03-8): hueco nulo/sin magic = saltar ese present
        /* r131 (03-6): la textura de la ventana se leia en sitio
         * (d.width/height) y se pasaba guest a capture/backend, que
         * la desreferencian: foto host entera (win_tex_snap) y el
         * backend trabaja sobre la foto, mismos campos. */
        tex_t th;
        if (win_tex_snap(o->tex[idx], &th) && nvn_tex_storage_ok(&th)) {   /* r153 (03-3) */
            const tex_t *t = &th; int lc[4]; const int *crop = present_crop(o->crop, (int)t->d.width, (int)t->d.height, lc);
            nvn_cap_present(t, crop);   // DM_NVN_CAPTURE (nvn_capture.inc)
            gpb_set_present_origin_lower_left(o->origin_ll);   // the window's own origin (nvnWindowInitialize)
            o->ticket[idx] = gpb_present(t, present_period(o) / 1e9, crop);
            o->pfence[idx] = gpb_last_fence();
            g_pres_tk[o->presents % 16] = o->ticket[idx];   // this present's ticket, for the on-screen statistics (below)
            encolado = 1;
        } else g_pres_tk[o->presents % 16] = 0;
    } else g_pres_tk[o->presents % 16] = 0;
    /* r257 (02-1): el slot/avail se calculaba y publicaba
     * tras las estadisticas, dump_frame (fflush TSV) y
     * tsummary: la fase salia del reloj de despues de la
     * cola y un acquire concurrente leia el avail viejo
     * de la ronda anterior. Publicar el plazo al encolar,
     * antes de la contabilidad; esta no cambia.
     * r258 (02-4): ticket/pfence se publicaban al encolar y
     * avail despues de las estadisticas, sin cerrojo comun:
     * un acquire entre ambas veia el ticket nuevo con el
     * avail viejo y entregaba la textura antes de su plazo
     * (la triple de r258 (02-1) nunca se veia entera).
     * Calcular el plazo aqui y publicar ticket/pfence/pace/
     * avail juntos bajo g_acq_mu, el cerrojo con el que
     * acquire comprueba la triple y WindowFinalize ordena
     * pres->acq: sin inversion nueva. */
    // Real-device semantics: present only enqueues and returns immediately; this frame's display time is scheduled by the pacer, and the texture can be acquired again only at "display time + one period" (blocking in AcquireTexture)
    uint64_t period = present_period(o), now = dm_detclock_enabled() ? guest_ns() : now_ns();
    int itv_fotograma = present_itv(o);   /* r262 (02-2): la fila @itv de abajo volvia a pedirlo */
    g_hold_ring[o->presents % 16] = (uint8_t)itv_fotograma;
    // DM_VK_PACE_PANEL: the slots are whole refreshes of the panel as measured, not sixtieths of a second on the host's clock (an AYN Thor's panel runs at
    // 59.83 Hz: the game outran it and waited about 24 ms in an acquire every few seconds). Only when the game may go on changes: the period it is told stays
    g_pace_nominal = period; if (!dm_detclock_enabled()) period = vka_panel_tick(period); g_pace_tick = period;
    nvn_pacer pc = {o->pace};
    uint64_t wait = nvn_pace(&pc, now, period);
    uint64_t slot = wait > UINT64_MAX - now ? UINT64_MAX : now + wait;   /* r116 (03-8): saturar, no envolver a un slot en el pasado */
    o->pace = pc.target;
    if (idx >= 0 && idx < 4) o->avail[idx] = period ? (period > UINT64_MAX - slot ? UINT64_MAX : slot + period) : 0;   /* r116 (03-8) */
    pthread_mutex_lock(&g_acq_mu);   /* r258 (02-4) */
    if (encolado && (plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, ticket) + idx * sizeof o->ticket[0], &o->ticket[idx], sizeof o->ticket[idx]) | plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, pfence) + idx * sizeof o->pfence[0], &o->pfence[idx], sizeof o->pfence[idx]))) LOG8("[RED] QueuePresentTexture: the ticket/pfence writeback is not writable");   /* r132 (03-4); r161 (03-4) */
    if (plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, pace), &o->pace, sizeof o->pace)) LOG8("[RED] QueuePresentTexture: the pace writeback is not writable");   /* r132 (03-4); r161 (03-5) */
    if (idx >= 0 && idx < 4 && plat_mem_write((uint64_t)(uintptr_t)w + offsetof(win_t, avail) + idx * sizeof o->avail[0], &o->avail[idx], sizeof o->avail[idx])) LOG8("[RED] QueuePresentTexture: the avail writeback is not writable");   /* r161 (03-5) */
    pthread_mutex_unlock(&g_acq_mu);
    nvn_pool_use(0);   /* r153 (03-3) */
    gfx_leave();
    atomic_fetch_add(&g_nvn_ns, now_ns() - t0);
    uint64_t f = atomic_load_explicit(&g_frame, memory_order_relaxed), ps, dr; gpb_stats(&ps, &dr);   /* r154 (03-5) */
    static uint64_t prev_slot; if (prev_slot && period) trow(f, "@display_ms", (slot - prev_slot) / 1e6); prev_slot = slot;   // display interval between two adjacent frames on screen (this is the one to look at for dropped frames)
    uint64_t acq_ns = atomic_exchange_explicit(&g_acq_wait_ns, 0, memory_order_relaxed), pq_ns = atomic_exchange_explicit(&g_pq_wait_ns, 0, memory_order_relaxed);
    {   // DM_MARK_DRAWS=<n> (test timing): logs once the first frame with n draws or more, in seconds from process start and on the wall clock, so the time from launch to a scene
        // (a level's first 3D frame: Donkey Kong Bananza's title has 63 draws, its loading screen 6-9, the first level 5,500 and more) reads off the log. The count is the replay's,
        // which on Vulkan can lag the presents and then count several frames' draws at one present (a title frame showed 1,417): the mark wants 5 frames in a row at n or more and
        // stamps the first of them
        static long mark = -1; static int run; static uint64_t run_f; static double run_s; static struct timespec run_w;
        if (mark < 0) mark = present_env_long("DM_MARK_DRAWS", 0, 100000000);   /* r120 (03-5) */
        if (mark > 0 && prev_draw) {
            if (dr - prev_draw < (uint64_t)mark) run = 0;
            else if (!run++) { run_f = f; run_s = (now_ns() - g_t0_ns) / 1e9; clock_gettime(CLOCK_REALTIME, &run_w); }
            if (run == 5) {
                LOG("[mark] frame %llu: %llu draws (DM_MARK_DRAWS %ld, 5 frames in a row), %.2f s from process start, wall clock %lld.%03ld", (unsigned long long)run_f,
                    (unsigned long long)(dr - prev_draw), mark, run_s, (long long)run_w.tv_sec, run_w.tv_nsec / 1000000);
                mark = 0;
                if (present_env_bool("DM_MARK_KEYS_STOP", 0)) dm_keys_stop();   /* r122 (03-4): "false"/"00" tambien paraban las teclas */
            }
        }
    }
    if (nvn_real[0] || nvn_real[1]) {   // DM_NVN_PROF: record phase = time of all implemented functions except submit; submit phase = QueueSubmitCommands
        static unsigned isub = ~0u; static plat_timebase_t tb; if (!tb.denom) plat_timebase(&tb);
        if (isub == ~0u) for (isub = 0; isub < NVN_NFUNC && strcmp(nvn_names[isub], "nvnQueueSubmitCommands"); isub++) {}
        uint64_t rec = 0, sub = 0;
        static uint64_t acc[NVN_NFUNC];
        for (unsigned i = 0; i < NVN_NFUNC; i++) { uint64_t t = atomic_exchange(&nvn_prof_ticks[i], 0); acc[i] += t; if (i == isub) sub = t; else rec += t; }
        if ((f + 1) % TWIN == 0) {   // every 300 frames list the 5 most time-consuming functions
            char line[1024] = ""; size_t o = 0;   /* r165 (03-8): sin acc, line sin inicializar iba al %s */
            for (int k = 0; k < 5; k++) { unsigned best = 0; for (unsigned i = 1; i < NVN_NFUNC; i++) if (acc[i] > acc[best]) best = i;
                if (!acc[best]) break; { int w = snprintf(line + o, sizeof line - o, " %s %.2f ms;", nvn_names[best] + 3, acc[best] * tb.numer / tb.denom / 1e6); if (w > 0) o += (size_t)w < sizeof line - o ? (size_t)w : sizeof line - o - 1; } acc[best] = 0; }   /* r165 (03-8): offset snprintf sin clamp */
            LOG("[nvn] translation layer top 5 by time (sum over the last 300 frames):%s", line); memset(acc, 0, sizeof acc);
        }
        trow(f, "@rec_ms", rec * tb.numer / tb.denom / 1e6); trow(f, "@submit_ms", sub * tb.numer / tb.denom / 1e6);
        tpush(4, rec * tb.numer / tb.denom / 1e6); tpush(5, sub * tb.numer / tb.denom / 1e6);
    }
    if (prev_in) {
        double fr = (t0 - prev_in) / 1e6, wk = (t0 - prev_out) / 1e6, nv = atomic_exchange(&g_nvn_ns, 0) / 1e6;
        tpush(0, fr); tpush(1, wk); tpush(2, nv);
        double sync_ms = atomic_exchange(&g_sync_ns, 0) / 1e6;
        trow(f, "@frame_ms", fr); trow(f, "@work_ms", wk); trow(f, "@nvn_ms", nv); trow(f, "@sync_ms", sync_ms); trow(f, "@itv", (double)itv_fotograma);   /* r262 (02-2): el argumento se evaluaba aunque trow saliera sin grabar (sin TSV ni slow, el caso normal): otra cadena fps_present_cap/fstep/thermal por present para tirar el valor; el del hold es el mismo fotograma */
        // Slow-frame attribution (taken only when DM_NVN_TSV is on): this frame's present-thread CPU time (−1 if the thread changed), CPU of all threads in the process, acquire wait accumulated per frame, present call time (same base as the GPU / on-screen present times: ms since process start)
        trow(f, "@wait_ms", acq_ns / 1e6); trow(f, "@pq_wait_ms", pq_ns / 1e6);
        if (frame_rec()) {
            static pthread_t pth; static uint64_t pcpu, pproc;
            uint64_t c = plat_clock_ns(CLOCK_THREAD_CPUTIME_ID); pthread_t th = pthread_self();
            trow(f, "@cpu_ms", pcpu && pthread_equal(th, pth) ? (c - pcpu) / 1e6 : -1); pth = th; pcpu = c;
            struct rusage ru; getrusage(RUSAGE_SELF, &ru);
            uint64_t pc = (uint64_t)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000000000ull + (uint64_t)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) * 1000ull;
            if (pproc) trow(f, "@proc_cpu_ms", (pc - pproc) / 1e6); pproc = pc;
            trow(f, "@call_ms", (t0 - g_t0_ns) / 1e6);
        }
        trow(f, "@passes", (double)(ps - prev_pass)); trow(f, "@draws", (double)(dr - prev_draw));
        static uint64_t pfa, pre_; uint64_t fa_, pr_, up_, re_; nvn_dirty_stats(&fa_, &pr_); gpb_pkg_stats(&up_, &re_);
        trow(f, "@faults", (double)(fa_ - pfa)); trow(f, "@reuploads", (double)(re_ - pre_)); pfa = fa_; pre_ = re_;
        static uint64_t pmc, pmp, pmn; uint64_t mc_, mpg_, mn_; nvn_dirty_mp_stats(&mc_, &mpg_, &mn_);
        { static uint64_t ptf[NVN_TF_N]; uint64_t tf[NVN_TF_N]; nvn_tex_follow_counts(tf);   // texture follow: first uses tracked by the rule, flush marks, re-uploads, re-uploads declined after a GPU write
          trow(f, "@tf_first", (double)(tf[1] - ptf[1])); trow(f, "@tf_flush", (double)(tf[4] + tf[5] - ptf[4] - ptf[5])); trow(f, "@tf_reup", (double)(tf[7] - ptf[7])); trow(f, "@tf_skip", (double)(tf[8] - ptf[8]));
          memcpy(ptf, tf, sizeof ptf); }
        trow(f, "@mprotect_calls", (double)(mc_ - pmc)); trow(f, "@mprotect_pages", (double)(mpg_ - pmp)); trow(f, "@mprotect_ms", (mn_ - pmn) / 1e6); pmc = mc_; pmp = mpg_; pmn = mn_;
        double up_ms = gpb_upload_ns_take() / 1e6; trow(f, "@upload_ms", up_ms);
        // Accounting: number of synchronous creations on the submit thread this frame + a timestamp on the same clock as UIMSG (offline, frames are split into front end / loading / in-run by the loading screen intervals)
        static uint64_t plib, ppso; uint64_t lib_, pso_; gpb_create_stats(&lib_, &pso_);
        trow(f, "@lib_new", (double)(lib_ - plib)); trow(f, "@pso_new", (double)(pso_ - ppso));
        {   // long-frame log: this frame's items are first recorded into the ring; whether to print is decided 8 frames later, once the GPU time has arrived (see below)
            static uint64_t plns, ppns, pup, prup, pub, phy; uint64_t lns, pns, up, rup, ub, hy, hm_, hn_; gpb_create_ns(&lns, &pns); gpb_pkg_stats(&up, &rup); ub = gpb_upload_bytes(); gpb_hybrid_stats(&hy, &hm_, &hn_);
            lf_rec *r = &g_lf[f % LFN]; r->f = f; r->fr = fr; r->nv = nv; r->t_s = (now_ns() - g_t0_ns) / 1e9; r->pso = (unsigned)(pso_ - ppso); r->lib = (unsigned)(lib_ - plib);
            r->make_ms = ((lns - plns) + (pns - ppns)) / 1e6; r->up = (unsigned)(up - pup); r->rup = (unsigned)(rup - prup); r->up_mb = (ub - pub) / 1048576.0; r->up_ms = up_ms;
            r->hy = (unsigned)(hy - phy); plns = lns; ppns = pns; pup = up; prup = rup; pub = ub; phy = hy;
            {   // lf_attr: deltas since the last frame (this thread presents every frame; its CPU clock is per thread, so a change of thread reads -1)
                static pthread_t ath; static uint64_t acpu, aproc, amaj, amin, afo, afr, afb, afa; static int ainit;
                uint64_t c = plat_clock_ns(CLOCK_THREAD_CPUTIME_ID); pthread_t th = pthread_self();
                struct rusage ru; getrusage(RUSAGE_SELF, &ru);
                uint64_t pc = (uint64_t)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000000000ull + (uint64_t)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) * 1000ull;
                uint64_t fo = 0, frd = 0, fb = 0; dm_fs_time(&fo, &frd, &fb);
                uint64_t fa = 0, fp = 0; nvn_dirty_stats(&fa, &fp);
                char be[700] = ""; gpb_frame_extra(f, be, sizeof be);   /* r165 (03-9): be[0] se leia aunque el relleno no escribiera */   // 520 -> 640 (vka_perf.c adds the pipelines fields) -> 700 (and the waits for give-backs)
                // This thread's guest waits (hle_thread.c): a long frame whose thread neither ran nor waited on the GPU or the acquire stood here, waiting for another game thread
                uint64_t gw = 0, gmax = 0, gsl = 0, gnat = 0; char gwhat[96] = "", gx[200] = "";
                if (dm_guest_wait_take(&gw, &gmax, &gsl, &gnat, gwhat, sizeof gwhat))
                    snprintf(gx, sizeof gx, "; guest waits %.1f (longest %.1f%s%s), sleeps %.1f, service waits %.1f", gw / 1e6, gmax / 1e6, gwhat[0] ? ": " : "", gwhat, gsl / 1e6, gnat / 1e6);
                if (ainit) snprintf(r->ex, sizeof r->ex, "; waits: GPU fences %.1f, acquire %.1f; this thread's CPU %.1f, process CPU %.1f; page faults %llu major / %llu minor; files: read %.1f MB %.1f ms, opens %.1f ms; write faults %llu%s%s%s",
                                    sync_ms, (acq_ns + pq_ns) / 1e6, pthread_equal(th, ath) ? (c - acpu) / 1e6 : -1.0, (pc - aproc) / 1e6,
                                    (unsigned long long)((uint64_t)ru.ru_majflt - amaj), (unsigned long long)((uint64_t)ru.ru_minflt - amin), (fb - afb) / 1048576.0, (frd - afr) / 1e6, (fo - afo) / 1e6,
                                    (unsigned long long)(fa - afa), gx, be[0] ? "; " : "", be);
                else r->ex[0] = 0;
                ath = th; acpu = c; aproc = pc; amaj = (uint64_t)ru.ru_majflt; amin = (uint64_t)ru.ru_minflt; afo = fo; afr = frd; afb = fb; afa = fa; ainit = 1;
            }
        }
        plib = lib_; ppso = pso_;
        trow(f, "@t_s", (now_ns() - g_t0_ns) / 1e9);
        trow(f, "@drawable_ms", gpb_drawable_ns_take() / 1e6);
        trow(f, "@sub_wall_ms", atomic_exchange(&g_sub_wall_ns, 0) / 1e6); trow(f, "@sub_cpu_ms", atomic_exchange(&g_sub_cpu_ns, 0) / 1e6);
    } else atomic_store(&g_nvn_ns, 0);
    /* r154 (03-5): esperas ya tomadas con exchange arriba */
    if (f >= 8) { double g = gpb_gpu_ms(f - 8); if (g >= 0) { tpush(3, g); trow(f - 8, "@gpu_ms", g); }   // GPU time is taken 8 frames late (already completed)
        { lf_rec *r = &g_lf[(f - 8) % LFN];   // long-frame log (on by default, DM_LONGFRAME=0 turns it off): a line is printed only when the whole frame > 20 ms or GPU > 16.7 ms, and it is clearly above recent conditions
          static _Atomic int on = -1; if (atomic_load_explicit(&on, memory_order_acquire) < 0) { int v = present_env_bool("DM_LONGFRAME", 1), exp = -1; atomic_compare_exchange_strong_explicit(&on, &exp, v, memory_order_acq_rel, memory_order_acquire); }   /* r122 (03-4) */
          // "Long" is relative to recent conditions: when running steadily at 30 fps (menus / windowless host) or under sustained overload, every frame is > 20 ms; those are not long frames and must not flood the log - a frame has to be 40% above the sliding mean of the last 16 frames to count
          static double ef = 16.7, eg = 8; int lf = r->fr > 20.0 && r->fr > 1.4 * ef, lg = g > 16.7 && g > 1.3 * eg;
          if (r->f == f - 8) { ef += ((r->fr < 3 * ef ? r->fr : 3 * ef) - ef) / 16; eg += ((g < 3 * eg ? g : 3 * eg) - eg) / 16; }
          if (on && r->f == f - 8 && f - 8 > 0 && (lf || lg)) { char b[1700], gx[360] = ""; gpb_gpu_extra(f - 8, gx, sizeof gx);   /* r165 (03-9): idem gx al %s */
              snprintf(b, sizeof b, "frame %llu (%.2f s) whole frame %.1f ms, submit+present %.1f ms, GPU %.1f ms%s; new pipelines %u + shader libraries %u, %.1f ms in all; texture uploads %u first + %u re-uploads, %.1f MB / %.1f ms; draws with a hybrid pipeline %u%s",
                       (unsigned long long)r->f, r->t_s, r->fr, r->nv, g, gx, r->pso, r->lib, r->make_ms, r->up, r->rup, r->up_mb, r->up_ms, r->hy, r->ex);
              // Visibility: during the time a long frame "comes out late", what stays on screen is the previous frame; if the previous frame was a loading screen (or this frame itself is one), all the player sees is the loading screen staying a bit longer, with no motion interrupted
              dm_longframe_note(b); } } }
    prev_in = t0; prev_pass = ps; prev_draw = dr;
    dump_frame();
    { uint64_t gf = atomic_load_explicit(&g_frame, memory_order_relaxed); void dm_vi_frame_queued(uint64_t); dm_vi_frame_queued(gf);   // the layer's frame history (hle_vi.c), numbered as GetLatestFrameNumber
    if (gf % TWIN == 0) tsummary(gf);
    gpb_set_frame(gf); }   /* r154 (03-5) */
    // Actual presentation interval (windowed mode): taken 8 presents late (the presented callback has arrived by then), as the difference between the n-th and the (n−1)-th; −1 = discarded
    // the two times are asked for by the presents' tickets (g_pres_tk), not by the window's count of presents. The graphics layer keeps a present's time under
    // its ticket, which counts for the whole run, and the count starts again at 1 when the game makes its window again (Final Fantasy Resonance when the operation
    // mode changes, AYN Thor 2026-11-15): from then on every frame read as "no reading", the on-screen line stopped and the panel line said "no timing 300"
    if (o->presents > 9) { uint64_t n = o->presents - 8; double a_ = gpb_presented_time(g_pres_tk[n % 16]), b_ = gpb_presented_time(g_pres_tk[(n - 1) % 16]);
        if (a_ < 0) trow(f - 8, "@presented_ms", -1); else if (a_ > 0 && b_ > 0) trow(f - 8, "@presented_ms", (a_ - b_) * 1e3);
        g_pres_exp[g_presn % TWIN] = g_pres_exp_last = pres_expect_ms(n);
        g_pres_iv[g_presn++ % TWIN] = a_ < 0 ? -1 : (a_ > 0 && b_ > 0 ? (a_ - b_) * 1e3 : 0);
        if (a_ > 0) trow(f - 8, "@pres_at_ms", a_ * 1e3 - g_t0_ns / 1e6); }   // on-screen present time (ms since process start; presentedTime shares a time base with mach_absolute_time)
    if (f >= 8 && slow_on()) slow_emit(f - 8);
    prev_out = now_ns();
}

NVN(nvnQueuePresentTexture, void, NVNqueue *q, NVNwindow *w, int idx) {
    dm_host_mutex_lock(&g_pres_mu); present_locked(q, w, idx); pthread_mutex_unlock(&g_pres_mu);   /* r150 (03-7) */
}

// Window: number of active swapchain textures (the host rotates through the count given at creation; logged once)
/* r184 (03-9): el aviso unico consumia tambien un n invalido o un
 * builder/window nulo, que quedaban como un valor plausible sin
 * decir que no hay nada que activar. Invalido acotado en rojo; el
 * valido conserva su aviso unico. */
NVN_NOPROTO(nvnWindowBuilderSetNumActiveTextures, void, NVNwindowBuilder *b, int n) { if (!b || n <= 0) LOG8("[RED] WindowBuilderSetNumActiveTextures %d%s: nothing set", n, b ? "" : " with no builder"); else ONCE_LOG("WindowBuilderSetNumActiveTextures %d (the host rotates through the SetTextures count)", n); }
NVN_NOPROTO(nvnWindowSetNumActiveTextures, void, NVNwindow *w, int n) { if (!w || n <= 0) LOG8("[RED] WindowSetNumActiveTextures %d%s: nothing set", n, w ? "" : " with no window"); else ONCE_LOG("WindowSetNumActiveTextures %d (the host rotates through the SetTextures count)", n); }
