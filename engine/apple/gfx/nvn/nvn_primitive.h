// Expand lists, fans, quads and quad strips into triangle lists, respecting NVN primitive restart.
#pragma once
#include <stdint.h>
#include <string.h>

// Two successive pairs A,B and C,D enclose A,B,D,C. Use NVIDIA's quad-strip
// diagonal A-D and keep A first in both triangles so Metal's first-vertex
// flat shading matches NVN's default FIRST convention and QUADS (also prim_restart.metal).
static inline size_t nvn_quad_strip_triangles(size_t count) {
    return count < 4 ? 0 : (count / 2 - 1) * 2;
}
static inline void nvn_quad_strip_emit(uint32_t *out, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    if (!out) return;   // r32
    out[0] = a; out[1] = b; out[2] = d;
    out[3] = a; out[4] = d; out[5] = c;
}

static inline uint32_t nvn_expand_primitive(uint32_t *out, const uint8_t *src, uint32_t count,
                                           unsigned bytes, unsigned primitive, int restart, uint32_t restart_index) {
    /* r32: an unknown index size read 4 bytes a vertex past the index
     * buffer, an unknown primitive expanded as quads, and used wrapped
     * past the caller's arena. None of those is a draw. */
    if (!out || count > UINT32_MAX / 3 || (src && bytes != 1 && bytes != 2 && bytes != 4) || (primitive != 4 && primitive != 6 && primitive != 7 && primitive != 8)) return 0;
    /* r230 (03-3): out solapando src escribe indices expandidos
     * (hasta 3 por vertice) sobre indices aun sin leer. */
    if (src && count) { uintptr_t o = (uintptr_t)out, s = (uintptr_t)src;
        if ((o >= s && o - s < (size_t)count * bytes) || (s > o && s - o < (size_t)count * 3 * sizeof *out)) return 0; }
    uint32_t used = 0, have = 0, first = 0, previous = 0, quad[4];
    if (src && bytes < 4) restart_index &= bytes == 1 ? 0xffu : 0xffffu;   /* r194 (03-10): un restart 0xffffffff con indices u8/u16 nunca casaba (la geometria ya enmascara por isz); el restart es del ancho del indice */
    int do_restart = src && restart, is_fan = primitive == 6, is_tris = primitive == 4, is_qstrip = primitive == 8;   /* r177 (02-10): invariantes re-comprobados por indice expandido */
    for (uint32_t i = 0; i < count; i++) {
        uint32_t index = 0;
        if (!src) index = i;   // DrawArrays: first is applied as the base vertex
        else if (bytes == 1) index = src[i];
        else if (bytes == 2) { uint16_t value; memcpy(&value, src + (size_t)i * 2, 2); index = value; }
        else memcpy(&index, src + (size_t)i * 4, 4);
        if (do_restart && index == restart_index) { have = 0; continue; }   /* r109: restart es de draws indexados; en DrawArrays el indice sintetico i no es un restart; r177 (02-10) */
        if (is_fan) {
            if (!have) first = index;
            else if (have >= 2) { out[used++] = first; out[used++] = previous; out[used++] = index; }
            previous = index;
            if (have < 2) have++;
        } else if (is_tris) {   /* r177 (02-10) */
            quad[have++] = index;
            if (have == 3) { out[used++] = quad[0]; out[used++] = quad[1]; out[used++] = quad[2]; have = 0; }
        } else {
            quad[have++] = index;
            if (have == 4 && is_qstrip) {   /* r177 (02-10) */
                nvn_quad_strip_emit(out + used, quad[0], quad[1], quad[2], quad[3]);
                used += 6;
                quad[0] = quad[2]; quad[1] = quad[3]; have = 2;
            } else if (have == 4) {
                out[used++] = quad[0]; out[used++] = quad[1]; out[used++] = quad[2];
                out[used++] = quad[0]; out[used++] = quad[2]; out[used++] = quad[3];
                have = 0;
            }
        }
    }
    return used;
}
