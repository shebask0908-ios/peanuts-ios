// nn::vi (display layer): on a real device, the vi service is used to open the display, create a layer and get the native window handle; the handle is passed to NVN's window builder.
// Host: returns host static objects; the real window is the launcher's Surface, which reaches the Vulkan replay through nxhost_set_window.
#include "../host/hle.h"
#include <stdatomic.h>
#define VI_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r162 (03-4/03-5): aviso/log por llamada guest acotado a 8 por sitio */

static struct { uint32_t magic; } g_display = {0x50534944}, g_layer = {0x5259414c};
static struct { uint32_t magic; void *layer; } g_native = {0x4e49574e, 0};
static _Atomic uint32_t g_layer_wh;   /* r158 (03-1): declarados antes de CreateLayer, que los limpia */
static _Atomic uint64_t g_crop;
/* r120 (03-1/03-2): los outs de vi son guest y se escribian en sitio:
 * un out al final de una pagina (o en memoria de solo lectura)
 * tumbaba el host en vez de devolver error. Todo sale acotado. */
static int vi_out(const void *dst, const void *src, size_t n) { return dst && !plat_mem_write((uint64_t)(uintptr_t)dst, src, n); }
static Result vi_out_ptr(void **out, void *v) { return vi_out(out, &v, sizeof v) ? RES_OK : RES_FAIL; }

/* r184 (03-5, sospecha): Initialize era un {} y Finalize limpiaba
 * sin balance: un Finalize sin Initialize o un Initialize anidado
 * eran invisibles. No consta si el original permite anidar, asi que
 * solo se dice acotado y no cambia ningun resultado. */
static _Atomic int g_vi_depth;
HLE_FORCE("_ZN2nn2vi10InitializeEv", "display service init; the host has no vi service", void, h_vi_Init, void) {
    int d = atomic_load_explicit(&g_vi_depth, memory_order_relaxed);
    while (d < 0x3fffffff && !atomic_compare_exchange_weak_explicit(&g_vi_depth, &d, d + 1, memory_order_relaxed, memory_order_relaxed)) {}
    if (d > 0) VI_LOG("[RED] vi::Initialize while already initialized (depth %d%s): the host keeps one display state", d < 0x3fffffff ? d + 1 : d, d < 0x3fffffff ? "" : ", saturated"); }   /* r191 (03-7): en el tope no se incrementa y el log anunciaba depth+1 */
