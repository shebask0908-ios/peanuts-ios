// nn::codec::HardwareOpusDecoder: the real device decodes in hardware via the hwopus service (the game's audio and cutscene tracks are all Opus; this is not an online feature).
// Host: the constructor instead constructs the SDK's software OpusDecoder in the same memory (the sdk bundles libopus, native ARM).
// Basis: both are implementations of nn::codec::IOpusDecoder, with the 10 vtable slots identical one by one in order and signature (destructor×2, GetWorkBufferSize, IsInitialized,
// Initialize, Finalize, GetSampleRate, GetChannelCount, Reset, DecodeInterleaved); the game allocates 0x40 bytes and the software object is 0x30 bytes.
#include "hle.h"
#if defined(__unix__) || defined(__APPLE__)
size_t strnlen(const char *, size_t);   /* r198 (04-5): -std=c11 estricto no la declara sin feature macros */
#endif
#include <stdatomic.h>   // (the init log count)
#include <fcntl.h>   /* r128 (04-8): O_NOFOLLOW del dump */
#include <unistd.h>
#include <pthread.h>   /* r160 (04-2): resolucion de soft_ctor una vez */
#define CODEC_LOG(...) do { static _Atomic unsigned said_; if (atomic_load_explicit(&said_, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said_, 1, memory_order_relaxed) < 8) LOG(__VA_ARGS__); } while (0)   /* r162 (04-9): aviso/log por llamada guest acotado a 8 por sitio */
static void (*g_soft_ctor)(void *); static pthread_once_t g_soft_once = PTHREAD_ONCE_INIT;
static void soft_resolve(void) { g_soft_ctor = guest_sym("_ZN2nn5codec11OpusDecoderC1Ev"); }

HLE_FORCE("_ZN2nn5codec19HardwareOpusDecoderC1Ei", "hwopus service; replaced by the SDK software OpusDecoder (same IOpusDecoder virtual interface)",
          void, h_codec_HwOpusCtor, void *self, int option) {
    (void)option;
    /* r160 (04-3): self nulo llegaba al ctor guest / al cero acotado. */
    if (!self) { static _Atomic int said_null; if (!atomic_exchange_explicit(&said_null, 1, memory_order_relaxed)) LOG("[RED] HardwareOpusDecoder constructor with no object: nothing constructed"); return; }
    /* r160 (04-2): soft_ctor plano entre hilos guest (como real de
     * uemalloc antes de r159); resolucion una vez con pthread_once. */
    pthread_once(&g_soft_once, soft_resolve); void (*soft_ctor)(void *) = g_soft_ctor;
    /* r148 (04-8): SDK sin OpusDecoder software era die() en el ctor
     * guest. Objeto a cero (vtable nula: una llamada virtual guest
     * fallara en el guest, declarado parcial), no abort del host. */
    if (soft_ctor) soft_ctor(self);
    else {
        static _Atomic int said;
        if (!atomic_exchange_explicit(&said, 1, memory_order_relaxed)) LOG("[RED] missing the OpusDecoder constructor: hardware Opus object left zeroed");
        uint8_t zero[0x30] = {0}; if (plat_mem_write((uint64_t)(uintptr_t)self, zero, sizeof zero)) { static _Atomic int said_w; if (!atomic_exchange_explicit(&said_w, 1, memory_order_relaxed)) LOG("[RED] HardwareOpusDecoder object is not writable: not zeroed"); }   /* r160 (04-3): cero mudo */
    }
}

// The C interface to the same hardware decoder (Tears of the Kingdom, SDK 20.5.22: GetHardwareOpusDecoderWorkBufferSize opens hwopus and aborts in sm::Initialize).
// Each call goes to the sdk's software C interface instead. The software decoder state lives in a host block kept per game decoder object (objmap), so the size of the
// game's HardwareOpusDecoderType does not matter; the game's work buffer is sized by GetOpusDecoderWorkBufferSize and handed to the software decoder as is.
#define SOFT_OPUS_STATE 0x200   // bytes for the software OpusDecoderType (larger than the SDK's)
/* r148 (04-8): simbolo Opus ausente en el SDK era die() en la
 * llamada guest. Stub segun el contrato del llamante: opus_fn
 * responde 8 (el error que ya usan Initialize/Decode; en void es
 * no-op) y opus_fn0 responde 0 (WorkBufferSize, rate/channel/count:
 * la respuesta de un decoder sin inicializar). */
