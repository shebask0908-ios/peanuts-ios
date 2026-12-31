// H.264 (AVC) decoding for the movie decoder (hle_movie.c), on Apple's VideoToolbox (the hardware decoder on the Mac and the iPhone).
// Super Mario Odyssey's 44 movies are MP4 / H.264 (the hint videos in its tutorial boxes, the kingdom travel videos): 41 High or Main profile with B-frames, 3 Baseline.
// The SDK's demuxer hands over one access unit per packet with Annex B start codes; SPS / PPS come in Configure's csd-0 / csd-1 (as with Android's MediaCodec) and may also appear in the stream.
// VideoToolbox wants a format description built from SPS / PPS and NAL units with 4-byte length prefixes. Decoding is synchronous and yields pictures in decode order; MediaCodec yields them
// in presentation order, so pictures wait in a queue sorted by coded sequence then presentation time and leave it once more than `depth` are queued,
// once their sequence is complete, or all at the end of the stream.
// SPS pic_order_cnt_type 2 has decode order equal to output order: even High profile needs no reorder queue in that case
#include "hle.h"
#include <VideoToolbox/VideoToolbox.h>
#include <arm_neon.h>
#include "hle_movie_avc.h"
#include "hle_movie_vt.h"   // Peanuts iOS (tanda 27): control/history VideoToolbox, como en la mitad Apple de nxnative
#include "movie_vui.h"   // mavc_colour

#define QMAX 16
struct mavc {
    uint8_t sps[512], pps[512]; int nsps, npps, dirty;
    CMVideoFormatDescriptionRef fd; VTDecompressionSessionRef vs;
    struct { CVPixelBufferRef pb; int64_t pts; uint64_t sequence; } q[QMAX]; int nq, depth;
    uint64_t sequence; int saw_picture;
    uint8_t *au; size_t aucap;   // length-prefixed copy of the access unit being decoded
    int red, rgba;               // rgba: pictures as 4-byte RGBA (native texture mode, Monster Hunter Rise) instead of NV12
    movie_vt_control control;    // Peanuts iOS (tanda 27): propio, como mav1 (tanda 25); mavc_new(void) de Peanuts no trae el control del dueño que nxnative prestaba, las esperas de ciclo de vida siguen gateadas por dm_movie_active
    movie_vt_history history;    // compressed input since the last IDR, to rebuild the session if VideoToolbox invalidates it
};

mavc *mavc_new(void) { mavc *a = calloc(1, sizeof *a); if (!a) return NULL; a->history.control = &a->control; return a; }   /* r146 (04-2): NULL ya lo toleran decode/take/param_sets/set_rgba/drop/free */
static void close_session(mavc *a) {
    if (a->vs) { VTDecompressionSessionWaitForAsynchronousFrames(a->vs); VTDecompressionSessionInvalidate(a->vs); CFRelease(a->vs); a->vs = NULL; }
    if (a->fd) { CFRelease(a->fd); a->fd = NULL; }
}
void mavc_drop(mavc *a) { if (!a) return; int n = a->nq < 0 ? 0 : a->nq > QMAX ? QMAX : a->nq; for (int i = 0; i < n; i++) if (a->q[i].pb) CVPixelBufferRelease(a->q[i].pb); a->nq = 0; a->sequence = 0; a->saw_picture = 0; movie_vt_clear(&a->history); }
void mavc_free(mavc *a) { if (!a) return; close_session(a); mavc_drop(a); free(a->au); free(a); }
int mavc_queued(const mavc *a) { return a ? a->nq : 0; }
// Peanuts iOS (tanda 27): a picture would come out of mavc_take without flush (the Apple hle_movie.c pump asks before taking one without a packet); the same condition mavc_take itself uses
int mavc_ready(const mavc *a) { return a && a->nq > 0 && a->nq <= QMAX && (a->nq > a->depth || a->q[0].sequence != a->sequence); }
int mavc_colour(const mavc *a, int *bt709, int *full) { return a && a->nsps && h264_sps_colour(a->sps, (size_t)a->nsps, bt709, full); }   // hle_movie.c's nv12-colorspace (movie_vui.h)

