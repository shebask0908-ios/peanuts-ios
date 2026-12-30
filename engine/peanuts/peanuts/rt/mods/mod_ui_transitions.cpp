// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Page transition frames, composed from whole-canvas snapshots of the two pages: ComposePageSlide
// (slide up / down with an edge shadow), ComposePageGrow (a rect growing from an origin, with a
// shadow band) and ComposePageFade (a cross-fade). Div255 / BlendOver are the exact integer blend
// they share. Driven by DrivePageTransition (mod_pages.cpp).

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <limits>
#include <vector>
#include <cstdint> // r190 (05-9): tablas cacheadas por factor
#include <span> // r129 (05-5): direct, not via transitive headers
#include <stddef.h> // r129 (05-5): direct, not via transitive headers

#include "core/mods/mod_ui.h"

namespace Core::Mods {
namespace {
// r85: std::clamp passes NaN through and lround(NaN) cast to s32 is UB; a
// NaN progress (a zero-duration transition divided by its duration) is 0.
float Unit(float v) {
    return std::isfinite(v) ? std::clamp(v, 0.0f, 1.0f) : 0.0f;
}
s32 ClampS64(s64 v, s64 lo, s64 hi) {
    return static_cast<s32>(std::clamp<s64>(v, lo, hi));
}
/// Exact floor(x/255) for x in [0, 65025] without a hardware divide (see BlendOver below).
/// r168 (05-8): definida antes de ComposePageSlide, cuya sombra también divide por 255.
inline u32 Div255(u32 x) {
    return (x + 1 + (x >> 8)) >> 8;
}
/// r190 (05-9): las tablas por factor (sombra de Slide/Grow,
/// mezcla de Grow/Fade) se reconstruian en cada fotograma
/// de transicion (hasta 29x256 + 2x256 productos) y el
/// factor es un byte: cada tabla se calcula una vez por
/// hilo y se reutiliza, mismos sumandos y mismos bytes.
const std::uint8_t* Div255Table(u32 factor) {
    static thread_local std::uint8_t tables[256][256];
    static thread_local bool ready[256]{};
    if (!ready[factor]) {
        ready[factor] = true;
        for (u32 v = 0; v < 256; ++v) {
            tables[factor][v] = static_cast<std::uint8_t>(Div255(v * factor));
        }
    }
    return tables[factor];
}
const std::uint16_t* ProductTable(u32 factor) {
    static thread_local std::uint16_t tables[256][256];
    static thread_local bool ready[256]{};
    if (!ready[factor]) {
        ready[factor] = true;
        for (u32 v = 0; v < 256; ++v) {
            tables[factor][v] = static_cast<std::uint16_t>(v * factor);
        }
    }
    return tables[factor];
}
} // namespace

void ComposePageSlide(std::span<u32> out, std::span<const u32> from, std::span<const u32> to, u32 w,
                      u32 h, PageTransition kind, float eased, float shadow) {
    const size_t row_px = w;
    // r124 (05-5): edge/top_rows below cast h to s32 (and
    // clamp with that as the hi bound); past INT32_MAX the
    // cast wraps and clamp's lo <= hi breaks. Canvas sizes
    // never reach it; refuse rather than compose wrong.
    // r144 (05-3): the canvas is w*h; spans larger than it are
    // not more canvas. Guards demanded from/to cover all of out
    // (refusing exact-canvas inputs behind an oversized out),
    // while Grow/Fade copied all of out past the canvas.
    const size_t canvas = static_cast<size_t>(w) * h;
    if (out.size() < canvas || from.size() < canvas || to.size() < canvas || w == 0 || h == 0 ||
        h > static_cast<u32>(std::numeric_limits<s32>::max())) {
        return;
    }
    eased = Unit(eased);
    shadow = Unit(shadow);
    const bool up = kind == PageTransition::SlideUp;
    // Edge = the moving page's top edge. Above it: the page underneath (rows 0..edge of the old
    // page for slide_up, of the new page for slide_down). Below it: the moving page's own top rows.
    const s32 edge =
        static_cast<s32>(std::lround(static_cast<float>(h) * (up ? 1.0f - eased : eased)));
    const std::span<const u32> under = up ? from : to;
    const std::span<const u32> mover = up ? to : from;
    const size_t top_rows = static_cast<size_t>(std::clamp<s32>(edge, 0, static_cast<s32>(h)));
    if (top_rows > 0) {
        std::memcpy(out.data(), under.data(), top_rows * row_px * sizeof(u32));
    }
    if (top_rows < h) {
        std::memcpy(out.data() + top_rows * row_px, mover.data(),
                    (h - top_rows) * row_px * sizeof(u32));
    }
    // A soft shadow on the page underneath, strongest right at the edge: the moving page reads as
    // lying on top of the other one.
    constexpr s32 ShadowRows = 24;
    if (shadow > 0.0f && top_rows > 0 && top_rows < h) {
        const s32 first = std::max<s32>(0, edge - ShadowRows);
        for (s32 y = first; y < edge; ++y) {
            const float t = static_cast<float>(y - (edge - ShadowRows) + 1) / ShadowRows;
            const u32 keep = static_cast<u32>(
                std::lround(255.0f * (1.0f - shadow * t * t)));
            // r170 (05-1): keep es de la fila y se multiplicaba
            // por canal y píxel; con keep 255 la fila no cambia
            // (Div255(c*255)==c) y en fila ancha una tabla de
            // 256 basta. Mismos píxeles.
            if (keep >= 255) {
                continue;
            }
            u32* const row = out.data() + static_cast<size_t>(y) * row_px;
            if (row_px >= 512) {
                const std::uint8_t* const scaled = Div255Table(keep); // r190 (05-9)
                for (size_t x = 0; x < row_px; ++x) {
                    const u32 p = row[x];
                    row[x] = (p & 0xFF000000u) | (scaled[(p >> 16) & 0xFF] << 16) |
                             (scaled[(p >> 8) & 0xFF] << 8) | scaled[p & 0xFF];
                }
                continue;
            }
            for (size_t x = 0; x < row_px; ++x) {
                const u32 p = row[x];
                // r168 (05-8): tres divisiones por píxel de
                // sombra; Div255 exacto (keep<=255).
                const u32 r = Div255(((p >> 16) & 0xFF) * keep);
                const u32 g = Div255(((p >> 8) & 0xFF) * keep);
                const u32 b = Div255((p & 0xFF) * keep);
                row[x] = (p & 0xFF000000u) | (r << 16) | (g << 8) | b;
            }
        }
    }
}

namespace {
/// Div255 (above) is exact on [0, 65025]: every BlendOver channel sum is bounded there
/// (ch*alpha + ch*inv <= 255*alpha + 255*inv == 255*255, since alpha+inv==255 and each channel
/// byte is <=255), and so is channel*keep in the Slide/Grow shadows (keep in [0,255]).
/// It matters for the Fade transition, which (unlike Grow/Shrink) runs this blend across the
/// WHOLE canvas on EVERY frame rather than only within a shrinking/growing rect during its
/// first/last quarter -- the division was showing up as real cost at that call volume.
/// Grow/Shrink's own fade-in/out blend uses it too, with bit-identical output. r168 (05-8)

/// Blends `src` over `dst` by `alpha` (0..255), keeping dst's alpha channel opaque (both spans are
/// whole opaque canvas frames).
inline u32 BlendOver(u32 dst, u32 src, u32 alpha) {
    if (alpha >= 255) {
        return src;
    }
    if (alpha == 0) {
        return dst;
    }
    const u32 inv = 255 - alpha;
    const u32 r = Div255(((src >> 16) & 0xFF) * alpha + ((dst >> 16) & 0xFF) * inv);
    const u32 g = Div255(((src >> 8) & 0xFF) * alpha + ((dst >> 8) & 0xFF) * inv);
    const u32 b = Div255((src & 0xFF) * alpha + (dst & 0xFF) * inv);
    return 0xFF000000u | (r << 16) | (g << 8) | b;
}
} // namespace

void ComposePageGrow(std::span<u32> out, std::span<const u32> background,
                     std::span<const u32> moving, u32 w, u32 h, std::array<s32, 4> origin,
                     std::array<s32, 4> dest, float p, float shadow) {
    // r124 (05-5): iw/ih below cast w/h to s32; as Slide.
    const size_t canvas = static_cast<size_t>(w) * h; // r144 (05-3): as Slide
    if (out.size() < canvas || background.size() < canvas || moving.size() < canvas || w == 0 ||
        h == 0 ||
        w > static_cast<u32>(std::numeric_limits<s32>::max()) ||
        h > static_cast<u32>(std::numeric_limits<s32>::max())) {
        return;
    }
    p = Unit(p);
    shadow = Unit(shadow);
    const size_t row_px = w;
    // Background everywhere first: always a plain memcpy (a per-pixel dim of the WHOLE canvas,
    // tried first, cost ~6-7 ms of the ~7-9 ms this transition style measured at full canvas size
    // -- by far the dominant cost, and most of it invisible, dimming pixels the moving rect is
    // about to draw over anyway). The shadow below is a bounded band around the rect instead.
    std::memcpy(out.data(), background.data(), canvas * sizeof(u32));
    // r85: (b - a) and rect[0] + rect[2] overflowed s32 for extreme rects.
    const auto lerp = [p](s32 a, s32 b) {
        return ClampS64(static_cast<s64>(std::lround(static_cast<double>(a) +
                                                     (static_cast<double>(b) - a) * p)),
                        std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max());
    };
    const std::array<s32, 4> rect = {lerp(origin[0], dest[0]), lerp(origin[1], dest[1]),
                                     lerp(origin[2], dest[2]), lerp(origin[3], dest[3])};
    const s32 iw = static_cast<s32>(w), ih = static_cast<s32>(h);
    const s32 rx0 = std::clamp(rect[0], 0, iw);
    const s32 ry0 = std::clamp(rect[1], 0, ih);
    const s32 rx1 = ClampS64(static_cast<s64>(rect[0]) + rect[2], 0, iw);
    const s32 ry1 = ClampS64(static_cast<s64>(rect[1]) + rect[3], 0, ih);
    if (rx1 <= rx0 || ry1 <= ry0 || rect[2] <= 0 || rect[3] <= 0 || dest[2] <= 0 || dest[3] <= 0) {
        return; // an unresolved / zero-size origin or dest: background only, nothing to grow
    }
    // r170 (05-2): alpha solo depende de p; se calculaba tras
    // construir xsrc, y con alpha 0 esa tabla por columna se
    // tiraba sin usar (la sombra sí se aplica). Mismos píxeles.
    const float alpha_f = std::clamp(p / 0.25f, 0.0f, 1.0f);
    const u32 alpha = static_cast<u32>(std::lround(alpha_f * 255.0f));
    // A soft shadow in a band just outside the growing/shrinking rect, strongest right at its
    // edge (the same idea as the slide transition's edge shadow, wrapped around a rect instead of
    // one horizontal line): bounded to the rect's perimeter x ShadowPx, not the whole canvas, so
    // it stays cheap even while the rect covers most of the canvas.
    if (shadow > 0.0f) {
        constexpr s32 ShadowPx = 28;
        const s32 sx0 = std::max(0, rx0 - ShadowPx), sy0 = std::max(0, ry0 - ShadowPx);
        const s32 sx1 = std::min(iw, rx1 + ShadowPx), sy1 = std::min(ih, ry1 + ShadowPx);
        const float shadow_c = shadow;
        // The darkening per distance from the edge, computed once (same formula per pixel).
        std::array<u32, ShadowPx + 1> keep_at{};
        for (s32 d = 0; d <= ShadowPx; ++d) {
            const float t = 1.0f - static_cast<float>(d) / static_cast<float>(ShadowPx);
            keep_at[static_cast<size_t>(d)] =
                static_cast<u32>(std::lround(255.0f * (1.0f - shadow_c * t * t)));
        }
        // r189 (05-4): keep solo toma 29 valores y se
        // multiplicaba canal*keep (3 Div255) por pixel de la
        // banda (perimetro x 28 en cada fotograma); tablas por
        // distancia en banda grande, mismos sumandos y bytes.
        const s64 banda = static_cast<s64>(sx1 - sx0) * (sy1 - sy0) -
                          static_cast<s64>(rx1 - rx0) * (ry1 - ry0);
        const bool tablas_sombra = banda >= 8192;
        // r190 (05-9): punteros a las tablas cacheadas por
        // keep, sin reconstruir 29x256 por fotograma.
        std::array<const std::uint8_t*, ShadowPx + 1> sombra_escalada{};
        if (tablas_sombra) {
            for (s32 d = 0; d <= ShadowPx; ++d) {
                const u32 keep = keep_at[static_cast<size_t>(d)];
                if (keep < 255) {
                    sombra_escalada[static_cast<size_t>(d)] = Div255Table(keep);
                }
            }
        }
        const auto shade = [&](u32* row, s32 x0, s32 x1, s32 dy) {
            for (s32 x = x0; x < x1; ++x) {
                const s32 dx = x < rx0 ? rx0 - x : (x >= rx1 ? x - rx1 + 1 : 0);
                const s32 d = std::max(dx, dy);
                if (d > ShadowPx) {
                    continue;
                }
                const u32 keep = keep_at[static_cast<size_t>(d)];
                // r183 (05-5): con keep 255 la sombra es la
                // identidad (Div255(c*255)==c) y se multiplicaba
                // por canal y píxel de la banda, como Slide ya
                // saltaba la fila entera.
                if (keep >= 255) {
                    continue;
                }
                const u32 px = row[x];
                const std::uint8_t* const tabla = // r189 (05-4), r190 (05-9)
                    tablas_sombra ? sombra_escalada[static_cast<size_t>(d)] : nullptr;
                const u32 r = tabla != nullptr ? tabla[(px >> 16) & 0xFF]
                                               : Div255(((px >> 16) & 0xFF) * keep);
                const u32 g = tabla != nullptr ? tabla[(px >> 8) & 0xFF]
                                               : Div255(((px >> 8) & 0xFF) * keep);
                const u32 b = tabla != nullptr ? tabla[px & 0xFF]
                                               : Div255((px & 0xFF) * keep);
                row[x] = (px & 0xFF000000u) | (r << 16) | (g << 8) | b;
            }
        };
        for (s32 y = sy0; y < sy1; ++y) {
            u32* const row = out.data() + static_cast<size_t>(y) * row_px;
            const s32 dy = y < ry0 ? ry0 - y : (y >= ry1 ? y - ry1 + 1 : 0);
            if (y >= ry0 && y < ry1) {
                // Beside the rect only: inside it the moving blit below overwrites everything.
                shade(row, sx0, rx0, dy);
                shade(row, rx1, sx1, dy);
            } else {
                shade(row, sx0, sx1, dy);
            }
        }
    }
    if (alpha == 0) {
        return; // r170 (05-2): sin tabla xsrc que nadie lee
    }
    // Nearest-neighbour, with the destination column precomputed once per output column so the
    // inner loop over rows is pure array lookups (no per-pixel divide).
    // r133 (05-6): reserva + push_back; el vector de tamaño
    // ponía a cero cada columna sobrescrita entera.
    // r169 (05-8): asignaba por fotograma de transición;
    // thread_local como las tablas de imagen (sin
    // reentrada: ComposePageGrow no se llama a sí misma).
    static thread_local std::vector<s32> xsrc;
    xsrc.clear();
    xsrc.reserve(static_cast<size_t>(rx1 - rx0));
    for (s32 x = rx0; x < rx1; ++x) {
        // r113 (05-2): x - rect[0] overflowed s32 for an extreme
        // origin rect clipped to the canvas (rect[0] near INT_MIN).
        const float nx = static_cast<float>(static_cast<s64>(x) - rect[0]) /
                         static_cast<float>(rect[2]);
        xsrc.push_back(ClampS64(static_cast<s64>(dest[0]) +
                                    static_cast<s64>(nx * static_cast<float>(dest[2])),
                                0, iw - 1));
    }
    // Fades the moving page in over the first quarter of the grow (out over the last quarter of
    // the shrink, since the caller passes p already flipped for Shrink) so the very first,
    // heavily-downscaled frame reads as a soft materialisation rather than a jarring pop of noise.
    // r169 (05-8): alpha>=255 se juzgaba por píxel, y con
    // alpha 0 BlendOver devuelve el fondo pero se recorría
    // el rect entero recogiendo texels. Mismos píxeles.
    // r170 (05-3): con alpha fijo de fotograma, BlendOver
    // multiplicaba canal*alpha y canal*inv seis veces por
    // píxel del rect; tablas de 256 por lado en rect grande,
    // como Fade (r169), mismos sumandos y mismos bytes.
    const bool blend_tables =
        alpha < 255 && static_cast<s64>(rx1 - rx0) * (ry1 - ry0) >= 4096;
    // r190 (05-9): tablas cacheadas por alpha.
    const std::uint16_t* const src_scaled = blend_tables ? ProductTable(alpha) : nullptr;
    const std::uint16_t* const dst_scaled =
        blend_tables ? ProductTable(255 - alpha) : nullptr;
    for (s32 y = ry0; y < ry1; ++y) {
        const float ny = static_cast<float>(static_cast<s64>(y) - rect[1]) /
                         static_cast<float>(rect[3]);
        const s32 sy = ClampS64(static_cast<s64>(dest[1]) +
                                    static_cast<s64>(ny * static_cast<float>(dest[3])),
                                0, ih - 1);
        const u32* const src_row = moving.data() + static_cast<size_t>(sy) * row_px;
        u32* const out_row = out.data() + static_cast<size_t>(y) * row_px;
        if (alpha >= 255) {
            for (s32 x = rx0; x < rx1; ++x) {
                out_row[x] =
                    src_row[static_cast<size_t>(xsrc[static_cast<size_t>(x - rx0)])];
            }
        } else if (blend_tables) {
            for (s32 x = rx0; x < rx1; ++x) {
                const u32 src =
                    src_row[static_cast<size_t>(xsrc[static_cast<size_t>(x - rx0)])];
                const u32 dst = out_row[x];
                const u32 r = Div255(src_scaled[(src >> 16) & 0xFF] +
                                     dst_scaled[(dst >> 16) & 0xFF]);
                const u32 g =
                    Div255(src_scaled[(src >> 8) & 0xFF] + dst_scaled[(dst >> 8) & 0xFF]);
                const u32 b = Div255(src_scaled[src & 0xFF] + dst_scaled[dst & 0xFF]);
                out_row[x] = 0xFF000000u | (r << 16) | (g << 8) | b;
            }
        } else {
            for (s32 x = rx0; x < rx1; ++x) {
                const u32 src =
                    src_row[static_cast<size_t>(xsrc[static_cast<size_t>(x - rx0)])];
                out_row[x] = BlendOver(out_row[x], src, alpha);
            }
        }
    }
}

void ComposePageFade(std::span<u32> out, std::span<const u32> from, std::span<const u32> to, u32 w,
                     u32 h, float eased) {
    const size_t canvas = static_cast<size_t>(w) * h; // r144 (05-3): as Slide
    if (out.size() < canvas || from.size() < canvas || to.size() < canvas || w == 0 || h == 0) {
        return;
    }
    eased = Unit(eased);
    const u32 alpha = static_cast<u32>(std::lround(eased * 255.0f));
    // The extremes are a plain memcpy (both pages already exist at full size, nothing to blend
    // yet/anymore) -- cheaper than routing them through BlendOver's per-pixel branch, and it is
    // exactly what the loop below would have produced anyway.
    if (alpha == 0) {
        std::memcpy(out.data(), from.data(), canvas * sizeof(u32));
        return;
    }
    if (alpha >= 255) {
        std::memcpy(out.data(), to.data(), canvas * sizeof(u32));
        return;
    }
    // One pass, no LUT, no rect geometry -- both inputs already cover the whole canvas at full
    // size (the one-time page snapshots), so unlike Grow/Shrink there is nothing to sample or
    // scale, only a per-pixel blend. The cheapest transition of the set by construction.
    // `alpha` is the same for every pixel this frame, so `inv` is hoisted out of the loop and the
    // blend is inlined rather than routed through BlendOver's alpha==0/alpha>=255 branch checks
    // (already handled once, above, for the whole frame -- re-testing them per pixel here would
    // be pure overhead since neither can be true inside this loop).
    const u32 inv = 255 - alpha;
    // r169 (05-9): seis multiplicaciones por píxel de todo
    // el canvas con alpha fijo; tablas canal*alpha y
    // canal*inv (512 productos) en canvas grande, mismos
    // sumandos y mismos bytes. En pequeño, el bucle de
    // siempre.
    if (canvas >= 4096) {
        const std::uint16_t* const src_scaled = ProductTable(alpha); // r190 (05-9)
        const std::uint16_t* const dst_scaled = ProductTable(inv);
        for (size_t i = 0; i < canvas; ++i) {
            const u32 s = to[i];
            const u32 d = from[i];
            const u32 r = Div255(src_scaled[(s >> 16) & 0xFF] +
                                 dst_scaled[(d >> 16) & 0xFF]);
            const u32 g =
                Div255(src_scaled[(s >> 8) & 0xFF] + dst_scaled[(d >> 8) & 0xFF]);
            const u32 b = Div255(src_scaled[s & 0xFF] + dst_scaled[d & 0xFF]);
            out[i] = 0xFF000000u | (r << 16) | (g << 8) | b;
        }
        return;
    }
    for (size_t i = 0; i < canvas; ++i) {
        const u32 s = to[i];
        const u32 d = from[i];
        const u32 r = Div255(((s >> 16) & 0xFF) * alpha + ((d >> 16) & 0xFF) * inv);
        const u32 g = Div255(((s >> 8) & 0xFF) * alpha + ((d >> 8) & 0xFF) * inv);
        const u32 b = Div255((s & 0xFF) * alpha + (d & 0xFF) * inv);
        out[i] = 0xFF000000u | (r << 16) | (g << 8) | b;
    }
}

} // namespace Core::Mods