static int opus_missing_8(void) { return 8; }
static int opus_missing_0(void) { return 0; }
static void *opus_fn(const char *name) {
    void *f = guest_sym(name);
    if (!f) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] sdk lacks %s: Opus call answered with an error", name); return (void *)opus_missing_8; }
    return f;
}
static void *opus_fn0(const char *name) {
    void *f = guest_sym(name);
    if (!f) { static _Atomic int said; if (atomic_load_explicit(&said, memory_order_relaxed) < 8 && atomic_fetch_add_explicit(&said, 1, memory_order_relaxed) < 8 /* r164 (04-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("[RED] sdk lacks %s: Opus query answered 0", name); return (void *)opus_missing_0; }
    return f;
}
/* r220 (04-1): el estado SDK simple y multistream vivia en objmap
 * sin tipo, junto al popus (mucho menor) y al owned de audren:
 * reusar la direccion entre interfaces finalizaba/liberaba el
 * objeto ajeno y el re-Initialize multistream hacia memset de
 * SOFT_OPUS_STATE sobre la asignacion pequena. Registro propio
 * tipado (1 simple, 2 multistream) bajo g_opus_rw, que todos los
 * llamantes ya toman (lectura en decode/rate/ch, escritura en
 * init/fini/reset); popus sigue en objmap con su magic. */
static pthread_rwlock_t g_opus_rw = PTHREAD_RWLOCK_INITIALIZER;
typedef struct opus_sdk_ent { const void *hw; void *s; int kind; struct opus_sdk_ent *next; } opus_sdk_ent;
static opus_sdk_ent *g_opus_sdk;
static void *opus_sdk_get(const void *hw, int kind) {   // caller holds g_opus_rw
    for (opus_sdk_ent *e = g_opus_sdk; e; e = e->next) if (e->hw == hw) return e->kind == kind ? e->s : NULL;
    return NULL;
}
static int opus_sdk_kind(const void *hw) {   // caller holds g_opus_rw; 0: none
    for (opus_sdk_ent *e = g_opus_sdk; e; e = e->next) if (e->hw == hw) return e->kind;
    return 0;
}
static int opus_sdk_put(const void *hw, int kind, void *st) {   // caller holds g_opus_rw (write)
    opus_sdk_ent *e = malloc(sizeof *e); if (!e) return 0;
    e->hw = hw; e->s = st; e->kind = kind; e->next = g_opus_sdk; g_opus_sdk = e; return 1;
}
static void *opus_sdk_del(const void *hw, int kind) {   // caller holds g_opus_rw (write); only its own kind
    for (opus_sdk_ent **pp = &g_opus_sdk; *pp; pp = &(*pp)->next)
        if ((*pp)->hw == hw) { if ((*pp)->kind != kind) return NULL; opus_sdk_ent *e = *pp; *pp = e->next; void *st = e->s; free(e); return st; }
    return NULL;
}
// the game's own libopus instead of the sdk's. The sdk's libopus (fixed point, functions named nncodecLibopus_*) keeps its tables under libopus's plain
// names (eMeans, tf_select_table, silk_*) with default visibility, and the loader binds a name to the first module that defines it: in Hogwarts Legacy that is main's own
// libopus 1.1-beta (floating point), so the sdk's decoder read main's float eMeans as bytes and decoded every Opus stream 15-20 dB low with three of four CELT bands nearly
// gone (speech and music muffled and thin; the same code run on its own decodes as libopus does). On the console this code never runs: the hardware decoder does the work.
// When a game module exports the plain libopus decoder, the hardware decoder's C interface decodes with it (a block of its own per game decoder); DM_OPUS_SDK=1 keeps the sdk's.
// Only a module other than sdk counts: older sdks (3.5.1, 5.5.0) export their libopus under the plain opus_* names themselves, and their own C interface decodes with it as it is
typedef struct { uint32_t magic; int rate, ch; void *st; } popus;
#define POPUS_MAGIC 0x53554f50u
static struct { int (*size)(int); int (*init)(void *, int32_t, int); int (*dec)(void *, const uint8_t *, int32_t, int16_t *, int, int); int (*ctl)(void *, int, ...); } g_po;
static int popus_game(const void *f) { module_t *m = f ? module_of(f) : NULL; return m && strcmp(m->name, "sdk"); }   // a definition in a game module, not the sdk
static int popus_on(void) {
    static _Atomic int on = -1; int v = atomic_load(&on); if (v >= 0) return v;
    /* r227 (04-4): dos primeros llamantes concurrentes escribian g_po y
     * leian el del otro a medio publicar (carrera de datos, aunque el
     * valor final coincida); una sola resolucion bajo mutex. */
    static pthread_mutex_t po_mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&po_mu);
    v = atomic_load(&on); if (v >= 0) { pthread_mutex_unlock(&po_mu); return v; }
    g_po.size = guest_sym("opus_decoder_get_size"); g_po.init = guest_sym("opus_decoder_init"); g_po.dec = guest_sym("opus_decode"); g_po.ctl = guest_sym("opus_decoder_ctl");
    const char *e = getenv("DM_OPUS_SDK");   /* r143 (04-9): recorte env.txt */
    if (e && strnlen(e, 257) > 256) e = "largo";   /* r198 (04-5): recorte/strlen escaneaban un env enorme entero por un bool corto; cae al [RED] como la basura */
    char e_buf[16]; if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r153 (04-7): CRLF de cabeza */ size_t en = strlen(e); while (en && (e[en-1] == ' ' || e[en-1] == '\t' || e[en-1] == '\r' || e[en-1] == '\n')) en--; if (en < sizeof e_buf) { memcpy(e_buf, e, en); e_buf[en] = 0; e = e_buf; } else e = "?"; }
    int game = popus_game(g_po.size) && popus_game(g_po.init) && popus_game(g_po.dec) && popus_game(g_po.ctl);
    /* r125 (04-8): bool exacto; "false"/"off"/basura mantenian el SDK
     * porque solo "0" contaba como no. */
    int keep_sdk = e && (!strcmp(e, "1") || !strcmp(e, "true") || !strcmp(e, "on"));
    if (e && *e && !keep_sdk && strcmp(e, "0") && strcmp(e, "false") && strcmp(e, "off"))
        LOG("[RED] codec: DM_OPUS_SDK is not 1/true/on or 0/false/off; the game's libopus stays in use");
    v = game && !keep_sdk;
    if (atomic_exchange(&on, v) < 0) {
        module_t *m = g_po.dec ? module_of(g_po.dec) : NULL;
        LOG("codec: hardware Opus decoder through %s%s%s", v ? "the game's own libopus (opus_decode exported by " : "the sdk's software OpusDecoder", v && m ? m->name : "",
            v ? ")" : g_po.dec && !game ? " (the plain opus_* names are the sdk's own)" : "");
    }
    pthread_mutex_unlock(&po_mu);   /* r227 (04-4) */
    return v;
}
static popus *popus_of(const void *hw) { popus *p = objmap_get(hw); return p && p->magic == POPUS_MAGIC ? p : NULL; }
/* r127 (04-3): decode obtenia p/s de objmap y lo usaba sin lock ni
 * referencia; Finalize/re-Initialize liberaban el estado bajo un decode
 * en curso en otro hilo. Rwlock del decoder simple: decode/rate/ch en
 * lectura, init/fini/reset en escritura (esperan a que no haya decode).
 * El manager y el multistream tienen su propio lock/camino y no pasan
 * por aqui (sus fini/reset se resuelven antes de tomarlo). */
/* (g_opus_rw se declara arriba, con el registro tipado r220) */

HLE_FORCE("_ZN2nn5codec36GetHardwareOpusDecoderWorkBufferSizeEiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusWorkSize, int rate, int ch, int option) {
    (void)option; size_t (*f)(int, int) = opus_fn0("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii"); return f(rate, ch);
}
// SDK 11's form without the option (Big Brain Academy: Brain vs. Brain sizes its decoders with it early in nnMain, main+0x31f8e8; the SDK's own opens hwopus and aborts resolving the service)
HLE_FORCE("_ZN2nn5codec36GetHardwareOpusDecoderWorkBufferSizeEii", "hwopus service; work buffer computed for the software decoder (SDK 11 two-argument version)", size_t, h_codec_HwOpusWorkSize2,
          int rate, int ch) {
    size_t (*f)(int, int) = opus_fn0("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii"); return f(rate, ch);
}
HLE_FORCE_BIG("_ZN2nn5codec29InitializeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEiiPvmi", "hwopus service; replaced by the software OpusDecoder", int, h_codec_HwOpusInit,   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
          void *hw, int rate, int ch, void *buf, size_t size, int option) {
    (void)option; int r; int use_pop = popus_on();
    pthread_rwlock_wrlock(&g_opus_rw);   /* r127 (04-3) */
    if (use_pop) {   // the game's own libopus (above)
        popus *p = popus_of(hw); if (!p) { if (objmap_get(hw) || opus_sdk_kind(hw)) { pthread_rwlock_unlock(&g_opus_rw); return 8; }   /* r144 (04-5): objeto de otra interfaz/forjado: error, no die(); r220 (04-1): tambien el estado SDK */
            p = calloc(1, sizeof *p); if (!p) { pthread_rwlock_unlock(&g_opus_rw); return 8; } objmap_put(hw, p);
            /* r227 (04-3): objmap_put descarta en silencio (hw nulo/1 o
             * tabla llena) y el init devolvia exito sin decoder registrado:
             * decode/rate respondian como nunca inicializado y p se fugaba.
             * Sin registro, error 8 como el resto de rechazos. */
            if (objmap_get(hw) != p)   /* no popus_of: el magic aun no esta puesto */ { free(p); pthread_rwlock_unlock(&g_opus_rw); return 8; } }
        int n = g_po.size(ch); free(p->st);
        *p = (popus){POPUS_MAGIC, rate, ch, n > 0 ? calloc(1, (size_t)n) : NULL};
        r = p->st && !g_po.init(p->st, rate, ch) ? 0 : 8;   // 8: the sdk's answer to a rate or channel count it does not take
        if (r) { objmap_del(hw); free(p->st); free(p); }   // no decoder is left behind: its calls answer as for one never initialized (below)
    } else {
    int (*f)(void *, int, int, void *, size_t) = opus_fn("_ZN2nn5codec21InitializeOpusDecoderEPNS0_15OpusDecoderTypeEiiPvm");
    /* r220 (04-1): un popus/multistream/owned de audren en esta
     * direccion no es un estado simple: error, no finalize+memset
     * sobre el objeto ajeno. */
    if (objmap_get(hw) || opus_sdk_kind(hw) == 2) { pthread_rwlock_unlock(&g_opus_rw); return 8; }
    void *s = opus_sdk_get(hw, 1);
    /* r111: re-init sin Finalize inicializaba sobre el estado vivo
     * del decoder anterior (la via multistream lo finaliza y limpia
     * desde r103; esta no). Igual que alli. */
    if (s) { void (*fin)(void *) = opus_fn("_ZN2nn5codec19FinalizeOpusDecoderEPNS0_15OpusDecoderTypeE"); fin(s); memset(s, 0, SOFT_OPUS_STATE); }
    else { s = calloc(1, SOFT_OPUS_STATE); if (!s || !opus_sdk_put(hw, 1, s)) { free(s); pthread_rwlock_unlock(&g_opus_rw); return 8; } }
    r = f(s, rate, ch, buf, size);
    if (r) { opus_sdk_del(hw, 1); free(s); }   // r103: init fallido dejaba estado a medias
    }
    pthread_rwlock_unlock(&g_opus_rw);   /* r127 (04-3) */
    { static _Atomic int n; if (atomic_load(&n) < 16 && atomic_fetch_add(&n, 1) < 16 /* r164 (04-3): contador de log sin carga previa, envolvia y reabría el log */) LOG("codec: hardware Opus decoder %p: %d Hz, %d channels, work buffer %#zx: result %#x (%s)", hw, rate, ch, size, r, use_pop ? "the game's libopus" : "software OpusDecoder"); }   // what the game asks for
    return r;
}
static int opus_mgr_dec_fini(void *gd); static int opus_mgr_dec_reset(void *gd);   // a decoder of a manager (below)
HLE_FORCE("_ZN2nn5codec27FinalizeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", void, h_codec_HwOpusFini, void *hw) {
    if (opus_mgr_dec_fini(hw)) return;
    pthread_rwlock_wrlock(&g_opus_rw);   /* r127 (04-3): espera a los decode en curso */
    if (popus_of(hw)) { popus *p = objmap_del(hw); free(p->st); free(p); pthread_rwlock_unlock(&g_opus_rw); return; }
    void (*f)(void *) = opus_fn("_ZN2nn5codec19FinalizeOpusDecoderEPNS0_15OpusDecoderTypeE");
    void *s = opus_sdk_del(hw, 1); if (s) { f(s); free(s); }   /* r220 (04-1): solo el estado simple propio; multistream/popus/owned no se tocan */
    pthread_rwlock_unlock(&g_opus_rw);
}
// The class's Finalize called by name, not through the vtable (Portal Knights, SDK 9.3.1: main imports HardwareOpusDecoder's C1, Initialize, Finalize and
// D1 and decodes with DecodeOpusInterleavedWithHardware on the object's +8). The sdk's Initialize (add x0, #8; b InitializeHardwareOpusDecoder) hands the object's
// HardwareOpusDecoderType to the hook above, so the decoder's state is the host's; the sdk's Finalize then called through the type's first word, the hwopus session a
// console has there, and faulted at 0 (sdk+0x22fd44, three seconds into the game). It ends the host's decoder instead; one never initialized has none. The sdk's D1 is a
// bare ret and stays
HLE_FORCE("_ZN2nn5codec19HardwareOpusDecoder8FinalizeEv", "hwopus service; software OpusDecoder", void, h_codec_HwOpusClassFini, void *self) {
    h_codec_HwOpusFini((char *)self + 8);
}
HLE_FORCE_BIG("_ZN2nn5codec32GetHardwareOpusDecoderSampleRateEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", int, h_codec_HwOpusRate, const void *hw) {   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
    pthread_rwlock_rdlock(&g_opus_rw);   /* r127 (04-3) */
    popus *p = popus_of(hw); int v = p ? p->rate : 0;
    if (!p && !popus_on()) { int (*f)(const void *) = opus_fn0("_ZN2nn5codec24GetOpusDecoderSampleRateEPKNS0_15OpusDecoderTypeE"); void *s = opus_sdk_get(hw, 1); v = s ? f(s) : 0; }
    pthread_rwlock_unlock(&g_opus_rw); return v;   // 0 for a decoder whose initialization failed
}
HLE_FORCE_BIG("_ZN2nn5codec34GetHardwareOpusDecoderChannelCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", int, h_codec_HwOpusCh, const void *hw) {   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
    pthread_rwlock_rdlock(&g_opus_rw);   /* r127 (04-3) */
    popus *p = popus_of(hw); int v = p ? p->ch : 0;
    if (!p && !popus_on()) { int (*f)(const void *) = opus_fn0("_ZN2nn5codec26GetOpusDecoderChannelCountEPKNS0_15OpusDecoderTypeE"); void *s = opus_sdk_get(hw, 1); v = s ? f(s) : 0; }
    pthread_rwlock_unlock(&g_opus_rw); return v;   // 0 for a decoder whose initialization failed
}
HLE_FORCE_BIG("_ZN2nn5codec24ResetHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeE", "hwopus service; software OpusDecoder", void, h_codec_HwOpusReset, void *hw) {   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
    if (opus_mgr_dec_reset(hw)) return;
    pthread_rwlock_wrlock(&g_opus_rw);   /* r127 (04-3) */
    popus *p = popus_of(hw);
    if (p) g_po.ctl(p->st, 4028);   // OPUS_RESET_STATE; nothing to reset when its initialization failed
    else if (!popus_on()) { void (*f)(void *) = opus_fn("_ZN2nn5codec16ResetOpusDecoderEPNS0_15OpusDecoderTypeE"); void *s = opus_sdk_get(hw, 1); if (s) f(s); }
    pthread_rwlock_unlock(&g_opus_rw);
}
HLE_FORCE_BIG("_ZN2nn5codec33DecodeOpusInterleavedWithHardwareEPNS0_23HardwareOpusDecoderTypeEPmPiPsmPKvm", "hwopus service; software OpusDecoder", int, h_codec_HwOpusDecode,   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
          void *hw, size_t *consumed, int *samples, int16_t *out, size_t out_size, const void *in, size_t in_size) {
    /* r127 (04-2): in/out y los outs consumed/samples se desreferenciaban
     * guest en sitio (cabecera b[0..3], PCM sobre out con el out_size
     * declarado, *samples releido, dump fwrite directo de in/out): un
     * in/out corto, sin mapear o con tamano exagerado leia/escribia fuera
     * de la asignacion, host incluido. Snapshot acotado de in, decode a
     * buffer host con cota (un frame Opus no pasa de 120 ms: 1 MiB sobra
     * para cualquier canal), entrega acotada de PCM y de los outs, y el
     * dump desde las copias host. Los outs se precargan a cero acotados:
     * si no aterrizan no se decodifica nada. */
    enum { OPUS_IN_MAX = 1 << 20, OPUS_OUT_MAX = 1 << 20 };
    static __thread uint8_t *in_copy; static __thread size_t in_cap;
    static __thread int16_t *out_host; static __thread size_t out_cap_alloc;
    size_t consumed_v = 0; int samples_v = 0, rate = 0, ch = 0, r;
    size_t out_cap = out_size < OPUS_OUT_MAX ? out_size : OPUS_OUT_MAX;
    if (!in || in_size < 8 || in_size > OPUS_IN_MAX || !out || !out_cap) return 6;   // the sdk's code: a short packet
    /* r147 (04-6): realloc exacto al tamano pedido: tamanos guest
     * crecientes de 1 en 1 copiaban el buffer en cada decode.
     * Crecimiento geometrico hasta la cota de 1 MiB. */
    if (in_cap < in_size) { size_t nc = in_cap ? in_cap : 4096; while (nc < in_size) nc *= 2; uint8_t *g = realloc(in_copy, nc); if (!g) return 4; in_copy = g; in_cap = nc; }
    if (out_cap_alloc < out_cap) { size_t nc = out_cap_alloc ? out_cap_alloc : 4096; while (nc < out_cap) nc *= 2; int16_t *g = realloc(out_host, nc); if (!g) return 4; out_host = g; out_cap_alloc = nc; }
    if (plat_mem_read((uint64_t)(uintptr_t)in, in_copy, in_size)) return 6;
    { size_t z = 0; int zi = 0;
      if ((consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &z, sizeof z)) ||
          (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &zi, sizeof zi))) return 4; }
    pthread_rwlock_rdlock(&g_opus_rw);   /* r127 (04-3) */
    popus *p = popus_of(hw);
    if (p) {   // Nintendo's packet header (big-endian payload size, final range), then the packet, as the sdk's DecodeOpusInterleaved takes it
        uint32_t n = (uint32_t)in_copy[0] << 24 | in_copy[1] << 16 | in_copy[2] << 8 | in_copy[3];
        rate = p->rate; ch = p->ch;
        int ok = n <= in_size - 8 && n <= INT32_MAX && ch > 0 && ch <= 8 && out_cap / 2 / (size_t)ch <= INT32_MAX;
        int got = ok ? g_po.dec(p->st, in_copy + 8, (int32_t)n, out_host, (int)(out_cap / 2 / (size_t)ch), 0) : -1;
        r = !ok ? 6 : got < 0 ? 4 : 0;   // the sdk's codes: 6 a short packet, 4 a decode error
        if (!r) { consumed_v = 8 + (size_t)n; samples_v = got; }
    } else if (popus_on()) {   // a decoder whose initialization failed: a decode error, not a call on no state
        r = 4;
    } else {
        int (*f)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec21DecodeOpusInterleavedEPNS0_15OpusDecoderTypeEPmPiPsmPKvm");
        void *st = opus_sdk_get(hw, 1);   /* r220 (04-1) */
        if (st) {
            int (*fr)(const void *) = opus_fn0("_ZN2nn5codec24GetOpusDecoderSampleRateEPKNS0_15OpusDecoderTypeE");
            int (*fc)(const void *) = opus_fn0("_ZN2nn5codec26GetOpusDecoderChannelCountEPKNS0_15OpusDecoderTypeE");
            rate = fr(st); ch = fc(st);
            r = f(st, &consumed_v, &samples_v, out_host, out_cap, in_copy, in_size);
        } else r = 4;
    }
    pthread_rwlock_unlock(&g_opus_rw);
    size_t pcm = 0;
    if (!r) {
        if (samples_v < 0 || ch <= 0 || ch > 8 || consumed_v > in_size ||
            (uint64_t)(uint32_t)samples_v * (uint64_t)ch * 2 > out_cap) r = 4;
        else pcm = (size_t)samples_v * (size_t)ch * 2;
    }
    if (!r && ((pcm && plat_mem_write((uint64_t)(uintptr_t)out, out_host, pcm)) ||
               (consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &consumed_v, sizeof consumed_v)) ||
               (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &samples_v, sizeof samples_v)))) r = 4;
    {   // every 2000 packets, the packets' coded bandwidth (TOC byte after the 8-byte packet header), failures and output, to tell a band-limited encode from a decode that loses the top
        static _Atomic uint64_t bw[5], n, bad, smp; static const char *nm[5] = {"narrowband", "mediumband", "wideband", "superwideband", "fullband"};
        if (in_size > 8) { unsigned c = in_copy[8] >> 3; int k = c < 12 ? c / 4 : c < 16 ? 3 + (c >= 14) : c < 20 ? 0 : c < 24 ? 2 : c < 28 ? 3 : 4; atomic_fetch_add(&bw[k], 1); }
        if (r) atomic_fetch_add(&bad, 1); else if (samples_v > 0) atomic_fetch_add(&smp, (uint64_t)samples_v);
        {   /* r125 (04-8): df/on planos entre hilos de decode y un
             * fopen fallido en silencio. Una sola apertura, con mutex
             * tambien para escribir (fwrite entrelazado corrompia). */
            static FILE *df; static _Atomic int on = -1; static pthread_mutex_t dmu = PTHREAD_MUTEX_INITIALIZER;
            if (atomic_load_explicit(&on, memory_order_acquire) < 0) {
                pthread_mutex_lock(&dmu);
                if (atomic_load_explicit(&on, memory_order_relaxed) < 0) {
                    const char *e = getenv("DM_OPUS_DUMP");   /* r143 (04-9): ruta recortada, solo-espacios = no puesto */
                    if (e && strnlen(e, 1281) > 1280) e = NULL;   /* r198 (04-5): idem por una ruta de <1024; sin dump, como la demasiado larga de abajo */
                    static char e_path[1024];
                    if (e) { while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r153 (04-7): CRLF de cabeza */ size_t en = strlen(e); while (en && (e[en-1] == ' ' || e[en-1] == '\t' || e[en-1] == '\r' || e[en-1] == '\n')) en--; if (!en || en >= sizeof e_path) e = NULL; else { memcpy(e_path, e, en); e_path[en] = 0; e = e_path; } }
                    /* r128 (04-8): fopen seguia un symlink plantado y
                     * truncaba su destino, como el TSV/memdump de r127. */
                    int dfd = e && *e ? open(e, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644)   /* r174 (04-1): un FIFO como DM_OPUS_DUMP colgaba el primer decode bajo dmu sin lector */ : -1;
                    df = dfd >= 0 ? fdopen(dfd, "wb") : NULL;
                    if (!df && dfd >= 0) close(dfd);
                    if (e && *e && !df) LOG("[RED] codec: DM_OPUS_DUMP cannot be opened; no dump is written");
                    atomic_store_explicit(&on, df != NULL, memory_order_release);
                }
                pthread_mutex_unlock(&dmu);
            }
            if (atomic_load_explicit(&on, memory_order_acquire) > 0 && !r && samples_v > 0 && in_size <= INT32_MAX) {
                int32_t h[5] = {rate, ch, (int32_t)in_size, samples_v, 0}; uint64_t id = (uint64_t)(uintptr_t)hw;
                if (h[1] > 0) { pthread_mutex_lock(&dmu);
                    /* r128 (04-8): fwrite sin comprobar: un dump corto
                     * o corrupto se seguia escribiendo como si nada.
                     * Fallo = dump apagado en rojo. */
                    int wok = df && fwrite("OPKT", 1, 4, df) == 4 && fwrite(&id, 8, 1, df) == 1 && fwrite(h, 4, 5, df) == 5 &&
                              fwrite(in_copy, 1, in_size, df) == in_size &&
                              fwrite(out_host, 2, (size_t)samples_v * (size_t)h[1], df) == (size_t)samples_v * (size_t)h[1] &&
                              fflush(df) == 0;
                    if (!wok && df) { LOG("[RED] codec: DM_OPUS_DUMP write failed; the dump is off"); fclose(df); df = NULL; atomic_store_explicit(&on, 0, memory_order_release); }
                    pthread_mutex_unlock(&dmu); }
            }
        }
        if (atomic_fetch_add(&n, 1) % 2000 == 1999) LOG("codec: Opus packets %llu: %s %llu, %s %llu, %s %llu, %s %llu, %s %llu; failed %llu; %llu samples a channel out", (unsigned long long)atomic_load(&n),
            nm[0], (unsigned long long)bw[0], nm[1], (unsigned long long)bw[1], nm[2], (unsigned long long)bw[2], nm[3], (unsigned long long)bw[3], nm[4], (unsigned long long)bw[4], (unsigned long long)bad, (unsigned long long)smp);
    }
    return r;
}

