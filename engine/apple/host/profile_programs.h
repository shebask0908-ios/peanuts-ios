// DM_PROFILE_PROGRAMS (programs.bin / vk_programs.bin): the profile's
// program list of the original (upstream vka_pso.c pcl_open,
// plearn_parse, prog_parts). A record is a program's stage keys as
// nvnProgramSetShaders makes them (prog_key: the first 8 bytes of the
// SHA-256 of the control section and code, the same 16-hex-digit key
// shader_map.tsv is keyed by) plus the state its shader parts are
// keyed by when a draw asked for other than the usual. PNTPGRP3: a
// 16-byte header (magic, rec_size 144) and 144-byte records; legacy:
// 64-byte records, the tex_u/tex_s tail absent (zero).
//
// The original's consumer compiles Vulkan shader parts for the exact
// state of each record (and rejects compute: prog_parts requires a
// vertex shader and no compute stage). Metal has no shader parts: its
// equivalent prebuild is the unspecialized base of a (vertex, pixel)
// pair (nvn_mtl.m pre_desc/pre_pair, the shader_pairs.tsv bases). So
// only a record that names exactly that base is consumed here: two
// stages and the base state (no fs variant, alpha test, alpha to
// coverage, depth clamp, polygon mode, patch control points, vertex
// or texture retype; samples 0/1, as prog_parts reads 0 as 1). Every
// other record is left to the draws, counted by the caller, never
// silently treated as prepared. Which stage each key is comes from
// the shader map, as in prog_get; the caller resolves it.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef struct {
    uint8_t md[6][8];
    uint8_t n, fs_variant, alpha_func, a2c, samples, depth_clamp,
        poly_mode, pad;   // pad: patch control points (prog_parts)
    uint32_t vin_u, vin_s;
    uint64_t tex_u[5], tex_s[5];
} pn_profile_program;

static inline uint32_t pn_pp_le32(const uint8_t *p) {
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 |
           (uint32_t)p[3] << 24;
}
static inline uint64_t pn_pp_le64(const uint8_t *p) {
    return (uint64_t)pn_pp_le32(p) | (uint64_t)pn_pp_le32(p + 4) << 32;
}

