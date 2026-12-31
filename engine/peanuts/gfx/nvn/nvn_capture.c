// NVN frame capture: the record field walk and the chunk file (see nvn_capture.h). Plain C, shared by the host, the replayer and the unit test.
#include "nvn_capture.h"
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>   /* r153 (03-5) */
#include <sys/stat.h>
#include <unistd.h>
#include <sched.h>   /* r204 (03-10): sched_yield en la espera de publicacion */
// No LZFSE outside Apple: captures are written uncompressed (CAP_RAW), and an LZFSE chunk from a Mac capture does not decode
/* r254 (02-1): el stub era incondicional, tambien en Apple: en
 * iOS esta TU es la que escribe/lee la captura (cap_put/cap_next
 * del backend Metal), asi que la captura salia siempre raw y un
 * chunk LZFSE de una captura de Mac no decodificaba, contra el
 * comentario de arriba. En Apple, las de libcompression como
 * weak_import (patron r247: sin la libreria enlazada valen NULL
 * y se sigue en raw, sin tumbar el enlace) con el valor real de
 * COMPRESSION_LZFSE de <compression.h> (0x801); fuera de Apple,
 * el stub de siempre. */
#if defined(__APPLE__)
#define COMPRESSION_LZFSE 0x801
__attribute__((weak_import)) size_t compression_encode_buffer(uint8_t *d, size_t dn, const uint8_t *s, size_t sn, void *scratch, int alg);
__attribute__((weak_import)) size_t compression_decode_buffer(uint8_t *d, size_t dn, const uint8_t *s, size_t sn, void *scratch, int alg);
#else
#define COMPRESSION_LZFSE 0
static size_t compression_encode_buffer(uint8_t *d, size_t dn, const uint8_t *s, size_t sn, void *scratch, int alg) { (void)d; (void)dn; (void)s; (void)sn; (void)scratch; (void)alg; return 0; }
static size_t compression_decode_buffer(uint8_t *d, size_t dn, const uint8_t *s, size_t sn, void *scratch, int alg) { (void)d; (void)dn; (void)s; (void)sn; (void)scratch; (void)alg; return 0; }
#endif

// The walk below names every pointer field of every payload by its offset. A change to a payload struct in nvn_obj.h must come here too: these asserts stop the build
// instead of letting a capture carry a host pointer or relocate the wrong bytes. The numbers are the layout the walk was written against.
#define CAP_SIZE(T, n) _Static_assert(sizeof(T) == (n), "nvn_capture.c: " #T " changed size: update cap_rec_fields and cap_layout")
#define CAP_OFF(T, f, n) _Static_assert(offsetof(T, f) == (n), "nvn_capture.c: " #T "." #f " moved: update cap_rec_fields and cap_layout")
CAP_SIZE(tex_t, 128); CAP_OFF(tex_t, mem, 88); CAP_OFF(tex_t, pool, 96); CAP_OFF(tex_t, serial, 120);
CAP_SIZE(pool_t, 40); CAP_SIZE(dpool_t, 24); CAP_SIZE(prog_t, 112); CAP_SIZE(sync_t, 16); CAP_SIZE(samp_par, 40); CAP_SIZE(view_t, 16);
CAP_SIZE(p_set_rt, 240); CAP_OFF(p_set_rt, n, 0); CAP_OFF(p_set_rt, color, 8); CAP_OFF(p_set_rt, depth, 208);
CAP_SIZE(p_bind_program, 16); CAP_OFF(p_bind_program, prog, 0);
CAP_SIZE(NVNbufferRange, 16); CAP_SIZE(p_bind_vbuf, 264); CAP_OFF(p_bind_vbuf, n, 4); CAP_OFF(p_bind_vbuf, r, 8);
CAP_SIZE(p_bind_vbuf1, 16); CAP_OFF(p_bind_vbuf1, size, 4); CAP_OFF(p_bind_vbuf1, addr, 8);
CAP_SIZE(p_bind_buf, 24); CAP_OFF(p_bind_buf, addr, 8); CAP_OFF(p_bind_buf, size, 16);
CAP_SIZE(p_bind_ubo_small, 16); CAP_OFF(p_bind_ubo_small, size, 4); CAP_OFF(p_bind_ubo_small, addr, 8);
CAP_SIZE(p_bind_handles, 280); CAP_OFF(p_bind_handles, n, 8); CAP_OFF(p_bind_handles, defer, 12); CAP_OFF(p_bind_handles, src, 16);
CAP_SIZE(p_bind_tex1, 24); _Static_assert(BIND_TEX1_NOBASE == 0x100, "nvn_capture.c: BIND_TEX1_NOBASE changed: update cap_layout");
CAP_SIZE(p_draw, 48); CAP_OFF(p_draw, ind, 24); CAP_OFF(p_draw, mdi_cnt, 32);
CAP_SIZE(p_draw_idx, 56); CAP_OFF(p_draw_idx, ibuf, 24); CAP_OFF(p_draw_idx, ind, 32); CAP_OFF(p_draw_idx, mdi_cnt, 40);
CAP_SIZE(p_dispatch, 32); CAP_OFF(p_dispatch, ind, 24);
CAP_SIZE(p_set_pool, 8); CAP_OFF(p_set_pool, pool, 0);
CAP_SIZE(p_copy_b2t, 64); CAP_OFF(p_copy_b2t, src, 0); CAP_OFF(p_copy_b2t, tex, 8);
CAP_SIZE(p_copy_t2t, 104); CAP_OFF(p_copy_t2t, src, 0); CAP_OFF(p_copy_t2t, dst, 8);
CAP_SIZE(p_clear_tex, 72); CAP_OFF(p_clear_tex, tex, 0);
CAP_SIZE(p_clear_buf, 24); CAP_OFF(p_clear_buf, addr, 0); CAP_OFF(p_clear_buf, size, 8);
CAP_SIZE(p_tf_bind, 24); CAP_OFF(p_tf_bind, addr, 8); CAP_OFF(p_tf_bind, size, 16);
CAP_SIZE(p_tf_state, 16); CAP_OFF(p_tf_state, ctl, 8);
CAP_SIZE(p_render_cond, 16); CAP_OFF(p_render_cond, mode, 0); CAP_OFF(p_render_cond, addr, 8);
_Static_assert(OP_COUNT_ == 58, "nvn_capture.c: a record op was added or removed: give it a case in cap_rec_fields");   // 58 with OP_PATCH_SIZE

