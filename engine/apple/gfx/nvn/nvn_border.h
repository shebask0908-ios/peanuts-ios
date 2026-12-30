// Border colours Metal has no sampler state for (pure function, unit test tests/t_border.m). NVN takes any RGBA colour, Metal has three (MTLSamplerBorderColor 0 transparent black,
// 1 opaque black, 2 opaque white). The sampler gets the nearest, bn. When the colour B is none of them, a wrap mode reaches the border and the sampler filters linearly (a min / max
// reduction does not), a twin with another Metal colour bw lets the shader correct its samples, r = s_n + (s_w - s_n) k with k = (B - Bn) / (Bw - Bn) per channel
// (dmsh_rewrite.py border_emu): exact, since a filtered sample is linear in the border colour. bw must differ from bn in every channel where B does; when no colour does that beside
// the nearest one, bn becomes transparent black and bw opaque white, which differ in all four. Tears of the Kingdom's grass bend map samples with border (0.5, 0.5, 0.5, 0.5)
#pragma once
#include <math.h>
#include <stdint.h>
#include <string.h>

static const float nvn_mtl_border[3][4] = { {0, 0, 0, 0}, {0, 0, 0, 1}, {1, 1, 1, 1} };
// B: NVN's border colour; wrap: the s, t, r wrap modes (NVN: 4 mirror-clamp-to-border, 5 clamp-to-border); reduction: NVN's (1 min, 2 max). → whether a twin is needed; bn always,
// bw and k only then
static inline int nvn_border(const float B_[4], const uint8_t wrap_[3], int reduction, int *bn, int *bw, float k[4]) {
    /* r230 (03-4): B/wrap alias de k: el memset de k los borraba
     * antes de leerlos (border negro sin twin). Foto primero; y
     * bn==bw no puede guardar los dos: sin twin, bn el cercano. */
    float Bv[4] = {0, 0, 0, 0}; uint8_t wrapv[3] = {0, 0, 0};
    if (B_) memcpy(Bv, B_, sizeof Bv);
    if (wrap_) memcpy(wrapv, wrap_, sizeof wrapv);
    const float *B = B_ ? Bv : NULL; const uint8_t *wrap = wrap_ ? wrapv : NULL;
    if (bw && bw == bn) bw = NULL;
    if (bw) *bw = -1;
    if (k) memset(k, 0, 4 * sizeof *k);   /* r195 (03-5): sin twin, bw/k quedaban del sampler anterior */
    if (!bn) return 0;
    *bn = 0;
    if (!B) return 0;   /* r193 (03-2): bn siempre (contrato): sin bw/k/wrap el cercano se calcula igual abajo */
    /* r32: a NaN/Inf channel made k NaN/Inf and the shader correction
     * poisoned every border sample; no twin for a colour Metal cannot
     * be handed either. The nearest colour alone stands. */
    for (int c = 0; c < 4; c++) if (!isfinite(B[c])) return 0;
    /* r108: el «más cercano» solo miraba R y A: (0.4,1,1,1) salía negro
     * opaco (distancia 1.47) en vez de blanco opaco (0.6). Distancia
     * euclídea en los cuatro canales a los tres colores Metal. */
    /* r112: con |B| ~1e30 el cuadrado en float era inf para los
     * tres colores y el "mas cercano" quedaba el 0; en double sin
     * escalar las distancias empatan por redondeo. Escalado por
     * max|B| el orden se conserva y no desborda. */
    { double mejor = 0; *bn = 0;
      /* |B-c|^2 = |B|^2 + (|c|^2 - 2 B.c): el orden lo da el segundo
       * termino, en double sin desbordar ni empatar por redondeo. */
      for (int c = 0; c < 3; c++) { double d = 0;
          for (int ch = 0; ch < 4; ch++) d += (double)nvn_mtl_border[c][ch] * nvn_mtl_border[c][ch] - 2.0 * B[ch] * nvn_mtl_border[c][ch];
          if (!c || d < mejor) { mejor = d; *bn = c; } } }
    /* r133 (03-6): memcmp distinguia -0.0 de 0.0 y un border
     * (-0,0,0,0) pedia twin con k=0; igualdad por canal. */
    for (int c = 0; c < 3; c++) { int eq = 1; for (int ch = 0; ch < 4; ch++) eq &= B[ch] == nvn_mtl_border[c][ch]; if (eq) { *bn = c; return 0; } }
    if (!wrap || !bw || !k) return 0;   /* r193 (03-2) */
    int border = 0; for (int i = 0; i < 3; i++) border |= wrap[i] == 4 || wrap[i] == 5;
    if (!border || reduction == 1 || reduction == 2) return 0;   // r77; r110: una reduccion fuera de {0,1,2} no es min/max y no suprime el twin
    int bn_cercano = *bn;
    for (int pass = 0; pass < 2; pass++) {
        if (pass) *bn = 0;
        for (int c = 0; c < 3; c++) { if (c == *bn) continue; int ok = 1;
            for (int ch = 0; ch < 4; ch++) ok &= nvn_mtl_border[c][ch] != nvn_mtl_border[*bn][ch] || B[ch] == nvn_mtl_border[*bn][ch];
            if (!ok) continue;
            /* r112: k fuera de float (B cerca de FLT_MAX contra el
             * color opuesto) era inf y envenenaba la correccion del
             * shader, como el NaN/Inf de r32: sin twin, bn el cercano. */
            float kk[4]; int kok = 1;
            for (int ch = 0; ch < 4; ch++) { float d = nvn_mtl_border[c][ch] - nvn_mtl_border[*bn][ch];
                double v = d ? ((double)B[ch] - nvn_mtl_border[*bn][ch]) / d : 0;
                kk[ch] = (float)v; if (!isfinite(kk[ch])) kok = 0; }
            if (!kok) continue;
            *bw = c;
            for (int ch = 0; ch < 4; ch++) k[ch] = kk[ch];
            return 1; }
    }
    *bn = bn_cercano;
    return 0;
}
