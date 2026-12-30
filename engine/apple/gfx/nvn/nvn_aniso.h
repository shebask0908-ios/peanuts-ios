// DM_NVN_ANISO=<2..16>: a floor on the anisotropy of the game's texture samplers (default off: the game's own value, as on the console).
// Only samplers that filter linearly in the texture and across mips take it, the ones that sample surface textures: not a nearest filter
// (lookup tables, pixel art), not a sampler without mips or clamped to one LOD (a screen-space read, where derivatives are isotropic anyway),
// not a depth comparison (shadow maps) or a min / max reduction (depth pyramids), whose results anisotropy would change. A game value above
// the floor stays.
// A sampler is separate from the textures it reads, so a raised sampler also keeps the game's own state, and a binding whose texture view has
// a single mip level takes that (nvn_aniso_tex): with one level there is no finer level for anisotropy to choose, it can only spread the taps
// along the footprint's long axis, which a lookup table, an atlas or a screen-space read does not tolerate. Unreal Engine 4 builds its colour
// grading table from a 256x16 strip of 16 tiles (an unwrapped 16x16x16 table) through its bilinear clamp sampler: the tile follows the graded
// blue channel, so the coordinate jumps by a tile (16 texels) between neighbouring pixels, and at 8x or 16x the Apple GPU took taps across
// neighbouring tiles. Stray's shaded areas turned red (Apple M4, DM_NVN_ANISO=16: the final picture's red rose 13 / 255 on average; 4x stayed clean).
#pragma once
#include <math.h>
#include <stdlib.h>
#include <string.h>   /* r145 (02-3): strnlen propio */

// minf: NVN minification filter (0 nearest, 1 linear, 2 / 3 nearest / linear with nearest mip, 4 / 5 with linear mips); magf: 0 nearest, 1 linear
static inline float nvn_aniso_floor(int minf, int magf, int cmp_mode, int reduction, float lod_min, float lod_max, float aniso, int floor_) {
    /* r31: a NaN lod range compared false everywhere and took the
     * floor (the one sampler shape the floor must not touch could be
     * raised), a NaN aniso was silently replaced by the floor, an
     * invalid magf counted as linear, and a hand-made floor past the
     * env's 2..16 reached Metal unchecked. Unknown shape: the game's
     * own value, as with every other excluded shape. */
    /* r111: r109 acoto el aniso guest >16 solo en la via que levanta
     * el suelo; los retornos tempranos (suelo apagado, el caso por
     * defecto, nearest, comparacion, reduccion, LOD no finito o
     * clamp a un LOD) lo dejaban pasar tal cual a Metal, cuyo rango
     * es 1..16 (GL y VK ya acotan asi). Todo retorno finito sale
     * acotado; el no finito sigue como el valor del juego (r31). */
    /* r133 (03-10): un aniso NaN/Inf salia tal cual a Metal en
     * todos los retornos (r111 acoto solo el finito); fuera del
     * rango 1..16 de Metal vale el minimo, como en GL/VK. */
    float capped = isfinite(aniso) ? (aniso < 1.0f ? 1.0f : aniso > 16.0f ? 16.0f : aniso) : 1.0f;
    if (floor_ <= 1 || magf != 1 || !(minf == 3 || minf == 5) || cmp_mode || reduction == 1 || reduction == 2) return capped;   /* r193 (03-3): reduccion fuera de {0,1,2} no es min/max (como border r110) y suprimia el suelo */
    /* r142 (02-1): lod_min=-Inf / lod_max=+Inf es el rango mas
     * ancho, no un clamp a un LOD: el guest puede fijarlo con
     * SetLodClamp y el suelo se perdia. NaN y el infinito del
     * lado equivocado (rango vacio) siguen sin suelo. */
    if (!isfinite(aniso) || lod_min != lod_min || lod_max != lod_max || lod_min == INFINITY || lod_max == -INFINITY) return capped;
    if (floor_ > 16) floor_ = 16;
    float lo = lod_min < 0.0f ? 0.0f : lod_min;
    if (lod_max <= lo) return capped;
    return capped > (float)floor_ ? capped : (float)floor_;
}

// Whether a raised sampler keeps its floor for the texture view it reads: only with more than one mip level. levels 0 = unknown (no texture), the floor stays
static inline int nvn_aniso_tex(unsigned levels) { return levels != 1; }

// The switch's value: 0 (off) unless it is an exact integer in 2..16; read once
static inline int nvn_aniso_env(const char *e) {
    /* r138 (02-4): " 8" / "8 " de un env.txt editado apagaba el
     * suelo en silencio; recortar como los demas lectores de env. */
    if (!e || strnlen(e, 257) > 256) return 0;   /* r145 (02-3): strtol/recorte de cola escaneaban un env enorme entero */
    while (*e == ' ' || *e == '\t' || *e == '\r' || *e == '\n') e++;   /* r144 (02-1): CRLF de cabeza, como la cola */
    if (*e == '+') e++;   /* r191 (02-5): "+8" se rechazaba y apagaba el suelo; los demas lectores env aceptan el signo via strtol/strtod */
    if (*e < '1' || *e > '9') return 0;   // r77
    char *end = NULL;
    long v = strtol(e, &end, 10);
    while (end && (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')) end++;
    if (!end || *end != '\0' || v < 2 || v > 16) return 0;
    return (int)v;
}