const char *cap_layout(void) {
    // sizes and pointer offsets as the walk knows them (the asserts above hold them to nvn_obj.h); bump this text with any change to the walk
    return "format 1\nops 58\n"   /* r114: decia 54 con OP_COUNT_=58: la huella no distinguia capturas con los ops nuevos */
           "pool-local texture and sampler handles\n"   // older Vulkan captures baked host bases into the command stream
           "tex_t 128 mem 88 pool 96 serial 120\npool_t 40\ndpool_t 24\nprog_t 112\nsync_t 16\nsamp_par 40\nview_t 16\n"
           "p_set_rt 240 color 8 depth 208\np_bind_program 16\np_bind_vbuf 264 r 8\np_bind_vbuf1 16 addr 8\np_bind_buf 24 addr 8\np_bind_ubo_small 16 addr 8\n"
           "p_bind_handles 280 src 16\np_bind_tex1 24 nobase 0x100 short 16\np_bind_state short\np_draw 48 ind 24 mdi_cnt 32\np_draw_idx 56 ibuf 24 ind 32 mdi_cnt 40\np_dispatch 32 ind 24\np_set_pool 8\n"
           "p_copy_b2t 64 src 0 tex 8\np_copy_t2t 104 src 0 dst 8\np_clear_tex 72 tex 0\np_clear_buf 24 addr 0\np_tf_bind 24 addr 8\np_tf_state 16 ctl 8\np_render_cond 16 addr 8\n"
           "signal_event 16 val 0\nreport_counter 16 addr 8\ncopy_b2b 24 src 0 dst 8\nupdate_ub dst 0\nfence_sync 8 sync 0\njump 8\ncall 8\n"
           /* r136 (cierre r135 03-5): la huella no distinguia la
            * semantica apple (cap_prog.depth y cap_sreg.gone en lo que
            * la gemela peanuts tiene como padding, chunks CAP_RSPA y
            * CAP_FAIL): un replayer sin ella aceptaba la captura
            * interpretando depth/gone como padding e ignorando el
            * FAIL. La huella lo declara; las capturas anteriores se
            * rechazan en vez de leerse mal. */
           "apple cap_prog depth cap_sreg gone cap_rspa cap_fail\n"
           "r144 record minima bind_state kind tex1 nobase draw short update_ub inline\n";
}