HLE_FORCE("_ZN2nn2vi18OpenDefaultDisplayEPPNS0_7DisplayE", "open default display; the host returns a static object", Result, h_vi_OpenDisp, void **out) {
    return vi_out_ptr(out, &g_display);   /* r92; r120 (03-1) */
}
// open the default vi display by the name returned by ListDisplays.
HLE_FORCE("_ZN2nn2vi11OpenDisplayEPPNS0_7DisplayEPKc", "open the host display by name", Result, h_vi_OpenNamedDisp, void **out, const char *name) {
    if (!out) return RES_FAIL;   /* r92 */
    /* r114: name es guest y strcmp/strnlen lo recorrian en sitio: sin
     * NUL al final de una pagina tumbaba el host. Copia acotada. */
    char shown[64]; size_t n = 0; int bad = !name;
    /* r190 (03-7): name+n envolvia cerca de UINT64_MAX a memoria baja
     * ajena, como los nombres NVN de r178. */
    if (name && (uint64_t)(uintptr_t)name > UINT64_MAX - 63) bad = 1;
    else if (name) {
        /* r176 (03-7): la lectura byte a byte eran hasta 63
         * plat_mem_read por llamada, y un nombre de exactamente 63
         * bytes + NUL (que cabe en shown) se rechazaba como largo.
         * Por trozos, como nvdrv (r94), con repliegue byte a byte
         * solo en el trozo ilegible. */
        while (n + 1 < sizeof shown) {
            size_t want = sizeof shown - 1 - n < 32 ? sizeof shown - 1 - n : 32;
            if (plat_mem_read((uint64_t)(uintptr_t)name + n, shown + n, want)) {
                while (n + 1 < sizeof shown && !plat_mem_read((uint64_t)(uintptr_t)name + n, shown + n, 1) && shown[n]) n++;
                break;
            }
            char *z = memchr(shown + n, 0, want);
            if (z) { n = (size_t)(z - shown); break; }
            n += want;
        }
        if (plat_mem_read((uint64_t)(uintptr_t)name + n, shown + n, 1) || shown[n]) bad = 1;
    }
    shown[n] = 0;
    if (!bad && !strcmp(shown, "Default")) return h_vi_OpenDisp(out);
    if (vi_out_ptr(out, NULL) != RES_OK) VI_LOG("[RED] vi::OpenDisplay: the null display out is not writable: the guest keeps its previous display");   /* r120 (03-1); r162 (03-4): out de error mudo */
    /* r189 (03-4): un nombre valido de exactamente 63 bytes cabe en
     * shown y bad ya cubre el de mas de 63 (shown[63] != 0): el
     * n >= 63 lo devolvia como nombre malo (0xe72) en vez de
     * desconocido (0x272). */
    return bad || !shown[0] ? 0xe72 : 0x272;
}
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayE", "create layer; the host returns a static object", Result, h_vi_CreateLayer, void **out, void *disp) {
    if (!disp) VI_LOG("[RED] vi::CreateLayer with no display: the host layer is returned anyway");   /* r185 (03-6): identidad ignorada con exito mudo */
    Result r = vi_out_ptr(out, &g_layer);   /* r92; r120 (03-1) */
    /* r158 (03-1): la layer sin tamano heredaba el wh/crop de la
     * anterior con tamano (Destroy/Finalize ya los limpian, r157):
     * la ventana GL/present nacia con el tamano ajeno. */
    if (r == RES_OK) { atomic_store(&g_layer_wh, 0); atomic_store(&g_crop, 0); }
    return r;
}
// The overload with the layer's size (SDL3's Switch video driver, Absolum: 1920x1080 docked); the SDK's version calls through the vi service object the host never made (SIGSEGV at +0xe4).
// An NVN or Vulkan window's textures decide what is presented; an EGL window surface takes the layer's size (engine/gfx/gl/hle_gl.m: Digimon Story Cyber Sleuth sizes its layer
// itself and draws into the surface at that size)
// g_layer_wh: w | h << 16 of the last sized CreateLayer, 0 = none (declarado arriba)
void dm_vi_layer_size(int *w, int *h) { uint32_t v = g_layer_wh; if (w) *w = (int)(v & 0xffff); if (h) *h = (int)(v >> 16); }   /* r92 */
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEii", "create layer of a given size; the host returns a static object", Result, h_vi_CreateLayerWH, void **out, void *disp, int w, int h) {
    if (!disp) VI_LOG("[RED] vi::CreateLayer with no display: the host layer is returned anyway");   /* r185 (03-6) */
    if (!out) return RES_FAIL;   /* r154 (03-8): log solo al cambiar el tamano (era por llamada) */
    if (!vi_out(out, &(void *){&g_layer}, sizeof(void *))) return RES_FAIL;   /* r120 (03-1) */
    atomic_store(&g_crop, 0);   /* r167 (03-1): la layer nueva con tamano heredaba el crop de la anterior (la sin tamano lo limpia desde r158 y Destroy/Finalize tambien); el present recortaba la layer nueva con el rectangulo ajeno */
    /* r114: un tamano invalido dejaba el anterior: la ventana GL nacia
     * con el tamano de una layer ya sustituida. Invalido = ninguno. */
    { uint32_t v = w > 0 && h > 0 && w < 0x10000 && h < 0x10000 ? (uint32_t)w | (uint32_t)h << 16 : 0;
      if (atomic_exchange(&g_layer_wh, v) != v) VI_LOG("vi::CreateLayer %dx%d", w, h); }   /* r154 (03-8); r162 (03-5): solo-al-cambiar se inunda alternando valores */
    return RES_OK;
}
// SDK 22's overload with a LayerCreationSettings, which its constructor LayerCreationSettings(int w, int h) fills as {w, h, 2} (sdk+0x4526a0 in EA SPORTS FC 27; the SDK's own
// constructor runs). The SDK's CreateLayer goes to am::GetSelfController(), which the host never made (SIGSEGV at the load from it, sdk+0x44ea94)
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEPKNS0_21LayerCreationSettingsE", "create layer from creation settings (SDK 22); the host returns a static object",
          Result, h_vi_CreateLayerSettings, void **out, void *disp, const int32_t *settings) {
    /* r114: settings es guest y se leia en sitio: al final de una
     * pagina tumbaba el host. Copia protegida de w/h. */
    int32_t wh[2] = {0, 0};
    /* r173 (03-3): settings nulo/ilegible se ignoraba y se creaba
     * una layer 0x0 con RES_OK, limpiando tamano/crop de la anterior:
     * exito sin haber leido los settings. Sin settings no hay layer. */
    if (!settings || plat_mem_read((uint64_t)(uintptr_t)settings, wh, sizeof wh)) return RES_FAIL;
    return h_vi_CreateLayerWH(out, disp, wh[0], wh[1]);
}
HLE_FORCE("_ZN2nn2vi15GetNativeWindowEPPvPNS0_5LayerE", "native window handle, passed to the NVN window builder; the host returns a static object", Result, h_vi_GetNative, void **out, void *layer) {
    if (!layer) VI_LOG("[RED] vi::GetNativeWindow with no layer: the host window is returned anyway");   /* r185 (03-6) */
    return vi_out_ptr(out, &g_native);   /* r92; r120 (03-1) */
}
// Link's Awakening also crops its layer and tears the display down on exit; the SDK's versions dereference the vi service objects the host never made (SetLayerCrop: SIGSEGV at +0x64).
// The crop is kept for the present: the Vulkan present (hle_vk.m), where Super Mario Galaxy keeps a 1920x1080 swapchain in handheld mode, draws into its top-left 1280x720 and
// crops the layer to that every frame; and the NVN present when the game sets no window crop of its own (nvnWindowSetCrop; present_crop in nvn_present.c), where Link's Awakening
// draws 1280x720 into its 1920x1080 window textures in handheld mode and crops the layer to that. Logged only when it changes
// g_crop: x | y << 16 | w << 32 | h << 48, 0 = none (declarado arriba)
void dm_vi_layer_crop(int c[4]) { if (!c) return; uint64_t v = g_crop; c[0]   /* r92 */ = (int)(v & 0xffff); c[1] = (int)(v >> 16 & 0xffff); c[2] = (int)(v >> 32 & 0xffff); c[3] = (int)(v >> 48); }
HLE_FORCE("_ZN2nn2vi12SetLayerCropEPNS0_5LayerEiiii", "layer crop; the host records it and the present crops by it", Result, h_vi_SetCrop, void *layer, int x, int y, int w, int h) {
    if (!layer) VI_LOG("[RED] vi::SetLayerCrop with no layer: crop recorded anyway");   /* r186 (03-3): identidad ignorada y rectangulo invalido limpiaba el crop sin decirlo */
    uint64_t v = x < 0 || y < 0 || w <= 0 || h <= 0 || x > 0xffff || y > 0xffff || w > 0xffff || h > 0xffff ? 0 : (uint64_t)x | (uint64_t)y << 16 | (uint64_t)w << 32 | (uint64_t)h << 48;
    if (!v && (x || y || w || h)) VI_LOG("[RED] vi::SetLayerCrop %d,%d %dx%d is not a usable crop: crop cleared", x, y, w, h);
    if (atomic_exchange(&g_crop, v) != v) VI_LOG("vi::SetLayerCrop %d,%d %dx%d", x, y, w, h);   /* r162 (03-5) */
    return RES_OK;
}
// Super Mario Odyssey sets its layer's scaling mode; the SDK's version uses the vi service objects the host never made
HLE_FORCE("_ZN2nn2vi19SetLayerScalingModeEPNS0_5LayerENS0_11ScalingModeE", "layer scaling mode; the host present does its own scaling", Result, h_vi_SetScaling, void *layer, int mode) {
    if (!layer) VI_LOG("[RED] vi::SetLayerScalingMode with no layer: nothing set");   /* r186 (03-4) */ static _Atomic int last = 2147483647; if (atomic_exchange(&last, mode) != mode) VI_LOG("vi::SetLayerScalingMode %d (ignored)", mode);   /* r162 (03-5) */ return RES_OK;   /* r154 (03-8): solo al cambiar */
}
// Unreal Engine paces its frames by the layer's frame number (Octopath Traveler 0, main+0x10140e8); the SDK's versions read the Android surface of the vi service the host never made
// (SIGSEGV in android::Surface::getQueuedFrameNumber). The host's frame number is the count of frames the game has presented
uint64_t dm_nvn_frame_count(void);
HLE_FORCE("_ZN2nn2vi20GetLatestFrameNumberEPmPKNS0_5LayerE", "the layer's latest frame number: the frames presented so far", Result, h_vi_FrameNo, uint64_t *out, const void *layer) {
    if (!layer) VI_LOG("[RED] vi::GetLatestFrameNumber with no layer: answering anyway");   /* r186 (03-5) */ uint64_t fc = dm_nvn_frame_count(); return vi_out(out, &fc, sizeof fc) ? RES_OK : RES_FAIL;   /* r92; r120 (03-1) */
}
// The layer's frame history: the last 8 frames presented, newest first, each with whether it reached the screen. Unreal Engine 5's Switch RHI tracks its flips by it: its
// "Viewport Thread" waits for each vsync, asks how many entries there are (a null buffer: the SDK answers 8, the history's size), reads them and takes the first one shown as the
// latest flip, which completes the frame-end fences that wait for the swap chain (r.GTSyncType 2). With no history no flip ever came, and the first FlushRenderingCommands, which
// waits for every fence (FFrameEndSync), waited for ever after the opening logo: nothing was presented again (Orbitals on Android: 7 frames, then only the audio thread).
// FrameInfo is 40 bytes, as the SDK's ListFrameHistory fills it from the compositor's records: status (2 shown with a present time, 1 queued and not shown yet), frame number (the
// numbering of GetLatestFrameNumber), the queue tick and the present tick twice; newest first. A frame is shown once the present has handed it on (gpb_present_progress: the Vulkan
// present thread, vka_present.c) and the system did not drop it; its present time is the presented time when the present reports one
// (Vulkan's display timing), else the time it was first seen handed on. After upstream nxnative (Minecraft Dungeons II)
#define VFH 8
typedef struct { uint64_t frame, ticket, queued_ns, seen_ns; } vfh_ent;
static vfh_ent g_vfh[VFH]; static pthread_mutex_t g_vfh_mu = PTHREAD_MUTEX_INITIALIZER;
void gpb_present_progress(uint64_t *queued, uint64_t *done);   // vka_present.c
double gpb_presented_time(uint64_t n);                         // the now_ns clock in seconds, 0 not yet, -1 dropped (vka_present.c)
void dm_vi_frame_queued(uint64_t frame) {   // nvn_present.c, at each present the game queues: frame = GetLatestFrameNumber's count with it
    uint64_t q, d; gpb_present_progress(&q, &d); (void)d;
    pthread_mutex_lock(&g_vfh_mu); g_vfh[frame % VFH] = (vfh_ent){frame, q, guest_ns(), 0}; pthread_mutex_unlock(&g_vfh_mu);
}
static uint64_t vfh_ticks(uint64_t ns) { return dm_sdk_ounce() ? ns / 32 : ns / 625 * 12 + ns % 625 * 12 / 625; }   /* r167 (03-3): ns*12 envolvia con ns enorme (guest_ns forjado/saturado) y el tick salia pequeno; misma division exacta por partes */   // as guest_ticks (hle_os.c)
HLE_FORCE("_ZN2nn2vi16ListFrameHistoryEPNS0_9FrameInfoEiPKNS0_5LayerE", "the layer's frame history: the last 8 presents, newest first, shown once the present handed them on", int, h_vi_FrameHist, void *out, int n, const void *layer) {
    if (!layer) VI_LOG("[RED] vi::ListFrameHistory with no layer: answering anyway");   /* r186 (03-5): n negativo tambien respondia VFH como la consulta de tamano */
    if (n < 0) VI_LOG("[RED] vi::ListFrameHistory with a negative count %d: answering the history size", n);
    if (!out || n <= 0) return VFH;
    uint64_t q, d; gpb_present_progress(&q, &d); (void)q;
    uint64_t gnow = guest_ns(), hnow = now_ns(), latest = dm_nvn_frame_count();
    int k = 0;
    /* r157 (03-2): la escritura guest (vi_out) corria bajo g_vfh_mu:
     * un present concurrente (dm_vi_frame_queued) esperaba tras ella.
     * Foto bajo el lock, entrega fuera; k cuenta solo lo entregado. */
    uint64_t recs[VFH][5]; int nrec = 0;
    /* r176 (03-8): gpb_presented_time (reloj del present, otro
     * frente) corria bajo g_vfh_mu, contra el orden de r157 (la
     * entrega guest ya salio del lock): un present concurrente
     * esperaba tras esa llamada externa. Foto de las entradas bajo
     * el lock; el tiempo presentado se pregunta fuera y seen_ns se
     * escribe de vuelta bajo el lock solo si la entrada sigue
     * siendo la misma. */
    vfh_ent snap[VFH]; uint64_t snap_f[VFH]; int nsnap = 0;
    pthread_mutex_lock(&g_vfh_mu);
    for (uint64_t f = latest; f > 0 && latest - f < VFH && nsnap < n; f--) {
        vfh_ent *e = &g_vfh[f % VFH]; if (e->frame != f) continue;
        snap[nsnap] = *e; snap_f[nsnap] = f; nsnap++;
    }
    pthread_mutex_unlock(&g_vfh_mu);
    for (int i = 0; i < nsnap; i++) {
        vfh_ent *e = &snap[i]; uint64_t f = snap_f[i];
        uint64_t *rec = recs[nrec], shown = 0;
        double pt = e->ticket <= d ? gpb_presented_time(e->ticket) : -1;
        if (pt > 0) { uint64_t ago = pt >= (double)hnow / 1e9 ? 0 : hnow - (uint64_t)(pt * 1e9); shown = gnow > ago ? gnow - ago : 1; }   /* r167 (03-2): pt infinito/enorme (reloj del present forjado) hacia UB en el cast double->uint64; futuro o inabarcable = ago 0, como ya salia para pt representable > hnow */
        else if (pt == 0) {
            if (!e->seen_ns) {
                pthread_mutex_lock(&g_vfh_mu);
                vfh_ent *live = &g_vfh[f % VFH];
                if (live->frame == f && !live->seen_ns) live->seen_ns = gnow;
                e->seen_ns = live->frame == f && live->seen_ns ? live->seen_ns : gnow;
                pthread_mutex_unlock(&g_vfh_mu);
            }
            shown = e->seen_ns;
        }
        rec[0] = shown ? 2 : 1; rec[1] = f; rec[2] = vfh_ticks(e->queued_ns); rec[3] = rec[4] = shown ? vfh_ticks(shown) : 0;
        nrec++;
    }
    /* r190 (03-7): out+40*k envolvia cerca del fin del espacio guest
     * y el record aterrizaba en memoria baja ajena. */
    while (k < nrec && (uint64_t)(uintptr_t)out <= UINT64_MAX - 40 * (size_t)(k + 1) &&
           vi_out((void *)((uint64_t)(uintptr_t)out + 40 * (size_t)k), recs[k], sizeof recs[k])) k++;
    static _Atomic int once;   /* r92: once plano entre hilos */ if (k && !atomic_exchange(&once, 1)) LOG("vi::ListFrameHistory: %d of the last %d presents returned (up to frame %llu, the present at %llu)", k, VFH, (unsigned long long)latest, (unsigned long long)d);
    return k;
}
// Rhythm Heaven Groove (SDK 21) asks for the built-in panel's identity at start (main+0xa9a4); the SDK's version calls through the vi service object the host never made (SIGSEGV at +0x20).
//   The game reads a u32 kind and, when it is 2 or more, 0x14 more bytes that it hands on; any other answer makes it hand on zeros. The host has no panel: an all-zero identifier, kind 0
HLE_FORCE("_ZN2nn2vi32GetDefaultDisplayPanelIdentifierEPNS0_15PanelIdentifierE", "built-in panel identity; the host has no panel: all zero", Result, h_vi_PanelId, void *out) {
    static const uint8_t z[0x18] = {0}; return vi_out(out, z, sizeof z) ? RES_OK : RES_FAIL;   /* r92; r120 (03-2) */
}
// The Great Ace Attorney Chronicles (SDK 10) lists up to 10 displays before opening the default one (main+0x808f08) and does not read the list. DisplayInfo is 0x60 bytes:
//   name[0x40], bool has a layer limit at +0x40, then u64 layer count limit, largest layer width and height. One display, "Default", as Horizon lists for an application
HLE_FORCE("_ZN2nn2vi12ListDisplaysEPNS0_11DisplayInfoEi", "list displays; the host has one, \"Default\"", int, h_vi_ListDisp, void *out, int n) {
    if (n <= 0 || !out) { VI_LOG("[RED] vi::ListDisplays with %s: no display listed", !out ? "no out" : "a non-positive count"); return 0; }   /* r186 (03-7) */
    /* r120 (03-2): el DisplayInfo guest se componia en sitio
     * (memset/strcpy/memcpy): corto o al borde de pagina, fuera. */
    uint8_t rec[0x60] = {0}; memcpy(rec, "Default", 8);
    rec[0x40] = 1; uint64_t lim[3] = {1, 1920, 1080}; memcpy(rec + 0x48, lim, sizeof lim);
    return vi_out(out, rec, sizeof rec) ? 1 : 0;
}
HLE_FORCE("_ZN2nn2vi12DestroyLayerEPNS0_5LayerE", "destroy layer; host static object", void, h_vi_DestroyLayer, void *layer) { if (!layer) VI_LOG("[RED] vi::DestroyLayer with no layer: layer size/crop cleared anyway");   /* r185 (03-5): destruir nada limpiaba el estado en silencio */ atomic_store(&g_layer_wh, 0); atomic_store(&g_crop, 0); }   /* r157 (03-1): tamano/crop de la layer destruida quedaba para la siguiente ventana/present */
HLE_FORCE("_ZN2nn2vi12CloseDisplayEPNS0_7DisplayE", "close display; host static object", void, h_vi_CloseDisp, void *disp) {
    /* r184 (03-4): cerrar el display no decia nada ni limpiaba el
     * tamano/crop de la layer (DestroyLayer y Finalize si, r157):
     * el present seguia recortando/escalando con la layer de un
     * display ya cerrado. Se limpia como en Destroy y se dice. */
    if (!disp) VI_LOG("[RED] vi::CloseDisplay with no display: layer size/crop cleared anyway");
    else VI_LOG("vi::CloseDisplay: layer size/crop cleared");
    atomic_store(&g_layer_wh, 0); atomic_store(&g_crop, 0); }
