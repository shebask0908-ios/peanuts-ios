#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "nvn_obj.h"
#include "nvn_pso_ds.h"

typedef struct {
    const void *vs, *fs; uint32_t cfmt[8], dfmt, sfmt, samples, blend_en, chmask, a2c; blend_st blend[8];
    va_st attr[16]; vs_st stream[16];
    uint8_t lmap[8]; const void *fsfn;
    uint32_t atest, logic;   // atest: 1 = drawn with the alpha test, the fragment from the shader's side library <key>_bx (nvn_mtl.m atest_key); last, so a prewarm row written before it reads as 0
                             // logic: 1 = drawn with a logic operation, the fragment from the side library <key>_bx (lop_key); in what was padding (0 in older rows)
    va_st attr_hi[16];       // NVN2's attributes 16 to 31 (pso_key_attr); last, so a prewarm row written before them reads as 0
    uint8_t border, sb_checked, gmem_wide, pso_pad; // border: a sampler has a twin (border_need). sb_checked: keep bounded c[0] storage-buffer length-table tests (omits FN_OFF_SB; 0 = common fast path where eligible c[0] bindings fit). gmem_wide: enable >1 TiB 4-level radix gmem_map fallback (FN_OFF_GMEM_WIDE; 0 = common <=1 TiB L1/L2 fast path). Occupies the former uint32_t border slot (little-endian: byte 0 = border, bytes 1..3 were 0), keeping sizeof(pso_key) unchanged so older prewarm rows deserialize identically.
    uint8_t early_read_only, pool_mark_off, sparse, bias_clamp; // early_read_only: a fragment with discard can test read-only depth early. pool_mark_off: bindless pool read marks compiled out (FN_OFF_POOL_MARK).
                                                               // sparse: a bounded storage/uniform binding needs the sparse page-table fallback (omits FN_OFF_SPARSE; 0 = common non-sparse fast path).
                                                               // bias_clamp: software polygon-offset-before-clamp mode (0=off, 1=greater, 2=less, 3=any; DM_NVN_BIAS_CLAMP). Occupies former zero padding, keeping sizeof(pso_key) unchanged.
} pso_key;
static inline va_st pso_key_attr(const pso_key *k, int a) {
    va_st z; memset(&z, 0, sizeof z);
    if (!k || a < 0 || a >= 32) return z;   // r32: a outside 0..31 read past the key
    return a < 16 ? k->attr[a] : k->attr_hi[a - 16];
}

typedef struct {
    uint8_t kind, fbmask;
    int8_t fx[32];
} pso_fz_desc;

typedef struct { char vs[24], fs[24]; uint8_t vs_stage, fs_stage, merged, fz; pso_fz_desc fz_desc; pso_key k; } pso_skey;

// Drop blend factors when blending is disabled, and blend / mask bits for absent normal-pass attachments. Merged passes index logical blend / mask state through lmap,
// so physical formats cannot decide which logical targets to drop. Depth / stencil formats stay for MTLDevice pipelines, paired for combined storage (nvn_pso_ds.h). Normalize both live keys and old prewarm rows.
// See docs/reference/shaders.md, Pipeline keys omit unused colour state; measurements belong to the linked game notes.
static inline void pso_key_norm(pso_key *k, int merged) {
    if (!k) return;   // r32
    pso_ds_pair(&k->dfmt, &k->sfmt);
    for (int i = 0; i < 8; i++) {
        if (!merged && !k->cfmt[i]) { k->blend_en &= ~(1u << i); k->chmask &= ~(0xfu << (4 * i)); }
        if (!(k->blend_en >> i & 1)) memset(&k->blend[i], 0, sizeof k->blend[i]);
        else k->blend[i].pad = 0;
    }
}

/* r238 (03-2): el hex serializa la clave entera, padding interno
 * incluido, y pso_skey_from copiaba la clave viva tal cual: si el
 * rellenador no partia de una clave a cero, dos draws identicos
 * daban filas distintas segun la basura del padding. Cero en cada
 * hueco entre campos (y en la cola), sea cual sea el layout de la
 * variante que compile; los campos no se tocan. Al parsear tambien,
 * para que una fila vieja con basura en el padding case con la
 * clave viva en vez de precalentar una que ningun draw produce. */