// Read only the SPS prefix through pic_order_cnt_type (H.264 7.4.2.1.1, 8.2.1.3).
// CRI Sofdec2 waits for every picture; holding four merely because profile_idc
// is High made the final picture arrive with EOS, which its player discards.
// Other POC modes keep the existing depth; a truncated/unsupported SPS does too.
typedef struct { uint8_t rbsp[512]; size_t n, bit; int bad; } avc_bits;
static unsigned avc_u(avc_bits *b, unsigned n) {
    if (n > 32 || b->bit + n > b->n * 8) { b->bad = 1; return 0; }
    unsigned v = 0;
    while (n--) { v = (v << 1) | ((b->rbsp[b->bit / 8] >> (7 - b->bit % 8)) & 1); b->bit++; }
    return v;
}
static unsigned avc_ue(avc_bits *b) {
    unsigned z = 0;
    while (!b->bad && !avc_u(b, 1)) if (++z > 30) { b->bad = 1; return 0; }
    return b->bad ? 0 : ((1u << z) - 1) + avc_u(b, z);
}
static int avc_reorder_depth(const uint8_t *nal, size_t n) {
    int fallback = n > 1 && nal[1] == 66 ? 0 : 4;
    if (n < 4 || n > 512 || (nal[0] & 31) != 7) return fallback;
    avc_bits b = {0};
    for (size_t i = 1; i < n; i++) {
        if (i >= 3 && nal[i] == 3 && !nal[i - 1] && !nal[i - 2]) continue; // emulation_prevention_three_byte
        b.rbsp[b.n++] = nal[i];
    }
    unsigned profile = avc_u(&b, 8); avc_u(&b, 16); // constraints, level_idc
    if (avc_ue(&b) > 31) return fallback; // seq_parameter_set_id
    switch (profile) {
    case 44: case 83: case 86: case 100: case 110: case 118: case 122:
    case 128: case 134: case 135: case 138: case 139: case 144: case 244: {
        unsigned chroma = avc_ue(&b);
        if (chroma > 3) return fallback;
        if (chroma == 3) avc_u(&b, 1); // separate_colour_plane_flag
        avc_ue(&b); avc_ue(&b); avc_u(&b, 1); // bit depths, transform bypass
        if (avc_u(&b, 1)) for (unsigned i = 0; i < (chroma == 3 ? 12u : 8u) && !b.bad; i++) {
            if (!avc_u(&b, 1)) continue;
            int last = 8, next = 8;
            for (unsigned j = 0; j < (i < 6 ? 16u : 64u) && !b.bad; j++) {
                if (next) { unsigned code = avc_ue(&b); int delta = code & 1 ? (int)((code + 1) / 2) : -(int)(code / 2); next = (last + delta) & 255; }
                if (next) last = next;
            }
        }
        break;
    }
    case 66: case 77: case 88: break;
    default: return fallback;
    }
    if (avc_ue(&b) > 12) return fallback; // log2_max_frame_num_minus4
    unsigned poc = avc_ue(&b);
    return !b.bad && poc == 2 ? 0 : fallback;
}