// One 8-byte field at byte offset off of the payload, present only when the record is long enough to hold it
#define HAS(off) ((uint64_t)(off) + 8 <= plen)
#define F(off) ((uint64_t *)(payload + (off)))   // records are 8-byte aligned and so are these fields
static uint64_t u64_at(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static int32_t i32_at(const uint8_t *p) { int32_t v; memcpy(&v, p, 4); return v; }
static int64_t i64_at(const uint8_t *p) { int64_t v; memcpy(&v, p, 8); return v; }   /* r177 (03-5) */
/* r177 (03-4/03-5/03-6): campos que el grabador ya descarta o
 * normaliza (extents de viewport, dimensiones de region, floats
 * DLSS) forjados pasaban el walk. */
static int cap_f32_finite(const uint8_t *payload, size_t off) { uint32_t bits; memcpy(&bits, payload + off, 4); return (bits & 0x7f800000u) != 0x7f800000u; }
static int cap_region_ok(const uint8_t *payload, size_t off) {
    return i32_at(payload + off + offsetof(NVNcopyRegion, width)) >= 0
        && i32_at(payload + off + offsetof(NVNcopyRegion, height)) >= 0
        && i32_at(payload + off + offsetof(NVNcopyRegion, depth)) >= 0;
}

int cap_tex_fields(tex_t *t, const cap_ops *ops, void *ctx) {
    if (!t || !ops || !ops->addr || !ops->obj) return 0;   /* r119 (03-8) */
    uint64_t *mem = (uint64_t *)((uint8_t *)t + offsetof(tex_t, mem)), *pool = (uint64_t *)((uint8_t *)t + offsetof(tex_t, pool));
    // the texture's storage: its whole extent when the layout knows it (a linear or buffer texture is read in place)
    int ok = ops->addr(ctx, mem, t->L.size, 0);
    return ops->obj(ctx, CAP_K_POOL, pool, NULL, 0) && ok;
}

int cap_rec_fields(uint32_t op, uint8_t *payload, uint32_t size, const cap_ops *ops, void *ctx) {
    /* r119 (03-8): un record truncado (< cabecera) o sin payload/ops se
     * aceptaba en los ops sin campos y en DRAW/DISPATCH cortos: la
     * captura parecia valida sin los datos del record. */
    if (!payload || !ops || !ops->addr || !ops->obj || size < 8) return 0;
    uint64_t plen = size - 8; int ok = 1;
    /* r176 (03-9): los ops fijos sin snapshot aceptaban cualquier
     * cola tras el struct (plen >= sizeof): bytes forjados que el
     * walk no relocaliza ni mira, como el payload de OP_BEGIN de
     * r175. El grabador escribe el struct alineado a 8 (rec()) o el
     * total fijo de cmd_alloc; esa es la unica forma legitima. */
#define EXACT(n) (plen == (((uint64_t)(n) + 7) & ~(uint64_t)7))
    /* r190 (03-4): el resto de formas variables/con snapshot tambien
     * aceptaba cola forjada tras lo grabado (plen >=): RECN por cuenta,
     * REC_SNAP con sus tex_t y las formas cortas de draw/tex1 tienen
     * un unico tamano legitimo, como los fijos de r176. */
#define SNAP_EXACT(T, K) EXACT((((sizeof(T) + 7) & ~(size_t)7) + (size_t)(K) * sizeof(tex_t)))
    switch (op) {
        /* r136 (cierre r135 03-9): los ops sin campos relocalizables
         * aceptaban cualquier plen >= 0: un record truncado pasaba el
         * walk y el replay leia pasado su final. Minimos de
         * nvn_record.c (rec() alinea el payload a 8; RECN por cuenta
         * en vattr/vstream/push, forma corta en bind_state/tex1). */
        /* r171 (03-2): el END legitimo es solo la cabecera (size 8,
         * nvn_cmdmem/nq_end); con payload forjado el walk lo aceptaba
         * y esos bytes quedaban sin relocalizar ni mirar. */
        case OP_END: return plen == 0;
        case OP_BEGIN: return plen == 0;   /* r175 (03-7): OP_BEGIN ya no se graba (nvn_obj.h) y con payload forjado pasaba el walk sin relocalizar ni mirar, como el END de r171 */
        case OP_CLEAR_COLOR: return EXACT(sizeof(p_clear_color)) && i32_at(payload) >= 0 && i32_at(payload) <= 7 && (uint32_t)i32_at(payload + 4) <= 0xf && cap_f32_finite(payload, 8) && cap_f32_finite(payload, 12) && cap_f32_finite(payload, 16) && cap_f32_finite(payload, 20);   /* r178 (03-3): color forjado no finito */   /* r177 (03-3): mask forjada fuera de los 4 canales */   /* r173 (03-5): indice forjado, el setter lo descarta r170 */
        case OP_CLEAR_DS: return EXACT(sizeof(p_clear_ds)) && cap_f32_finite(payload, 0) && (uint32_t)i32_at(payload + 4) <= 0xff   /* r178 (03-3): depth forjado no finito */ && (uint32_t)i32_at(payload + 8) <= 0xff && (uint32_t)i32_at(payload + 12) <= 0xff;   /* r174 (03-8): depth_mask forjado, el setter lo pasa por B() (&0xff); r176 (03-3): stencil/smask idem */
        case OP_VIEWPORTS: { if (!EXACT(sizeof(p_viewports))) return 0; int32_t first = i32_at(payload), n = i32_at(payload + 4);
            if (!(first >= 0 && n >= 0 && first <= 16 && n <= 16 - first)) return 0;   /* r173 (03-5) */
            for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++) { size_t off = offsetof(p_viewports, v) + 24 * (size_t)i + 4 * (size_t)k; uint32_t bits; memcpy(&bits, payload + off, 4);
                if (!cap_f32_finite(payload, off) || (k >= 2 && (bits & 0x80000000u) && (bits & 0x7fffffffu))) return 0; }   /* r177 (03-4): extent negativo/no finito forjado */
            return 1; }
        case OP_SCISSOR: return EXACT(sizeof(p_scissor)) && i32_at(payload + 8) >= 0 && i32_at(payload + 12) >= 0;   /* r176 (03-2): w/h negativos forjados, el grabador los descarta */
        case OP_DEPTH_RANGE: return EXACT(sizeof(p_depth_range)) && cap_f32_finite(payload, 0) && cap_f32_finite(payload, 4);   /* r178 (03-4) */
        case OP_BIND_STATE: {   /* r144 (03-1): kind forjado o forma corta de otro kind pasaba y el replay leia bytes que no estan */
            if (!HAS(0)) return 0;
            int32_t kind = i32_at(payload);
            if (kind < 0 || kind > 5) return 0;
            return plen == (kind == 0 || kind == 3 || kind == 5 ? 16u : 8u);   /* r190 (03-4) */
        }
        case OP_BIND_VATTR: { if (!HAS(0)) return 0; int32_t n = i32_at(payload + 4); return i32_at(payload) == 0 && n >= 0 && n <= 16 && EXACT(8 + 4 * (uint64_t)n); }   /* r174 (03-1): first forjado, el grabador siempre pone 0 y el replay indexaba desde el */
        case OP_BIND_VSTREAM: { if (!HAS(0)) return 0; int32_t n = i32_at(payload + 4); return i32_at(payload) == 0 && n >= 0 && n <= 16 && EXACT(8 + 8 * (uint64_t)n); }   /* r174 (03-1) */
        case OP_BIND_TEX1: {   /* r144 (03-1): sin NOBASE bind_rec lee tbase/sbase en 16/20: la forma corta solo vale con el bit */
            if (plen < 16) return 0;
            { int32_t st = i32_at(payload), slot = i32_at(payload + 4);   /* r174 (03-5): stage/slot forjados, BindTexture descarta stage fuera de 0..5 y slot fuera de la tabla */
              if ((st & ~(BIND_TEX1_NOBASE | 7)) || (st & 7) > 5 || slot < 0 || slot >= NVN_SEPTEX_SLOT0 + 128) return 0; }
            return (i32_at(payload) & BIND_TEX1_NOBASE) ? plen == 16 : EXACT(sizeof(p_bind_tex1));   /* r190 (03-4) */
        }
        /* r172 (03-5): los campos enum de estos records solo se
         * miraban por tamano: una captura forjada con face/mode/
         * which/size imposibles pasaba el walk y el replay los
         * leia como una cara/modo real (los setters ya descartan
         * esos valores al grabar: r171 03-7/03-8, r170 03-5). */
        case OP_STENCIL: { if (!EXACT(sizeof(p_stencil))) return 0; int32_t face = i32_at(payload), which = i32_at(payload + 16); if (face < 0 || face > 3 || which < 0 || which > 2) return 0; for (int k = 0; k < 3; k++) if (k != which && i32_at(payload + 4 + 4 * k)) return 0; return (uint32_t)i32_at(payload + 4 + 4 * which) <= 0xff; }   /* r177 (03-2): campo usado fuera del byte forjado */   /* r175 (03-2): los setters solo ponen el campo de which y dejan los otros dos a 0; forjados pasaban el walk */
        case OP_POLY_OFFSET: return EXACT(sizeof(p_poly_offset)) && cap_f32_finite(payload, 0) && cap_f32_finite(payload, 4) && cap_f32_finite(payload, 8);   /* r178 (03-4) */
        case OP_BARRIER: return plen == 8;   /* r176 (03-9) */
        case OP_COPY_STRIDE: return EXACT(sizeof(p_copy_stride)) && i64_at(payload) >= 0 && (i32_at(payload + 8) == 0 || i32_at(payload + 8) == 1);   /* r177 (03-5): stride negativo forjado */   /* r173 (03-6): image forjado no es fila ni imagen */
        case OP_BLEND_COLOR: return EXACT(sizeof(p_blend_color)) && cap_f32_finite(payload, 0) && cap_f32_finite(payload, 4) && cap_f32_finite(payload, 8) && cap_f32_finite(payload, 12);   /* r178 (03-3) */
        case OP_RESET_COUNTER: return plen == 8;   /* r176 (03-9) */
        case OP_DEPTH_CLAMP: return EXACT(sizeof(p_depth_clamp)) && (i32_at(payload) == 0 || i32_at(payload) == 1);   /* r174 (03-8): on forjado, el setter normaliza a 0/1 */
        case OP_RAST_DISCARD: return EXACT(sizeof(p_rast_discard)) && (i32_at(payload) == 0 || i32_at(payload) == 1);   /* r174 (03-8) */
        case OP_VP_SWIZZLE: {   /* r173 (03-5): first/n y canales forjados (el setter acota r169) */
            if (!EXACT(sizeof(p_vp_swizzle))) return 0; int32_t first = i32_at(payload), n = i32_at(payload + 4);
            if (first < 0 || n < 0 || first > 16 || n > 16 - first) return 0;
            for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++) if (payload[offsetof(p_vp_swizzle, sw) + 4 * (size_t)i + k] > 7) return 0;
            return 1; }
        case OP_PRIM_RESTART: return EXACT(sizeof(p_prim_restart)) && (uint32_t)i32_at(payload) <= 1;   /* r174 (03-8): on es uint32 normalizado a 0/1 al grabar */
        case OP_ALPHA_REF: return EXACT(sizeof(p_alpha_ref)) && cap_f32_finite(payload, 0);   /* r178 (03-4) */
        case OP_PUSH_CONST: { if (!HAS(0)) return 0; uint32_t n; memcpy(&n, payload + 4, 4); uint16_t comp, off; memcpy(&comp, payload, 2); memcpy(&off, payload + 2, 2); return comp <= 1 && off <= DMSH_PUSH_SIZE && n <= (uint32_t)DMSH_PUSH_SIZE - off && EXACT(8 + (uint64_t)n); }   /* r174 (03-6): compute/offset/size forjados, push_const descarta fuera del bloque */
        case OP_DRAW_TEX: return EXACT(sizeof(p_draw_tex)) && !(u64_at(payload) >> 32);   /* r175 (03-3): el grabador guarda (uint32_t)h; la mitad alta forjada pasaba el walk */
        case OP_PATCH_SIZE: { if (!EXACT(sizeof(p_patch_size))) return 0; int32_t sz = i32_at(payload); return sz >= 1 && sz <= 32; }   /* r172 (03-5) */
        case OP_JUMP: case OP_CALL: return plen == 8 && ops->obj(ctx, CAP_K_SEG, F(0), payload, (uint32_t)plen);
        case OP_SIGNAL_EVENT: { if (plen != 16) return 0;   /* r176 (03-9) */ uint32_t sm; memcpy(&sm, payload + 8, 4); return (sm == (uint32_t)NVN_EVENT_SIGNAL_MODE_ADD || sm == (uint32_t)NVN_EVENT_SIGNAL_MODE_WRITE) && ops->addr(ctx, F(0), 4, 1); }   /* r144 (03-1): val+mode+value enteros; r173 (03-7): mode forjado, el setter lo descarta r170 */
        case OP_REPORT_COUNTER: return plen == 16 && ops->addr(ctx, F(8), 16, 1);   /* r176 (03-9) */  // type, address of the 16-byte report
        case OP_COPY_B2B: { if (plen != 24) return 0;   /* r176 (03-9) */ uint64_t n = u64_at(payload + 16); return ops->addr(ctx, F(0), n, 0) & ops->addr(ctx, F(8), n, 1); }
        case OP_UPDATE_UB: {   /* r144 (03-1): los n bytes inline forman parte del record; sin ellos el replay leia pasado su final */
            if (!HAS(8)) return 0;
            uint64_t n = u64_at(payload + 8);
            if (n > plen - 16 || n > (64u << 10) || !EXACT(16 + n)) return 0;   /* r190 (03-4) */   /* r174 (03-7): n forjado pasado el tope de 64 KiB que UpdateUniformBuffer impone al grabar */
            return ops->addr(ctx, F(0), n, 1);
        }
        case OP_FENCE_SYNC: return plen == 8 && ops->obj(ctx, CAP_K_SYNC, F(0), payload, (uint32_t)plen);   /* r176 (03-9) */
        case OP_WAIT_EVENT: { if (!EXACT(sizeof(p_wait_event))) return 0; uint32_t wm; memcpy(&wm, payload + 8, 4); return wm <= 1 && ops->addr(ctx, F(0), 4, 0); }   /* r144 (03-1): p_wait_event entero; r172 (03-5): mode 0/1 */
        case OP_WAIT_SYNC: return plen == 8 && ops->obj(ctx, CAP_K_SYNC, F(0), payload, (uint32_t)plen);   /* r176 (03-9) */
        case OP_SET_RT: {
            /* r126 (03-5): bastaba llegar a depth: un record sin las views/has_* enteros pasaba y el replay leia pasado el record. p_set_rt entero. */
            int32_t n = HAS(0) ? i32_at(payload) : -1; if (n < 0 || n > 8 || !SNAP_EXACT(p_set_rt, n + 1)) return 0;   /* r190 (03-4) */
            for (int i = 0; i < 8; i++) if (payload[offsetof(p_set_rt, has_cview) + i] > 1) return 0; if (payload[offsetof(p_set_rt, has_dview)] > 1) return 0;   /* r175 (03-4): has_cview/has_dview forjados, copy_view solo pone 0/1 */
            for (int i = 0; i < n; i++) ok &= ops->obj(ctx, CAP_K_TEX, F(offsetof(p_set_rt, color) + 8 * (size_t)i), payload, (uint32_t)plen);
            return ok & ops->obj(ctx, CAP_K_TEX, F(offsetof(p_set_rt, depth)), payload, (uint32_t)plen);
        }
        case OP_BIND_PROGRAM: return EXACT(sizeof(p_bind_program)) && ops->obj(ctx, CAP_K_PROG, F(0), payload, (uint32_t)plen);   /* r144 (03-1): stages tambien */
        case OP_BIND_VBUF: {
            int32_t first = HAS(0) ? i32_at(payload) : -1, n = HAS(0) ? i32_at(payload + 4) : -1; if (first < 0 || n < 1 || first > 16 - n || !EXACT(offsetof(p_bind_vbuf, r) + 16 * (uint64_t)n)) return 0;   /* r174 (03-2): first/n forjados, BindVertexBuffers recorta a los 16 streams y no graba n=0; r190 (03-4): cola */
            for (int i = 0; i < n; i++) { size_t o = offsetof(p_bind_vbuf, r) + 16 * (size_t)i; if (!HAS(o + 8)) return 0; ok &= ops->addr(ctx, F(o), u64_at(payload + o + 8), 0); }
            return ok;
        }
        case OP_BIND_VBUF1: { if (!EXACT(sizeof(p_bind_vbuf1))) return 0; uint32_t n, idx; memcpy(&idx, payload, 4); memcpy(&n, payload + 4, 4); return idx < 16 && ops->addr(ctx, F(8), n, 0); }   /* r174 (03-2): index forjado fuera de los 16 streams */
        case OP_BIND_UBO: case OP_BIND_SSBO: { if (!EXACT(sizeof(p_bind_buf))) return 0; if ((unsigned)i32_at(payload) >= 6 || (unsigned)i32_at(payload + 4) >= 16) return 0; return ops->addr(ctx, F(8), u64_at(payload + 16), op == OP_BIND_SSBO); }   /* r174 (03-3): stage/slot forjados, los setters descartan stage>=6 o slot>=16 */
        case OP_BIND_UBO_SMALL: { if (!EXACT(sizeof(p_bind_ubo_small))) return 0; uint32_t n; uint16_t st, idx; memcpy(&st, payload, 2); memcpy(&idx, payload + 2, 2); memcpy(&n, payload + 4, 4); return st < 6 && idx < 16 && ops->addr(ctx, F(8), n, 0); }   /* r174 (03-3) */
        case OP_BIND_TEX: case OP_BIND_SAMP: case OP_BIND_IMG: {   // deferred handles are read from src at replay: the 8 * n bytes there are part of the frame's input
            if (!HAS(16)) return 0;
            int32_t n = i32_at(payload + 8), defer = i32_at(payload + 12);
            /* r126 (03-5): con defer==0 se devolvia 1 sin validar n ni
             * que los handles inline cupieran en el record: el replay
             * leia h[] pasado el final. n acotado siempre y, sin
             * defer, el record lleva los n handles tras la cabecera. */
            if (n < 0 || n > 32) return 0;
            { int32_t stage = i32_at(payload), first = i32_at(payload + 4), slots = op == OP_BIND_TEX ? NVN_SEPTEX_SLOT0 + 128 : 32;   /* r174 (03-4): stage/first/defer forjados, bind_handles descarta stage fuera de 0..5, recorta first+n a la tabla y normaliza defer a 0/1 */
              if (stage < 0 || stage > 5 || first < 0 || first >= slots || n > slots - first || (defer != 0 && defer != 1)) return 0; }
            if (!defer) return EXACT(24 + 8 * (uint64_t)n);   /* r190 (03-4) */
            if (!EXACT(24 + 8 * (uint64_t)n)) return 0;   /* r190 (03-4): el record diferido lleva tambien la copia inline */
            if (n == 0) return 1;   /* r175 (03-1): un bind diferido de 0 handles con h no nulo se graba con src=h (bind_handles_defer) y el walk lo rechazaba como corrupto: captura legitima ilegible */
            /* r106: n fuera de 1..32 capturaba 0 bytes y la captura
             * parecia valida sin los handles diferidos; es un record
             * corrupto, como los demas conteos del walk. */
            if (n <= 0 || n > 32) return 0;
            return ops->addr(ctx, F(16), 8 * (uint64_t)n, 0);
        }
        case OP_DRAW:   /* r144 (03-1): el draw plano legitimo para en ind (payload 24, rec_draw) y el walk lo rechazaba; una forma intermedia traeria media direccion sin relocalizar */
            if (plen < offsetof(p_draw, ind)) return 0;
            { int32_t prim = i32_at(payload); if ((unsigned)prim > 14 && prim != NVN_PRIM_MESH) return 0;   /* r206 (03-1): 11/13 adyacencia, 14 patches */ if (i32_at(payload + 4) < 0 || i32_at(payload + 8) < 0 || i32_at(payload + 12) < 0 || i32_at(payload + 16) < 0) return 0; }   /* r173 (03-7): prim forjada; r175 (03-9): first/count/instances/base_instance negativos forjados */
            if (plen == offsetof(p_draw, ind)) return 1;
            if (!EXACT(sizeof(p_draw))) return 0;   /* r190 (03-4) */
            ok &= ops->addr(ctx, F(24), 16, 0); ok &= ops->addr(ctx, F(32), 4, 0); return ok;
        case OP_DRAW_IDX:   /* r144 (03-1): idem, plano en ind (payload 32) o entero (56) */
            if (plen < offsetof(p_draw_idx, ind)) return 0;
            if ((unsigned)i32_at(payload) > 14 || (unsigned)i32_at(payload + 4) > 2   /* r206 (03-1) */ || i32_at(payload + 8) < 0 || i32_at(payload + 16) < 0 || i32_at(payload + 20) < 0) return 0;   /* r173 (03-7): prim/itype forjados; r175 (03-9): count/base_instance/instances negativos forjados (base_vertex en +12 si puede) */
            if (plen == offsetof(p_draw_idx, ind)) return ops->addr(ctx, F(24), 0, 0);
            if (!EXACT(sizeof(p_draw_idx))) return 0;   /* r190 (03-4) */
            ok &= ops->addr(ctx, F(24), 0, 0); ok &= ops->addr(ctx, F(32), 20, 0); ok &= ops->addr(ctx, F(40), 4, 0); return ok;
        case OP_DISPATCH: return EXACT(sizeof(p_dispatch)) && i32_at(payload) >= 0 && i32_at(payload + 4) >= 0 && i32_at(payload + 8) >= 0 && ops->addr(ctx, F(24), 12, 0);   /* r119 (03-8); r175 (03-10): x/y/z negativos forjados, el grabador los descarta */   // caller (+8) is a code address, kept as it is
        case OP_SET_TEX_POOL: case OP_SET_SAMP_POOL: return plen == 8 && ops->obj(ctx, CAP_K_DPOOL, F(0), payload, (uint32_t)plen);
        case OP_COPY_B2T: case OP_COPY_T2B: {   // src: the buffer address (the destination for T2B)
            if (!SNAP_EXACT(p_copy_b2t, 1) || payload[offsetof(p_copy_b2t, has_view)] > 1 || !cap_region_ok(payload, offsetof(p_copy_b2t, r))) return 0;   /* r177 (03-5) */   /* r144 (03-1): view/region/flags enteros, no solo src+tex; r175 (03-6): has_view forjado, copy_view solo pone 0/1 */
            return ops->addr(ctx, F(0), 0, op == OP_COPY_T2B) & ops->obj(ctx, CAP_K_TEX, F(8), payload, (uint32_t)plen);
        }
        case OP_COPY_T2T: if (!SNAP_EXACT(p_copy_t2t, 2) || payload[offsetof(p_copy_t2t, has_sv)] > 1 || payload[offsetof(p_copy_t2t, has_dv)] > 1 || !cap_region_ok(payload, offsetof(p_copy_t2t, sr)) || !cap_region_ok(payload, offsetof(p_copy_t2t, dr))) return 0;   /* r177 (03-5) */   /* r144 (03-1); r175 (03-6): has_sv/has_dv forjados */ return ops->obj(ctx, CAP_K_TEX, F(0), payload, (uint32_t)plen) & ops->obj(ctx, CAP_K_TEX, F(8), payload, (uint32_t)plen);
        case OP_CLEAR_TEX: return SNAP_EXACT(p_clear_tex, 1) && payload[offsetof(p_clear_tex, has_view)] <= 1 && payload[offsetof(p_clear_tex, is_uint)] <= 1 && (uint32_t)i32_at(payload + offsetof(p_clear_tex, mask)) <= 0xf && cap_region_ok(payload, offsetof(p_clear_tex, r)) && ops->obj(ctx, CAP_K_TEX, F(0), payload, (uint32_t)plen);   /* r177 (03-3/03-5) */   /* r144 (03-1); r175 (03-5): has_view/is_uint forjados, el grabador solo pone 0/1 */
        case OP_DLSS: if (!SNAP_EXACT(p_dlss, DLSS_TEXTURES)) return 0;   /* r144 (03-1): net/rects/jitter/flags enteros */
            /* r176 (03-10): iw/ih/ow/oh negativos y reset >1 forjados
             * (el grabador descarta los negativos y normaliza reset
             * a 0/1) pasaban el walk. */
            if (i32_at(payload + offsetof(p_dlss, iw)) < 0 || i32_at(payload + offsetof(p_dlss, ih)) < 0 ||
                i32_at(payload + offsetof(p_dlss, ow)) < 0 || i32_at(payload + offsetof(p_dlss, oh)) < 0 ||
                (uint32_t)i32_at(payload + offsetof(p_dlss, reset)) > 1) return 0;
            /* r177 (03-6): bases negativas y floats no finitos forjados */
            for (int k = 0; k < DLSS_TEXTURES; k++) if (i32_at(payload + offsetof(p_dlss, base) + 8 * (size_t)k) < 0 || i32_at(payload + offsetof(p_dlss, base) + 8 * (size_t)k + 4) < 0) return 0;
            if (!cap_f32_finite(payload, offsetof(p_dlss, mv)) || !cap_f32_finite(payload, offsetof(p_dlss, mv) + 4)
                || !cap_f32_finite(payload, offsetof(p_dlss, jitter)) || !cap_f32_finite(payload, offsetof(p_dlss, jitter) + 4)
                || !cap_f32_finite(payload, offsetof(p_dlss, pre_exposure))) return 0;
            for (int k = 0; k < DLSS_TEXTURES; k++) ok &= ops->obj(ctx, CAP_K_TEX, F(offsetof(p_dlss, tex) + 8 * (size_t)k), payload, (uint32_t)plen); return ok;
        case OP_CLEAR_BUF: return EXACT(sizeof(p_clear_buf)) && ops->addr(ctx, F(0), u64_at(payload + 8), 1);   /* r144 (03-1): value tambien */
        case OP_TF_BIND: return EXACT(sizeof(p_tf_bind)) && i32_at(payload) >= 0 && i32_at(payload) < 4 && !i32_at(payload + 4) && ops->addr(ctx, F(8), u64_at(payload + 16), 1);   /* r173 (03-6): indice TF forjado, hay 4 buffers; r175 (03-8): pad forjado, el grabador pone 0 */
        case OP_TF_STATE: return EXACT(sizeof(p_tf_state)) && i32_at(payload) >= 0 && i32_at(payload) <= 3 && !i32_at(payload + 4) && ops->addr(ctx, F(8), 32, 1);   /* r173 (03-6): what forjado no es begin/end/pause/resume; r175 (03-8): pad forjado */
        case OP_RENDER_COND: { if (!EXACT(sizeof(p_render_cond))) return 0; int32_t mode = i32_at(payload); return mode >= 0 && mode <= 3 && !i32_at(payload + 4) && (mode >= 2 || ops->addr(ctx, F(8), 32, 0)); }   /* r175 (03-8): pad forjado, el grabador pone 0 */   /* r172 (03-5): 0/1 comparan contadores, 2/3 render enable; otro mode evitaba mirar la direccion */
    }
    return 0;
}