// nn::codec::HardwareOpusMultiStreamDecoder (Hyrule Warriors: Age of Calamity, SDK 9.6.0: its sound streams are multi-stream Opus): the same swap as HardwareOpusDecoder above.
// Both classes implement one interface: their 12 vtable slots match one by one (destructor×2, GetWorkBufferSize, IsInitialized, Initialize, Finalize, GetSampleRate, GetChannelCount,
// GetTotalStreamCount, GetStereoStreamCount, Reset, DecodeInterleaved); the hardware object is 0x48 bytes, the software one 0x38. Both destructors are a bare ret.
// Without it the game's KIDS resource loader never finished the first sound stream (asset/data/0x272c6efb.file) and the main thread waited for it forever (main+0x8d9bc8)
HLE_FORCE("_ZN2nn5codec30HardwareOpusMultiStreamDecoderC1Ei", "hwopus service; replaced by the SDK software OpusMultiStreamDecoder (same virtual interface)",
          void, h_codec_HwOpusMsCtor, void *self, int option) {
    (void)option;
    if (!self) { static _Atomic int said_null; if (!atomic_exchange_explicit(&said_null, 1, memory_order_relaxed)) LOG("[RED] HardwareOpusMultiStreamDecoder constructor with no object: nothing constructed"); return; }   /* r227 (04-5): gemelo del ctor simple r160, self nulo llegaba al ctor guest */
    void (*f)(void *) = opus_fn("_ZN2nn5codec22OpusMultiStreamDecoderC1Ev"); f(self);
}
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderWorkBufferSizeEiiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusMsWorkSize,
          int rate, int ch, int streams, int stereo) {
    size_t (*f)(int, int, int, int) = opus_fn0("_ZN2nn5codec39GetOpusMultiStreamDecoderWorkBufferSizeEiiii"); return f(rate, ch, streams, stereo);
}

