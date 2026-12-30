// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Widget expansion and hit-testing. ExpandWidgets / ExpandWidgetsInto turn a page into the widgets
// drawn for a snapshot: a repeat template becomes one widget per element ("{i}" substituted, placed
// on its grid, packed, rows outside a scroll region's viewport culled) and x_bind / y_bind move a
// widget (ResolveBindOffset). Drawing, the dirty scan and taps all use this one expansion.
// HitTest / HitTestIndex find the topmost visible widget under a point (a scrolled row only inside
// its viewport); WidgetPayload reads the value a widget carries.

#include <algorithm>
#include <bit>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <limits>
#include <string>
#include <string_view>
#include <vector>
#include <array> // r128 (05-9): std::array below, not via transitive headers
#include <cstddef> // r128 (05-9): std::ptrdiff_t below, not via transitive headers
#include <functional> // r128 (05-9): std::function below, not via transitive headers
#include <memory> // r128 (05-9): std::shared_ptr/std::make_shared below, not via transitive headers
#include <optional> // r128 (05-9): std::optional below, not via transitive headers
#include <ranges> // r128 (05-9): std::ranges below, not via transitive headers
#include <unordered_map> // r128 (05-9): std::unordered_map below, not via transitive headers
#include <utility> // r128 (05-9): std::move/std::pair below, not via transitive headers
#include <stddef.h> // r131 (05-8): size_t below, not via transitive headers

#include "core/mods/mod_ui.h"