HLE_FORCE("_ZN2nn2vi8FinalizeEv", "display service shutdown; the host has no vi service", void, h_vi_Fini, void) {
    int restan = 0;
    { int d = atomic_load_explicit(&g_vi_depth, memory_order_relaxed);   /* r184 (03-5, sospecha): balance solo dicho */
      while (d > 0 && !atomic_compare_exchange_weak_explicit(&g_vi_depth, &d, d - 1, memory_order_relaxed, memory_order_relaxed)) {}
      restan = d > 0 ? d - 1 : 0;
      if (!d) VI_LOG("[RED] vi::Finalize without a matching vi::Initialize: state cleared anyway"); }
    /* r218 (03-1): con Initialize anidado (depth > 1) el primer
     * Finalize limpiaba layer/crop/historial aunque la sesion
     * exterior seguia inicializada: el present perdia el tamano y
     * ListFrameHistory el historial a mitad de sesion. Solo se
     * limpia al llegar a cero (o sin Initialize coincidente). */
    if (restan) { VI_LOG("[RED] vi::Finalize with %d Initialize still open: display state kept", restan); return; }
    atomic_store(&g_layer_wh, 0); atomic_store(&g_crop, 0);   /* r157 (03-1) */
    /* r158 (03-2): el historial de frames sobrevivia a Finalize: tras
     * re-Initialize, ListFrameHistory servia presents de la sesion
     * anterior como flips de la nueva. */
    pthread_mutex_lock(&g_vfh_mu); memset(g_vfh, 0, sizeof g_vfh); pthread_mutex_unlock(&g_vfh_mu); }