static inline void pso_key_zero_pad(pso_key *k) {
    if (!k) return;
    char *b = (char *)k;
#define PSO_GAP(a, bb) memset(b + offsetof(pso_key, a) + sizeof k->a, 0, offsetof(pso_key, bb) - (offsetof(pso_key, a) + sizeof k->a))
    PSO_GAP(vs, fs); PSO_GAP(fs, cfmt); PSO_GAP(cfmt, dfmt); PSO_GAP(dfmt, sfmt); PSO_GAP(sfmt, samples);
    PSO_GAP(samples, blend_en); PSO_GAP(blend_en, chmask); PSO_GAP(chmask, a2c); PSO_GAP(a2c, blend);
    PSO_GAP(blend, attr); PSO_GAP(attr, stream); PSO_GAP(stream, lmap); PSO_GAP(lmap, fsfn);
    PSO_GAP(fsfn, atest); PSO_GAP(atest, logic); PSO_GAP(logic, attr_hi); PSO_GAP(attr_hi, border);
    PSO_GAP(border, sb_checked); PSO_GAP(sb_checked, gmem_wide); PSO_GAP(gmem_wide, pso_pad);
    PSO_GAP(pso_pad, early_read_only); PSO_GAP(early_read_only, pool_mark_off);
    PSO_GAP(pool_mark_off, sparse); PSO_GAP(sparse, bias_clamp);
#undef PSO_GAP
    memset(b + offsetof(pso_key, bias_clamp) + sizeof k->bias_clamp, 0,
           sizeof *k - (offsetof(pso_key, bias_clamp) + sizeof k->bias_clamp));
}

/* r141 (03-1): una clave con controles/ESC se serializaba y
 * pso_skey_parse la rechazaba: la fila recien escrita no casaba.
 * Como un stage invalido, no se serializa. */