namespace Core::Mods {

s32 ResolveBindOffset(s32 base, const std::string& bind, float scale,
                      const StateSnapshot& snapshot) {
    if (bind.empty())
        return base;
    const auto it = snapshot.floats.find(bind);
    const double value = it == snapshot.floats.end() ? snapshot.GetInt(bind) : it->second;
    const double result = base + value * scale;
    return std::isfinite(result) ? static_cast<s32>(std::clamp(result, -32768.0, 32768.0)) : base;
}

/// Repeating widgets become one widget per element. Both drawing and hit testing need the
/// same answer, so the expansion lives here rather than inside the renderer.

namespace {
// r150 (05-1/05-2/05-3): copy work charged per page expansion, not
// per template. r149 charged list entries inside one template only:
// text_map (4096 entries, values up to 4096 bytes, copied and scanned
// by substitute into every indexed clone) was not charged at all,
// scalar string fields (unbounded at parse, a 4 MiB manifest field
// copied and find-scanned per clone) were not charged, many templates
// each got a fresh list budget, and non-repeat widgets copied their
// lists outside any budget (8192 widgets x 4096 entries per redraw).
// Entries keep r149's 1<<20; bytes get a defensive 64 MiB. Neither is
// verified against the largest legitimate package: past the budget
// the tail elements/widgets are dropped instead of hanging the page
// build (partial, as r149 declared for lists). ExpandRepeatTemplateInto
// (one template, slot-reused by redraw/nav) keeps its own budget.
struct ExpansionBudget {
    size_t entries = size_t{1} << 20;
    size_t bytes = size_t{64} << 20;
    bool Charge(size_t e, size_t b) {
        if (e > entries || b > bytes) {
            return false;
        }
        entries -= e;
        bytes -= b;
        return true;
    }
};

/// Entries and string bytes one Widget copy carries (lists, text_map
/// and the scalar fields substitute scans per clone).
/// r151 (05-6): the scan itself was uncapped -- past the budget
/// every remaining widget (8192 x 4096 list entries) was still
/// measured whole per redraw only for Charge to refuse it. Stop
/// once past what the budget could still pay: Charge only ever
/// judges cost against the remaining budget, so a capped cost
/// over the cap refuses exactly as the whole cost did.
std::pair<size_t, size_t> WidgetCopyCost(const Widget& w, size_t max_entries,
                                         size_t max_bytes) {
    size_t entries = w.src_names.size() + w.names.size() + w.hidden_icons.size() +
                     w.src_thresholds.size() +
                     (w.text_map != nullptr ? w.text_map->size() : size_t{0});
    if (entries > max_entries) {
        return {entries, max_bytes + 1};
    }
    size_t bytes = 0;
    const auto add_list = [&bytes, max_bytes](const auto& list) {
        for (const auto& v : list) {
            bytes += v.size();
            if (bytes > max_bytes) {
                return;
            }
        }
    };
    add_list(w.src_names);
    if (bytes <= max_bytes) {
        add_list(w.names);
    }
    if (bytes <= max_bytes) {
        add_list(w.hidden_icons);
    }
    if (bytes <= max_bytes) {
        for (const auto& t : w.src_thresholds) {
            bytes += t.second.size();
            if (bytes > max_bytes) {
                break;
            }
        }
    }
    if (bytes <= max_bytes && w.text_map != nullptr) {
        for (const auto& [value, text] : *w.text_map) {
            bytes += text.size();
            if (bytes > max_bytes) {
                break;
            }
        }
    }
    for (const std::string* f :
         {&w.text, &w.x_bind, &w.y_bind, &w.bind, &w.max_bind, &w.bind_text, &w.src, &w.src_bind,
          &w.src_fade_bind, &w.fill_bind, &w.on_tap, &w.on_hold, &w.on_swipe_left, &w.on_swipe_right,
          &w.on_swipe_up, &w.on_swipe_down, &w.on_pan, &w.on_pinch, &w.id, &w.hide_bind,
          &w.need_bind, &w.payload, &w.select_group, &w.accept_group, &w.drop_action,
          &w.highlight_src, &w.drag_under_src, &w.text_src, &w.text_bind, &w.rotate_bind,
          &w.scale_bind, &w.tint_bind, &w.fill_image, &w.empty_src, &w.suffix, &w.max_sep,
          &w.table, &w.src_format, &w.group_sep, &w.area_bind, &w.room_bind, &w.area,
          &w.marker_x_bind, &w.marker_y_bind, &w.marker_icon, &w.marker_src, &w.actor_x_bind,
          &w.actor_y_bind, &w.actor_icon, &w.scroll}) {
        bytes += f->size();
        if (bytes > max_bytes) {
            break;
        }
    }
    return {entries, bytes};
}

/// Builds the elements of one repeat template into `out` from slot `count` on, reusing the Widget
/// objects already there (a copy-assignment keeps their strings' storage: no allocation once the
/// slots are warm); returns the new count. Elements past the returned count are stale leftovers.
size_t ExpandTemplateInto(const Page& page, const Widget& source, const StateSnapshot& snapshot,
                          std::vector<Widget>& out, size_t count, ScrollMemo* memo,
                          std::vector<s64>* slot_index = nullptr,
                          size_t limit = std::numeric_limits<size_t>::max(),
                          ExpansionBudget* budget = nullptr) {
    // r151 (05-5): the "{i}" scans below walked every list entry
    // (4096 x 4096 bytes) per template per expansion even when
    // repeat_bind resolved to zero elements or the page limit
    // was already reached -- no clone was built and no budget
    // charged the scan. No elements, no scan: same result.
    const s64 rows = RepeatElementCount(source, snapshot);
    if (rows <= 0 || count >= limit) {
        return count;
    }
    // List fields hold "{i}" rarely: look once per template, not per element.
    const auto has_index = [](const std::string& s) { return s.find("{i") != std::string::npos; };
    const bool names_indexed = std::ranges::any_of(source.src_names, has_index);
    const bool text_map_indexed =
        source.text_map != nullptr &&
        std::ranges::any_of(*source.text_map, [&](const auto& kv) { return has_index(kv.second); });
    // Runtime 17: the remaining list fields.
    const bool value_names_indexed = std::ranges::any_of(source.names, has_index);
    const bool hidden_icons_indexed = std::ranges::any_of(source.hidden_icons, has_index);
    const bool thresholds_indexed = std::ranges::any_of(
        source.src_thresholds, [&](const auto& t) { return has_index(t.second); });
    const bool view_default_indexed =
        source.view_default != nullptr &&
        (has_index(source.view_default->zoom_bind) || has_index(source.view_default->cx_bind) ||
         has_index(source.view_default->cy_bind) || has_index(source.view_default->reset_bind));
    // r174 (05-8): position buscaba x_bind/y_bind en el
    // snapshot (hash del nombre entero) por clon aunque
    // el bind no llevara «{i» y el resultado fuera el
    // mismo para todos (rect base y bind del template);
    // eje sin índice, una vez. Misma colocación.
    const bool x_indexed = has_index(source.x_bind);
    const bool y_indexed = has_index(source.y_bind);
    const s32 pos_x = x_indexed ? 0
                                : ResolveBindOffset(source.rect[0], source.x_bind,
                                                    source.x_scale, snapshot);
    const s32 pos_y = y_indexed ? 0
                                : ResolveBindOffset(source.rect[1], source.y_bind,
                                                    source.y_scale, snapshot);
    const auto position = [&](Widget& widget) {
        widget.rect[0] = x_indexed ? ResolveBindOffset(widget.rect[0], widget.x_bind,
                                                       widget.x_scale, snapshot)
                                   : pos_x;
        widget.rect[1] = y_indexed ? ResolveBindOffset(widget.rect[1], widget.y_bind,
                                                       widget.y_scale, snapshot)
                                   : pos_y;
    };
    // r174 (05-7): con pack, hide_bind se copiaba entero
    // y se buscaba en el snapshot por elemento aunque
    // no llevara «{i» y la puerta fuera la misma para
    // todos; sin índice, una vez. Mismo descarte.
    const bool hide_indexed = has_index(source.hide_bind);
    const s64 hide_value = source.pack && !source.hide_bind.empty() && !hide_indexed
                               ? snapshot.GetInt(source.hide_bind)
                               : 0;
    {
        // Scrolled list: only the cells whose rows show through the region's rect are built, at
        // the region's offset. A template naming an unknown region expands as before.
        const ScrollRegion* const region =
            source.scroll.empty() ? nullptr : FindScrollRegion(page, source.scroll);
        s32 scroll_offset = 0;   // y, after this template's scroll_follow
        s32 scroll_offset_x = 0; // x, two-axis regions only
        s64 cell_first = 0;
        s64 cell_end = std::numeric_limits<s64>::max();
        // The clip a scrolled element draws and hit-tests inside: the region's rect, unbounded on
        // an axis the template does not follow (a frozen header row sits above the rect and a
        // label column beside it; they are placed like any other widget on that axis).
        std::array<s32, 4> scroll_clip{0, 0, 0, 0};
        if (region != nullptr) {
            const ScrollMetrics m = memo != nullptr ? memo->Get(page, *region, snapshot)
                                                    : MeasureScroll(page, *region, snapshot);
            const auto shift =
                ScrollShift(source, *region, std::min(ScrollOffsetX(*region, snapshot), m.max_offset_x),
                            std::min(ScrollOffset(*region, snapshot), m.max_offset));
            scroll_offset_x = shift[0];
            scroll_offset = shift[1];
            const u8 follows = static_cast<u8>(source.scroll_follow & region->axes);
            scroll_clip = region->rect;
            constexpr s32 Unbounded = 1 << 20;
            if ((follows & ScrollRegion::AxisX) == 0 && (region->axes & ScrollRegion::AxisX) != 0) {
                scroll_clip[0] = -Unbounded;
                scroll_clip[2] = 2 * Unbounded;
            }
            if ((follows & ScrollRegion::AxisY) == 0 && (region->axes & ScrollRegion::AxisY) != 0) {
                scroll_clip[1] = -Unbounded;
                scroll_clip[3] = 2 * Unbounded;
            }
            // Rows are culled by the viewport only when they move with it (a y-following
            // template); a header row or an x-only strip keeps every element.
            if ((follows & ScrollRegion::AxisY) != 0) {
                // y_bind moves a template as a whole; take it into the visibility maths too.
                const s32 base_y =
                    ResolveBindOffset(source.rect[1], source.y_bind, source.y_scale, snapshot);
                // A label's text can show below its (zero or short) rect: cull by what it
                // paints, so a half-visible row keeps its text (clipped) as well as its icon.
                const auto paint = RowPaintSpan(source, snapshot, region->rect[3]);
                const auto range = VisibleElementRange(source, *region, base_y, scroll_offset,
                                                       rows, paint[0], paint[1]);
                cell_first = range.first;
                cell_end = range.second;
            }
        }
        // r55: la colocación repeat multiplicaba en s32 (cell * repeat_dx): con repeat 65536
        // y repeat_dx capado a 1<<20 el producto desbordaba con signo ya en cell=3000. Se
        // calcula en s64 y se satura al mismo +-(1 << 29) que RepeatTemplateUnionRect
        // (mod_redraw.cpp); con el ancho capado a 1<<20, los rect[0] + rect[2] de después
        // quedan bajo 2^30.
        // r170 (05-6): cell%cols y cell/cols por clon; las
        // celdas construidas crecen, así que columna/fila
        // avanzan de una en una y solo un salto (pack/scroll)
        // recalcula el divmod. Misma colocación.
        s64 last_cell = -2, cell_col = 0, cell_row = 0; // -2: la celda 0 recalcula
        const auto place_repeat = [&source, region, scroll_offset_x, scroll_offset, &last_cell,
                                   &cell_col, &cell_row](Widget& clone, s64 cell) {
            s64 dx = 0, dy = 0;
            if (source.repeat_cols > 0) {
                if (cell == last_cell + 1) {
                    if (++cell_col == source.repeat_cols) {
                        cell_col = 0;
                        ++cell_row;
                    }
                } else {
                    cell_col = cell % source.repeat_cols;
                    cell_row = cell / source.repeat_cols;
                }
                last_cell = cell;
                dx = cell_col * source.repeat_dx;
                dy = cell_row * source.repeat_row_dy;
            } else {
                dx = cell * source.repeat_dx;
                dy = cell * source.repeat_dy;
            }
            if (region != nullptr) {
                dx -= scroll_offset_x;
                dy -= scroll_offset;
            }
            constexpr s64 kLimit = s64{1} << 29;
            clone.rect[0] =
                static_cast<s32>(std::clamp<s64>(clone.rect[0] + dx, -kLimit, kLimit));
            clone.rect[1] =
                static_cast<s32>(std::clamp<s64>(clone.rect[1] + dy, -kLimit, kLimit));
        };
        s64 placed = 0; // grid position after packing out the skipped elements
        // r149 (05-3) + r150 (05-1/05-2/05-3): see ExpansionBudget.
        ExpansionBudget own_budget;
        ExpansionBudget& copy_budget = budget != nullptr ? *budget : own_budget;
        const auto [copy_entries, copy_bytes] =
            WidgetCopyCost(source, copy_budget.entries, copy_budget.bytes);
        // Without packing, element i sits in cell i: jump straight to the first visible one.
        const s64 start = region != nullptr && !source.pack ? cell_first : 0;
        for (s64 i = start; i < rows; ++i) {
            // r146 (05-1): presupuesto total de elementos de
            // la página (el parseo ya acota la suma de
            // repeat; esto cubre un manifiesto construido
            // por otra vía).
            if (count >= limit) {
                break;
            }
            if (region != nullptr && !source.pack && i >= cell_end) {
                break;
            }
            std::string index; // std::to_string(i), made on first use
            // r174 (05-9): «{i+N}» repetido en un campo (o
            // en los 51 de un clon) pagaba to_string por
            // ocurrencia; el último desplazamiento, una
            // vez por elemento. Mismo texto sustituido.
            char offset_sign = 0;
            s64 offset_k = 0;
            std::string offset_text;
            // "{i}" is the element index; "{i+N}" / "{i-N}" the index offset by a constant (a
            // payload that encodes a tab as well: "{i+1000}").
            // r147 (05-3): replace en bucle desplazaba la
            // cola por ocurrencia (y el find('}') de una
            // expresión inválida reescaneaba el resto):
            // campo artesanal de «{i}{i}...» era cuadrático
            // en su longitud ya en un clon. Una pasada que
            // construye la salida, con la misma semántica:
            // {i} y {i+N}/{i-N} de 1 a 15 dígitos se
            // sustituyen, lo inválido queda intacto y la
            // búsqueda sigue tras «{i», lo insertado no se
            // reescanea.
            const auto substitute = [&](std::string& field) {
                // r170 (05-5): el find de guarda y el primero
                // del bucle escaneaban el mismo prefijo dos
                // veces por campo y clon (51 campos); una vez.
                size_t at = field.find("{i");
                if (at == std::string::npos) {
                    return;
                }
                std::string out;
                out.reserve(field.size());
                size_t pos = 0;
                while (true) {
                    if (at == std::string::npos) {
                        out.append(field, pos, std::string::npos);
                        break;
                    }
                    out.append(field, pos, at - pos);
                    if (at + 2 < field.size() && field[at + 2] == '}') {
                        if (index.empty()) {
                            index = std::to_string(i);
                        }
                        out += index;
                        pos = at + 3;
                        at = field.find("{i", pos);
                        if (at == std::string::npos) {
                            out.append(field, pos, std::string::npos);
                            break;
                        }
                        continue;
                    }
                    const char sign = at + 2 < field.size() ? field[at + 2] : '\0';
                    size_t digits = 0;
                    s64 k = 0;
                    if (sign == '+' || sign == '-') {
                        while (at + 3 + digits < field.size() &&
                               field[at + 3 + digits] >= '0' &&
                               field[at + 3 + digits] <= '9' && digits < 16) {
                            k = k * 10 + (field[at + 3 + digits] - '0');
                            ++digits;
                        }
                    }
                    if ((sign != '+' && sign != '-') || digits == 0 || digits > 15 ||
                        at + 3 + digits >= field.size() ||
                        field[at + 3 + digits] != '}') {
                        out.append(field, at, 2); // no es expresión: intacto
                        pos = at + 2;
                        at = field.find("{i", pos);
                        if (at == std::string::npos) {
                            out.append(field, pos, std::string::npos);
                            break;
                        }
                        continue;
                    }
                    if (sign != offset_sign || k != offset_k) {
                        offset_sign = sign;
                        offset_k = k;
                        offset_text = std::to_string(sign == '+' ? i + k : i - k);
                    }
                    out += offset_text; // r174 (05-9)
                    pos = at + 3 + digits + 1;
                    at = field.find("{i", pos);
                    if (at == std::string::npos) {
                        out.append(field, pos, std::string::npos);
                        break;
                    }
                }
                field = std::move(out);
            };
            // Packing: drop elements whose gate fails so the grid closes up. The gate is read on
            // the per-element hide_bind (with {i} substituted), using the same keep-range rules as
            // draw.
            if (source.pack && !source.hide_bind.empty()) {
                s64 gv = hide_value; // r174 (05-7)
                if (hide_indexed) {
                    std::string hb = source.hide_bind;
                    substitute(hb);
                    gv = snapshot.GetInt(hb);
                }
                const s64 kmin = source.keep_min_i ? i + source.keep_min : source.keep_min;
                const s64 kmax = source.keep_max_i ? i + source.keep_max : source.keep_max;
                if (gv < kmin || gv > kmax || (source.hide_eq_on && gv == source.hide_eq)) {
                    continue;
                }
            }
            const s64 cell = source.pack ? placed : i;
            if (region != nullptr && source.pack && (cell < cell_first || cell >= cell_end)) {
                ++placed; // packed but scrolled out of view: keeps its cell, costs no clone
                if (cell >= cell_end) {
                    break;
                }
                continue;
            }
            Widget& clone = count < out.size() ? out[count] : out.emplace_back();
            // A slot that already holds element i of this template (the caller keeps one slot
            // vector per template) needs only its position: everything else is a function of i.
            if (slot_index != nullptr) {
                if (slot_index->size() <= count) {
                    slot_index->resize(count + 1, -1);
                }
                if ((*slot_index)[count] == i) {
                    ++count;
                    clone.rect = source.rect;
                    position(clone);
                    place_repeat(clone, cell); // r55: s64 saturado, no producto s32
                    if (source.auto_w) {
                        clone.auto_box = false; // re-measured: its text may have changed
                        ApplyAutoWidth(clone, snapshot);
                    }
                    ++placed;
                    continue;
                }
                (*slot_index)[count] = i;
            }
            if (!copy_budget.Charge(copy_entries, copy_bytes)) {
                break;
            }
            ++count;
            clone = source;
            clone.repeat = 0;
            if (source.keep_min_i) {
                clone.keep_min = i + source.keep_min;
            }
            if (source.keep_max_i) {
                clone.keep_max = i + source.keep_max;
            }
            substitute(clone.text);
            substitute(clone.x_bind);
            substitute(clone.y_bind);
            substitute(clone.bind);
            substitute(clone.max_bind);
            substitute(clone.bind_text);
            substitute(clone.src);
            substitute(clone.src_bind);
            substitute(clone.src_fade_bind);
            substitute(clone.fill_bind);
            substitute(clone.on_tap);
            substitute(clone.on_hold);
            substitute(clone.on_swipe_left);
            substitute(clone.on_swipe_right);
            substitute(clone.on_swipe_up);
            substitute(clone.on_swipe_down);
            substitute(clone.on_pan);
            substitute(clone.on_pinch);
            substitute(clone.id);
            substitute(clone.hide_bind);
            substitute(clone.need_bind);
            substitute(clone.payload);
            substitute(clone.select_group);
            substitute(clone.accept_group);
            substitute(clone.drop_action);
            substitute(clone.highlight_src);
            substitute(clone.drag_under_src);
            substitute(clone.text_src);
            substitute(clone.text_bind);
            substitute(clone.rotate_bind); // runtime 16
            substitute(clone.scale_bind);
            substitute(clone.tint_bind);
            substitute(clone.fill_image);
            substitute(clone.empty_src);
            substitute(clone.suffix);
            substitute(clone.max_sep);
            substitute(clone.table);
            // Runtime 17: every other per-element string field (not `scroll`, which places the
            // template, nor the page-level anim group or the map's shared extras).
            substitute(clone.src_format);
            substitute(clone.group_sep);
            substitute(clone.area_bind);
            substitute(clone.room_bind);
            substitute(clone.area);
            substitute(clone.marker_x_bind);
            substitute(clone.marker_y_bind);
            substitute(clone.marker_icon);
            substitute(clone.marker_src);
            substitute(clone.actor_x_bind);
            substitute(clone.actor_y_bind);
            substitute(clone.actor_icon);
            if (value_names_indexed) {
                for (auto& name : clone.names) {
                    substitute(name);
                }
            }
            if (hidden_icons_indexed) {
                for (auto& icon : clone.hidden_icons) {
                    substitute(icon);
                }
            }
            if (thresholds_indexed) {
                for (auto& threshold : clone.src_thresholds) {
                    substitute(threshold.second);
                }
            }
            if (view_default_indexed) {
                auto binds = std::make_shared<ViewDefaultBinds>(*source.view_default);
                substitute(binds->zoom_bind);
                substitute(binds->cx_bind);
                substitute(binds->cy_bind);
                substitute(binds->reset_bind);
                clone.view_default = std::move(binds);
            }
            if (names_indexed) {
                for (auto& name : clone.src_names) {
                    substitute(name);
                }
            }
            if (text_map_indexed) {
                // Shared between the template's elements: this element gets its own copy.
                auto map = std::make_shared<std::unordered_map<s64, std::string>>(*source.text_map);
                for (auto& [value, text] : *map) {
                    substitute(text);
                }
                clone.text_map = std::move(map);
            }
            position(clone);
            place_repeat(clone, cell); // r55: s64 saturado, no producto s32
            if (region != nullptr) {
                clone.scroll_clip = scroll_clip;
            }
            if (source.pack) {
                // already gated here; don't let the draw pass hide it again
                clone.hide_bind.clear();
            }
            ApplyAutoWidth(clone, snapshot);
            ++placed;
        }
    }
    return count;
}
} // namespace

namespace {
// Runtime 17 auto_w: the measuring canvas of this thread's innermost TextMeasureScope.
thread_local Canvas* measure_canvas = nullptr;
thread_local const TextProvider* measure_texts = nullptr;
} // namespace

TextMeasureScope::TextMeasureScope(Canvas& canvas, const TextProvider* texts)
    : prev_canvas{measure_canvas}, prev_texts{measure_texts} {
    measure_canvas = &canvas;
    measure_texts = texts;
}

TextMeasureScope::~TextMeasureScope() {
    measure_canvas = prev_canvas;
    measure_texts = prev_texts;
}

const std::string* LabelShownText(const Widget& widget, const StateSnapshot& snapshot,
                                  const TextProvider& texts,
                                  std::shared_ptr<const std::string>& owner) {
    // texts() returns shared_ptr<const std::string> (see TextProvider's own declaration
    // comment); `owner` keeps a resolved msbt string alive past this call.
    const auto resolve = [&texts, &owner](const std::string& ref) -> const std::string* {
        if (!ref.starts_with("msbt:")) {
            return &ref;
        }
        owner = texts ? texts(ref) : nullptr;
        return owner.get();
    };
    if (!widget.text_bind.empty()) {
        const auto bound = snapshot.ints.find(widget.text_bind);
        if (bound != snapshot.ints.end() && bound->second != -1 && widget.text_map) {
            if (const auto m = widget.text_map->find(bound->second); m != widget.text_map->end()) {
                return resolve(m->second);
            }
        }
        return nullptr;
    }
    if (!widget.text_src.empty()) {
        return resolve(widget.text_src);
    }
    if (!widget.bind_text.empty()) {
        static const std::string dash = "-";
        const auto text = snapshot.texts.find(widget.bind_text);
        return text == snapshot.texts.end() ? &dash : &text->second;
    }
    return &widget.text;
}

// r55: en s64 y saturado a +-(1 << 29) como la colocación repeat; text_w ya viene saturado
// de MeasureText y pad/text_inset capados al leer el manifiesto, pero un widget interno
// (ajustes) no pasa por ese parseo.
s32 SaturateBox(s64 value) {
    constexpr s64 kLimit = s64{1} << 29;
    return static_cast<s32>(std::clamp<s64>(value, -kLimit, kLimit));
}

std::array<s32, 4> AutoWidthBox(const Widget& widget, const std::array<s32, 4>& rect, s32 text_w,
                                s32 text_h) {
    const s64 pad = std::max(0, widget.pad);
    if (widget.type == WidgetType::Button) {
        const s64 content =
            widget.align == 1 ? text_w + 2 * pad : std::max(0, widget.text_inset) + s64{text_w} + pad;
        const s64 width = std::max<s64>(rect[2], content);
        const s64 x = widget.align == 1 ? rect[0] + rect[2] / 2 - width / 2 : rect[0];
        return {SaturateBox(x), rect[1], SaturateBox(width), rect[3]};
    }
    const s64 width = std::max<s64>(rect[2], text_w + 2 * pad);
    const s64 x = widget.align == 2   ? rect[0] + pad - width
                  : widget.align == 1 ? rect[0] - width / 2
                                      : rect[0] - pad;
    return {SaturateBox(x), SaturateBox(rect[1] - pad), SaturateBox(width),
            SaturateBox(std::max<s64>(rect[3], text_h) + 2 * pad)};
}

std::array<s32, 2> AutoBoxTextAnchor(const Widget& widget, s32 x, s32 y, s32 rw) {
    const s64 pad = std::max(0, widget.pad); // r55: x + rw puede venir saturado a 2^29
    const s64 tx = widget.align == 2 ? x + s64{rw} - pad : widget.align == 1 ? x + rw / 2 : x + pad;
    return {SaturateBox(tx), SaturateBox(y + pad)};
}

void ApplyAutoWidth(Widget& widget, const StateSnapshot& snapshot) {
    if (!widget.auto_w || widget.auto_box || measure_canvas == nullptr ||
        (widget.type != WidgetType::Label && widget.type != WidgetType::Button)) {
        return;
    }
    Canvas& canvas = *measure_canvas;
    const s32 scale = std::max(1, widget.text_scale);
    s32 text_w = 0;
    s32 text_h = scale * 5;
    const bool markup = canvas.ColorMarkup();
    if (widget.type == WidgetType::Button) {
        canvas.SetColorMarkup(false); // as DrawButton draws its caption
        text_w = canvas.MeasureText(widget.text, scale);
    } else {
        static const TextProvider no_texts;
        std::shared_ptr<const std::string> owner;
        const std::string* const shown = LabelShownText(
            widget, snapshot, measure_texts != nullptr ? *measure_texts : no_texts, owner);
        canvas.SetColorMarkup(widget.color_markup);
        if (shown != nullptr && !shown->empty()) {
            if (widget.wrap_width > 0 || shown->find('\n') != std::string::npos) {
                const auto& lines =
                    canvas.LayoutLines(*shown, scale, widget.wrap_width, widget.max_lines);
                for (const auto& line : lines) {
                    text_w = std::max(text_w, canvas.MeasureText(line, scale));
                }
                const s64 pitch = s64{scale} * 5 + (widget.line_gap >= 0 ? widget.line_gap : scale * 3);
                // r55: líneas * pitch en s64 saturado; en s32 desbordaba con line_gap extremo.
                text_h = SaturateBox(static_cast<s64>(std::max<size_t>(lines.size(), 1) - 1) *
                                         pitch +
                                     s64{scale} * 5);
            } else {
                text_w = canvas.MeasureText(*shown, scale);
            }
        }
    }
    canvas.SetColorMarkup(markup);
    widget.rect = AutoWidthBox(widget, widget.rect, text_w, text_h);
    widget.auto_box = true;
}

size_t ExpandRepeatTemplateInto(const Page& page, const Widget& source,
                                const StateSnapshot& snapshot, std::vector<Widget>& slots,
                                std::vector<s64>* slot_index, ScrollMemo* memo) {
    return ExpandTemplateInto(page, source, snapshot, slots, 0, memo, slot_index);
}

size_t ExpandWidgetsInto(const Page& page, const StateSnapshot& snapshot,
                         std::vector<Widget>& slots) {
    constexpr size_t kMaxExpandedPerPage = 262144; // r146 (05-1)
    // Expand repeating widgets first: one definition per row, drawn once per element. Doing it
    // here rather than in the draw switch keeps every widget type repeatable for free.
    ScrollMemo memo;
    memo.Reset(page.scrolls.size());
    ExpansionBudget budget; // r150 (05-2): one budget for the page
    size_t count = 0;
    for (const auto& source : page.widgets) {
        if (count >= kMaxExpandedPerPage) {
            break;
        }
        if (source.repeat <= 0) {
            const auto [e, b] = WidgetCopyCost(source, budget.entries, budget.bytes);
            if (!budget.Charge(e, b)) {
                continue; // r150 (05-2): partial, see ExpansionBudget
            }
            Widget& w = count < slots.size() ? slots[count] : slots.emplace_back();
            ++count;
            w = source;
            w.rect[0] = ResolveBindOffset(source.rect[0], source.x_bind, source.x_scale, snapshot);
            w.rect[1] = ResolveBindOffset(source.rect[1], source.y_bind, source.y_scale, snapshot);
            ApplyAutoWidth(w, snapshot);
            continue;
        }
        count = ExpandTemplateInto(page, source, snapshot, slots, count, &memo, nullptr,
                                   kMaxExpandedPerPage, &budget);
    }
    return count;
}

void ExpandWidgetRefsInto(const Page& page, const StateSnapshot& snapshot,
                          std::vector<Widget>& slots, std::vector<const Widget*>& refs) {
    constexpr size_t kMaxExpandedPerPage = 262144; // r146 (05-1)
    // ExpandWidgetsInto, except that a widget the expansion would copy unchanged (no repeat, no
    // x_bind/y_bind: ResolveBindOffset returns the base for an empty bind) is referenced in place.
    // Slots are filled first and referenced after, as the vector may grow while filling.
    ScrollMemo memo;
    memo.Reset(page.scrolls.size());
    ExpansionBudget budget; // r150 (05-2): one budget for the page
    static thread_local std::vector<std::pair<const Widget*, size_t>> plan;
    plan.clear();
    plan.reserve(std::min<size_t>(page.widgets.size(), 1024)); // r180 (05-3): solo entran los que el presupuesto deja
    size_t count = 0;
    for (const auto& source : page.widgets) {
        if (count >= kMaxExpandedPerPage) {
            break;
        }
        if (source.repeat <= 0) {
            if (source.x_bind.empty() && source.y_bind.empty() && !source.auto_w) {
                plan.emplace_back(&source, 0);
                continue;
            }
            const auto [e, b] = WidgetCopyCost(source, budget.entries, budget.bytes);
            if (!budget.Charge(e, b)) {
                continue; // r150 (05-2): partial, see ExpansionBudget
            }
            Widget& w = count < slots.size() ? slots[count] : slots.emplace_back();
            w = source;
            w.rect[0] = ResolveBindOffset(source.rect[0], source.x_bind, source.x_scale, snapshot);
            w.rect[1] = ResolveBindOffset(source.rect[1], source.y_bind, source.y_scale, snapshot);
            ApplyAutoWidth(w, snapshot);
            plan.emplace_back(nullptr, count++);
            continue;
        }
        const size_t before = count;
        count = ExpandTemplateInto(page, source, snapshot, slots, count, &memo, nullptr,
                                   kMaxExpandedPerPage, &budget);
        for (size_t k = before; k < count; ++k) {
            plan.emplace_back(nullptr, k);
        }
    }
    refs.clear();
    refs.reserve(plan.size());
    for (const auto& [ptr, k] : plan) {
        refs.push_back(ptr != nullptr ? ptr : &slots[k]);
    }
}

std::vector<Widget> ExpandWidgets(const Page& page, const StateSnapshot& snapshot) {
    std::vector<Widget> expanded;
    // r180 (05-3): reservaba un Widget por widget de la
    // pagina aunque la expansion deje un subconjunto.
    expanded.reserve(std::min<size_t>(page.widgets.size(), 1024));
    expanded.resize(ExpandWidgetsInto(page, snapshot, expanded));
    return expanded;
}

namespace {
/// A scrolled row is only touchable through its region's viewport (the part scrolled under the
/// header or footer is not there).
bool InScrollClip(const Widget& w, s32 x, s32 y) {
    const auto& c = w.scroll_clip;
    // r89: c[0] + c[2] overflowed s32 on an extreme clip rect (UB, and a wrapped edge hit-tests wrong)
    return c[2] <= 0 || c[3] <= 0 ||
           (x >= c[0] && s64{x} < s64{c[0]} + c[2] && y >= c[1] && s64{y} < s64{c[1]} + c[3]);
}
} // namespace

std::string HitTest(const Page& page, const StateSnapshot& snapshot, s32 x, s32 y) {
    // Later widgets are drawn on top, so search back to front. A widget the page currently hides
    // is not tappable either.
    // r170 (05-7): ExpandWidgets asignaba el vector y copiaba
    // cada Widget (con sus strings) en cada toque; slots
    // reutilizados como en el redibujo (sin reentrada:
    // WidgetHidden no llama a HitTest). Misma expansión.
    static thread_local std::vector<Widget> slots;
    const size_t count = ExpandWidgetsInto(page, snapshot, slots);
    for (size_t idx = count; idx-- > 0;) {
        const Widget& w = slots[idx];
        if (w.on_tap.empty() || WidgetHidden(w, snapshot) || !InScrollClip(w, x, y)) {
            continue;
        }
        const s32 wx = w.rect[0];
        const s32 wy = w.rect[1];
        if (x >= wx && s64{x} < s64{wx} + w.rect[2] && y >= wy &&
            s64{y} < s64{wy} + w.rect[3]) { // r89: s64 edges, as InScrollClip
            return w.on_tap;
        }
    }
    return {};
}

s64 HitTestIndex(const std::vector<Widget>& expanded, const StateSnapshot& snapshot, s32 x, s32 y,
                 const std::function<bool(const Widget&)>& accept) {
    for (size_t i = expanded.size(); i-- > 0;) {
        const Widget& w = expanded[i];
        if (!accept(w) || WidgetHidden(w, snapshot) || !InScrollClip(w, x, y)) {
            continue;
        }
        if (x >= w.rect[0] && s64{x} < s64{w.rect[0]} + w.rect[2] && y >= w.rect[1] &&
            s64{y} < s64{w.rect[1]} + w.rect[3]) { // r89: s64 edges
            return static_cast<s64>(i);
        }
    }
    return -1;
}

std::optional<s64> TapPayload(const Page& page, const Widget& widget, const StateSnapshot& snapshot,
                              s32 x, s32 y) {
    std::string_view text = widget.payload;
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.front()))) {
        text.remove_prefix(1);
    }
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.back()))) {
        text.remove_suffix(1);
    }
    if (text != "$tap") {
        return WidgetPayload(widget, snapshot);
    }
    // r89: x - rect[0] overflowed s32 for a widget placed at an extreme rect
    s32 cx = static_cast<s32>(std::clamp<s64>(s64{x} - widget.rect[0],
                                              std::numeric_limits<s32>::min(),
                                              std::numeric_limits<s32>::max()));
    s32 cy = static_cast<s32>(std::clamp<s64>(s64{y} - widget.rect[1],
                                              std::numeric_limits<s32>::min(),
                                              std::numeric_limits<s32>::max()));
    if (!widget.scroll.empty()) {
        if (const ScrollRegion* const region = FindScrollRegion(page, widget.scroll)) {
            const ScrollMetrics m = MeasureScroll(page, *region, snapshot);
            cx = static_cast<s32>(std::clamp<s64>(
                s64{x} - region->rect[0] + std::min(ScrollOffsetX(*region, snapshot), m.max_offset_x),
                std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max())); // r89
            cy = static_cast<s32>(std::clamp<s64>(
                s64{y} - region->rect[1] + std::min(ScrollOffset(*region, snapshot), m.max_offset),
                std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max()));
        }
    }
    return std::bit_cast<s64>((u64{static_cast<u32>(cx)} << 32) | static_cast<u32>(cy));
}