static void keep_ps(mavc *a, const uint8_t *nal, size_t n) {   // a parameter set NAL unit (without start code)
    if (!a || !nal || !n) return;
    int t = nal[0] & 31; if (t != 7 && t != 8) return; uint8_t *dst = t == 7 ? a->sps : a->pps; int *dn = t == 7 ? &a->nsps : &a->npps;
    if (n > sizeof a->sps) { if (!a->red++) LOG("[RED] movie: AVC parameter set of %zu bytes, too long", n); return; }
    if ((size_t)*dn == n && !memcmp(dst, nal, n)) return;
    memcpy(dst, nal, n); *dn = (int)n; a->dirty = 1;
    if (t == 7) a->depth = avc_reorder_depth(nal, n);
}
// walk the NAL units of p (Annex B start codes, or else 4-byte lengths); fn gets each unit without its prefix. Zero bytes before a start code (the first byte of a 4-byte
// start code, trailing_zero_8bits) are not part of the unit
static size_t next_sc(const uint8_t *p, size_t n, size_t i) { for (; i + 3 <= n; i++) if (!p[i] && !p[i + 1] && p[i + 2] == 1) return i; return n; }
static void each_nal(const uint8_t *p, size_t n, void (*fn)(void *, const uint8_t *, size_t), void *ctx) {
    if (!p || !fn) return;
    size_t s = next_sc(p, n, 0);
    /* r121 (04-2): Annex B admite leading_zero_8bits arbitrarios; con
     * 2+ ceros antes del primer start code se caia al parseo por
     * longitudes y el paquete se perdia. Todo cero antes del start
     * code es Annex B (una longitud 4-byte asi seria 0, invalida). */
    int annexb = s < n;
    for (size_t i = 0; annexb && i < s; i++) if (p[i]) annexb = 0;
    if (annexb) {
        while (s < n) {
            size_t b = s + 3, e = next_sc(p, n, b), end = e;
            while (end > b && !p[end - 1]) end--;
            if (end > b) fn(ctx, p + b, end - b);
            s = e;
        }
    } else for (size_t i = 0; i + 4 <= n;) {
        size_t len = (size_t)p[i] << 24 | (size_t)p[i + 1] << 16 | (size_t)p[i + 2] << 8 | p[i + 3]; i += 4;
        if (!len || len > n - i) break;
        fn(ctx, p + i, len); i += len;
    }
}
static void ps_only(void *ctx, const uint8_t *nal, size_t n) { if (!nal || !n) return; int t = nal[0] & 31; if (t == 7 || t == 8) keep_ps(ctx, nal, n); }
void mavc_param_sets(mavc *a, const uint8_t *p, size_t n) { if (a) each_nal(p, n, ps_only, a); }
// AVCDecoderConfigurationRecord: version, profile, compatibility, level, NAL length size - 1, SPS count (low 5 bits) and 16-bit-length SPS, PPS count and 16-bit-length PPS
void mavc_avcc(mavc *a, const uint8_t *p, size_t n) {
    if (!a) return;
    if (!p || n < 7 || p[0] != 1) { if (!a->red++) LOG("[RED] movie: unrecognized avcC record (%zu bytes, version %d)", n, p && n ? p[0] : -1); return; }
    /* r121 (04-1): el lengthSize (p[4]&3) se ignoraba y open_session
     * crea la descripcion siempre con longitud 4: un avcC con otro
     * lengthSize se interpretaba mal en silencio. Y un registro
     * truncado dejaba los sets anteriores ya guardados (dirty) y
     * aceptaba parcial si el conteo excedia lo que cabia. Validar el
     * registro entero antes de aplicar ningun set. */
    if ((p[4] & 3) != 3) { if (!a->red++) LOG("[RED] movie: avcC NAL length size %d, the host decodes 4-byte lengths; record refused", (p[4] & 3) + 1); return; }
    size_t i = 5;
    for (int pass = 0; pass < 2; pass++) {
        i = 5;
        for (int set = 0; set < 2; set++) {
            if (i >= n) { if (!a->red++) LOG("[RED] movie: avcC record truncated before the %s count", set ? "PPS" : "SPS"); return; }
            int cnt = set ? p[i] : p[i] & 31; i++;
            for (int k = 0; k < cnt; k++) {
                if (i + 2 > n) { if (!a->red++) LOG("[RED] movie: avcC record truncated in a parameter set length"); return; }
                size_t len = (size_t)p[i] << 8 | p[i + 1]; i += 2;
                if (len > n - i) { if (!a->red++) LOG("[RED] movie: avcC parameter set of %zu bytes overruns the %zu-byte record", len, n); return; }
                /* r236 (04-2): un set vacio o del tipo contrario
                 * (PPS en la lista SPS) se ignoraba en keep_ps y el
                 * registro se aceptaba como si lo trajera. */
                if (!len || (p[i] & 31) != (set ? 8 : 7)) { if (!a->red++) LOG("[RED] movie: avcC %s entry is not a %s parameter set; record refused", set ? "PPS" : "SPS", set ? "PPS" : "SPS"); return; }
                if (pass) keep_ps(a, p + i, len);
                i += len;
            }
        }
        /* r236 (04-2): bytes tras el ultimo PPS no son parte del
         * registro y se aceptaban en silencio. */
        if (i != n) { if (!a->red++) LOG("[RED] movie: avcC record has %zu trailing bytes; record refused", n - i); return; }
    }
}