// The C interface to the hardware multi-stream decoder (Unicorn Overlord, SDK 16.2.4: CRI's Opus streams; GetHardwareOpusMultiStreamDecoderWorkBufferSize opened hwopus and the
// game aborted in sm::Initialize at nnMain). The same swap as the single-stream C interface above: software state per game decoder object, the work buffer sized for the software decoder.
// The software OpusMultiStreamDecoderType is 0x28 bytes (InitializeOpusMultiStreamDecoder writes up to +0x24), well inside SOFT_OPUS_STATE.
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderWorkBufferSizeEiiiii", "hwopus service; work buffer computed for the software decoder", size_t, h_codec_HwOpusMsWorkSize5,
          int rate, int ch, int streams, int stereo, int option) {
    (void)option; size_t (*f)(int, int, int, int) = opus_fn0("_ZN2nn5codec39GetOpusMultiStreamDecoderWorkBufferSizeEiiii"); return f(rate, ch, streams, stereo);
}
/* r128 (04-1): el multistream no recibio el tratamiento del simple
 * en r127: Decode pasaba consumed/samples/out/in guest tal cual al
 * SDK (un in/out corto o exagerado leia/escribia fuera) e
 * Init/Finalize/Reset/Rate/Ch usaban el estado de objmap sin lock
 * (un Finalize concurrente lo liberaba bajo un decode en curso).
 * Mismo rwlock g_opus_rw que el simple (decode/rate/ch/total/stereo
 * en lectura, init/fini/reset en escritura) y mismo decode acotado:
 * snapshot de in, decode a host, entrega acotada de PCM y outs. */