#undef SNAP_EXACT
#undef EXACT   /* r176 (03-9) */

// ---------- Chunk file ----------
int cap_open(cap_writer *w, const char *path) {
    if (!w || !path) return 0;   // r91: memset/fopen through null
    /* r218 (03-9): reabrir un writer aun abierto hacia memset sobre
     * el FILE* vivo: fd fugado y captura anterior sin cerrar. Se
     * cierra sin END (queda incompleta, como estaba) antes de reusar. */
    if (w->f) fclose(w->f);
    memset(w, 0, sizeof *w);
    /* r153 (03-5): fopen("wb") seguia un symlink plantado en la ruta
     * de captura y truncaba su destino. O_NOFOLLOW, como el resto
     * de dumps. */
    { int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);   /* r173 (03-1): un FIFO plantado en la ruta de escritura colgaba cap_open sin lector (la lectura ya era O_NONBLOCK r153); sin lector = ENXIO, con lector las escrituras fallan en err */
      w->f = fd >= 0 ? fdopen(fd, "wb") : NULL;
      if (!w->f) { if (fd >= 0) close(fd); return 0; } }
    uint32_t v[2] = {CAP_VERSION, 0};
    /* r114: la cabecera no se comprobaba: un fallo al abrir (disco lleno)
     * devolvia 1 y la captura parecia buena hasta el cierre. */
    if (fwrite(CAP_MAGIC, 1, 8, w->f) != 8 || fwrite(v, 4, 2, w->f) != 2) { fclose(w->f); w->f = NULL; w->err = 1; return 0; }
    return 1;
}
static void cap_put2(cap_writer *w, uint32_t tag, uint32_t submit, const void *data, uint64_t n, int compress, int end_ok) {
    if (!w || !w->f || w->err) return;   // r91; r157 (03-6): tras un error se seguia escribiendo tras el hueco y contando bytes no escritos
    if (tag == CAP_END_ && !end_ok) { w->err = 1; return; }   /* r167 (03-9): un CAP_END_ por cap_put y el de cap_close dejaban doble END: el lector exige el primer END exactamente al final, captura ilegible sin err (como el >2 GiB de r119). Solo cap_close escribe el END */
    if (n && !data) { w->err = 1; return; }
    if (n > (2ull << 30)) { w->err = 1; return; }   /* r119 (03-8): cap_next rechaza >2 GiB; escribirlo dejaba una captura ilegible sin err */
    cap_chunk c = {tag, CAP_RAW, n, n, submit, 0};
    uint8_t *z = NULL;
    /* r189 (03-3): en esta copia el encoder es un stub que siempre
     * devuelve 0 (sin LZFSE fuera de Apple): reservar n+n/16+4096
     * (mas de 2 GiB en un chunk maximo) solo para liberarlo y
     * escribir raw era presion de memoria/jetsam sin beneficio.
     * Sin encoder real no se intenta; el formato raw no cambia. */
    if (compress && n >= 256 && COMPRESSION_LZFSE && compression_encode_buffer) {   /* r254 (02-1): weak_import sin libreria = NULL, raw como antes */
        size_t cap = (size_t)n + n / 16 + 4096;
        if (n <= SIZE_MAX - n / 16 - 4096 && (z = malloc(cap))) {   // a wrapped cap would hand the encoder a buffer smaller than the chunk
            size_t zn = compression_encode_buffer(z, cap, data, (size_t)n, NULL, COMPRESSION_LZFSE);
            if (zn && zn < n) { c.codec = CAP_LZFSE; c.stored = zn; } else { free(z); z = NULL; }
        }
    }
    /* r225 (03-1): la cota de cap_load es del archivo entero (2 GiB),
     * pero cap_put solo acotaba cada chunk: varios chunks bajo la
     * cota (o uno de 2 GiB) daban un archivo que el lector rechaza
     * y cap_close devolvia exito. El total escrito (cabecera de 16
     * + w->stored) tampoco pasa de la cota; el END de cap_close
     * cuenta igual y si no cabe la captura queda en err. */
    if (16 + w->stored + sizeof c + c.stored > (2ull << 30)) { w->err = 1; free(z); return; }
    if (fwrite(&c, sizeof c, 1, w->f) != 1 || (c.stored && fwrite(z ? z : data, 1, (size_t)c.stored, w->f) != c.stored)) w->err = 1;
    else { w->raw += n; w->stored += c.stored + sizeof c; }   /* r157 (03-6) */
    free(z);
}
void cap_put(cap_writer *w, uint32_t tag, uint32_t submit, const void *data, uint64_t n, int compress) { cap_put2(w, tag, submit, data, n, compress, 0); }   /* r167 (03-9) */
int cap_close(cap_writer *w) {
    if (!w || !w->f) return 0;   // r91
    cap_put2(w, CAP_END_, 0, NULL, 0, 0, 1);   /* r167 (03-9): el unico END legitimo */
    /* r171 (03-1): con err puesto el cortocircuito de && no cerraba
     * el FILE y w->f=NULL perdia el handle (fd fugado por captura
     * fallida). Cerrar siempre; el ok mira err y fclose. */
    int cerrado = fclose(w->f) == 0; int ok = !w->err && cerrado; w->f = NULL; return ok;
}
int cap_load(cap_reader *r, const char *path) {
    if (!r || !path) return 0;   // r91
    free(r->buf);   /* r218 (03-9): recargar el mismo reader fugaba el buffer anterior en el memset */
    memset(r, 0, sizeof *r);
    /* r153 (03-5): fopen de un FIFO plantado como captura colgaba
     * el replayer. Solo regular, sin bloquear. */
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC); if (fd < 0) return 0;
    struct stat st; if (fstat(fd, &st) || !S_ISREG(st.st_mode)) { close(fd); return 0; }
    FILE *f = fdopen(fd, "rb"); if (!f) { close(fd); return 0; }
    if (fseeko(f, 0, SEEK_END)) { fclose(f); return 0; } off_t n = ftello(f); if (n < 0 || fseeko(f, 0, SEEK_SET)) { fclose(f); return 0; }
    /* r126 (03-5): el archivo entero se cargaba sin cota: una captura
     * enorme/corrupta era un malloc de GiB y en iOS un jetsam, no un
     * error. La misma cota que un chunk (2 GiB) para el archivo. */
    /* r169 (03-6): si el archivo crecia entre el ftello y la
     * lectura, los bytes anadidos quedaban fuera sin decirlo y
     * se aceptaba una captura distinta de la que hay en disco.
     * Un byte extra tras los n leidos = no es esa captura. */
    /* r188 (03-7): fgetc devolvia EOF tambien por error de lectura, no solo por fin de archivo: una captura con error tras los n bytes se aceptaba como exacta. */
    if (n < 16 || n > (off_t)(2ull << 30) || !(r->buf = malloc((size_t)n)) || fread(r->buf, 1, (size_t)n, f) != (size_t)n || fgetc(f) != EOF || ferror(f)) { fclose(f); free(r->buf); r->buf = NULL; return 0; }
    fclose(f); r->n = (size_t)n;
    uint32_t ver, reservado; memcpy(&ver, r->buf + 8, 4); memcpy(&reservado, r->buf + 12, 4);
    /* r158 (03-8): el segundo u32 de la cabecera (cap_open escribe 0)
     * no se validaba: un valor forjado pasaba como captura v1, como
     * el pad del END antes de r157. */
    if (memcmp(r->buf, CAP_MAGIC, 8) || ver != CAP_VERSION || reservado) { free(r->buf); r->buf = NULL; return -1; }
    r->pos = 16; return 1;
}
int cap_next(cap_reader *r, cap_chunk *c, uint8_t **data) {
    if (!r || !c || !data) return -1;   // r91: *data through null
    *data = NULL;
    if (!r->buf || r->pos > r->n || r->n - r->pos < sizeof *c) return -1;   // r91: pos past the end underflowed the stored check below
    /* r126 (03-5): pos avanzaba sobre la cabecera antes de validar:
     * tras un error, reintentar partia de una posicion corrupta y
     * podia aceptar basura como chunk. Solo se consume al validar. */
    memcpy(c, r->buf + r->pos, sizeof *c);
    if (c->stored > r->n - r->pos - sizeof *c) return -1;
    if (c->tag == CAP_END_) return c->stored || c->raw || c->codec != CAP_RAW || c->submit || c->pad || r->pos + sizeof *c != r->n ? -1 : 0;   /* r157 (03-7): pad forjado y bytes tras el END pasaban como captura valida */   /* r119 (03-8); r144 (03-1): codec/submit forjados en el END */
    /* r91: the raw length was malloc'd before the codec and the stored
     * length were checked: a corrupt chunk header (codec 99, raw
     * 16 GiB, stored 0) allocated its raw size and only then was
     * refused -- on iOS that is a jetsam kill, not a malloc failure.
     * Validate first, and no chunk of a frame capture is past 2 GiB. */
    if (c->pad) return -1;   /* r166 (03-6): pad forjado en un chunk no-END pasaba (cap_put escribe 0; el END ya lo validaba r157) */
    if (c->raw > (2ull << 30)) return -1;
    if (c->codec == CAP_RAW && c->stored != c->raw) return -1;
    /* r169 (03-5): cap_put solo escribe LZFSE con raw >= 256 y
     * stored < raw; un chunk forjado con stored >= raw (o raw
     * corto) no salio del escritor y pasaba al decodificador. */
    if (c->codec == CAP_LZFSE && (c->raw < 256 || !c->stored || c->stored >= c->raw)) return -1;   /* r144 (03-1): LZFSE de 0 bytes con carga pasaba (decode de 0 = 0) */
    if (c->codec != CAP_RAW && c->codec != CAP_LZFSE) return -1;
    uint8_t *d = malloc(c->raw ? (size_t)c->raw : 1); if (!d) return -1;
    if (c->codec == CAP_RAW) { memcpy(d, r->buf + r->pos + sizeof *c, (size_t)c->raw); }
    else if (!compression_decode_buffer || compression_decode_buffer(d, (size_t)c->raw, r->buf + r->pos + sizeof *c, (size_t)c->stored, NULL, COMPRESSION_LZFSE) != c->raw) { free(d); return -1; }   /* r254 (02-1) */
    r->pos += sizeof *c + (size_t)c->stored; *data = d; return 1;   /* r126 (03-5) */
}
void cap_unload(cap_reader *r) { if (!r) return; free(r->buf); memset(r, 0, sizeof *r); }   // r91
void cap_buf_put(cap_buf *b, const void *data, size_t n) {
    if (!b || b->oom || !n) return;
    /* r158 (03-9): sin cota, el buffer crecia pasado el maximo de un
     * chunk (cap_put rechaza >2 GiB) hasta OOM/jetsam en vez de
     * marcar oom: lo que no puede ser un chunk no se acumula. */
    if (!data || n > SIZE_MAX - b->n || b->n + n > (2ull << 30)) { b->oom = 1; return; }
    if (b->n + n > b->cap) {
        size_t c = b->cap ? b->cap : 4096;
        /* r171 (03-3): doblar sin tope pedia hasta casi 4 GiB para un
         * total que ya cabe en el chunk de 2 GiB (r158): jetsam en
         * vez de oom. Crecer como mucho hasta lo que se necesita. */
        while (c < b->n + n) { if (c > (b->n + n) / 2) { c = b->n + n; break; } c *= 2; }
        uint8_t *grown = realloc(b->p, c);
        if (!grown) { b->oom = 1; return; }   // the old buffer stays: dropping the put beats memcpy through the null realloc returned
        b->p = grown; b->cap = c;
    }
    memcpy(b->p + b->n, data, n); b->n += n;
}