// ---------- Switch 2 SDKs: HDR, VRR and extended swap intervals ----------
// The SDK's versions check the display against its own default display object and forward the layer to vi2, whose layer object the host never made (Donkey Kong Bananza: a call
// through null from SetLayerNextHdrContentGamutMetadata, main+0x2036f4). The host's output is SDR at a fixed refresh rate: no HDR output, no VRR, and the layer metadata has
// nothing to apply to. HdrOutputFormat 0 is SDR; paper white is the BT.2408 reference, 203 nits, read only when HDR is on
HLE_FORCE("_ZN2nn2vi21QueryDisplayHdrStatusEPbPNS0_15HdrOutputFormatEPtPKNS0_7DisplayE", "display HDR status: SDR output (the host presents SDR)", Result, h_vi_HdrStatus,
          uint8_t *on, uint32_t *fmt, uint16_t *peak, const void *disp) {
    if (!disp) VI_LOG("[RED] vi::QueryDisplayHdrStatus with no display: answering anyway");   /* r186 (03-6) */ uint8_t z8 = 0; uint32_t z32 = 0; uint16_t z16 = 0;   /* r120 (03-2): outs guest acotados */
    /* r125 (03-1): RES_OK solo si los tres outs aterrizan; antes un
     * out nulo o que no cabia tambien era exito. */
    return (vi_out(on, &z8, sizeof z8) & vi_out(fmt, &z32, sizeof z32) & vi_out(peak, &z16, sizeof z16)) ? RES_OK : RES_FAIL; }   /* r165 (03-1): && cortocircuitaba: si on no aterrizaba, fmt/peak ni se intentaban */