HLE_FORCE("_ZN2nn5codec40InitializeHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeEiiiiPKhPvmi", "hwopus service; replaced by the software OpusMultiStreamDecoder",
          int, h_codec_HwOpusMsInit, void *hw, int rate, int ch, int streams, int stereo, const uint8_t *mapping, void *buf, size_t size, int option) {
    (void)option; int (*f)(void *, int, int, int, int, const uint8_t *, void *, size_t) = opus_fn("_ZN2nn5codec32InitializeOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeEiiiiPKhPvm");
    /* r128 (04-1): el mapping guest (ch bytes) se copia acotado; el
     * SDK lo leia en sitio. */
    uint8_t map_copy[255];
    if (ch < 0 || ch > (int)sizeof map_copy || (ch && (!mapping || plat_mem_read((uint64_t)(uintptr_t)mapping, map_copy, (size_t)ch)))) return 8;
    pthread_rwlock_wrlock(&g_opus_rw);   /* r128 (04-1) */
    /* r220 (04-1): popus/simple/owned en esta direccion no es un
     * estado multistream: el memset de SOFT_OPUS_STATE caia fuera
     * de la asignacion pequena. Error, como la via popus r144. */
    if (objmap_get(hw) || opus_sdk_kind(hw) == 1) { pthread_rwlock_unlock(&g_opus_rw); return 8; }
    void *s = opus_sdk_get(hw, 2);
    if (s) { void (*fin)(void *) = opus_fn("_ZN2nn5codec30FinalizeOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeE"); fin(s); memset(s, 0, SOFT_OPUS_STATE); }   // r103: re-init sin Finalize
    else { s = calloc(1, SOFT_OPUS_STATE); if (!s || !opus_sdk_put(hw, 2, s)) { free(s); pthread_rwlock_unlock(&g_opus_rw); return 8; } }
    int r = f(s, rate, ch, streams, stereo, ch ? map_copy : mapping, buf, size);
    if (r) { opus_sdk_del(hw, 2); free(s); }
    pthread_rwlock_unlock(&g_opus_rw);
    return r;
}
HLE_FORCE("_ZN2nn5codec38FinalizeHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", void, h_codec_HwOpusMsFini, void *hw) {
    void (*f)(void *) = opus_fn("_ZN2nn5codec30FinalizeOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_wrlock(&g_opus_rw);   /* r128 (04-1): espera a los decode en curso */
    void *s = opus_sdk_del(hw, 2); if (s) { f(s); free(s); }   /* r220 (04-1): solo el multistream propio */
    pthread_rwlock_unlock(&g_opus_rw);
}
HLE_FORCE("_ZN2nn5codec43GetHardwareOpusMultiStreamDecoderSampleRateEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsRate, const void *hw) {
    int (*f)(const void *) = opus_fn0("_ZN2nn5codec35GetOpusMultiStreamDecoderSampleRateEPKNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_rdlock(&g_opus_rw); void *s = opus_sdk_get(hw, 2); int v = s ? f(s) : 0; pthread_rwlock_unlock(&g_opus_rw); return v;   /* r128 (04-1) */
}
HLE_FORCE("_ZN2nn5codec45GetHardwareOpusMultiStreamDecoderChannelCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsCh, const void *hw) {
    int (*f)(const void *) = opus_fn0("_ZN2nn5codec37GetOpusMultiStreamDecoderChannelCountEPKNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_rdlock(&g_opus_rw); void *s = opus_sdk_get(hw, 2); int v = s ? f(s) : 0; pthread_rwlock_unlock(&g_opus_rw); return v;   /* r128 (04-1) */
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusMultiStreamDecoderTotalStreamCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsTotal, const void *hw) {
    int (*f)(const void *) = opus_fn0("_ZN2nn5codec41GetOpusMultiStreamDecoderTotalStreamCountEPKNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_rdlock(&g_opus_rw); void *s = opus_sdk_get(hw, 2); int v = s ? f(s) : 0; pthread_rwlock_unlock(&g_opus_rw); return v;   /* r128 (04-1) */
}
HLE_FORCE("_ZN2nn5codec50GetHardwareOpusMultiStreamDecoderStereoStreamCountEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsStereo, const void *hw) {
    int (*f)(const void *) = opus_fn0("_ZN2nn5codec42GetOpusMultiStreamDecoderStereoStreamCountEPKNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_rdlock(&g_opus_rw); void *s = opus_sdk_get(hw, 2); int v = s ? f(s) : 0; pthread_rwlock_unlock(&g_opus_rw); return v;   /* r128 (04-1) */
}
HLE_FORCE("_ZN2nn5codec35ResetHardwareOpusMultiStreamDecoderEPNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; software OpusMultiStreamDecoder", void, h_codec_HwOpusMsReset, void *hw) {
    void (*f)(void *) = opus_fn("_ZN2nn5codec27ResetOpusMultiStreamDecoderEPNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_wrlock(&g_opus_rw); void *s = opus_sdk_get(hw, 2); if (s) f(s); pthread_rwlock_unlock(&g_opus_rw);   /* r128 (04-1) */
}
HLE_FORCE_BIG("_ZN2nn5codec44DecodeOpusMultiStreamInterleavedWithHardwareEPNS0_34HardwareOpusMultiStreamDecoderTypeEPmPiPsmPKvm", "hwopus service; software OpusMultiStreamDecoder", int, h_codec_HwOpusMsDecode,
          void *hw, size_t *consumed, int *samples, int16_t *out, size_t out_size, const void *in, size_t in_size) {
    /* r128 (04-1): decode acotado como el simple de r127 (04-2). */
    enum { MS_IN_MAX = 1 << 20, MS_OUT_MAX = 1 << 20 };
    static __thread uint8_t *in_copy; static __thread size_t in_cap;
    static __thread int16_t *out_host; static __thread size_t out_cap_alloc;
    size_t consumed_v = 0; int samples_v = 0, ch = 0, r;
    size_t out_cap = out_size < MS_OUT_MAX ? out_size : MS_OUT_MAX;
    if (!in || in_size < 8 || in_size > MS_IN_MAX || !out || !out_cap) return 6;
    /* r147 (04-6): realloc exacto al tamano pedido: tamanos guest
     * crecientes de 1 en 1 copiaban el buffer en cada decode.
     * Crecimiento geometrico hasta la cota de 1 MiB. */
    if (in_cap < in_size) { size_t nc = in_cap ? in_cap : 4096; while (nc < in_size) nc *= 2; uint8_t *g = realloc(in_copy, nc); if (!g) return 4; in_copy = g; in_cap = nc; }
    if (out_cap_alloc < out_cap) { size_t nc = out_cap_alloc ? out_cap_alloc : 4096; while (nc < out_cap) nc *= 2; int16_t *g = realloc(out_host, nc); if (!g) return 4; out_host = g; out_cap_alloc = nc; }
    if (plat_mem_read((uint64_t)(uintptr_t)in, in_copy, in_size)) return 6;
    { size_t z = 0; int zi = 0;
      if ((consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &z, sizeof z)) ||
          (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &zi, sizeof zi))) return 4; }
    int (*f)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec32DecodeOpusMultiStreamInterleavedEPNS0_26OpusMultiStreamDecoderTypeEPmPiPsmPKvm");
    int (*fc)(const void *) = opus_fn0("_ZN2nn5codec37GetOpusMultiStreamDecoderChannelCountEPKNS0_26OpusMultiStreamDecoderTypeE");
    pthread_rwlock_rdlock(&g_opus_rw);   /* r128 (04-1) */
    void *s = opus_sdk_get(hw, 2);
    if (s) { ch = fc(s); r = f(s, &consumed_v, &samples_v, out_host, out_cap, in_copy, in_size); }
    else r = 4;   // r103: decode sin decoder = error, no die()
    pthread_rwlock_unlock(&g_opus_rw);
    size_t pcm = 0;
    if (!r) {
        if (samples_v < 0 || ch <= 0 || ch > 255 || consumed_v > in_size ||
            (uint64_t)(uint32_t)samples_v * (uint64_t)ch * 2 > out_cap) r = 4;
        else pcm = (size_t)samples_v * (size_t)ch * 2;
    }
    if (!r && ((pcm && plat_mem_write((uint64_t)(uintptr_t)out, out_host, pcm)) ||
               (consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &consumed_v, sizeof consumed_v)) ||
               (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &samples_v, sizeof samples_v)))) r = 4;
    return r;
}
// The hardware's decode time of the last frame (nn::TimeSpan); the software decoder runs inline on the caller's thread, so none is reported
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusMultiStreamDecoderProcessingTimeEPKNS0_34HardwareOpusMultiStreamDecoderTypeE", "hwopus service; no hardware decode time", int64_t, h_codec_HwOpusMsTime, const void *hw) {
    (void)hw; return 0;
}

// ---------- SDK 21's hardware Opus decoder manager (Xenoblade Chronicles 2's Switch 2 Edition, SDK 21.4.4) ----------
// The asynchronous interface over hwopus: a manager (the game's 0x18-byte HardwareOpusDecoderManagerType, with a system event) owns decoders (0x30-byte HardwareOpusDecoderType each)
// and a pool of I/O buffers. The game enqueues one packet per call (Nintendo's 8-byte header, big-endian size and final range, then the packet: what DecodeOpusInterleaved takes),
// calls ExecuteHardwareOpusDecoderDecoding on each manager once per audio frame, then dequeues each finished frame (960 samples a channel at 48 kHz) and reads the request counts
// (main+0xad2810, main+0xad2e80, main+0xad3140). Host: Execute decodes every waiting packet with the sdk's software OpusDecoder on the caller's thread and signals the event, so a request is
// waiting until Execute, never executing, and completed until dequeued; each holds one I/O buffer from Enqueue to Dequeue. The game tells an initialized manager by its first word
// (main+0xad2828), so that holds the host state. Without these the SDK opened hwopus itself and aborted with 0xe15 (sdk+0x323180, under GetHardwareOpusDecoderManagerWorkBufferSize)
#define OPUS_MAX_PACKET 0x1800                 // header + packet: a 20 ms frame of at most 6 streams' bytes is far below it
#define OPUS_MAX_PCM (960 * 2 * 2 * 3)         // a frame of up to 60 ms, stereo, 16-bit
typedef struct opus_req { struct opus_req *next; size_t n; int samples; uint8_t data[]; } opus_req;   // a waiting packet, then (decoded) its PCM
typedef struct opus_mgr opus_mgr;
typedef struct opus_dec { const void *gd; struct opus_dec *next_all; opus_mgr *m; void *soft; void *work; int ch; opus_req *wait, *wait_tail, *done, *done_tail; int nwait, ndone; int dead; uint64_t gen; pthread_mutex_t dec_mu;   /* gen: sube en Reset (r128 04-4) */ } opus_dec;   /* r112: dead = finalized (tombstone, no se libera); r128 (04-4): dec_mu serializa decode/Reset del decoder fuera del lock del manager */
struct opus_mgr { pthread_mutex_t lock; void *event; int io_total, io_used, ndec, cap, dead; opus_dec **dec; struct opus_mgr *next_reg; };   // dead: finalized (r85); next_reg: registro host (r128 04-2)
/* r118 (04-2): la primera palabra del manager y los outs
 * consumed/samples se leian/escribian guest en sitio, y el paquete
 * y el PCM se copiaban con memcpy directo. Copias acotadas. */
/* r128 (04-2): la primera palabra guest se creia un opus_mgr* host
 * sin validar: un guest que sobrescribiera su manager (o pasara otro
 * objeto) hacia que el host bloqueara y desreferenciara una direccion
 * arbitraria (tambien el old del re-Initialize). Registro host de
 * managers creados por MgrInit (tombstones, nunca se liberan): la
 * palabra guest solo vale si es uno de ellos. */
static pthread_mutex_t g_mgr_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static opus_mgr *g_mgr_reg; static int g_mgr_reg_n;   /* r262 (04-1): registro de tumbas con cuota */
static opus_mgr *opus_mgr_read(const void *gm) {
    opus_mgr *m = NULL;
    if (!gm || plat_mem_read((uint64_t)(uintptr_t)gm, &m, sizeof m) || !m) return NULL;
    pthread_mutex_lock(&g_mgr_reg_mu);
    opus_mgr *r = g_mgr_reg; while (r && r != m) r = r->next_reg;
    pthread_mutex_unlock(&g_mgr_reg_mu);
    if (!r) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] codec: Opus manager %p holds a word that is not a host manager: refused", gm); }
    return r;
}
static int opus_mgr_write(void *gm, opus_mgr *m) { return gm && !plat_mem_write((uint64_t)(uintptr_t)gm, &m, sizeof m); }
static opus_mgr *opus_mgr_of(const void *gm) { return opus_mgr_read(gm); }   /* r144 (04-5): manager forjado/sin inicializar: NULL y el llamante responde error, no die() */
// A manager's decoders are listed here by the game's object, apart from objmap: FinalizeHardwareOpusDecoder and ResetHardwareOpusDecoder serve both interfaces, and objmap's
// entry of a decoder of the older interface is the software OpusDecoderType itself (work buffer at +0 and +8, its size at +0x10), which read as an opus_dec looked like one with
// a manager. Its Reset then locked a "mutex" inside the game's libopus state and reset the work buffer as a decoder: Ocarina of Time's sound streams decoded to silence (0.3.12)
static pthread_mutex_t g_mdec_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_mdec_init_lock = PTHREAD_MUTEX_INITIALIZER;   /* r112: serializa DecInit (duplicado/dead) */
static opus_dec *g_mdecs;
static opus_dec *opus_mdec_find(const void *gd, int take) {
    pthread_mutex_lock(&g_mdec_lock);
    opus_dec **pp = &g_mdecs; while (*pp && (*pp)->gd != gd) pp = &(*pp)->next_all;
    opus_dec *d = *pp; if (d && take) *pp = d->next_all;
    pthread_mutex_unlock(&g_mdec_lock);
    return d;
}
static opus_dec *opus_dec_of(const void *gd) { return opus_mdec_find(gd, 0); }   /* r144 (04-5): idem */
static void opus_free_list(opus_req *r) { while (r) { opus_req *n = r->next; free(r); r = n; } }

