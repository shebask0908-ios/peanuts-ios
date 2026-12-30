// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Drag-to-scroll lists (Page::scrolls): the "@scroll:<id>" offset key, region lookup, a repeat
// template's element count and row pitch, the content size (MeasureScroll, memoised per snapshot by
// ScrollMemo), the clamped offset, the follow_bind offset (FollowOffset), the visible element range
// and the scrollbar thumb. Pure functions; the drag and fling are in mod_input.cpp.

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <optional>
#include <array> // r129 (05-3): direct, not via transitive headers
#include <stddef.h> // r129 (05-3): direct, not via transitive headers
#include <string> // r129 (05-3): direct, not via transitive headers
#include <utility> // r129 (05-3): direct, not via transitive headers
#include <vector> // r151 (05-4): direct, not via transitive headers

#include "core/mods/mod_runtime_shared.h"
#include "core/mods/mod_ui.h"

namespace Core::Mods {

std::string ScrollOffsetKey(const std::string& id) {
    return "@scroll:" + id;
}

std::string ScrollOffsetXKey(const std::string& id) {
    return "@scroll_x:" + id;
}

const ScrollRegion* FindScrollRegion(const Page& page, const std::string& id) {
    for (const auto& region : page.scrolls) {
        if (region.id == id) {
            return &region;
        }
    }
    return nullptr;
}

s64 RepeatElementCount(const Widget& widget, const StateSnapshot& snapshot) {
    if (widget.repeat <= 0) {
        return 0;
    }
    if (widget.repeat_bind.empty()) {
        return widget.repeat;
    }
    s64 counted = snapshot.GetInt(widget.repeat_bind);
    if (widget.repeat_div > 1) {
        counted /= widget.repeat_div;
    }
    return std::clamp<s64>(counted, 0, widget.repeat);
}

s32 RepeatRowPitch(const Widget& widget) {
    return widget.repeat_cols > 0 ? widget.repeat_row_dy : widget.repeat_dy;
}

ScrollMetrics MeasureScroll(const Page& page, const ScrollRegion& region,
                            const StateSnapshot& snapshot) {
    ScrollMetrics m;
    m.cols = std::max(1, region.cols);
    m.row_h = region.row_h;
    s64 template_count = 0;
    // r151 (05-4): this scanned every widget three times (rows,
    // auto_w document, x extent), and PublishScroll measures
    // every region every tick: 1024 regions x 8192 widgets x 3
    // scroll-id compares a tick. One pass collects all three;
    // the auto_w candidates are judged after, as before, when
    // the region declares no row height. The regions x widgets
    // product itself remains (partial, declared): the header
    // that could carry a per-page index is outside this tree.
    const auto declared = [&snapshot](s32 constant, const std::string& bind) -> std::optional<s64> {
        if (!bind.empty()) {
            if (const auto v = SnapshotNumber(snapshot, bind)) {
                return std::max<s64>(0, RoundedSaturating(*v));
            }
        }
        if (constant > 0) {
            return constant;
        }
        return std::nullopt;
    };
    const std::optional<s64> declared_w =
        (region.axes & ScrollRegion::AxisX) != 0
            ? declared(region.content_w, region.content_w_bind)
            : std::nullopt;
    const bool want_x = (region.axes & ScrollRegion::AxisX) != 0 && !declared_w.has_value();
    // r170 (05-8): con alto declarado, el contenido auto_w se
    // medía entero (copia del widget y medida de texto por
    // candidato, región y tick) para sobrescribirlo después.
    const std::optional<s64> declared_h =
        declared(region.content_h, region.content_h_bind);
    // r183 (05-4): el conteo del candidato auto_w ya se
    // calculó en la pasada principal; guardarlo evita
    // re-hashear su bind al medirlo.
    std::vector<std::pair<const Widget*, s64>> auto_candidates;
    s64 x_extent = m.content_w;
    for (const auto& w : page.widgets) {
        if (w.scroll != region.id) {
            continue;
        }
        s64 repeat_n = 0;
        if (w.repeat > 0) {
            if (m.row_h <= 0) {
                m.row_h = RepeatRowPitch(w);
            }
            // r167 (05-2): RepeatElementCount (hash del
            // bind en el snapshot) se pagaba dos veces
            // por widget con want_x, por región y tick;
            // una vez, mismo conteo.
            const s64 n = RepeatElementCount(w, snapshot);
            repeat_n = n; // r183 (05-4)
            template_count = std::max(template_count, n);
            if (want_x && (w.scroll_follow & ScrollRegion::AxisX) != 0) {
                const s64 across = w.repeat_cols > 0 ? std::min<s64>(n, w.repeat_cols)
                                   : (w.repeat_dy == 0 && w.repeat_dx != 0 ? n : 1);
                const s64 span = across > 0
                                     ? static_cast<s64>(std::min<__int128>(
                                           static_cast<__int128>(across - 1) *
                                                   std::abs(static_cast<s64>(w.repeat_dx)) +
                                               w.rect[2],
                                           static_cast<__int128>(4'000'000'000'000LL)))
                                     : 0;
                x_extent = std::max<s64>(
                    x_extent, static_cast<s64>(w.rect[0]) - region.rect[0] + span);
            }
        }
        // r191 (05-10): candidatos con conteo != 1 se
        // guardaban (vector que crece por region y tick)
        // para saltarlos al medir; solo entra el que se
        // mide, mismo content_h.
        if (region.row_h <= 0 && !declared_h.has_value() && w.repeat == 1 && w.auto_w &&
            repeat_n == 1) {
            auto_candidates.emplace_back(&w, repeat_n);
        }
    }
    // r85: count_bind is snapshot data; INT64_MAX overflowed rows/content_h
    // (signed UB) and wrapped the content height negative. Cap the count far
    // past any list the 1,000,000px offset cap can show, saturate the rest.
    m.count = region.count_bind.empty()
                  ? template_count
                  : std::clamp<s64>(snapshot.GetInt(region.count_bind), 0, 1'000'000'000);
    m.row_h = std::max(0, m.row_h);
    const s64 rows = (m.count + m.cols - 1) / m.cols;
    m.content_h = static_cast<s64>(std::min<__int128>(
        static_cast<__int128>(rows) * m.row_h + (rows > 0 ? std::max(0, region.pad) : 0),
        static_cast<__int128>(4'000'000'000'000LL)));
    // A single wrapped auto_w label is a document, with its real native-font height.
    // Reuse the same measuring scope as rendering/hit tests; fixed-pitch lists keep
    // their existing metrics. This avoids either truncating text or blank scroll tails.
    if (region.row_h <= 0 && !declared_h.has_value()) {
        for (const auto& [candidate, candidate_n] : auto_candidates) {
            const Widget& w = *candidate;
            if (candidate_n != 1) { // r183 (05-4)
                continue;
            }
            Widget measured = w;
            ApplyAutoWidth(measured, snapshot);
            if (measured.auto_box) {
                m.content_h = std::max<s64>(m.content_h,
                    std::max<s64>(0, static_cast<s64>(measured.rect[1]) - region.rect[1]) +
                    measured.rect[3] + std::max(0, region.pad));
            }
        }
    }
    // Two-axis regions: a declared extent replaces the computed one on that axis, so a single
    // pane picture (or a table wider than its rect) scrolls over its whole size. Without one, the
    // x extent is what the templates span: each template's offset in the rect plus its columns.
    if (declared_h.has_value()) {
        m.content_h = *declared_h;
    }
    if ((region.axes & ScrollRegion::AxisX) != 0) {
        // r151 (05-4): the x extent was collected in the one pass.
        m.content_w = declared_w.has_value() ? *declared_w : x_extent;
        m.max_offset_x = static_cast<s32>(
            std::clamp<s64>(m.content_w - std::max(0, region.rect[2]), 0, 1'000'000));
    }
    if ((region.axes & ScrollRegion::AxisY) == 0) {
        m.max_offset = 0; // an x-only region never moves its rows
    } else {
        m.max_offset = static_cast<s32>(
            std::clamp<s64>(m.content_h - std::max(0, region.rect[3]), 0, 1'000'000));
    }
    return m;
}

float FollowOffset(const ScrollMetrics& m, s32 view_h, s64 index, float offset) {
    const float max_offset = static_cast<float>(std::max(0, m.max_offset));
    // r122 (05-7): std::clamp passes NaN through, so a NaN
    // offset stayed NaN here and in PublishScroll (neither
    // end branch fires, the follow comparison is false) --
    // the list never scrolled again. Non-finite is the top.
    if (!std::isfinite(offset)) {
        offset = 0.0f;
    }
    offset = std::clamp(offset, 0.0f, max_offset);
    if (index < 0 || m.row_h <= 0) {
        return offset;
    }
    const s64 row = index / std::max(1, m.cols);
    // r85: row * row_h overflowed s64 for a huge follow index.
    const float top = static_cast<float>(std::min<__int128>(
        static_cast<__int128>(row) * m.row_h, static_cast<__int128>(4'000'000'000'000LL)));
    const float bottom = top + static_cast<float>(m.row_h);
    const float h = static_cast<float>(std::max(0, view_h));
    if (top < offset || m.row_h > view_h) {
        offset = top;
    } else if (bottom > offset + h) {
        offset = bottom - h;
    }
    return std::clamp(offset, 0.0f, max_offset);
}

s32 ScrollOffset(const ScrollRegion& region, const StateSnapshot& snapshot) {
    // r175 (05-3): la clave se construia (asignacion + copia del
    // id sin cota) por region y render; buffer reutilizado.
    thread_local std::string key;
    key.assign("@scroll:");
    key += region.id;
    const s64 v = snapshot.GetInt(key);
    return static_cast<s32>(std::clamp<s64>(v, 0, 1'000'000));
}

s32 ScrollOffsetX(const ScrollRegion& region, const StateSnapshot& snapshot) {
    if ((region.axes & ScrollRegion::AxisX) == 0) {
        return 0;
    }
    thread_local std::string key;
    key.assign("@scroll_x:");
    key += region.id;
    const s64 v = snapshot.GetInt(key);
    return static_cast<s32>(std::clamp<s64>(v, 0, 1'000'000));
}

std::array<s32, 2> ScrollShift(const Widget& widget, const ScrollRegion& region, s32 offset_x,
                               s32 offset_y) {
    const u8 on = static_cast<u8>(widget.scroll_follow & region.axes);
    return {(on & ScrollRegion::AxisX) != 0 ? offset_x : 0,
            (on & ScrollRegion::AxisY) != 0 ? offset_y : 0};
}

std::pair<s64, s64> VisibleElementRange(const Widget& widget, const ScrollRegion& region,
                                        s32 base_y, s32 offset, s64 rows, s32 paint_top,
                                        s32 paint_bottom) {
    const s64 pitch = RepeatRowPitch(widget);
    if (rows <= 0) {
        return {0, 0};
    }
    if (pitch <= 0) {
        return {0, rows}; // rows do not advance vertically: nothing to cull by position
    }
    const s64 cols = widget.repeat_cols > 0 ? widget.repeat_cols : 1;
    // Row r paints [y_r + above, y_r + h) with y_r = base_y + r*pitch - offset: its rect, widened
    // to what its text paints (a label's glyphs run past a zero or short rect height). Keep it
    // when that touches [top, bottom); the draw clips it to the viewport.
    const s64 h = std::max<s64>({widget.rect[3], paint_bottom, 1});
    const s64 above = std::min(0, paint_top);
    const s64 top = region.rect[1];
    const s64 bottom = static_cast<s64>(region.rect[1]) + region.rect[3];
    const auto floor_div = [](s64 a, s64 b) { return a >= 0 ? a / b : -((-a + b - 1) / b); };
    const s64 first_row = std::max<s64>(0, floor_div(top + offset - base_y - h, pitch) + 1);
    const s64 end_row =
        std::max<s64>(0, floor_div(bottom + offset - base_y - above - 1, pitch) + 1);
    // r85: first_row * cols overflowed s64 before the min with rows.
    const auto capped = [rows, cols](s64 r) {
        return static_cast<s64>(
            std::min<__int128>(static_cast<__int128>(r) * cols, rows));
    };
    return {capped(first_row), capped(end_row)};
}

std::array<s32, 2> RowPaintSpan(const Widget& widget, const StateSnapshot& snapshot, s32 max_h) {
    if (widget.type != WidgetType::Label && widget.type != WidgetType::Value &&
        widget.type != WidgetType::Button) {
        return {0, 0};
    }
    // The text bound with the built-in metrics (widths do not matter here, so no manifest tables
    // and no font); a game font's descender reaches up to about one more em below. The canvas
    // height caps the extent (a wrapped label of unknown length), here the viewport's.
    static const Manifest no_manifest;
    const s32 em = std::clamp<s32>(widget.text_scale, 1, 1'000'000) * 5; // r85: *5 overflow
    const auto t = WidgetTextBounds(widget, widget.rect[0], 0, widget.rect[2], widget.rect[3],
                                    snapshot, no_manifest, nullptr, 1 << 16, std::max(1, max_h));
    if (t[3] <= 0) {
        return {0, 0};
    }
    return {std::min(0, t[1]), std::min(t[1] + t[3] + em + 2, std::max(1, max_h) + em + 2)};
}

std::array<s32, 4> ScrollBarThumb(const ScrollRegion& region, const ScrollMetrics& m, s32 offset) {
    if (region.bar_color == 0 || m.max_offset <= 0 || m.content_h <= 0 || region.rect[3] <= 0) {
        return {0, 0, 0, 0};
    }
    const s32 track = region.rect[3];
    const s32 thumb = std::clamp(static_cast<s32>(static_cast<s64>(track) * track / m.content_h),
                                 std::min(track, 24), track);
    const s32 y = static_cast<s32>(std::clamp<s64>(
        static_cast<s64>(region.rect[1]) +
            static_cast<s64>(track - thumb) *
                std::clamp(offset, 0, m.max_offset) / m.max_offset,
        -1'000'000'000LL, 1'000'000'000LL));
    const s32 bw = std::max(1, region.bar_w);
    // r112 (05-6): rect extremes overflowed s32 here (and in
    // the x thumb below) before the draw could clip them.
    const s32 x = static_cast<s32>(std::clamp<s64>(
        static_cast<s64>(region.rect[0]) + region.rect[2] - bw,
        -1'000'000'000LL, 1'000'000'000LL));
    return {x, y, bw, thumb};
}

std::array<s32, 4> ScrollBarThumbX(const ScrollRegion& region, const ScrollMetrics& m,
                                   s32 offset_x) {
    if (region.bar_color == 0 || m.max_offset_x <= 0 || m.content_w <= 0 || region.rect[2] <= 0) {
        return {0, 0, 0, 0};
    }
    const s32 track = region.rect[2];
    const s32 thumb = std::clamp(static_cast<s32>(static_cast<s64>(track) * track / m.content_w),
                                 std::min(track, 24), track);
    const s32 x = static_cast<s32>(std::clamp<s64>(
        static_cast<s64>(region.rect[0]) +
            static_cast<s64>(track - thumb) *
                std::clamp(offset_x, 0, m.max_offset_x) / m.max_offset_x,
        -1'000'000'000LL, 1'000'000'000LL));
    const s32 bw = std::max(1, region.bar_w);
    const s32 y = static_cast<s32>(std::clamp<s64>(
        static_cast<s64>(region.rect[1]) + region.rect[3] - bw,
        -1'000'000'000LL, 1'000'000'000LL));
    return {x, y, thumb, bw};
}

const ScrollMetrics& ScrollMemo::Get(const Page& page, const ScrollRegion& region,
                                     const StateSnapshot& snapshot) {
    const size_t ri = static_cast<size_t>(&region - page.scrolls.data());
    if (ri >= known.size()) {
        Reset(page.scrolls.size());
    }
    if (known[ri] == 0) {
        metrics[ri] = MeasureScroll(page, region, snapshot);
        known[ri] = 1;
    }
    return metrics[ri];
}

} // namespace Core::Mods