HLE_FORCE("_ZN2nn2vi25QueryDisplayHdrPaperWhiteEPtPKNS0_7DisplayE", "display HDR paper white: 203 nits (BT.2408); HDR is off", Result, h_vi_PaperWhite, uint16_t *nits, const void *disp) {
    if (!disp) VI_LOG("[RED] vi::QueryDisplayHdrPaperWhite with no display: answering anyway");   /* r186 (03-6) */ uint16_t v = 203; return vi_out(nits, &v, sizeof v) ? RES_OK : RES_FAIL; }   /* r120 (03-2); r125 (03-1) */
// The largest buffer the display takes: BufferMaxResolution 0 is 1280x720, 1 1920x1080, 2 2560x1440, 3 3840x2160 (Fire Emblem Fortune's Weave's tables, main+0x1abc2c0 and +0x1abc050). The SDK's version
// reads the service the host does not serve and left 0, so the game chose 720p output, its DLSS input 640x360, even docked. A Switch 2 drives a 4K TV docked and has a 1080p screen
HLE_FORCE("_ZN2nn2vi31QueryDisplayBufferMaxResolutionEPNS0_19BufferMaxResolutionEPKNS0_7DisplayE", "the display's largest buffer: 4K in console mode, the 1080p screen in handheld mode", Result, h_vi_MaxRes, uint32_t *res, const void *disp) {
    if (!disp) VI_LOG("[RED] vi::QueryDisplayBufferMaxResolution with no display: answering anyway");   /* r186 (03-6) */ uint32_t v = dm_opmode() == 1 ? 3 : 1; return vi_out(res, &v, sizeof v) ? RES_OK : RES_FAIL; }   /* r120 (03-2); r125 (03-1) */
