// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Per-widget answers shared by drawing, the dirty scan (mod_redraw.cpp) and input (mod_input.cpp):
//   - Values and gates: SnapshotNumber, GateOpen, WidgetHidden, WidgetHiddenHolding (a group
//     sliding out keeps its gated widgets drawn).
//   - Paint bounds: WidgetDrawOverhang (spin / shake), WidgetTextBounds (text past an unsized rect,
//     from the font's real extents), WidgetPaintBounds (text, or a run of pips).
//   - Animation groups: AnimGroupBox, WidgetRectById.
// Pure functions of their arguments (FontBounds keeps a per-thread cache of one font's maxima).

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <optional>
#include <utility>
#include <stddef.h> // r129 (05-6): direct, not via transitive headers
#include <string> // r129 (05-6): direct, not via transitive headers
#include <vector> // r129 (05-6): direct, not via transitive headers

#include "core/mods/mod_ui.h"
#include "core/mods/mod_ui_internal.h"

namespace Core::Mods {

std::optional<f64> SnapshotNumber(const StateSnapshot& snapshot, const std::string& key) {
    if (const auto i = snapshot.ints.find(key); i != snapshot.ints.end()) {
        return static_cast<f64>(i->second);
    }
    if (const auto f = snapshot.floats.find(key); f != snapshot.floats.end()) {
        return f->second;
    }
    return std::nullopt;
}

bool GateOpen(const PointGate& gate, const StateSnapshot& snapshot) {
    const auto v = SnapshotNumber(snapshot, gate.point);
    const bool nonzero = v.has_value() && *v != 0.0;
    return gate.negate ? !nonzero : nonzero;
}

ImageTransform WidgetImageTransform(const Widget& widget, s32 rw, s32 rh,
                                    const StateSnapshot* snapshot) {
    ImageTransform t;
    if (widget.type != WidgetType::Image) {
        return t;
    }
    t.active = widget.rotate != 0.0f || !widget.rotate_bind.empty() || !widget.scale_bind.empty();
    if (!t.active) {
        return t;
    }
    t.degrees = widget.rotate;
    t.pivot_x = widget.has_pivot ? widget.pivot[0] : static_cast<float>(rw) * 0.5f;
    t.pivot_y = widget.has_pivot ? widget.pivot[1] : static_cast<float>(rh) * 0.5f;
    if (snapshot != nullptr) {
        if (const auto deg = SnapshotNumber(*snapshot, widget.rotate_bind);
            deg.has_value() && std::isfinite(*deg)) {
            t.degrees += static_cast<float>(std::fmod(*deg, 360.0));
        }
        if (const auto milli = SnapshotNumber(*snapshot, widget.scale_bind);
            milli.has_value() && std::isfinite(*milli)) {
            t.scale = static_cast<float>(std::clamp(*milli / 1000.0, 0.0, 16.0));
        }
    }
    return t;
}

std::array<s32, 4> TransformedImageBounds(s32 x, s32 y, s32 rw, s32 rh, float degrees, float scale,
                                          float pivot_x, float pivot_y) {
    // r88: a NaN/inf angle, scale or pivot (manifest float, bound value) flowed
    // through clamp() (clamp(NaN) is NaN) into a float->s32 cast: UB. No box.
    if (!std::isfinite(degrees) || !std::isfinite(scale) || !std::isfinite(pivot_x) ||
        !std::isfinite(pivot_y)) {
        return {0, 0, 0, 0};
    }
    // r121 (05-1): finite is not small -- a pivot of 1e38 with
    // scale 16 overflowed float to inf and back to NaN, and
    // clamp(NaN) cast to s32 is UB. Corners in double: a float
    // pivot times a float scale always fits, and the box still
    // saturates to the same +-65536.
    const double ax = static_cast<double>(x) + pivot_x, ay = static_cast<double>(y) + pivot_y;
    const double rad = static_cast<double>(degrees) * 3.141592653589793 / 180.0;
    const double c = std::cos(rad), s = std::sin(rad);
    double lo_x = std::numeric_limits<double>::max(), lo_y = lo_x;
    double hi_x = std::numeric_limits<double>::lowest(), hi_y = hi_x;
    // r88: corners in float: x + rw overflowed s32 for an extreme rect.
    for (const auto& [cx, cy] :
         {std::pair{static_cast<double>(x), static_cast<double>(y)},
          std::pair{static_cast<double>(x) + static_cast<double>(rw), static_cast<double>(y)},
          std::pair{static_cast<double>(x), static_cast<double>(y) + static_cast<double>(rh)},
          std::pair{static_cast<double>(x) + static_cast<double>(rw),
                    static_cast<double>(y) + static_cast<double>(rh)}}) {
        const double dx = (cx - ax) * scale;
        const double dy = (cy - ay) * scale;
        const double px = ax + dx * c - dy * s, py = ay + dx * s + dy * c;
        lo_x = std::min(lo_x, px);
        hi_x = std::max(hi_x, px);
        lo_y = std::min(lo_y, py);
        hi_y = std::max(hi_y, py);
    }
    const auto lo = [](double v) {
        return static_cast<s32>(std::clamp(std::floor(v) - 1.0, -65536.0, 65536.0));
    };
    const auto hi = [](double v) {
        return static_cast<s32>(std::clamp(std::ceil(v) + 1.0, -65536.0, 65536.0));
    };
    return {lo(lo_x), lo(lo_y), hi(hi_x), hi(hi_y)};
}

u32 WidgetTint(const Widget& widget, const StateSnapshot& snapshot, u32 fallback) {
    if (!widget.tint_bind.empty() && !widget.tint_colors.empty()) {
        if (const auto v = SnapshotNumber(snapshot, widget.tint_bind);
            v.has_value() && *v >= 0.0 && *v < static_cast<f64>(widget.tint_colors.size())) {
            return widget.tint_colors[static_cast<size_t>(*v)];
        }
    }
    return widget.has_tint ? widget.tint : fallback;
}

s32 WidgetDrawOverhang(const Widget& widget, s32 rw, s32 rh, const StateSnapshot* snapshot) {
    if (widget.type != WidgetType::Image) {
        return 0;
    }
    s32 pad = 0;
    if (const ImageTransform t = WidgetImageTransform(widget, rw, rh, snapshot); t.active) {
        // Runtime 16: the transformed rect's box; a spin (or a bound angle read without a
        // snapshot) can take any angle, so then the circle the rect sweeps about the pivot.
        std::array<s32, 4> box{};
        if (widget.spin != 0.0f || (snapshot == nullptr && !widget.rotate_bind.empty())) {
            // r188 (05-6): sqrt por esquina solo para el maximo;
            // el cuadrado mayor y una sqrt dan el mismo radio
            // (sqrt monotona; NaN/inf igual con std::max).
            float radius2 = 0.0f;
            for (const auto& [cx, cy] : {std::pair{0.0f, 0.0f}, std::pair{1.0f, 0.0f},
                                         std::pair{0.0f, 1.0f}, std::pair{1.0f, 1.0f}}) {
                const float dx = cx * static_cast<float>(rw) - t.pivot_x;
                const float dy = cy * static_cast<float>(rh) - t.pivot_y;
                radius2 = std::max(radius2, dx * dx + dy * dy);
            }
            const float radius = std::sqrt(radius2) * t.scale + 2.0f;
            // r88: pivot/radius NaN or huge cast straight to s32 (UB); saturate
            // like TransformedImageBounds does.
            const auto sat = [](float v) {
                return std::isfinite(v)
                           ? static_cast<s32>(std::clamp(v, -65536.0f, 65536.0f))
                           : 0;
            };
            box = {sat(std::floor(t.pivot_x - radius)), sat(std::floor(t.pivot_y - radius)),
                   sat(std::ceil(t.pivot_x + radius)), sat(std::ceil(t.pivot_y + radius))};
        } else {
            box = TransformedImageBounds(0, 0, rw, rh, t.degrees, t.scale, t.pivot_x, t.pivot_y);
        }
        pad = std::max({0, -box[0], -box[1], box[2] - rw, box[3] - rh});
    } else if (widget.spin != 0.0f && rw > 0 && rh > 0) {
        // DrawImageRegionRotated covers the rect's bounding circle (radius + 1) around its centre.
        const float hw = static_cast<float>(rw) * 0.5f, hh = static_cast<float>(rh) * 0.5f;
        const float radius = std::sqrt(hw * hw + hh * hh) + 1.0f;
        pad = static_cast<s32>(std::ceil(radius - std::min(hw, hh))) + 1;
    }
    if (widget.shake != 0.0f && std::isfinite(widget.shake)) { // r88: lround(NaN/inf) is UB
        const s32 span =
            std::max(1, static_cast<s32>(std::lround(std::clamp(widget.shake, -4096.0f, 4096.0f))) * 2 + 1);
        pad += span / 2;
    }
    return std::clamp(pad, 0, 131072); // r88: pad sums could overflow s32
}

namespace {
/// Per-font maxima over every glyph (advance, ascent above the baseline, descent below it, ink
/// past the pen).
/// r129 (05-9): this was cached in a thread_local keyed by the
/// FontMetrics address plus glyph/extra counts and line_height.
/// A font freed on package reload and another allocated at the
/// same address with the same counts (the same family, another
/// size/weight) hit the stale entry and text bounds were the old
/// font's; a glyph table mutated in place at the same size did
/// too. Validating the content costs the same walk as computing
/// the maxima, so there is no cache to go stale.
struct FontBounds {
    f32 advance{}, ascent{}, descent{}, overhang{};
};
FontBounds BoundsOf(const FontMetrics& font) {
    FontBounds b;
    const auto add = [&b](const FontGlyph& g) {
        b.advance = std::max(b.advance, static_cast<f32>(g.advance));
        b.ascent = std::max(b.ascent, static_cast<f32>(g.bearing_y));
        b.descent = std::max(b.descent, static_cast<f32>(g.h) - static_cast<f32>(g.bearing_y));
        b.overhang = std::max({b.overhang, static_cast<f32>(g.bearing_x) + g.w - g.advance,
                               -static_cast<f32>(g.bearing_x)});
    };
    for (const auto& g : font.glyphs) {
        add(g);
    }
    for (const auto& [c, g] : font.extra) {
        add(g);
    }
    return b;
}
} // namespace

std::array<s32, 4> WidgetTextBounds(const Widget& widget, s32 x, s32 y, s32 rw, s32 rh,
                                    const StateSnapshot& snapshot, const Manifest& manifest,
                                    const FontMetrics* font, s32 canvas_w, s32 canvas_h) {
    // Runtime 17 auto_w: a label measured into its box (auto_box) draws its text at the box's
    // anchor; one still on its declared rect (no measuring scope) may grow a box around the
    // text: widen by everything that box can add.
    const std::array<s32, 4> auto_rect{x, y, rw, rh};
    if (widget.auto_box && widget.type == WidgetType::Label) {
        const auto anchor = AutoBoxTextAnchor(widget, x, y, rw);
        x = anchor[0];
        y = anchor[1];
    }
    // r121 (05-6): bounds arithmetic in s64, saturated back to
    // s32 -- adv * bytes and the auto-box sums overflowed s32
    // (UB) for a long literal/suffix under a small line_height.
    const auto sat32 = [](s64 v) {
        return static_cast<s32>(std::clamp<s64>(v, std::numeric_limits<s32>::min(),
                                                std::numeric_limits<s32>::max()));
    };
    const auto with_auto_box = [&](std::array<s32, 4> b) {
        if (!widget.auto_w || (widget.type != WidgetType::Label &&
                               widget.type != WidgetType::Button)) {
            return b;
        }
        std::array<s32, 4> box = auto_rect;
        if (!widget.auto_box) {
            // The text's box widened by the padding (and a button's inset and border), and the
            // declared w as a minimum width on either side of the anchor.
            const s64 pad = std::max(0, widget.pad);
            const s64 grow_x =
                pad + std::max(0, widget.text_inset) + std::max(0, widget.border) + 2;
            const s64 grow_y = pad + std::max(0, widget.border) + 1;
            if (b[2] > 0 && b[3] > 0) {
                b = {sat32(static_cast<s64>(b[0]) - grow_x), sat32(static_cast<s64>(b[1]) - grow_y),
                     sat32(static_cast<s64>(b[2]) + 2 * grow_x),
                     sat32(static_cast<s64>(b[3]) + 2 * grow_y)};
            }
            const s64 w = std::max(0, auto_rect[2]);
            box = {sat32(static_cast<s64>(auto_rect[0]) - w - grow_x),
                   sat32(static_cast<s64>(auto_rect[1]) - grow_y), sat32(2 * (w + grow_x)),
                   sat32(std::max(0, auto_rect[3]) + 2 * grow_y)};
        }
        if (b[2] <= 0 || b[3] <= 0) {
            return box;
        }
        const s64 x0 = std::min(b[0], box[0]), y0 = std::min(b[1], box[1]);
        const s64 x1 = std::max(static_cast<s64>(b[0]) + b[2], static_cast<s64>(box[0]) + box[2]);
        const s64 y1 = std::max(static_cast<s64>(b[1]) + b[3], static_cast<s64>(box[1]) + box[3]);
        return std::array<s32, 4>{sat32(x0), sat32(y0), sat32(x1 - x0), sat32(y1 - y0)};
    };
    // The text the draw would show (its byte length bounds its glyph count); nullopt = unknown.
    std::optional<size_t> bytes;
    bool block = false;
    if (widget.type == WidgetType::Label) {
        const auto known = [](const std::string& ref) -> std::optional<size_t> {
            if (ref.starts_with("msbt:")) {
                return std::nullopt; // resolved off-thread by the text provider: size unknown
            }
            return ref.size();
        };
        const std::string* literal = nullptr;
        if (!widget.text_bind.empty()) {
            const auto bound = snapshot.ints.find(widget.text_bind);
            bytes = 0; // nothing shown unless a mapped entry exists
            if (bound != snapshot.ints.end() && bound->second != -1 && widget.text_map) {
                if (const auto m = widget.text_map->find(bound->second);
                    m != widget.text_map->end()) {
                    bytes = known(m->second);
                    literal = &m->second;
                }
            }
        } else if (!widget.text_src.empty()) {
            bytes = known(widget.text_src);
            literal = &widget.text_src;
        } else if (!widget.bind_text.empty()) {
            const auto text = snapshot.texts.find(widget.bind_text);
            bytes = text == snapshot.texts.end() ? size_t{1} : text->second.size();
            if (text != snapshot.texts.end()) {
                literal = &text->second;
            }
        } else {
            bytes = widget.text.size();
            literal = &widget.text;
        }
        if (widget.color_markup && bytes.has_value() && literal != nullptr) {
            *bytes -= TextMarkupBytes(*literal); // colour tags draw nothing
        }
        block =
            widget.wrap_width > 0 || literal == nullptr || literal->find('\n') != std::string::npos;
    } else if (widget.type == WidgetType::Button) {
        // The caption (a literal), at the anchor the Button case draws it from.
        if (widget.text.empty()) {
            return with_auto_box({0, 0, 0, 0});
        }
        bytes = widget.text.size();
        if (widget.align == 1) {
            x = x + rw / 2;
            y = y + (rh - widget.text_scale * 5) / 2;
        } else {
            x = x + widget.text_inset;
            y = y + widget.text_inset;
        }
    } else if (widget.type == WidgetType::Value) {
        size_t label = 20; // a formatted s64 (with sign) or a padded one
        if (!widget.table.empty()) {
            label = 0;
            if (const auto known = manifest.table_max_len.find(widget.table);
                known != manifest.table_max_len.end()) {
                label = known->second;
            } else if (const auto tbl = manifest.tables.find(widget.table);
                       tbl != manifest.tables.end()) {
                for (const auto& name : tbl->second) {
                    label = std::max(label, name.size());
                    // r183 (05-8): bytes se acota a 127 abajo;
                    // pasado eso el máximo ya no cambia nada.
                    if (label >= 127) {
                        break;
                    }
                }
            }
        } else if (!widget.names.empty()) {
            label = 0;
            for (const auto& name : widget.names) {
                label = std::max(label, name.size());
                if (label >= 127) { // r183 (05-8): como arriba
                    break;
                }
            }
            label = std::max<size_t>(label, 20);
        }
        label = std::max<size_t>(label, static_cast<size_t>(std::max(0, widget.pad)));
        // Runtime 17 "group": one separator per three digits of the value (an s64, or zero-padded
        // to at most 40 characters, FormatGroupedNumber) and at most six in the maximum.
        const size_t value_digits = static_cast<size_t>(std::clamp(widget.pad, 19, 40));
        const size_t separators =
            widget.group ? ((value_digits - 1) / 3 + 6) * widget.group_sep.size() : 0;
        bytes = std::min<size_t>(127, widget.text.size() + label + widget.max_sep.size() + 20 +
                                          separators) +
                widget.suffix.size();
        if (widget.color_markup) {
            *bytes -=
                std::min(*bytes, TextMarkupBytes(widget.text) + TextMarkupBytes(widget.suffix));
        }
    } else {
        return {0, 0, 0, 0};
    }
    const s32 scale = std::max<s32>(1, widget.text_scale);
    const f32 wanted = static_cast<f32>(scale) * 5.0f;
    // Per-glyph advance and vertical ink, the larger of the game font and the built-in one.
    f32 adv = 4.0f * static_cast<f32>(scale);
    f32 above = 1.0f; // built-in glyphs: rows y .. y + 5 * scale
    f32 below = wanted + 1.0f;
    f32 slack = wanted;
    if (font != nullptr && font->line_height > 0) {
        const FontBounds b = BoundsOf(*font);
        const f32 ratio = wanted / static_cast<f32>(font->line_height);
        adv = std::max(adv, b.advance * ratio);
        above = std::max(above, b.ascent * ratio - wanted + 2.0f);
        below = std::max(below, wanted + b.descent * ratio + 2.0f);
        slack = std::max(slack, b.overhang * ratio + 2.0f);
    }
    // Inline icons: sized to the font's ascent, never wider than one em and a half per glyph.
    adv = std::max(adv, wanted * 1.5f);
    const s64 pitch =
        static_cast<s64>(scale) * 5 + (widget.line_gap >= 0 ? widget.line_gap : scale * 3);
    // The width the next line caps anyway, judged in double
    // before any cast (r121 05-6).
    const s64 width_cap = 4 * static_cast<s64>(std::max(canvas_w, 1));
    const auto measured = [&] {
        const double w = std::ceil(static_cast<double>(adv) * static_cast<double>(*bytes));
        return std::isfinite(w) ? static_cast<s64>(std::clamp(w, 0.0, static_cast<double>(width_cap)))
                                : width_cap;
    };
    s64 width = 0;
    s32 lines = 1;
    if (!bytes.has_value()) {
        width = canvas_w;
        lines = widget.max_lines > 0
                    ? widget.max_lines
                    : static_cast<s32>(std::max<s64>(1, canvas_h / std::max<s64>(1, pitch)));
    } else if (block) {
        width = widget.wrap_width > 0 ? widget.wrap_width : measured();
        lines = widget.max_lines > 0 ? widget.max_lines
                                     : static_cast<s32>(std::min<size_t>(*bytes + 1, 4096));
    } else {
        width = measured();
    }
    width = std::min(width, width_cap);
    const auto sat_ceil = [](f32 v) {
        return std::isfinite(v)
                   ? static_cast<s64>(std::clamp(static_cast<double>(std::ceil(v)), -4.0e18, 4.0e18))
                   : (v > 0 ? s64{4000000000000000000LL} : s64{-4000000000000000000LL});
    };
    const s64 pad = sat_ceil(slack);
    s64 x0 = x;
    if (widget.type == WidgetType::Button) {
        if (widget.align == 1) {
            x0 = static_cast<s64>(x) - width / 2 - 1;
        }
    } else if (widget.align == 1) {
        x0 = static_cast<s64>(x) - width / 2 - 1;
    } else if (widget.align == 2) {
        x0 = static_cast<s64>(x) - width - 1;
    }
    // Centered multiline text may extend above its anchor when the box is shorter than
    // the text. Include that ink in partial redraws as well as the space below the anchor.
    const s64 height = static_cast<s64>(lines - 1) * pitch + scale * 5;
    const s64 centered_above =
        widget.text_center_h > 0 ? std::max<s64>(0, (height - widget.text_center_h) / 2) : 0;
    const s64 top = std::max<s64>(std::numeric_limits<s32>::min(),
                                  static_cast<s64>(y) - sat_ceil(above) - centered_above);
    const s64 bottom = static_cast<s64>(y) +
                       std::max<s64>(widget.text_center_h, static_cast<s64>(lines - 1) * pitch) +
                       sat_ceil(below);
    const s64 bottom_c =
        std::clamp<s64>(bottom, std::numeric_limits<s32>::min(), static_cast<s64>(canvas_h) + 1);
    return with_auto_box({sat32(x0 - pad), sat32(top), sat32(width + 2 * pad + 2),
                          sat32(std::max<s64>(1, bottom_c - top))});
}

std::array<s32, 4> WidgetPaintBounds(const Widget& widget, s32 x, s32 y, s32 rw, s32 rh,
                                     const StateSnapshot& snapshot, const Manifest& manifest,
                                     const FontMetrics* font, s32 canvas_w, s32 canvas_h) {
    if (widget.type == WidgetType::Pips) {
        // A run of pips starts at the rect and continues right, one per point of the maximum
        // (clamped exactly as the Pips case clamps it): far past a rect sized for one pip.
        const s64 value = widget.bind.empty() ? 0 : snapshot.GetInt(widget.bind);
        const s64 maximum = widget.max_bind.empty()
                                ? widget.max_const
                                : snapshot.GetInt(widget.max_bind, widget.max_const);
        const s64 total = std::clamp<s64>(maximum > 0 ? maximum : value, 0, MaxPips);
        if (total <= 0) {
            return {0, 0, 0, 0};
        }
        // Sprite pips: rect-sized sprites every rect width + gap (8) px.
        // r121 (05-7, sospecha): total * step in s32 -- with the
        // manifest's gap/rect caps a step is ~2M px, so a total
        // past ~1024 overflowed; MaxPips is not in this tree to
        // prove it cannot. s64, saturated far past any canvas.
        const s64 sw = std::max(0, widget.rect[2]), sh = std::max(0, widget.rect[3]);
        const s64 sprite_w = (total - 1) * (sw + (widget.gap >= 0 ? widget.gap : 8)) + sw;
        // Drawn pips: squares of max(4, rh), every pip + gap (pip / 3) px (from the resolved
        // rect).
        const s64 pip = std::max(4, rh);
        const s64 box_w = total * (pip + (widget.gap >= 0 ? widget.gap : pip / 3));
        const s64 x0 = std::min(x, widget.rect[0]);
        const s64 y0 = std::min(y, widget.rect[1]);
        const s64 x1 = std::max(static_cast<s64>(x) + box_w, static_cast<s64>(widget.rect[0]) + sprite_w);
        const s64 y1 = std::max(static_cast<s64>(y) + pip, static_cast<s64>(widget.rect[1]) + sh);
        const auto sat = [](s64 v) {
            return static_cast<s32>(std::clamp<s64>(v, -(1 << 22), 1 << 22));
        };
        return {sat(x0), sat(y0), sat(x1 - x0), sat(y1 - y0)};
    }
    return WidgetTextBounds(widget, x, y, rw, rh, snapshot, manifest, font, canvas_w, canvas_h);
}

namespace {
bool NeedBindHidden(const std::string& bind, const StateSnapshot& snapshot,
                    const std::string& held_point = {}) {
    if (bind.empty())
        return false;
    const bool negated = bind.front() == '!';
    // r168 (05-10): substr copiaba la clave negada por
    // widget y tick; buffer reutilizado como en r167
    // (SnapshotNumber no reentra aquí), misma clave.
    static thread_local std::string negated_key;
    if (negated) {
        negated_key.assign(bind, 1, std::string::npos);
    }
    const std::string& key = negated ? negated_key : bind;
    if (!held_point.empty() && key == held_point)
        return false;
    const auto value = SnapshotNumber(snapshot, key);
    const bool nonzero = value.has_value() && *value != 0.0;
    return negated ? nonzero : !nonzero;
}
} // namespace

/// Widgets hidden by their hide_bind gate are neither drawn nor tappable; one answer for both.
bool WidgetHidden(const Widget& widget, const StateSnapshot& snapshot) {
    if (widget.anim && !GateOpen(widget.anim->gate, snapshot)) {
        return true;
    }
    if (NeedBindHidden(widget.need_bind, snapshot))
        return true;
    if (widget.hide_bind.empty()) {
        return false;
    }
    const s64 hv = snapshot.GetInt(widget.hide_bind);
    return hv < widget.keep_min || hv > widget.keep_max ||
           (widget.hide_eq_on && hv == widget.hide_eq);
}

bool WidgetHiddenHolding(const Widget& widget, const StateSnapshot& snapshot,
                         const std::string& held_point) {
    // The held point reads as it did while the group was open: a need gate on it passes, a hide
    // gate on it does not hide (the group only closes because that point changed).
    if (NeedBindHidden(widget.need_bind, snapshot, held_point))
        return true;
    if (widget.hide_bind.empty() || widget.hide_bind == held_point) {
        return false;
    }
    const s64 hv = snapshot.GetInt(widget.hide_bind);
    return hv < widget.keep_min || hv > widget.keep_max ||
           (widget.hide_eq_on && hv == widget.hide_eq);
}

std::array<s32, 4> AnimGroupBox(const std::vector<Widget>& widgets, const std::string& key) {
    s32 x0 = std::numeric_limits<s32>::max(), y0 = x0;
    s32 x1 = std::numeric_limits<s32>::min(), y1 = x1;
    for (const auto& w : widgets) {
        if (!w.anim || w.anim->key != key) {
            continue;
        }
        if (w.anim->has_box) {
            return w.anim->box;
        }
        if (w.rect[2] <= 0 || w.rect[3] <= 0) {
            continue;
        }
        x0 = std::min(x0, w.rect[0]);
        y0 = std::min(y0, w.rect[1]);
        // r88: rect origin + size overflowed s32 for an extreme manifest rect.
        x1 = std::max(x1, static_cast<s32>(std::clamp<s64>(
                              static_cast<s64>(w.rect[0]) + w.rect[2],
                              std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max())));
        y1 = std::max(y1, static_cast<s32>(std::clamp<s64>(
                              static_cast<s64>(w.rect[1]) + w.rect[3],
                              std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max())));
    }
    if (x1 <= x0 || y1 <= y0) {
        return {0, 0, 0, 0};
    }
    return {x0, y0, x1 - x0, y1 - y0};
}

std::optional<std::array<s32, 4>> WidgetRectById(const std::vector<Widget>& widgets,
                                                 const std::string& id) {
    if (id.empty()) {
        return std::nullopt;
    }
    for (const auto& w : widgets) {
        if (w.id == id) {
            return w.rect;
        }
    }
    return std::nullopt;
}

} // namespace Core::Mods