static inline int pso_skey_key_ok(const char *key, size_t n) {
    const char *z = memchr(key, 0, n);
    if (!z || z == key) return 0;
    for (const char *p = key; p < z; p++) if ((unsigned char)*p < 0x20 || (unsigned char)*p >= 0x7f) return 0;   /* r192 (03-3): >=0x80 pasaba aqui y el parse lo rechazaba (char con signo < 0x20) */
    return 1;
}
static inline void pso_skey_from(const pso_key *k_, NvShader *vs_, NvShader *fs_, int merged, const pso_fz_desc *fz_, pso_skey *out) {
    if (!out) return;   // r32
    /* r230 (03-7): k/fz/vs/fs dentro de out (p. ej. &out->k): el
     * memset de out los borraba antes de copiarlos y salia la clave
     * cero. Foto de las entradas antes de limpiar la salida. */
    pso_key kv; pso_fz_desc fzv;
    const pso_key *k = NULL; const pso_fz_desc *fz = NULL;
    char vs_key[sizeof ((pso_skey *)0)->vs], fs_key[sizeof ((pso_skey *)0)->fs];
    int vs_stage = -1, fs_stage = -1;
    if (k_) { kv = *k_; k = &kv; }
    if (fz_) { fzv = *fz_; fz = &fzv; }
    if (vs_) { memcpy(vs_key, vs_->key, sizeof vs_key); vs_stage = vs_->stage; }
    if (fs_) { memcpy(fs_key, fs_->key, sizeof fs_key); fs_stage = fs_->stage; }
    memset(out, 0, sizeof *out);
    if (!k) return;
    memcpy(&out->k, k, sizeof out->k);
    if (out->k.sb_checked > 1) out->k.sb_checked = (k->sb_checked == 255) ? 1 : 0;   // partial runtime per-binding masks depend on live bindings; serialize canonical 0/1
    /* r141 (03-1): pso_pad no nulo y flags booleanos >1 se copiaban
     * crudos y el parse rechazaba la fila recien escrita (la clase
     * de r133/r136/r138). Pad a 0 y booleanos a su verdad; un
     * bias_clamp >3 sigue rechazado al parsear (modo desconocido,
     * no se inventa como 0). */
    out->k.pso_pad = 0;
    out->k.atest = !!out->k.atest; out->k.logic = !!out->k.logic;
    out->k.border = !!out->k.border; out->k.gmem_wide = !!out->k.gmem_wide;
    out->k.early_read_only = !!out->k.early_read_only;
    out->k.pool_mark_off = !!out->k.pool_mark_off; out->k.sparse = !!out->k.sparse;
    out->k.a2c = !!out->k.a2c; out->k.blend_en &= 0xff;
    out->k.vs = out->k.fs = out->k.fsfn = NULL;
    /* r79 */
    /* r138 (03-10): una clave vacia serializaba su stage y
     * pso_skey_parse lo canonicalizaba a 0: la fila recien escrita
     * no casaba con la clave viva que la produjo. Sin clave, sin
     * stage, como al parsear. */
    if (vs_ && vs_stage >= 0 && vs_stage <= 7 && pso_skey_key_ok(vs_key, sizeof out->vs)) { memcpy(out->vs, vs_key, sizeof out->vs); out->vs_stage = (uint8_t)vs_stage; }
    if (fs_ && !k->bias_clamp && fs_stage >= 0 && fs_stage <= 7 && pso_skey_key_ok(fs_key, sizeof out->fs)) { memcpy(out->fs, fs_key, sizeof out->fs); out->fs_stage = (uint8_t)fs_stage; }
    out->merged = merged != 0;
    pso_key_norm(&out->k, out->merged);   /* r192 (03-4): blend/pad/dfmt sin normalizar serializaban y el parse normalizaba: la fila no casaba */
    pso_key_zero_pad(&out->k);   /* r238 (03-2) */
    /* r136 (02-2): con bias_clamp (o fs invalido/sin NUL) el
     * fragment no se serializa y fz=1 sin fs hacia que
     * pso_skey_parse rechazara la fila recien escrita (r107).
     * fz solo acompana a un fragment serializado. */
    out->fz = k->fsfn != NULL && out->fs[0] != 0;
    /* r133 (03-7): con fsfn nulo out->fz=0 y el desc copiado
     * (kind/fbmask) hacia que pso_skey_parse rechazara la fila
     * que esta misma funcion acababa de serializar. */
    if (fz && out->fz && fz->kind <= 1) { memcpy(&out->fz_desc, fz, sizeof out->fz_desc);
        /* r192 (03-4): fx fuera de fbmask (o tras el octavo target)
         * se copiaba crudo y el parse lo canonicalizaba a 0: la fila
         * recien escrita no casaba con la clave que la produjo. */
        for (int q = 0; q < 32; q++) if (q >= 8 || !(out->fz_desc.fbmask >> q & 1)) out->fz_desc.fx[q] = 0; }   /* r138 (02-6): un kind desconocido se copiaba y el parse rechazaba la fila recien escrita */
    else if (fz && out->fz) out->fz = 0;   /* r138 (02-6): sin desc valido, fz no acompana (pso_fz_valid ya lo leia como sin efecto) */
}

static inline void pso_skey_hex(const pso_skey *key, char *out) {
    if (!key || !out) return;   // r32
    static const char hex[] = "0123456789abcdef";
    /* r230 (03-8): out sobre la clave escribe 2 bytes por byte
     * leido y pisa bytes aun sin leer (gemelo pn_profile_program_key
     * en 04). Foto de la clave; el parse inverso si es en sitio
     * seguro a longitud plena (escribe tras lo leido). */
    pso_skey snap = *key;
    const uint8_t *p = (const uint8_t *)&snap;
    for (size_t i = 0; i < sizeof *key; i++) { out[i * 2] = hex[p[i] >> 4]; out[i * 2 + 1] = hex[p[i] & 15]; }
    out[sizeof *key * 2] = 0;
}