HLE_FORCE("_ZN2nn2vi24QueryDisplayVrrSupportedEPbPKNS0_7DisplayE", "display VRR: not supported (fixed refresh rate)", Result, h_vi_VrrSupported, uint8_t *on, const void *disp) {
    if (!disp) VI_LOG("[RED] vi::QueryDisplayVrrSupported with no display: answering anyway");   /* r186 (03-6) */ uint8_t z = 0; return vi_out(on, &z, sizeof z) ? RES_OK : RES_FAIL; }   /* r120 (03-2); r125 (03-1) */
HLE_FORCE("_ZN2nn2vi23SetDisplayVrrCapabilityEPNS0_7DisplayEb", "display VRR capability: the host has no VRR", Result, h_vi_SetVrr, void *disp, unsigned on) {
    /* r184 (03-2): encender VRR respondia exito mudo y
     * QueryDisplayVrrSupported sigue diciendo que no hay VRR: el
     * guest creia haberlo activado. */
    if (!disp) VI_LOG("[RED] vi::SetDisplayVrrCapability with no display: nothing set");
    else if (on & 0xff) VI_LOG("[RED] vi::SetDisplayVrrCapability on: the host has no VRR (fixed refresh rate), reporting success");
    return RES_OK; }
// The extended swap interval asks for a presentation rate between whole vsync intervals (VRR); without VRR the swap interval NVN sets stays in effect
HLE_FORCE("_ZN2nn2vi28SetLayerExtendedSwapIntervalEPNS0_5LayerEii", "layer extended swap interval: needs VRR, which the host has not; NVN's swap interval stays", Result, h_vi_ExtSwap,
          void *layer, int a, int b) {
    /* r185 (03-4): una layer nula consumia el aviso unico del caso
     * valido, y Clear era exito mudo total (residual del setter). */
    if (!layer) { VI_LOG("[RED] vi::SetLayerExtendedSwapInterval with no layer: nothing set"); return RES_OK; }
    static atomic_int once; if (!atomic_exchange(&once, 1)) LOG("vi::SetLayerExtendedSwapInterval %d %d: no VRR on the host, the NVN swap interval stays", a, b); return RES_OK; }