static void on_frame(void *ref, void *src, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    (void)fl; (void)dur; mavc *a = ref; if (!a) return;
    if (st) { a->history.status = st; if (!a->red++) LOG("[RED] movie: AVC decode error (VideoToolbox %d, first case)", (int)st); return; }
    if (a->history.replaying || !img) return;   // replay only rebuilds reference state; its pictures were already queued once
    if (a->nq < 0) a->nq = 0;
    if (a->nq >= QMAX) { if (!a->red++) LOG("[RED] movie: AVC reorder queue full, dropping the oldest frame"); if (a->q[0].pb) CVPixelBufferRelease(a->q[0].pb); memmove(a->q, a->q + 1, (size_t)(QMAX - 1) * sizeof a->q[0]); a->nq = QMAX - 1; }
    __int128 us = pts.timescale > 0 ? (__int128)pts.value * 1000000 / pts.timescale : 0;   /* r100: a negative timescale (invalid CMTime) divided as-is and queued the frame at a negative pts */
    int64_t t = us > INT64_MAX ? INT64_MAX : us < INT64_MIN ? INT64_MIN : (int64_t)us;
    uint64_t sequence = src ? (uint64_t)(uintptr_t)src - 1 : a->sequence;
    int k = a->nq;
    while (k > 0 && (a->q[k - 1].sequence > sequence ||
                    (a->q[k - 1].sequence == sequence && a->q[k - 1].pts > t))) { a->q[k] = a->q[k - 1]; k--; }
    a->q[k].pb = CVPixelBufferRetain(img); a->q[k].pts = t; a->q[k].sequence = sequence; a->nq++;
}
static int open_session(mavc *a) {
    close_session(a);
    if (!a->nsps || !a->npps) { if (!a->red++) LOG("[RED] movie: AVC has no SPS / PPS, outputting black frames"); return 0; }
    const uint8_t *ps[2] = {a->sps, a->pps}; size_t sz[2] = {(size_t)a->nsps, (size_t)a->npps};
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, ps, sz, 4, &a->fd);
    if (st) { if (!a->red++) LOG("[RED] movie: AVC parameter sets give no format description (%d), outputting black frames", (int)st); return 0; }
    int32_t pf = a->rgba ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;   // NV12, video range: what the SDK's decoder hands out; BGRA (converted by VideoToolbox with the stream's colour matrix) for RGBA output
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &pf);
    if (!n) { if (!a->red++) LOG("[RED] movie: AVC session attributes cannot be made, outputting black frames"); return 0; }   // r90: un NULL en el diccionario / CFRelease(NULL) crashea
    const void *k[] = {kCVPixelBufferPixelFormatTypeKey}, *v[] = {n};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(n);
    if (!attrs) { if (!a->red++) LOG("[RED] movie: AVC session attributes cannot be made, outputting black frames"); return 0; }   // r90
    VTDecompressionOutputCallbackRecord cb = {on_frame, a};
    st = movie_vt_create(&a->history, a->fd, attrs, &cb, &a->vs); CFRelease(attrs);   // waits out an inactive app / unavailable hardware decoder instead of failing the stream
    if (st == MOVIE_VT_CANCELLED) return -1;
    if (st) { if (!a->red++) LOG("[RED] movie: VideoToolbox cannot create an AVC decode session (%d), outputting black frames", (int)st); a->vs = NULL; return 0; }
    CMVideoDimensions dm = CMVideoFormatDescriptionGetDimensions(a->fd);
    LOG("[movie] AVC: VideoToolbox decoding %d×%d, profile %d, reorder depth %d", dm.width, dm.height, a->nsps > 1 ? a->sps[1] : 0, a->depth);
    a->dirty = 0; return 1;
}
typedef struct { mavc *a; size_t len; int idr, picture, oom; } au_ctx;   /* r146 (04-2) */
static void au_add(void *ctx, const uint8_t *nal, size_t n) {
    au_ctx *c = ctx; if (!c || !c->a || !nal || !n) return; mavc *a = c->a; int t = nal[0] & 31;
    if (t == 7 || t == 8) { keep_ps(a, nal, n); return; }
    if (t == 9 || t == 10 || t == 11) return;   // access unit delimiter, end of sequence, end of stream (no picture; a sample holding only one is rejected by VideoToolbox)
    /* r121 (04-2): picture/idr se marcaban antes del tope de tamano:
     * un IDR descartado por enorme aun limpiaba el history y marcaba
     * key en mavc_decode. Marcar solo el NAL que entra en el AU. */
    if (n > (size_t)256 << 20 || c->len > ((size_t)256 << 20) - 4 - n) { if (!a->red++) LOG("[RED] movie: AVC access unit too large, dropped"); return; }
    if (t >= 1 && t <= 5) c->picture = 1;
    if (t == 5) c->idr = 1;
    if (c->len + 4 + n > a->aucap) { size_t cap = (c->len + 4 + n) * 2; uint8_t *au = realloc(a->au, cap); if (!au) { c->oom = 1; if (!a->red++) LOG("[RED] movie: AVC access unit dropped, no host memory"); return; } a->au = au; a->aucap = cap; }   /* r146 (04-2): paquete guest enorme sin memoria era die(); el AU se descarta entero */
    uint8_t *o = a->au + c->len; o[0] = (uint8_t)(n >> 24); o[1] = (uint8_t)(n >> 16); o[2] = (uint8_t)(n >> 8); o[3] = (uint8_t)n;
    memcpy(o + 4, nal, n); c->len += 4 + n;
}
// PTS may restart when an MP4 loops without a Flush or EOS. Sorting all pictures
// by that time strands the previous loop's last `depth` pictures forever, so
// the next loop effectively has no reorder lookahead. An IDR starts a new coded
// sequence: previous pictures precede it, and only the current sequence needs
// lookahead. Keep them all; neither a timestamp clamp nor a playback delay is needed.
static void avc_picture_sequence(mavc *a, int idr) {
    if (idr && a->saw_picture) a->sequence++;
    a->saw_picture = 1;
}
int mavc_decode(mavc *a, const uint8_t *p, int n, int64_t pts_us) {
    if (!a || !p || n <= 0) return 0;
    au_ctx c = {a, 0}; each_nal(p, (size_t)n, au_add, &c);
    if (c.oom) return -1;   /* r146 (04-2): AU incompleto, no se somete a medias */
    if (!c.len || !c.picture) return 0;   /* r121 (04-2): un paquete solo SEI/filler se sometia a VideoToolbox sin picture y volvia -1; como AUD/EOS, se ignora sin tocar history ni secuencia */
    if (a->dirty || c.idr) { movie_vt_clear(&a->history); a->history.key = c.idr; }
    if (a->dirty || !a->vs) { int opened = open_session(a); if (opened < 0) return 0; if (!opened) return -1; }   // cancelled: the packet is not an error, the lifecycle wait was
    if (c.picture) avc_picture_sequence(a, c.idr);
    CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, c.len, NULL, NULL, 0, c.len, 0, &bb);
    if (!st) st = CMBlockBufferReplaceDataBytes(a->au, bb, 0, c.len);
    CMSampleTimingInfo ti = {kCMTimeInvalid, CMTimeMake(pts_us, 1000000), kCMTimeInvalid}; size_t ssz = c.len;
    if (!st) st = CMSampleBufferCreateReady(NULL, bb, a->fd, 1, 1, &ti, 1, &ssz, &sb);
    if (!st) {
        st = movie_vt_submit(&a->history, a->vs, sb, (void *)(uintptr_t)(a->sequence + 1));   // synchronous: the picture is queued before this returns
        while (st == kVTInvalidSessionErr && a->history.key) {   // the session died (inactive app): rebuild it and replay from the IDR, then this packet again
            int opened = open_session(a);
            if (opened < 0) st = MOVIE_VT_CANCELLED;
            else if (opened) {
                st = movie_vt_replay(&a->history, a->vs);
                if (!st) st = movie_vt_submit(&a->history, a->vs, sb, (void *)(uintptr_t)(a->sequence + 1));
            } else break;
        }
        if (!st) movie_vt_remember(&a->history, sb);
    }
    if (sb) CFRelease(sb); if (bb) CFRelease(bb);
    if (st == MOVIE_VT_CANCELLED) return 0;
    if (st) { if (!a->red++) LOG("[RED] movie: AVC decode submission failed (%d, first case)", (int)st); return -1; }
    return 0;
}
void mavc_set_rgba(mavc *a) { if (a && !a->rgba) { a->rgba = 1; a->dirty = 1; } }
// BGRA picture → RGBA rows of w pixels (stride w * 4); a smaller picture is padded with opaque black, a larger one cropped
static void take_rgba(CVPixelBufferRef pb, uint8_t *dst, int w, int h) {
    int pw = (int)CVPixelBufferGetWidth(pb), ph = (int)CVPixelBufferGetHeight(pb), cw = pw < w ? pw : w, chh = ph < h ? ph : h;
    const uint8_t *src = CVPixelBufferGetBaseAddress(pb); size_t ss = CVPixelBufferGetBytesPerRow(pb);
    if (!src) { for (size_t i = 0; i < (size_t)w * h; i++) ((uint32_t *)dst)[i] = 0xff000000u; return; }
    if (cw < w || chh < h) for (size_t i = 0; i < (size_t)w * h; i++) ((uint32_t *)dst)[i] = 0xff000000u;
    for (int r = 0; r < chh; r++) {
        const uint8_t *s = src + r * ss; uint8_t *o = dst + (size_t)r * w * 4; int x = 0;
        for (; x + 16 <= cw; x += 16) { uint8x16x4_t v = vld4q_u8(s + 4 * x); uint8x16_t t = v.val[0]; v.val[0] = v.val[2]; v.val[2] = t; v.val[3] = vdupq_n_u8(255); vst4q_u8(o + 4 * x, v); }   /* r121 (04-3): la ruta NEON conservaba el alpha BGRA y la escalar fuerza 255 */
        for (; x < cw; x++) { o[4 * x] = s[4 * x + 2]; o[4 * x + 1] = s[4 * x + 1]; o[4 * x + 2] = s[4 * x]; o[4 * x + 3] = 255; }
    }
}
int mavc_take(mavc *a, int flush, uint8_t *dst, int w, int h, int64_t *pts_us) {
    /* r100: each side was capped at 16384 but the area was not: a
     * 16384x16384 take wrote 384 MiB of NV12 (1 GiB of RGBA) into a dst
     * sized for the movie's own dimensions. 2^26 pixels is past any
     * movie this host decodes (8K is 33 Mpx); past it, no frame. */
    if (!a || !dst || w <= 0 || h <= 0 || w > 16384 || h > 16384 || (int64_t)w * h > (1 << 26)) return 0;
    if (a->nq <= 0 || a->nq > QMAX || (!flush && a->nq <= a->depth && a->q[0].sequence == a->sequence)) return 0;
    CVPixelBufferRef pb = a->q[0].pb; if (pts_us) *pts_us = a->q[0].pts;
    memmove(a->q, a->q + 1, --a->nq * sizeof a->q[0]);
    /* r293 (04-2): el retorno del lock se ignoraba (el gemelo
     * AV1 se cerro en r123): con el lock fallido se leian los
     * planos sin bloquear y el unlock de abajo quedaba sin
     * pareja. Cuadro negro como el de planos nulos, sin unlock. */
    CVReturn lk = CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    if (lk != kCVReturnSuccess) {
        if (!a->red++) LOG("[RED] movie: AVC picture cannot be locked (%d, first case)", (int)lk);
        if (a->rgba) { for (size_t i = 0; i < (size_t)w * h; i++) ((uint32_t *)dst)[i] = 0xff000000u; }
        else { memset(dst, 16, (size_t)w * h); memset(dst + (size_t)w * h, 128, (size_t)w * h / 2); }
        CVPixelBufferRelease(pb); return 1;
    }
    if (a->rgba) { take_rgba(pb, dst, w, h); CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(pb); return 1; }
    int pw = (int)CVPixelBufferGetWidthOfPlane(pb, 0), ph = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    const uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    if (!y || !uv) { memset(dst, 16, (size_t)w * h); memset(dst + (size_t)w * h, 128, (size_t)w * h / 2); CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(pb); return 1; }
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int cw = pw < w ? pw : w, chh = ph < h ? ph : h;
    if (cw < w || chh < h) { memset(dst, 16, (size_t)w * h); memset(dst + (size_t)w * h, 128, (size_t)w * h / 2); }
    for (int r = 0; r < chh; r++) memcpy(dst + (size_t)r * w, y + r * ys, (size_t)cw);
    size_t uvb = (size_t)((cw + 1) & ~1); if (uvb > (size_t)w) uvb = (size_t)w;   // interleaved U V: one byte per luma column
    for (int r = 0; r < (chh + 1) / 2 && r < h / 2; r++) memcpy(dst + (size_t)w * h + (size_t)r * w, uv + r * uvs, uvb);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(pb);
    return 1;
}