std::optional<s64> WidgetPayload(const Widget& widget, const StateSnapshot& snapshot) {
    std::string_view text = widget.payload;
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.front()))) {
        text.remove_prefix(1);
    }
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.back()))) {
        text.remove_suffix(1);
    }
    if (text.empty()) {
        return std::nullopt;
    }
    if (text.front() == '$') {
        // r176 (05-9): la clave se copiaba entera por llamada
        // (render/input); buffer reutilizado, misma clave.
        static thread_local std::string key;
        key.assign(text.substr(1));
        if (const auto it = snapshot.ints.find(key); it != snapshot.ints.end()) {
            return it->second;
        }
        if (const auto it = snapshot.floats.find(key); it != snapshot.floats.end()) {
            // r89: a float payload of NaN/inf or past s64 cast straight to s64: UB
            const double v = it->second;
            return std::isfinite(v)
                       ? static_cast<s64>(std::clamp(v, -9.0e18, 9.0e18))
                       : std::optional<s64>{};
        }
        return std::nullopt;
    }
    // r176 (05-9): el numero se copiaba entero a un string solo
    // para strtoll; parseo sobre la vista con la misma
    // semantica (texto ya recortado): signo, 0x hex o decimal,
    // todo consumido y desbordamiento = nullopt como el
    // ERANGE de r120.
    size_t pos = 0;
    bool negative = false;
    if (text[pos] == '+' || text[pos] == '-') {
        negative = text[pos] == '-';
        ++pos;
    }
    unsigned base = 10;
    if (pos + 2 <= text.size() && text[pos] == '0' &&
        (text[pos + 1] == 'x' || text[pos + 1] == 'X')) {
        base = 16;
        pos += 2;
    }
    if (pos >= text.size()) {
        return std::nullopt;
    }
    const unsigned long long limit =
        negative ? static_cast<unsigned long long>(std::numeric_limits<s64>::max()) + 1ULL
                 : static_cast<unsigned long long>(std::numeric_limits<s64>::max());
    unsigned long long magnitude = 0;
    for (; pos < text.size(); ++pos) {
        const char c = text[pos];
        unsigned digit;
        if (c >= '0' && c <= '9') {
            digit = static_cast<unsigned>(c - '0');
        } else if (base == 16 && c >= 'a' && c <= 'f') {
            digit = static_cast<unsigned>(c - 'a') + 10;
        } else if (base == 16 && c >= 'A' && c <= 'F') {
            digit = static_cast<unsigned>(c - 'A') + 10;
        } else {
            return std::nullopt;
        }
        if (digit >= base || magnitude > (limit - digit) / base) {
            return std::nullopt;
        }
        magnitude = magnitude * base + digit;
    }
    if (!negative) {
        return static_cast<s64>(magnitude);
    }
    return magnitude == limit ? std::numeric_limits<s64>::min() : -static_cast<s64>(magnitude);
}

} // namespace Core::Mods