HLE_FORCE("_ZN2nn2vi30ClearLayerExtendedSwapIntervalEPNS0_5LayerE", "layer extended swap interval cleared", Result, h_vi_ExtSwapClear, void *layer) { if (!layer) VI_LOG("[RED] vi::ClearLayerExtendedSwapInterval with no layer: nothing cleared"); return RES_OK; }   /* r185 (03-4) */
HLE_FORCE("_ZN2nn2vi35SetLayerNextHdrContentGamutMetadataEPNS0_5LayerENS0_15HdrContentGamutE", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrGamut, void *layer, int g) {
    (void)g; VI_LOG("[RED] vi::SetLayerNextHdrContentGamutMetadata: SDR output on the host, metadata not applied%s", layer ? "" : " (no layer)"); return RES_OK; }   /* r184 (03-3): familia HDR muda con exito */
HLE_FORCE("_ZN2nn2vi39SetLayerNextHdrToSdrToneMappingMetadataEPNS0_5LayerENS0_14HdrToneMappingE", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrToneMap, void *layer, int m) {
    (void)m; VI_LOG("[RED] vi::SetLayerNextHdrToSdrToneMappingMetadata: SDR output on the host, metadata not applied%s", layer ? "" : " (no layer)"); return RES_OK; }   /* r184 (03-3) */