static inline int pso_skey_parse(const char *hex, pso_skey *out) {
    size_t n = sizeof *out * 2, old2 = n - 2 * (sizeof out->k.border + sizeof out->k.sb_checked + sizeof out->k.gmem_wide + sizeof out->k.pso_pad + sizeof out->k.early_read_only + sizeof out->k.pool_mark_off + sizeof out->k.sparse + sizeof out->k.bias_clamp), old1 = old2 - 2 * sizeof out->k.attr_hi, old = old1 - 2 * (sizeof out->k.atest + sizeof out->k.logic);   // a row from before the border field, before the high attributes, or also before the alpha test field: the key without them
    /* r146 (02-1): strlen entero (cuatro veces) de una fila de
     * prewarm artesanal de megabytes antes de rechazarla por
     * longitud; strnlen para en el tamaño mayor valido. */
    if (!hex || !out) return -1;   // r32
    size_t hex_len = strnlen(hex, n + 1);
    if (hex_len != n && hex_len != old2 && hex_len != old1 && hex_len != old) { memset(out, 0, sizeof *out); return -1; }   /* r195 (03-4): este rechazo dejaba la clave anterior en out; el resto ya lo limpiaba */
    if (hex_len != n) { n = hex_len; memset(out, 0, sizeof *out); }
    uint8_t *p = (uint8_t *)out;
    for (size_t i = 0; i < n; i += 2) {
        int a = hex[i] >= '0' && hex[i] <= '9' ? hex[i] - '0' : hex[i] >= 'a' && hex[i] <= 'f' ? hex[i] - 'a' + 10 : hex[i] >= 'A' && hex[i] <= 'F' ? hex[i] - 'A' + 10 : -1;
        int b = hex[i + 1] >= '0' && hex[i + 1] <= '9' ? hex[i + 1] - '0' : hex[i + 1] >= 'a' && hex[i + 1] <= 'f' ? hex[i + 1] - 'a' + 10 : hex[i + 1] >= 'A' && hex[i + 1] <= 'F' ? hex[i + 1] - 'A' + 10 : -1;
        if (a < 0 || b < 0) { memset(out, 0, sizeof *out); return -1; }   // r79
        p[i / 2] = (uint8_t)(a << 4 | b);
    }
    // Reject non-zero struct padding and unknown flag values:
    // keeping them would prewarm pipelines under keys live draws can never match.
    for (size_t i = offsetof(pso_skey, fz_desc) + sizeof out->fz_desc; i < offsetof(pso_skey, k); i++) if (p[i]) { memset(out, 0, sizeof *out); return -1; }
    if (out->merged > 1 || out->fz > 1 || out->k.atest > 1 || out->k.logic > 1 || out->k.border > 1 ||
        out->k.sb_checked > 1 || out->k.gmem_wide > 1 || out->k.pso_pad ||
        out->k.early_read_only > 1 || out->k.pool_mark_off > 1 || out->k.sparse > 1 || out->k.bias_clamp > 3 ||
        /* r79 */
        out->k.a2c > 1 || out->k.blend_en > 0xff || out->vs_stage > 7 || out->fs_stage > 7 ||
        !out->k.samples || out->k.samples > 64 || (out->k.samples & (out->k.samples - 1)) ||
        !pso_formats_valid(out->k.cfmt, out->k.dfmt, out->k.sfmt) ||
        out->fz_desc.kind > 1 || (!out->fz && (out->fz_desc.kind || out->fz_desc.fbmask)) ||
        /* r102: pso_skey_from anula vs/fs/fsfn al serializar; una fila
         * con punteros no nulos no casa con ningún draw vivo (y el
         * prewarm podría desreferenciarlos). */
        out->k.vs || out->k.fs || out->k.fsfn ||
        !memchr(out->vs, 0, sizeof out->vs) || !memchr(out->fs, 0, sizeof out->fs))
        { memset(out, 0, sizeof *out); return -1; }   // r79
    for (int i = 0; out->vs[i] || out->fs[i]; i++)
        if ((out->vs[i] && (out->vs[i] < 0x20 || out->vs[i] == 0x7f)) ||
            (out->fs[i] && (out->fs[i] < 0x20 || out->fs[i] == 0x7f)))
            { memset(out, 0, sizeof *out); return -1; }
    /* r102: canonicalizar lo que ninguna clave viva distingue: basura
     * tras el NUL de vs/fs (el bucle de arriba se para en el primer
     * índice con ambos a 0) y fx[] sin fz (kind/fbmask ya se rechazan;
     * fx quedaba y la fila nunca casaba). */
    { char *z = memchr(out->vs, 0, sizeof out->vs); memset(z, 0, sizeof out->vs - (size_t)(z - out->vs)); }
    { char *z = memchr(out->fs, 0, sizeof out->fs); memset(z, 0, sizeof out->fs - (size_t)(z - out->fs)); }
    if (!out->fz) memset(out->fz_desc.fx, 0, sizeof out->fz_desc.fx);
    /* r107 (03-8): combinaciones que pso_skey_from nunca produce
     * precalentaban pipelines bajo claves que ningun draw vivo casa:
     * bias_clamp omite el fragment al serializar, y fz viene de fsfn,
     * que acompana a un fragment. fx solo donde fbmask lo nombra
     * (y nada tras el octavo target): se canonicaliza a 0. */
    if ((out->k.bias_clamp && out->fs[0]) || (out->fz && !out->fs[0]))
        { memset(out, 0, sizeof *out); return -1; }
    for (int q = 0; q < 32; q++) if (q >= 8 || !(out->fz_desc.fbmask >> q & 1)) out->fz_desc.fx[q] = 0;
    if (!out->vs[0]) out->vs_stage = 0;
    if (!out->fs[0]) out->fs_stage = 0;
    for (int q = 0; q < 8; q++) if (out->k.lmap[q] > 7) { memset(out, 0, sizeof *out); return -1; }   /* r110: lmap indexa los 8 targets logicos; un valor mayor precalentaba una clave que ningun draw vivo casa */
    pso_key_norm(&out->k, out->merged);
    pso_key_zero_pad(&out->k);   /* r238 (03-2): fila vieja con basura en el padding = la misma clave */
    return 0;
}