// Exact format only (the launcher already validated it in
// ArranqueHost.c; this is the defence behind it): a PNTPGRP3 file
// whose rec_size is not 144 or whose tail is not whole records, and
// a legacy file that is not whole 64-byte records, parse as nothing
// rather than as a truncated prefix. Returns 1 and the record count
// (filling at most cap records) or 0 for no usable list. A valid
// empty PNTPGRP3 list returns 1 with zero records.
static inline int pn_pp_shape(const uint8_t *buf, size_t len, size_t *rec,
                              size_t *off, size_t *n, int *is_v3) {
    if (is_v3) *is_v3 = 0;
    if (rec) *rec = 0;
    if (off) *off = 0;
    if (n) *n = 0;   /* r195 (04-6): un fallo dejaba rec/off/n de la lista anterior */
    if (!buf || !len || !rec || !off || !n) return 0;
    /* r239 (04-1): un PNTPGRP4 (formato futuro) no es legacy: con
     * cabecera de 16 y registros de 144 su largo puede ser multiplo
     * de 64 (3 registros: 448) y se parseaba como 7 registros legacy
     * desde el magic. Magic de la familia que no es el 3: nada, como
     * un v3 con rec_size ajeno. */
    if (len >= 8 && !memcmp(buf, "PNTPGRP", 7) && buf[7] != '3') return 0;
    int v3 = len >= 8 && !memcmp(buf, "PNTPGRP3", 8);
    if (v3) {
        if (len < 16 || pn_pp_le64(buf + 8) != 144 ||
            (len - 16) % 144 != 0)
            return 0;
        *rec = 144;
        *off = 16;
        *n = (len - 16) / 144;
    } else {
        if (len % 64 != 0) return 0;
        *rec = 64;
        *off = 0;
        *n = len / 64;
    }
    if (is_v3) *is_v3 = v3;
    return 1;
}
static inline void pn_pp_decode(const uint8_t *r_, size_t rec,
                                pn_profile_program *d) {
    if (!d) return;
    /* r230 (04-8): d sobre el registro: el memset lo borraba antes
     * de decodificarlo. Foto del registro (144 como mucho). */
    uint8_t rv[144]; const uint8_t *r = NULL;
    if (r_ && (rec == 64 || rec == 144)) { memcpy(rv, r_, rec); r = rv; }
    memset(d, 0, sizeof *d);
    if (!r || (rec != 64 && rec != 144)) return;   // r76
    memcpy(d->md, r, sizeof d->md);
    d->n = r[48];
    d->fs_variant = r[49];
    d->alpha_func = r[50];
    d->a2c = r[51];
    d->samples = r[52];
    d->depth_clamp = r[53];
    d->poly_mode = r[54];
    d->pad = r[55];
    d->vin_u = pn_pp_le32(r + 56);
    d->vin_s = pn_pp_le32(r + 60);
    if (rec == 144)
        for (int k = 0; k < 5; k++) {
            d->tex_u[k] = pn_pp_le64(r + 64 + 8 * k);
            d->tex_s[k] = pn_pp_le64(r + 104 + 8 * k);
        }
}
static inline int pn_profile_programs_parse(const uint8_t *buf, size_t len,
                                            pn_profile_program *dst,
                                            size_t cap, size_t *out_n,
                                            int *is_v3) {
    if (out_n) *out_n = 0;
    if (is_v3) *is_v3 = 0;
    size_t rec, off, n;
    if (!pn_pp_shape(buf, len, &rec, &off, &n, is_v3)) return 0;
    if (out_n) *out_n = n;
    if (!dst) cap = 0;
    size_t fill = n < cap ? n : cap;
    for (size_t i = 0; i < fill; i++)
        pn_pp_decode(buf + off + i * rec, rec, &dst[i]);
    return 1;
}
// One record by index, decoded in place (r29: the Metal consumer
// walked a malloc'd copy of every record -- 152 bytes a record on
// top of the file itself, under LiveContainer's memory limit --
// when the file is already in memory whole).
static inline int pn_profile_program_at(const uint8_t *buf, size_t len,
                                        size_t i, pn_profile_program *dst) {
    size_t rec, off, n;
    if (dst) memset(dst, 0, sizeof *dst);   /* r195 (04-6): un fallo dejaba el registro anterior en dst */
    if (!dst || !pn_pp_shape(buf, len, &rec, &off, &n, NULL) || i >= n)
        return 0;
    pn_pp_decode(buf + off + i * rec, rec, dst);
    return 1;
}

// The record names exactly the base the Metal prebuild makes.
static inline int pn_profile_program_base_state(const pn_profile_program *r) {
    static const uint8_t zero[8] = {0};
    if (!r || r->n != 2 || r->fs_variant || r->alpha_func || r->a2c ||
        r->samples > 1 || r->depth_clamp || r->poly_mode || r->pad ||
        r->vin_u || r->vin_s || !memcmp(r->md[0], zero, 8) ||
        !memcmp(r->md[1], zero, 8) || !memcmp(r->md[0], r->md[1], 8))
        return 0;
    for (int k = 2; k < 6; k++) if (memcmp(r->md[k], zero, 8)) return 0;   /* r113: claves de etapas extra con n=2 se trataban como base exacta */
    for (int k = 0; k < 5; k++)
        if (r->tex_u[k] || r->tex_s[k]) return 0;
    return 1;
}

// A stage key as shader_map.tsv spells it: 16 lowercase hex digits.
static inline void pn_profile_program_key(const uint8_t md[8], char out[17]) {
    if (!out) return;
    if (!md) { out[0] = '\0'; return; }   /* r193 (04-3): out quedaba con la clave anterior sin terminar */
    static const char hex[] = "0123456789abcdef";
    uint8_t mv[8]; memcpy(mv, md, sizeof mv);   /* r230 (04-8): out sobre md escribe 2 por byte y pisa md[4..] sin leer */
    for (int i = 0; i < 8; i++) {
        out[2 * i] = hex[mv[i] >> 4];
        out[2 * i + 1] = hex[mv[i] & 15];
    }
    out[16] = '\0';
}