HLE_FORCE("_ZN2nn2vi52SetLayerNextHdrExtendedContentLuminanceRangeMetadataEPNS0_5LayerEtt", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrExtLum,
          void *layer, uint32_t lo, uint32_t hi) { (void)lo; (void)hi; VI_LOG("[RED] vi::SetLayerNextHdrExtendedContentLuminanceRangeMetadata: SDR output on the host, metadata not applied%s", layer ? "" : " (no layer)"); return RES_OK; }   /* r184 (03-3) */
HLE_FORCE("_ZN2nn2vi52SetLayerNextHdrStandardContentLuminanceRangeMetadataEPNS0_5LayerEtt", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrStdLum,
          void *layer, uint32_t lo, uint32_t hi) { (void)lo; (void)hi; VI_LOG("[RED] vi::SetLayerNextHdrStandardContentLuminanceRangeMetadata: SDR output on the host, metadata not applied%s", layer ? "" : " (no layer)"); return RES_OK; }   /* r184 (03-3) */
// (Mario Kart World 1.8.0: vi2's version jumps through its backend table, never filled without the vi service: pc=0 from main+0x959ae4 at the world-map loading screen)
HLE_FORCE("_ZN2nn2vi39SetLayerNextHdrAdjustableBezierMetadataEPNS0_5LayerEfff", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrBezier,
          void *layer, float a, float b, float c) { (void)a; (void)b; (void)c; VI_LOG("[RED] vi::SetLayerNextHdrAdjustableBezierMetadata: SDR output on the host, metadata not applied%s", layer ? "" : " (no layer)"); return RES_OK; }   /* r184 (03-3) */