// The readable-tile entry point (<key>_bf / main0_f) declares every framebuffer-fetch input as float4 [[color(q)]].
// Reading an integer attachment as float violates Metal's type-matching contract and crashes Apple's MTLCompilerService
// (unable to legalize instruction in agc.read_framebuffer.Uint32...v4f32, #3741).
static inline int pso_fz_valid(const pso_skey *sk) {
    if (!sk) return 0;   // r32: no key is not a valid key
    if (!sk->fz || sk->fz_desc.kind != 1) return 1;
    for (int q = 0; q < 8; q++)
        if ((sk->fz_desc.fbmask >> q & 1) && pso_color_int_kind(sk->k.cfmt[q])) return 0;
    return 1;
}

// M rows carry their optional object shader separately. They never use a tile-specialized fragment or a vertex layout.
static inline int pso_mesh_skey_parse(const char *hex, pso_skey *out) {
    if (pso_skey_parse(hex, out)) return -1;
    if (!out->vs[0] || (out->vs_stage != 4 && out->vs_stage != 7) ||
        (out->fs[0] && out->fs_stage != 1) || out->merged || out->fz || out->k.bias_clamp ||
        out->k.vs || out->k.fs || out->k.fsfn || !pso_formats_valid(out->k.cfmt, out->k.dfmt, out->k.sfmt)) { memset(out, 0, sizeof *out); return -1; }   /* r195 (03-4): el rechazo mesh dejaba la clave parseada en out */
    out->vs_stage = 4;   // An older prewarm S row could load this mesh with NVN2's stage 7; warm_parse also checks the shader map.
    memset(out->k.attr, 0, sizeof out->k.attr);
    memset(out->k.attr_hi, 0, sizeof out->k.attr_hi);
    memset(out->k.stream, 0, sizeof out->k.stream);
    return 0;
}