// nxnative's capture guards, on Peanuts' op numbering (OP_WAIT_EVENT/OP_WAIT_SYNC are 54/55 here, 56/57 there; the records the Metal capture walks are Peanuts')
// and without its acceleration-structure ops, which Peanuts' record set does not have.
const char *cap_record_unsupported(uint32_t op) {
    if (op == OP_WAIT_EVENT) return "format 1 cannot replay event waits";
    if (op == OP_WAIT_SYNC) return "format 1 cannot replay sync receipt waits";
    return NULL;
}
void cap_queue_note(cap_queue_state *state, uint64_t serial, int waits) {
    if (!state) return;   /* r119 (03-8) */
    /* r133 (03-9): la primera cola con serial 0 dejaba first=0 y
     * la segunda se tomaba por primera: captura multiqueue sin
     * marcar. seen aparte del serial. */
    unsigned flags = waits ? CAP_QUEUE_WAIT : 0;
    /* r135 (03-3): seen=1 se publicaba antes que first: un segundo hilo
     * con la MISMA cola leia first todavia 0 y marcaba MULTIPLE en falso
     * (captura rechazada sin multiqueue). seen: 0 sin cola, 1 publicando
     * first, 2 publicado; el perdedor espera al 2 antes de comparar. */
    int seen = 0;
    if (atomic_compare_exchange_strong_explicit(&state->seen, &seen, 1, memory_order_acq_rel, memory_order_acquire)) {
        atomic_store_explicit(&state->first, serial, memory_order_relaxed);
        atomic_store_explicit(&state->seen, 2, memory_order_release);
    } else {
        /* r243 (03-2): el giro era sin cota: si el publicador queda
         * desalojado entre el CAS y el store (presion de CPU) cada
         * nota de cola giraba quemando un nucleo. La publicacion es
         * dos stores: tras unos giros se da por no confirmada y la
         * captura se marca multiqueue (se rechaza, como ya hacia un
         * serial distinto) en vez de colgar el hilo que graba. */
        int spin = 0;
        while (atomic_load_explicit(&state->seen, memory_order_acquire) == 1 && spin++ < 10000) sched_yield();   /* r204 (03-10) */
        if (atomic_load_explicit(&state->seen, memory_order_acquire) == 1 ||
            atomic_load_explicit(&state->first, memory_order_relaxed) != serial) flags |= CAP_QUEUE_MULTIPLE;
    }
    if (flags) atomic_fetch_or_explicit(&state->unsupported, flags, memory_order_relaxed);
}
const char *cap_queue_unsupported(const cap_queue_state *state) {
    if (!state) return "format 1 cannot capture without queue state";   /* r119 (03-8) */
    unsigned flags = atomic_load_explicit(&state->unsupported, memory_order_relaxed);
    if (flags & CAP_QUEUE_WAIT) return "format 1 cannot capture logical event or sync waits";
    if (flags & CAP_QUEUE_MULTIPLE) return "format 1 cannot capture multiple logical NVN queues";
    return NULL;
}