HLE_FORCE("_ZN2nn5codec43GetHardwareOpusDecoderManagerWorkBufferSizeEiiNS_8TimeSpanEii", "hwopus service; the host keeps the manager's state, the work buffer is not used",
          size_t, h_codec_HwOpusMgrWorkSize, int rate, int ch, int64_t frame, int decoders, int io) {
    (void)rate; (void)ch; (void)frame; (void)decoders; (void)io; return 0x1000;
}
HLE_FORCE("_ZN2nn5codec36InitializeHardwareOpusDecoderManagerEPNS0_30HardwareOpusDecoderManagerTypeEPNS_2os15SystemEventTypeEiiNS_8TimeSpanEiiPvm",
          "hwopus service; decoded by the software OpusDecoder in ExecuteHardwareOpusDecoderDecoding", int, h_codec_HwOpusMgrInit,
          void *gm, void *event, int rate, int ch, int64_t frame, int decoders, int io, void *buf, size_t size) {
    (void)rate; (void)ch; (void)frame; (void)buf; (void)size;
    if (!gm) return 8;
    /* r145 (04-9): OOM al inicializar era die() guest; error 8 como
     * el resto de rechazos de esta interfaz. La tabla se reserva
     * antes de registrar el manager: registrado y liberado seria un
     * puntero colgando en la lista de validacion. */
    opus_mgr *m = calloc(1, sizeof *m); if (!m) return 8;
    /* r262 (04-1): io era la cuota de peticiones encoladas y no tenia
     * tope (io=INT_MAX: paquetes de ~11 KiB sin fin por manager); los
     * decoders crecian luego hasta mas de un millon pese al tope
     * inicial de 4096, y cada manager es una tumba nunca liberada.
     * Cuotas del host, holgadas frente a un juego real. */
    pthread_mutex_init(&m->lock, NULL); m->event = event; m->io_total = io > 4096 ? 4096 : io > 0 ? io : 0; m->cap = decoders > 0 && decoders <= 4096 ? decoders : 1;
    if (!(m->dec = calloc((size_t)m->cap, sizeof *m->dec))) { pthread_mutex_destroy(&m->lock); free(m); return 8; }
    pthread_mutex_lock(&g_mgr_reg_mu);
    if (g_mgr_reg_n >= 1024) { pthread_mutex_unlock(&g_mgr_reg_mu); pthread_mutex_destroy(&m->lock); free(m->dec); free(m); return 8; }   /* r262 (04-1) */
    m->next_reg = g_mgr_reg; g_mgr_reg = m; g_mgr_reg_n++; pthread_mutex_unlock(&g_mgr_reg_mu);   /* r128 (04-2): registrado antes de publicar la palabra guest */
    /* r244 (04-1): sin vinculo el manager nacia con exito y su
     * evento no se senalaba nunca; error 8 como el resto de
     * rechazos, manager muerto y el anterior intacto. */
    if (event && !hle_bind_system_event(event, 1)) { pthread_mutex_lock(&m->lock); m->dead = 1; pthread_mutex_unlock(&m->lock); return 8; }   // the SDK creates it; the game destroys it after FinalizeHardwareOpusDecoderManager (main+0xad27c4)
    /* r118 (04-2): re-Initialize sin Finalize sobrescribia el
     * puntero y el manager anterior quedaba vivo (sus decoders lo
     * referencian): se marca dead como en Finalize (r85). */
    opus_mgr *old = opus_mgr_read(gm);
    if (old) { pthread_mutex_lock(&old->lock); old->dead = 1; pthread_mutex_unlock(&old->lock); }
    if (!opus_mgr_write(gm, m)) { pthread_mutex_lock(&m->lock); m->dead = 1; pthread_mutex_unlock(&m->lock); return 8; }
    return 0;
}
HLE_FORCE("_ZN2nn5codec34FinalizeHardwareOpusDecoderManagerEPNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", void, h_codec_HwOpusMgrFini, void *gm) {
    opus_mgr *m = opus_mgr_read(gm); if (!m) return;   /* r118 (04-2) */
    // r85: this freed the manager and destroyed its mutex while another guest
    // thread could already hold `m` (Enqueue/Execute/Dequeue/counts capture it
    // before locking): use-after-free on a destroyed mutex. Tombstone it
    // instead: mark dead under the lock and leak the small state (bounded by
    // managers created); every entry point below refuses a dead manager.
    pthread_mutex_lock(&m->lock);
    m->dead = 1;
    pthread_mutex_unlock(&m->lock);
    (void)opus_mgr_write(gm, NULL);   /* r118 (04-2) */
}
HLE_FORCE("_ZN2nn5codec46GetHardwareOpusDecoderManagerFreeIoBufferCountEPKNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; host manager state", int, h_codec_HwOpusMgrFreeIo, const void *gm) {
    opus_mgr *m = opus_mgr_of(gm); if (!m) return 0; pthread_mutex_lock(&m->lock); int n = m->dead ? 0 : m->io_total - m->io_used; pthread_mutex_unlock(&m->lock); return n;   /* r144 (04-5) */
}
HLE_FORCE("_ZN2nn5codec29InitializeHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEiiNS_8TimeSpanEPNS0_30HardwareOpusDecoderManagerTypeE",
          "hwopus service; replaced by the software OpusDecoder (manager form)", int, h_codec_HwOpusMgrDecInit, void *gd, int rate, int ch, int64_t frame, void *gm) {
    (void)frame;
    if (!gd) return 8;   /* r112 */
    pthread_mutex_lock(&g_mdec_init_lock);   /* r112: dos DecInit del mismo gd pasaban el chequeo de duplicado a la vez */
    opus_mgr *m = opus_mgr_of(gm);
    if (!m) { pthread_mutex_unlock(&g_mdec_init_lock); return 8; }   /* r144 (04-5) */
    size_t (*wsize)(int, int) = opus_fn0("_ZN2nn5codec28GetOpusDecoderWorkBufferSizeEii");
    int (*init)(void *, int, int, void *, size_t) = opus_fn("_ZN2nn5codec21InitializeOpusDecoderEPNS0_15OpusDecoderTypeEiiPvm");
    { opus_dec *old = opus_mdec_find(gd, 0);
      if (old && !old->dead) { pthread_mutex_unlock(&g_mdec_init_lock); return 8; }   /* r144 (04-5): doble init guest: error, no die() */
      if (old) opus_mdec_find(gd, 1); }   /* r112: reuso tras Finalize: fuera el tombstone de la lista (sigue vivo en memoria para quien lo capturo) */
    opus_dec *d = calloc(1, sizeof *d); if (!d) { pthread_mutex_unlock(&g_mdec_init_lock); return 8; }   /* r145 (04-9) */
    { pthread_mutexattr_t at; pthread_mutexattr_init(&at); pthread_mutexattr_settype(&at, PTHREAD_MUTEX_RECURSIVE);
      pthread_mutex_init(&d->dec_mu, &at); pthread_mutexattr_destroy(&at); }   /* r128 (04-4): recursivo: un decode guest que reentra en Execute no se autobloquea */
    size_t ws = wsize(rate, ch);
    if (!(d->soft = calloc(1, SOFT_OPUS_STATE)) || !(d->work = calloc(1, ws ? ws : 1))) {
        free(d->work); free(d->soft); pthread_mutex_destroy(&d->dec_mu); free(d);
        pthread_mutex_unlock(&g_mdec_init_lock); return 8;   /* r145 (04-9) */
    }
    int r = init(d->soft, rate, ch, d->work, ws);
    if (r) { free(d->work); free(d->soft); free(d); pthread_mutex_unlock(&g_mdec_init_lock); return r; }
    d->m = m; d->ch = ch; d->gd = gd;
    pthread_mutex_lock(&m->lock);
    if (m->dead) { pthread_mutex_unlock(&m->lock); free(d->work); free(d->soft); free(d); pthread_mutex_unlock(&g_mdec_init_lock); return 8; }   /* r112: decoder en un manager finalizado */
    if (m->ndec == m->cap) { if (m->cap >= 4096) { pthread_mutex_unlock(&m->lock); free(d->work); free(d->soft); free(d); pthread_mutex_unlock(&g_mdec_init_lock); return 8; }   /* r144 (04-5); r262 (04-1): el crecimiento no pasa la cuota inicial */
        opus_dec **nd = realloc(m->dec, (size_t)m->cap * 2 * sizeof *nd); if (!nd) { pthread_mutex_unlock(&m->lock); free(d->work); free(d->soft); free(d); pthread_mutex_unlock(&g_mdec_init_lock); return 8; } m->cap *= 2; m->dec = nd; }
    m->dec[m->ndec++] = d;
    pthread_mutex_unlock(&m->lock);
    pthread_mutex_lock(&g_mdec_lock); d->next_all = g_mdecs; g_mdecs = d; pthread_mutex_unlock(&g_mdec_lock);
    pthread_mutex_unlock(&g_mdec_init_lock);
    return 0;
}
static void opus_dec_clear(opus_dec *d) {   // under the manager's lock: every request of the decoder dropped, its I/O buffers back to the pool
    if (d->m) d->m->io_used -= d->nwait + d->ndone;
    opus_free_list(d->wait); opus_free_list(d->done);
    d->wait = d->wait_tail = d->done = d->done_tail = NULL; d->nwait = d->ndone = 0;
}
// FinalizeHardwareOpusDecoder and ResetHardwareOpusDecoder are the hooks above (the older C interface): both look for a manager's decoder first; 0 = not one, the older interface's
static int opus_mgr_dec_fini(void *gd) {
    opus_dec *d = opus_mdec_find(gd, 0); if (!d) return 0;
    /* r112: liberaba d/soft/work mientras otro hilo que ya habia
     * capturado d (Reset/Enqueue/Dequeue/counts) esperaba el lock del
     * manager y luego lo usaba: UAF. Tombstone como el manager (r85):
     * dead bajo el lock, fuera de la lista del manager, y el estado
     * se filtra (acotado por decoders finalizados); quien capturo d
     * ve dead y no toca el decoder. Queda en g_mdecs para que un
     * Reset/Enqueue posterior se reconozca como de este decoder. */
    opus_mgr *m = d->m;
    if (m) {
        pthread_mutex_lock(&m->lock);
        if (d->dead) { pthread_mutex_unlock(&m->lock); return 1; }
        d->dead = 1; opus_dec_clear(d);
        for (int i = 0; i < m->ndec; i++) if (m->dec[i] == d) { m->dec[i] = m->dec[--m->ndec]; break; }
        pthread_mutex_unlock(&m->lock);
    } else if (!d->dead) { d->dead = 1; opus_dec_clear(d); }
    return 1;
}
static int opus_mgr_dec_reset(void *gd) {
    opus_dec *d = opus_mdec_find(gd, 0); if (!d) return 0;
    void (*reset)(void *) = opus_fn("_ZN2nn5codec16ResetOpusDecoderEPNS0_15OpusDecoderTypeE");
    /* r128 (04-4): Execute decodifica fuera del lock del manager con
     * dec_mu tomado; Reset toma dec_mu antes que el del manager (el
     * orden de Execute al reinsertar) y espera al decode en curso en
     * vez de resetear el estado bajo el. */
    pthread_mutex_lock(&d->dec_mu);
    if (d->m) pthread_mutex_lock(&d->m->lock);
    if (!d->dead) { d->gen++; opus_dec_clear(d); reset(d->soft); }   /* r112; r128 (04-4): la tanda que Execute tenga desprendida ya no se reinserta */
    if (d->m) pthread_mutex_unlock(&d->m->lock);
    pthread_mutex_unlock(&d->dec_mu);
    return 1;
}
HLE_FORCE_BIG("_ZN2nn5codec36EnqueueOpusDataToHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEPmPKvm", "hwopus service; queued for ExecuteHardwareOpusDecoderDecoding", int, h_codec_HwOpusEnqueue,   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
          void *gd, size_t *consumed, const void *in, size_t in_size) {
    opus_dec *d = opus_dec_of(gd); if (!d) return 0x3a6f; opus_mgr *m = d->m;   /* r144 (04-5) */
    size_t zero = 0;
    if (consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &zero, sizeof zero)) return 0x3a6f;   /* r118 (04-2) */
    if (!m) return 0x3a6f;   // the manager was finalized
    if (!in || in_size < 8 || in_size > OPUS_MAX_PACKET) { CODEC_LOG("[RED] codec: Opus packet of %zu bytes enqueued", in_size);   /* r162 (04-9): logs opus por llamada guest sin acotar */ return 0x3a6f; }
    /* r118 (04-2): el paquete se copiaba en sitio antes de saber si
     * la peticion se aceptaba: incluso una rechazada leia guest en
     * sitio. Primero estado/capacidad, luego copia acotada, y
     * revalidar bajo el lock al encolar. */
    pthread_mutex_lock(&m->lock);
    int refuse = m->dead || d->dead || m->io_used >= m->io_total;
    pthread_mutex_unlock(&m->lock);
    if (refuse) return 0x3a6f;
    opus_req *r = malloc(sizeof *r + (in_size > OPUS_MAX_PCM ? in_size : OPUS_MAX_PCM)); if (!r) return 0x3a6f;   /* r145 (04-9): paquete guest sin memoria = error, no die() */
    r->next = NULL; r->n = in_size; r->samples = 0;
    if (plat_mem_read((uint64_t)(uintptr_t)in, r->data, in_size)) { free(r); CODEC_LOG("[RED] codec: Opus packet of %zu bytes at %p is not readable", in_size, in); return 0x3a6f; }
    pthread_mutex_lock(&m->lock);
    if (m->dead || d->dead || m->io_used >= m->io_total) { pthread_mutex_unlock(&m->lock); free(r); return 0x3a6f; }   /* r112 */   // no free I/O buffer: the game checks the count first (main+0xad2ec4); dead: r85
    m->io_used++; d->nwait++;
    if (d->wait_tail) d->wait_tail->next = r; else d->wait = r;
    d->wait_tail = r;
    pthread_mutex_unlock(&m->lock);
    if (consumed && plat_mem_write((uint64_t)(uintptr_t)consumed, &in_size, sizeof in_size)) return 0x3a6f;   /* r118 (04-2) */
    return 0;
}
HLE_FORCE_BIG("_ZN2nn5codec34ExecuteHardwareOpusDecoderDecodingEPNS0_30HardwareOpusDecoderManagerTypeE", "hwopus service; the software OpusDecoder decodes the waiting packets here",   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
          int, h_codec_HwOpusExecute, void *gm) {
    opus_mgr *m = opus_mgr_of(gm); if (!m) return 0x3a6f;   /* r144 (04-5) */
    int (*dec)(void *, size_t *, int *, int16_t *, size_t, const void *, size_t) = opus_fn("_ZN2nn5codec21DecodeOpusInterleavedEPNS0_15OpusDecoderTypeEPmPiPsmPKvm");
    int any = 0;
    /* r128 (04-4): se decodificaba codigo guest (el decoder del SDK)
     * con m->lock tomado, paquete a paquete: si reentraba en
     * Enqueue/Dequeue/Finalize/Reset del mismo manager, deadlock
     * sobre un mutex no recursivo, y todo el manager esperaba a la
     * tanda entera. Ahora: foto de decoders bajo lock; por decoder,
     * dec_mu (serializa decode/Reset de ese decoder), sacar su cola
     * wait bajo m->lock, decodificar fuera, y reinsertar en done
     * revalidando dead del decoder y del manager (si murieron
     * entretanto, los paquetes se liberan y sus I/O buffers vuelven
     * a la cuenta). Enqueue/Dequeue/counts ya no esperan al decode. */
    pthread_mutex_lock(&m->lock);
    if (m->dead) { pthread_mutex_unlock(&m->lock); return 0x3a6f; }   // r85
    int ndec = m->ndec;
    opus_dec **decs = malloc((size_t)(ndec ? ndec : 1) * sizeof *decs);
    if (!decs) { pthread_mutex_unlock(&m->lock); return 0x3a6f; }   /* r145 (04-9) */
    memcpy(decs, m->dec, (size_t)ndec * sizeof *decs);
    pthread_mutex_unlock(&m->lock);
    for (int i = 0; i < ndec; i++) {
        opus_dec *d = decs[i];
        pthread_mutex_lock(&d->dec_mu);
        pthread_mutex_lock(&m->lock);
        opus_req *list = NULL, *list_tail = NULL; int nlist = 0; uint64_t gen = d->gen;
        if (!m->dead && !d->dead) { list = d->wait; list_tail = d->wait_tail; nlist = d->nwait; d->wait = d->wait_tail = NULL; d->nwait = 0; }
        pthread_mutex_unlock(&m->lock);
        for (opus_req *r = list; r; r = r->next) {
            uint8_t pkt[OPUS_MAX_PACKET]; size_t n = r->n, used = 0; int samples = 0; memcpy(pkt, r->data, n);
            int res = dec(d->soft, &used, &samples, (int16_t *)r->data, OPUS_MAX_PCM, pkt, n);
            if (res || samples <= 0 || d->ch <= 0 || (size_t)samples * (size_t)d->ch * 2 > OPUS_MAX_PCM) {   // a frame the decoder refuses still completes, as silence of a 20 ms frame, so the game's stream stays in step
                static _Atomic unsigned nred; if (atomic_load(&nred) < 4 && atomic_fetch_add(&nred, 1) < 4)   /* r170 (04-1): sin carga previa el int envolvia (UB) y reabria el log */ LOG("[RED] codec: software Opus decode of a %zu-byte packet failed (%#x), silence instead", n, res);
                samples = d->ch > 0 && 960 * (size_t)d->ch * 2 <= OPUS_MAX_PCM ? 960 : 0;
                if (samples) memset(r->data, 0, (size_t)samples * d->ch * 2);
            }
            r->samples = samples; r->n = samples > 0 && d->ch > 0 ? (size_t)samples * d->ch * 2 : 0;
        }
        if (list) {
            pthread_mutex_lock(&m->lock);
            if (m->dead || d->dead || d->gen != gen) {   /* r128 (04-4): murio o se reseteo decodificando: fuera paquetes y su cuenta de I/O */
                pthread_mutex_unlock(&m->lock);
                opus_free_list(list);
                pthread_mutex_lock(&m->lock); m->io_used -= nlist; pthread_mutex_unlock(&m->lock);
            } else {
                if (d->done_tail) d->done_tail->next = list; else d->done = list;
                d->done_tail = list_tail; d->ndone += nlist; any = 1;
                pthread_mutex_unlock(&m->lock);
            }
        }
        pthread_mutex_unlock(&d->dec_mu);
    }
    free(decs);
    if (any) hle_signal_system_event_binding(hle_system_event_binding(m->event));
    return 0;
}
HLE_FORCE_BIG("_ZN2nn5codec48DequeuePcmInterleavedDataFromHardwareOpusDecoderEPNS0_23HardwareOpusDecoderTypeEPiPsm", "hwopus service; frames the software OpusDecoder decoded",   // on the big host stack (logging; The Witcher 3 calls it from a thread with a 4 KB stack)
          int, h_codec_HwOpusDequeue, void *gd, int *samples, int16_t *out, size_t out_size) {
    opus_dec *d = opus_dec_of(gd); if (!d) return 0x3a6f; opus_mgr *m = d->m;   /* r144 (04-5) */
    int zero = 0;
    if (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &zero, sizeof zero)) return 0x3a6f;   /* r118 (04-2) */
    if (!m) return 0x3a6f;
    pthread_mutex_lock(&m->lock);
    if (m->dead || d->dead) { pthread_mutex_unlock(&m->lock); return 0x3a6f; }   // r85, r112
    opus_req *r = d->done;
    if (!r) { pthread_mutex_unlock(&m->lock); return 0x3a6f; }   // nothing completed: the game dequeues only as many as the completed count (main+0xad31ac)
    if (!out || r->n > out_size) { pthread_mutex_unlock(&m->lock); CODEC_LOG("[RED] codec: a %zu-byte Opus frame for a %zu-byte buffer", r->n, out_size); return 0x3a6f; }
    /* r118 (04-2): la trama se retiraba de done y se soltaba el
     * lock antes del memcpy guest en sitio: si out no era
     * escribible tumbaba el host y la trama ya estaba consumida.
     * Entregar PCM y samples acotados (bajo el lock, sin codigo
     * guest) y solo entonces retirar la peticion. */
    if ((r->n && plat_mem_write((uint64_t)(uintptr_t)out, r->data, r->n)) ||
        (samples && plat_mem_write((uint64_t)(uintptr_t)samples, &r->samples, sizeof r->samples))) {
        pthread_mutex_unlock(&m->lock);
        CODEC_LOG("[RED] codec: a %zu-byte Opus frame cannot be delivered to %p: kept for a later dequeue", r->n, (void *)out);
        return 0x3a6f;
    }
    d->done = r->next; if (!d->done) d->done_tail = NULL; d->ndone--; m->io_used--;
    pthread_mutex_unlock(&m->lock);
    free(r);
    return 0;
}
static int opus_count(const void *gd, int which) {
    opus_dec *d = opus_dec_of(gd); if (!d || !d->m) return 0;   /* r144 (04-5) */
    pthread_mutex_lock(&d->m->lock); int n = d->m->dead || d->dead ? 0 : which == 0 ? d->nwait : which == 2 ? d->ndone : 0; pthread_mutex_unlock(&d->m->lock);   /* r112 */
    return n;
}
HLE_FORCE("_ZN2nn5codec47GetHardwareOpusDecoderWaitingDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; packets not yet decoded", int, h_codec_HwOpusWaiting, const void *gd) {
    return opus_count(gd, 0);
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusDecoderExecutingDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; Execute decodes synchronously, none run in the background",
          int, h_codec_HwOpusExecuting, const void *gd) {
    return opus_count(gd, 1);
}
HLE_FORCE("_ZN2nn5codec49GetHardwareOpusDecoderCompletedDecodeRequestCountEPKNS0_23HardwareOpusDecoderTypeE", "hwopus service; decoded frames not yet dequeued", int, h_codec_HwOpusCompleted, const void *gd) {
    return opus_count(gd, 2);
}
