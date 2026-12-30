// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Canvas basics and shape primitives: the pixel buffer (Resize), the clip (SetClip), Clear,
// FillRect, Pill, FrameRect, ClearRect and FillTriangle.
// Every call clips to [clip_x0, clip_x1) x [clip_y0, clip_y1). Clear and ClearRect store
// pixels as given; the others blend with Blend (mod_ui_internal.h) at the canvas opacity
// (ApplyDrawOpacity, mod_ui_image.cpp).
// Not here: images (mod_ui_image.cpp), text (mod_ui_text.cpp).
// Threads: a Canvas has no lock; each thread draws into its own.

#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>
#include <vector>
#include <ranges> // r129 (05-1): direct, not via transitive headers
#include <stddef.h> // r129 (05-1): direct, not via transitive headers

#include "core/mods/mod_ui.h"
#include "core/mods/mod_ui_internal.h"

namespace Core::Mods {
namespace {
// r85: x + rw and friends overflowed s32 (UB, and a wrapped end painted
// nothing or the wrong side) for extreme rects from a manifest.
s32 EndClamped(s32 start, s32 len, s32 lo, s32 hi) {
    return static_cast<s32>(std::clamp<s64>(static_cast<s64>(start) + len, lo, hi));
}
} // namespace

void Canvas::Resize(u32 width, u32 height) {
    if (width == w && height == h) {
        return;
    }
    // r85: an unbounded size threw bad_alloc (or OOM-killed) and w/h past
    // INT32_MAX broke every s32 clip cast. Keep the old canvas instead.
    if (width > 16384 || height > 16384 ||
        static_cast<size_t>(width) * height > (size_t{1} << 24)) {
        return;
    }
    // r113 (05-1): w/h were published before assign; a bad_alloc
    // left the new size over the old buffer and every later draw
    // wrote past it. Build the buffer first, then publish.
    std::vector<u32> fresh(static_cast<size_t>(width) * height, 0xFF000000u);
    pixels = std::move(fresh);
    w = width;
    h = height;
    ResetClip();
}

void Canvas::SetClip(s32 x, s32 y, s32 cw, s32 ch) {
    if (cw <= 0 || ch <= 0) {
        ResetClip();
        return;
    }
    clip_x0 = std::clamp(x, 0, static_cast<s32>(w));
    clip_y0 = std::clamp(y, 0, static_cast<s32>(h));
    clip_x1 = EndClamped(x, cw, clip_x0, static_cast<s32>(w));
    clip_y1 = EndClamped(y, ch, clip_y0, static_cast<s32>(h));
}

void Canvas::Clear(u32 argb) {
    if (clip_x0 == 0 && clip_y0 == 0 && clip_x1 == static_cast<s32>(w) &&
        clip_y1 == static_cast<s32>(h)) {
        std::ranges::fill(pixels, argb);
        return;
    }
    ClearRect(clip_x0, clip_y0, clip_x1 - clip_x0, clip_y1 - clip_y0, argb);
}

void Canvas::FillRect(s32 x, s32 y, s32 rw, s32 rh, u32 argb) {
    if (rw <= 0 || rh <= 0) {
        return;
    }
    const s32 x0 = std::max(clip_x0, x);
    const s32 y0 = std::max(clip_y0, y);
    const s32 x1 = EndClamped(x, rw, clip_x0, clip_x1);
    const s32 y1 = EndClamped(y, rh, clip_y0, clip_y1);
    const u32 color = ApplyDrawOpacity(argb);
    if (x1 <= x0) {
        return;
    }
    if ((color >> 24) == 0xFF) {
        // Blend() returns an opaque source unchanged: a plain fill, without reading the row.
        for (s32 py = y0; py < y1; ++py) {
            std::fill_n(pixels.data() + static_cast<size_t>(py) * w + static_cast<size_t>(x0),
                        static_cast<size_t>(x1 - x0), color);
        }
        return;
    }
    for (s32 py = y0; py < y1; ++py) {
        u32* row = pixels.data() + static_cast<size_t>(py) * w;
        for (s32 px = x0; px < x1; ++px) {
            row[px] = Blend(row[px], color);
        }
    }
}

void Canvas::Pill(s32 x, s32 y, s32 rw, s32 rh, s32 t, u32 fill, u32 frame) {
    if (rw <= 0 || rh <= 0) {
        return;
    }
    // Signed distance to the capsule: the segment between the two cap centres, minus the radius.
    const float r = static_cast<float>(std::min(rw, rh)) * 0.5f;
    const float ax = static_cast<float>(x) + r, bx = static_cast<float>(x) + static_cast<float>(rw) - r; // r85
    const float ay = static_cast<float>(y) + r, by = static_cast<float>(y) + static_cast<float>(rh) - r;
    const s32 x0 = std::max(clip_x0, x), y0 = std::max(clip_y0, y);
    const s32 x1 = EndClamped(x, rw, clip_x0, clip_x1);
    const s32 y1 = EndClamped(y, rh, clip_y0, clip_y1);
    const u32 faded_fill = ApplyDrawOpacity(fill);
    const u32 faded_frame = ApplyDrawOpacity(frame);
    const float neg_t = -static_cast<float>(t); // r168 (05-1)
    // r169 (05-1): entre los centros de las tapas qx == fx y
    // d es el mismo en toda la fila; se calculaba sqrt y
    // clamp por píxel interior (la mayor parte de una
    // píldora ancha). px visible está en [0,16384), así que
    // fx = px+0.5 es exacto y el rango interior sale de
    // ax <= fx <= bx en double (ax/bx float exactos).
    // Mismos píxeles: interior con un color, tapas igual.
    const s32 in0 = static_cast<s32>(std::clamp<double>(
        std::ceil(static_cast<double>(ax) - 0.5), x0, x1));
    const s32 in1 = std::max(
        in0, static_cast<s32>(std::clamp<double>(
                 std::floor(static_cast<double>(bx) - 0.5) + 1.0, x0, x1)));
    // r188 (05-5): tapa_opaca es de la pildora, no de la fila;
    // se juzgaba por fila. Mismos pixeles.
    const bool tapa_opaca = (faded_fill >> 24) == 0xFF && (faded_frame >> 24) == 0xFF;
    for (s32 py = y0; py < y1; ++py) {
        u32* row = pixels.data() + static_cast<size_t>(py) * w;
        const float fy = static_cast<float>(py) + 0.5f;
        // r168 (05-1): qy y (fy-qy)^2 son de la fila; se
        // recalculaban por píxel. Mismos float, mismo d.
        const float qy = std::clamp(fy, ay, by);
        const float dy2 = (fy - qy) * (fy - qy);
        // r170 (05-9): con relleno y marco opacos, Blend
        // devuelve la fuente (como el interior de r169) pero
        // las tapas lo llamaban por píxel; asignación directa.
        const auto tapa = [&](s32 desde, s32 hasta) {
            for (s32 px = desde; px < hasta; ++px) {
                const float fx = static_cast<float>(px) + 0.5f;
                const float qx = std::clamp(fx, ax, bx);
                const float d = std::sqrt((fx - qx) * (fx - qx) + dy2) - r;
                if (d >= 0.0f) {
                    continue;
                }
                const u32 color_tapa = d > neg_t ? faded_frame : faded_fill;
                row[px] = tapa_opaca ? color_tapa : Blend(row[px], color_tapa);
            }
        };
        tapa(x0, in0);
        if (in1 > in0) {
            const float d = std::sqrt(dy2) - r; // r169 (05-1)
            if (d < 0.0f) {
                const u32 color = d > neg_t ? faded_frame : faded_fill;
                if ((color >> 24) == 0xFF) {
                    std::fill_n(row + in0, static_cast<size_t>(in1 - in0), color);
                } else {
                    for (s32 px = in0; px < in1; ++px) {
                        row[px] = Blend(row[px], color);
                    }
                }
            }
        }
        tapa(in1, x1);
    }
}

void Canvas::FrameRect(s32 x, s32 y, s32 rw, s32 rh, s32 t, u32 argb) {
    // r85: y + rh - t overflowed s32 for extreme rects.
    const auto sat = [](s64 v) {
        return static_cast<s32>(std::clamp<s64>(v, -1000000000LL, 1000000000LL));
    };
    FillRect(x, y, rw, t, argb);
    FillRect(x, sat(static_cast<s64>(y) + rh - t), rw, t, argb);
    FillRect(x, y, t, rh, argb);
    FillRect(sat(static_cast<s64>(x) + rw - t), y, t, rh, argb);
}

void Canvas::ClearRect(s32 x, s32 y, s32 rw, s32 rh, u32 argb) {
    const s32 x0 = std::max(clip_x0, x);
    const s32 y0 = std::max(clip_y0, y);
    const s32 x1 = EndClamped(x, rw, clip_x0, clip_x1);
    const s32 y1 = EndClamped(y, rh, clip_y0, clip_y1);
    if (x1 <= x0) {
        return;
    }
    for (s32 py = y0; py < y1; ++py) {
        std::fill_n(pixels.data() + static_cast<size_t>(py) * w + static_cast<size_t>(x0),
                    static_cast<size_t>(x1 - x0), argb);
    }
}

void Canvas::FillTriangle(s32 x0, s32 y0, s32 x1, s32 y1, s32 x2, s32 y2, u32 argb) {
    if (w == 0 || h == 0) {
        return;
    }
    const s32 min_y = std::max<s32>(clip_y0, std::min({y0, y1, y2}));
    const s32 max_y = std::min<s32>(clip_y1 - 1, std::max({y0, y1, y2}));
    const s32 min_x = std::max<s32>(clip_x0, std::min({x0, x1, x2}));
    const s32 max_x = std::min<s32>(clip_x1 - 1, std::max({x0, x1, x2}));
    if (min_y > max_y || min_x > max_x) {
        return;
    }
    // Edge functions; the sign convention is normalised so winding order does not matter.
    // r124 (05-3): diffs fit s64 (r85) but their products do
    // not -- extreme s32 vertices overflowed s64 (UB) before
    // the clip bounds above could matter. __int128, as
    // mod_ui_scroll's saturating products already use.
    const __int128 area = (static_cast<__int128>(x1) - x0) * (static_cast<__int128>(y2) - y0) -
                          (static_cast<__int128>(y1) - y0) * (static_cast<__int128>(x2) - x0);
    if (area == 0) {
        return;
    }
    const __int128 sign = area > 0 ? 1 : -1;
    const u32 color = ApplyDrawOpacity(argb);
    // r168 (05-2): las tres funciones de borde se
    // recalculaban enteras en __int128 por píxel (seis
    // restas y seis productos). Cada una es lineal en px:
    // valor de fila en min_x y paso constante por píxel,
    // enteros exactos, mismos e0/e1/e2 y mismos píxeles.
    const __int128 dx0 = static_cast<__int128>(x1) - x0, dy0 = static_cast<__int128>(y1) - y0;
    const __int128 dx1 = static_cast<__int128>(x2) - x1, dy1 = static_cast<__int128>(y2) - y1;
    const __int128 dx2 = static_cast<__int128>(x0) - x2, dy2 = static_cast<__int128>(y0) - y2;
    const __int128 step0 = -dy0 * sign, step1 = -dy1 * sign, step2 = -dy2 * sign;
    // r189 (05-7): opaco es del triangulo, no de la fila, y
    // el arranque de fila de cada borde es lineal en py:
    // tres productos __int128 por fila se vuelven pasos
    // constantes, enteros exactos, mismos e0/e1/e2.
    const bool opaco = (color >> 24) == 0xFF;
    __int128 fila_e0 = (dx0 * (static_cast<__int128>(min_y) - y0) -
                        dy0 * (static_cast<__int128>(min_x) - x0)) *
                       sign;
    __int128 fila_e1 = (dx1 * (static_cast<__int128>(min_y) - y1) -
                        dy1 * (static_cast<__int128>(min_x) - x1)) *
                       sign;
    __int128 fila_e2 = (dx2 * (static_cast<__int128>(min_y) - y2) -
                        dy2 * (static_cast<__int128>(min_x) - x2)) *
                       sign;
    const __int128 fila_paso0 = dx0 * sign, fila_paso1 = dx1 * sign, fila_paso2 = dx2 * sign;
    for (s32 py = min_y; py <= max_y; ++py) {
        u32* const row = pixels.data() + static_cast<size_t>(py) * w;
        __int128 e0 = fila_e0, e1 = fila_e1, e2 = fila_e2;
        fila_e0 += fila_paso0;
        fila_e1 += fila_paso1;
        fila_e2 += fila_paso2;
        for (s32 px = min_x; px <= max_x; ++px) {
            if (e0 >= 0 && e1 >= 0 && e2 >= 0) {
                row[px] = opaco ? color : Blend(row[px], color);
            }
            e0 += step0;
            e1 += step1;
            e2 += step2;
        }
    }
}

} // namespace Core::Mods
