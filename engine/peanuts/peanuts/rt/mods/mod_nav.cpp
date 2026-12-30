// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Runtime 17: controller navigation of the second screen.
//   - The pure parts declared in mod_nav.h: chord parsing, the Controller state machine, focus
//     geometry and nav_order.
//   - ModRuntime::UpdateNav, the input stage after UpdateGestures and before DrainTaps: reads
//     player 1 / handheld from the EmulatedControllers (the real pad, before the HID gate),
//     toggles the mode, moves the focus among the page's tappable widgets (scrolling a list when
//     the next row is out of view), queues A as a tap at the focused widget's centre (so it runs
//     the same DrainTaps path as a finger: hit test, selection, action, haptic), turns the HID
//     gate (hid_core/resources/npad/dsmod_pad_gate.h) on or off, and publishes "@nav.*".
//   - NavOff: leaves the mode (the second screen went away, teardown).
// Threads: the tick thread. tap_mutex for pending_taps.

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <format>
#include <fstream>
#include <functional> // r146 (05-2)
#include <ios> // r130 (05-5): std::ios below, not via transitive headers
#include <limits>
#include <unordered_map>
#include <unordered_set> // r151 (05-2): direct, not via transitive headers
#include <array> // r128 (05-3): std::array below, not via transitive headers
#include <cstddef> // r128 (05-3): size_t below, not via transitive headers
#include <mutex> // r128 (05-3): std::scoped_lock below, not via transitive headers
#include <optional> // r128 (05-3): std::optional below, not via transitive headers
#include <span> // r128 (05-3): std::span below, not via transitive headers
#include <string> // r128 (05-3): std::string below, not via transitive headers
#include <string_view> // r128 (05-3): std::string_view below, not via transitive headers
#include <utility> // r128 (05-3): std::move below, not via transitive headers
#include <vector> // r128 (05-3): std::vector below, not via transitive headers
#include <stddef.h> // r131 (05-2): size_t below, not via transitive headers

#include "common/dsmod_dev_tools.h"
#include "common/logging.h"
#include "core/core.h"
#include "core/mods/mod_nav.h"
#include "core/mods/mod_runtime.h"
#include "core/mods/mod_runtime_shared.h"
#include "hid_core/frontend/emulated_controller.h"
#include "hid_core/hid_core.h"
#include "hid_core/hid_util.h"
#include "hid_core/resources/npad/dsmod_pad_gate.h"

namespace Core::Mods::Nav {

namespace {
bool EqualsNoCase(std::string_view a, std::string_view b) {
    return a.size() == b.size() &&
           std::equal(a.begin(), a.end(), b.begin(), [](char x, char y) {
               return std::tolower(static_cast<unsigned char>(x)) ==
                      std::tolower(static_cast<unsigned char>(y));
           });
}

std::string_view Trim(std::string_view s) {
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.front()))) {
        s.remove_prefix(1);
    }
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.back()))) {
        s.remove_suffix(1);
    }
    return s;
}

// r89: in s64 -- r[0] near INT_MAX plus half the width overflowed s32 (UB) on a manifest rect
s64 CentreX(const std::array<s32, 4>& r) {
    return s64{r[0]} + r[2] / 2;
}
s64 CentreY(const std::array<s32, 4>& r) {
    return s64{r[1]} + r[3] / 2;
}
} // namespace

u64 ButtonBit(std::string_view name) {
    struct Name {
        std::string_view text;
        u64 bit;
    };
    static constexpr Name names[] = {
        {"A", 1ULL << 0},       {"B", 1ULL << 1},       {"X", 1ULL << 2},
        {"Y", 1ULL << 3},       {"LS", BtnStickL},      {"L3", BtnStickL},
        {"StickL", BtnStickL},  {"RS", BtnStickR},      {"R3", BtnStickR},
        {"StickR", BtnStickR},  {"L", 1ULL << 6},       {"R", 1ULL << 7},
        {"ZL", 1ULL << 8},      {"ZR", 1ULL << 9},      {"Plus", 1ULL << 10},
        {"Minus", 1ULL << 11},  {"DLeft", BtnLeft},     {"Left", BtnLeft},
        {"DUp", BtnUp},         {"Up", BtnUp},          {"DRight", BtnRight},
        {"Right", BtnRight},    {"DDown", BtnDown},     {"Down", BtnDown},
    };
    name = Trim(name);
    for (const auto& n : names) {
        // r162 (05-9): EqualsNoCase se llamaba para los 23
        // nombres por parte de acorde; el largo descarta
        // antes de la llamada (ella ya lo exigía).
        if (n.text.size() == name.size() && EqualsNoCase(n.text, name)) {
            return n.bit;
        }
    }
    return 0;
}

std::optional<u64> ParseChord(std::string_view text) {
    u64 mask = 0;
    int parts = 0;
    while (true) {
        const size_t plus = text.find('+');
        const u64 bit = ButtonBit(text.substr(0, plus));
        if (bit == 0) {
            return std::nullopt;
        }
        if ((mask & bit) == 0) {
            ++parts;
        }
        mask |= bit;
        if (plus == std::string_view::npos) {
            break;
        }
        text.remove_prefix(plus + 1);
    }
    if (parts < 2) {
        return std::nullopt;
    }
    return mask;
}

Dir HeldDir(u64 buttons) {
    if (buttons & BtnUp) {
        return Dir::Up;
    }
    if (buttons & BtnDown) {
        return Dir::Down;
    }
    if (buttons & BtnLeft) {
        return Dir::Left;
    }
    if (buttons & BtnRight) {
        return Dir::Right;
    }
    if (buttons & BtnStickLUp) {
        return Dir::Up;
    }
    if (buttons & BtnStickLDown) {
        return Dir::Down;
    }
    if (buttons & BtnStickLLeft) {
        return Dir::Left;
    }
    if (buttons & BtnStickLRight) {
        return Dir::Right;
    }
    return Dir::None;
}

Controller::Events Controller::Step(u64 buttons, s64 now_ms, u64 toggle_mask) {
    Events ev;
    const u64 mask = toggle_mask != 0 ? toggle_mask : DefaultToggleMask;
    const bool chord = (buttons & mask) == mask;
    const bool chord_edge = chord && !chord_prev;
    const u64 pressed = buttons & ~prev;
    chord_prev = chord;
    prev = buttons;
    if (!active) {
        if (chord_edge) {
            active = true;
            ev.entered = true;
            // Whatever is already held (a chord with a direction in it) is not a fresh press.
            held = HeldDir(buttons);
            next_repeat = now_ms + RepeatDelayMs;
        }
        return ev;
    }
    // B leaves unless the chord itself is being completed with it.
    if (chord_edge || ((pressed & BtnB) != 0 && (mask & BtnB) == 0)) {
        active = false;
        ev.left = true;
        held = Dir::None;
        return ev;
    }
    if (chord) {
        return ev; // still holding the chord that opened the mode: nothing else counts
    }
    ev.activate = (pressed & BtnA) != 0;
    const Dir dir = HeldDir(buttons);
    if (dir == Dir::None) {
        held = Dir::None;
    } else if (dir != held) {
        held = dir;
        ev.move = dir;
        next_repeat = now_ms + RepeatDelayMs;
    } else if (now_ms >= next_repeat) {
        ev.move = dir;
        next_repeat = now_ms + RepeatPeriodMs;
    }
    return ev;
}

void Controller::ForceOff() {
    active = false;
    held = Dir::None;
}

std::vector<size_t> Order(std::span<const Candidate> candidates,
                          const std::vector<std::string>& nav_order) {
    std::vector<size_t> order;
    if (nav_order.empty()) {
        // r133 (05-6): reserva + push_back, sin ceros sobrescritos.
        order.reserve(candidates.size());
        for (size_t i = 0; i < candidates.size(); ++i) {
            order.push_back(i);
        }
        return order;
    }
    // r122 (05-6): nav_order x candidates, string compares
    // included, on every nav tick -- neither list is capped
    // at parse (a 4 MiB manifest holds tens of thousands of
    // each), so the product froze the tick. Index the
    // candidates by id and template_id once; each name then
    // walks only its matches, merged in candidate order as
    // the scan produced them.
    // r136 (05-6): reserva de los tres contenedores al conteo de
    // candidatos; sin ella rehasheaban/duplicaban por tick de nav.
    // r179 (05-6): reservas por todos los candidatos/nombres
    // aunque solo entren distintos/no vacios/con pareja
    // (hasta 262.144 por tick de nav); inicial acotada.
    order.reserve(std::min<size_t>(candidates.size(), 1024));
    // r166 (05-1): las claves copiaban el id/template de cada
    // candidato por tick de nav; vistas sobre candidates, que
    // vive toda la llamada, misma ordenación.
    std::unordered_map<std::string_view, std::vector<size_t>> by_id;
    std::unordered_map<std::string_view, std::vector<size_t>> by_template;
    by_id.reserve(std::min<size_t>(candidates.size(), 1024)); // r179 (05-6)
    by_template.reserve(std::min<size_t>(candidates.size(), 1024)); // r179 (05-6)
    for (size_t i = 0; i < candidates.size(); ++i) {
        if (!candidates[i].id.empty()) {
            by_id[candidates[i].id].push_back(i);
        }
        if (!candidates[i].template_id.empty() &&
            candidates[i].template_id != candidates[i].id) {
            by_template[candidates[i].template_id].push_back(i);
        }
    }
    // r180 (05-2): taken ponia a cero un byte por
    // candidato (hasta 262.144) por tick aunque nav_order
    // casara un punado; sellos reutilizados por hilo, solo
    // se escriben los casados, mismo orden. Sin reentrada:
    // Order no llama a Order.
    static thread_local std::vector<u32> taken_stamps;
    static thread_local u32 taken_stamp = 0;
    if (taken_stamps.size() < candidates.size()) {
        taken_stamps.resize(candidates.size(), 0);
    }
    if (++taken_stamp == 0) {
        std::fill(taken_stamps.begin(), taken_stamps.end(), 0);
        taken_stamp = 1;
    }
    const std::vector<size_t> none;
    // r151 (05-2): a repeated nav_order name re-walked every
    // match (8192 copies of one name x 262144 candidates a nav
    // tick); the second walk adds nothing, taken already says
    // so. Skip names already walked: same order, exact.
    std::unordered_set<std::string_view> walked;
    walked.reserve(std::min<size_t>(nav_order.size(), 1024)); // r179 (05-6)
    for (const auto& name : nav_order) {
        if (name.empty() || !walked.insert(name).second) {
            continue;
        }
        const auto id_it = by_id.find(name);
        const auto& ids = id_it == by_id.end() ? none : id_it->second;
        const auto tpl_it = by_template.find(name);
        const auto& tpls = tpl_it == by_template.end() ? none : tpl_it->second;
        size_t a = 0, b = 0;
        while (a < ids.size() || b < tpls.size()) {
            const size_t i = b == tpls.size() || (a < ids.size() && ids[a] < tpls[b])
                                 ? ids[a++]
                                 : tpls[b++];
            if (taken_stamps[i] != taken_stamp) {
                taken_stamps[i] = taken_stamp;
                order.push_back(i);
            }
        }
    }
    return order;
}

std::optional<size_t> MoveGeometric(std::span<const Candidate> candidates,
                                    std::span<const size_t> allowed, size_t from, Dir dir) {
    if (from >= candidates.size() || dir == Dir::None) {
        return std::nullopt;
    }
    const auto& f = candidates[from].shown;
    const s64 fx = CentreX(f), fy = CentreY(f); // r89: s64 centres
    const bool vertical = dir == Dir::Up || dir == Dir::Down;
    // r186 (05-6): el tramo del origen en el eje
    // cruzado se recalculaba por candidato; solo
    // depende de f y de vertical, mismo across.
    const s64 a0 = vertical ? f[0] : f[1];
    const s64 a1 = a0 + (vertical ? f[2] : f[3]);
    std::optional<size_t> best;
    s64 best_score = std::numeric_limits<s64>::max();
    s64 best_offset = std::numeric_limits<s64>::max();
    for (const size_t i : allowed) {
        if (i == from || i >= candidates.size()) {
            continue;
        }
        const auto& c = candidates[i].shown;
        const s64 cx = CentreX(c), cy = CentreY(c);
        s64 along = 0;
        switch (dir) {
        case Dir::Up:
            along = fy - cy;
            break;
        case Dir::Down:
            along = cy - fy;
            break;
        case Dir::Left:
            along = fx - cx;
            break;
        case Dir::Right:
            along = cx - fx;
            break;
        case Dir::None:
            break;
        }
        if (along <= 0) {
            continue;
        }
        // Distance across the axis between the two spans; 0 while they overlap.
        const s64 b0 = vertical ? c[0] : c[1];
        const s64 b1 = b0 + (vertical ? c[2] : c[3]);
        const s64 across = b1 <= a0 ? a0 - b1 : (b0 >= a1 ? b0 - a1 : 0);
        const s64 score = along + 2 * across;
        // Equal scores (a row of cells over one wide bar): the one most in line wins.
        const s64 offset = vertical ? (cx > fx ? cx - fx : fx - cx) : (cy > fy ? cy - fy : fy - cy);
        if (score < best_score || (score == best_score && offset < best_offset)) {
            best_score = score;
            best_offset = offset;
            best = i;
        }
    }
    return best;
}

std::optional<size_t> MoveOrdered(std::span<const size_t> order, size_t from, Dir dir) {
    if (order.empty() || dir == Dir::None) {
        return std::nullopt;
    }
    const auto it = std::find(order.begin(), order.end(), from);
    if (it == order.end()) {
        return order.front();
    }
    const size_t pos = static_cast<size_t>(it - order.begin());
    const bool forward = dir == Dir::Down || dir == Dir::Right;
    const size_t next = forward ? (pos + 1) % order.size() : (pos + order.size() - 1) % order.size();
    if (next == pos) {
        return std::nullopt;
    }
    return order[next];
}

std::optional<size_t> FirstFocus(std::span<const Candidate> candidates,
                                 std::span<const size_t> order, bool ordered) {
    if (order.empty()) {
        return std::nullopt;
    }
    if (ordered) {
        for (const size_t i : order) { // r89: the front entry was returned unchecked too
            if (i < candidates.size()) {
                return i;
            }
        }
        return std::nullopt;
    }
    // r89: order entries were indexed unchecked (MoveGeometric checks, these two did not):
    // a stale index past the candidate list read out of bounds
    std::optional<size_t> best;
    for (const size_t i : order) {
        if (i >= candidates.size()) {
            continue;
        }
        if (!best) {
            best = i;
            continue;
        }
        const auto& a = candidates[i].shown;
        const auto& b = candidates[*best].shown;
        if (a[1] < b[1] || (a[1] == b[1] && a[0] < b[0])) {
            best = i;
        }
    }
    return best;
}

std::optional<size_t> Nearest(std::span<const Candidate> candidates,
                              std::span<const size_t> allowed, s32 cx, s32 cy) {
    std::optional<size_t> best;
    // r191 (05-5): dx/dy llegan a ~5e9 con rects s32
    // extremos y dx*dx desbordaba s64 (UB) antes de
    // comparar; en __int128, mismo nearest.
    __int128 best_d2 = -1;
    for (const size_t i : allowed) {
        if (i >= candidates.size()) { // r89: unchecked index, as FirstFocus
            continue;
        }
        const s64 dx = CentreX(candidates[i].shown) - cx;
        const s64 dy = CentreY(candidates[i].shown) - cy;
        const __int128 d2 = static_cast<__int128>(dx) * dx +
                            static_cast<__int128>(dy) * dy;
        if (!best || d2 < best_d2) {
            best_d2 = d2;
            best = i;
        }
    }
    return best;
}

std::optional<size_t> Find(std::span<const Candidate> candidates, size_t source, s64 element) {
    for (size_t i = 0; i < candidates.size(); ++i) {
        if (candidates[i].source == source && candidates[i].element == element) {
            return i;
        }
    }
    return std::nullopt;
}

} // namespace Core::Mods::Nav

namespace Core::Mods {

namespace {
// r178 (05-5): texto del paquete/consola sin cota iba entero
// al log (inundacion y controles que suplantan lineas), como
// BoundedForLog en el resto de frentes. Solo cambia lo impreso.
std::string BoundedForLog(std::string_view text) {
    constexpr size_t kMax = 80;
    std::string out;
    out.reserve(std::min(kMax, text.size()) + (text.size() > kMax ? 32 : 0));
    for (const char c : text.substr(0, kMax)) {
        out += (static_cast<unsigned char>(c) < 0x20 || c == 0x7f) ? '?' : c;
    }
    if (text.size() > kMax) {
        out += "... (" + std::to_string(text.size()) + " bytes)";
    }
    return out;
}
s64 NavSteadyMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

void NavOutLine(const std::string& line) {
    LOG_INFO(Core, "{}", line);
    if (const char* const p = Common::DSMod::DevEnvironment("EDEN_DSMOD_CMD")) {
        std::ofstream f(std::string(p) + ".out", std::ios::app);
        if (f) {
            f << line << '\n';
        }
    }
}

/// What a tap at a widget's centre could land on (DrainTaps' widest hit-test predicate).
bool TapTarget(const Widget& w) {
    return !w.on_tap.empty() || !w.select_group.empty() || !w.drop_action.empty() ||
           w.input_block ||
           (w.type == WidgetType::Map && w.map_extras && w.map_extras->Tappable());
}

/// What the focus can land on: a widget a tap runs something for.
bool NavFocusable(const Widget& w) {
    return !w.on_tap.empty() || !w.select_group.empty() ||
           (!w.drop_action.empty() && !w.accept_group.empty());
}

std::array<s32, 4> Intersect(const std::array<s32, 4>& a, const std::array<s32, 4>& b) {
    const s32 x0 = std::max(a[0], b[0]);
    const s32 y0 = std::max(a[1], b[1]);
    // r89: a[0] + a[2] overflowed s32 on an extreme manifest rect before the min could clip it
    const s64 x1 = std::min(s64{a[0]} + a[2], s64{b[0]} + b[2]);
    const s64 y1 = std::min(s64{a[1]} + a[3], s64{b[1]} + b[3]);
    const auto span = [](s64 hi, s32 lo) {
        return static_cast<s32>(std::clamp<s64>(hi - lo, 0, std::numeric_limits<s32>::max()));
    };
    return {x0, y0, span(x1, x0), span(y1, y0)};
}
} // namespace

std::vector<Nav::Candidate> NavCandidates(const Page& page, const StateSnapshot& snapshot,
                                          s32 canvas_w, s32 canvas_h) {
    // Expanded exactly as ExpandWidgets does (same order), remembering each copy's page widget
    // and element so the focus survives a scroll or a moving widget.
    std::vector<Widget> expanded;
    std::vector<size_t> sources;
    std::vector<s64> elements;
    // r136 (05-7): cada widget de pagina da al menos una copia;
    // sin reserva los tres duplicaban (Widgets enteros) al crecer.
    // r181 (05-3): reserva inicial acotada; un repeat
    // declarado enorme puede expandir mucho menos.
    expanded.reserve(std::min<size_t>(page.widgets.size(), 1024));
    // r150 (05-9): sources/elements hold one entry per expanded
    // element (up to the 262144 budget), not per page widget: they
    // doubled and copied through the whole expansion. Reserve the
    // capped repeat sum; expanded itself is not reserved that far
    // (a Widget is large and repeat_bind may expand far fewer).
    size_t expected = 0;
    for (const auto& w : page.widgets) {
        expected += w.repeat > 0 ? static_cast<size_t>(std::min<s64>(w.repeat, 262144)) : 1;
        if (expected >= 262144) {
            expected = 262144;
            break;
        }
    }
    sources.reserve(std::min<size_t>(expected, 1024)); // r181 (05-3)
    elements.reserve(std::min<size_t>(expected, 1024));
    std::vector<Widget> slots;
    std::vector<s64> slot_index;
    // r146 (05-1/05-2): mismo presupuesto total de
    // elementos que el parseo/expansión, también aquí.
    constexpr size_t kMaxExpandedPerPage = 262144;
    s64 repeat_budget = static_cast<s64>(kMaxExpandedPerPage);
    for (size_t si = 0; si < page.widgets.size(); ++si) {
        if (expanded.size() >= kMaxExpandedPerPage) {
            break;
        }
        const Widget& source = page.widgets[si];
        if (source.repeat <= 0) {
            Widget w = source;
            w.rect[0] = ResolveBindOffset(source.rect[0], source.x_bind, source.x_scale, snapshot);
            w.rect[1] = ResolveBindOffset(source.rect[1], source.y_bind, source.y_scale, snapshot);
            ApplyAutoWidth(w, snapshot); // auto_w: focus and tap the box as drawn
            expanded.push_back(std::move(w));
            sources.push_back(si);
            elements.push_back(-1);
            continue;
        }
        if (repeat_budget <= 0) {
            continue;
        }
        repeat_budget -= std::min(source.repeat, repeat_budget);
        slot_index.clear();
        const size_t n = ExpandRepeatTemplateInto(page, source, snapshot, slots, &slot_index);
        for (size_t k = 0; k < n && expanded.size() < kMaxExpandedPerPage; ++k) {
            // r150 (05-9): move, not copy -- slot_index is cleared
            // per template and the next expansion assigns over the
            // moved-from slot; copying re-copied every list/text_map
            // the expansion had just built.
            expanded.push_back(std::move(slots[k]));
            sources.push_back(si);
            elements.push_back(k < slot_index.size() ? slot_index[k] : static_cast<s64>(k));
        }
    }
    const std::array<s32, 4> screen{0, 0, canvas_w > 0 ? canvas_w : 1 << 15,
                                    canvas_h > 0 ? canvas_h : 1 << 15};
    // r146 (05-2): cada candidato llamaba HitTestIndex,
    // que escanea todos los expandidos desde el final:
    // una rejilla artesanal de widgets pequeños donde el
    // centro de cada uno solo lo cubre él mismo costaba
    // O(n^2/2) por tick con la navegación activa (n hasta
    // el presupuesto de expansión). Ahora: centros en un
    // quadtree y una pasada inversa de widgets; el primer
    // widget (desde el final) que cubre un centro es su
    // hit-test, exactamente como HitTestIndex con
    // TapTarget. Con pocos candidatos se conserva el
    // bucle anterior.
    struct PreCandidate {
        size_t index;
        std::array<s32, 4> shown;
        s32 cx;
        s32 cy;
    };
    // r181 (05-1): WidgetHidden es pura; se juzga en el
    // sitio solo para enfocables con rect positivo y
    // TapTarget de la pasada inversa, sin array por
    // expandido ni llamada sobre todos por tick.
    std::vector<PreCandidate> pre;
    pre.reserve(std::min<size_t>(expanded.size(), 1024)); // r179 (05-6): solo enfocables visibles
    for (size_t i = 0; i < expanded.size(); ++i) {
        const Widget& w = expanded[i];
        if (!NavFocusable(w) || w.rect[2] <= 0 || w.rect[3] <= 0 ||
            WidgetHidden(w, snapshot)) {
            continue;
        }
        std::array<s32, 4> shown = Intersect(w.rect, screen);
        if (w.scroll_clip[2] > 0 && w.scroll_clip[3] > 0) {
            shown = Intersect(shown, w.scroll_clip);
        }
        if (shown[2] <= 0 || shown[3] <= 0) {
            continue;
        }
        pre.push_back(PreCandidate{i, shown, shown[0] + shown[2] / 2,
                                   shown[1] + shown[3] / 2});
    }
    std::vector<char> reaches(pre.size(), 0);
    if (pre.size() < 64) {
        for (size_t p = 0; p < pre.size(); ++p) {
            reaches[p] =
                HitTestIndex(expanded, snapshot, pre[p].cx, pre[p].cy, TapTarget) ==
                        static_cast<s64>(pre[p].index)
                    ? 1
                    : 0;
        }
    } else {
        // r181 (05-4): un unico array de ids particionado
        // en el sitio por cuadrante (primero por y, luego
        // por x en cada mitad: mismos conjuntos por hoja
        // que los cuatro bucket copiados) y nodos con
        // rango [begin, end) sobre el, sin copias
        // O(n*profundidad) ni asignaciones por nodo.
        // points solo guarda cuadrantes degenerados.
        struct QuadNode {
            s32 x0, y0, x1, y1;
            int child[4] = {-1, -1, -1, -1};
            int begin = 0;
            int end = 0;
            std::vector<int> points;
            int count = 0;
        };
        std::vector<QuadNode> nodes;
        // r182 (05-4): reserva inicial acotada, identidad en una
        // sola escritura y topmost en s32 (el indice cabe).
        nodes.reserve(std::min<size_t>(pre.size() / 8 + 1, 1024));
        std::vector<int> all;
        all.reserve(pre.size());
        for (size_t p = 0; p < pre.size(); ++p) {
            all.push_back(static_cast<int>(p));
        }
        const std::function<int(int, int, s32, s32, s32, s32, int)> build =
            [&](int begin, int end, s32 x0, s32 y0, s32 x1, s32 y1, int depth) -> int {
            const int self = static_cast<int>(nodes.size());
            nodes.push_back(QuadNode{x0, y0, x1, y1, {-1, -1, -1, -1}, begin, begin, {},
                                     end - begin});
            if (end - begin <= 16 || depth >= 24 || (x1 - x0 <= 1 && y1 - y0 <= 1)) {
                nodes[self].end = end;
                return self;
            }
            const s32 mx = x0 + (x1 - x0) / 2;
            const s32 my = y0 + (y1 - y0) / 2;
            const auto at = [&](int i) { return all.begin() + i; };
            const int mid_y = static_cast<int>(
                std::partition(at(begin), at(end),
                               [&](int id) { return pre[id].cy < my; }) -
                all.begin());
            const int mid_x0 = static_cast<int>(
                std::partition(at(begin), at(mid_y),
                               [&](int id) { return pre[id].cx < mx; }) -
                all.begin());
            const int mid_x1 = static_cast<int>(
                std::partition(at(mid_y), at(end),
                               [&](int id) { return pre[id].cx < mx; }) -
                all.begin());
            const int ranges[5] = {begin, mid_x0, mid_y, mid_x1, end};
            const s32 xs[4] = {x0, mx, x0, mx};
            const s32 xe[4] = {mx, x1, mx, x1};
            const s32 ys[4] = {y0, y0, my, my};
            const s32 ye[4] = {my, my, y1, y1};
            for (int q = 0; q < 4; ++q) {
                if (ranges[q] < ranges[q + 1] && xe[q] > xs[q] && ye[q] > ys[q]) {
                    nodes[self].child[q] = build(ranges[q], ranges[q + 1], xs[q], ys[q],
                                                 xe[q], ye[q], depth + 1);
                } else if (ranges[q] < ranges[q + 1]) {
                    // Cuadrante degenerado: quedan como puntos del nodo.
                    nodes[self].points.insert(nodes[self].points.end(), at(ranges[q]),
                                              at(ranges[q + 1]));
                }
            }
            return self;
        };
        const int root =
            build(0, static_cast<int>(all.size()), 0, 0, screen[2], screen[3], 0);
        std::vector<s32> topmost(pre.size(), -1);
        int remaining = static_cast<int>(pre.size());
        const std::function<void(int, s32, s32, s32, s32, s32)> cover =
            [&](int node_id, s32 rx0, s32 ry0, s32 rx1, s32 ry1, s32 widget_index) {
                QuadNode& node = nodes[node_id];
                if (node.count == 0 || rx1 <= node.x0 || rx0 >= node.x1 || ry1 <= node.y0 ||
                    ry0 >= node.y1) {
                    return;
                }
                if (!node.points.empty()) {
                    std::vector<int> keep;
                    keep.reserve(std::min<size_t>(node.points.size(), 1024)); // r179 (05-6): solo no cubiertos
                    for (const int id : node.points) {
                        if (pre[id].cx >= rx0 && pre[id].cx < rx1 && pre[id].cy >= ry0 &&
                            pre[id].cy < ry1) {
                            topmost[id] = widget_index;
                            --remaining;
                        } else {
                            keep.push_back(id);
                        }
                    }
                    node.points = std::move(keep);
                }
                // r181 (05-4): los cubiertos salen del rango
                // compactando en el sitio, como el keep de
                // antes pero sin asignar; mismo topmost.
                if (node.begin < node.end) {
                    int write = node.begin;
                    for (int read = node.begin; read < node.end; ++read) {
                        const int id = all[read];
                        if (pre[id].cx >= rx0 && pre[id].cx < rx1 && pre[id].cy >= ry0 &&
                            pre[id].cy < ry1) {
                            topmost[id] = widget_index;
                            --remaining;
                        } else {
                            all[write++] = id;
                        }
                    }
                    node.end = write;
                }
                int count = static_cast<int>(node.points.size()) + (node.end - node.begin);
                for (int q = 0; q < 4; ++q) {
                    if (node.child[q] >= 0) {
                        cover(node.child[q], rx0, ry0, rx1, ry1, widget_index);
                        count += nodes[node.child[q]].count;
                    }
                }
                node.count = count;
            };
        for (size_t i = expanded.size(); i-- > 0 && remaining > 0;) {
            const Widget& w = expanded[i];
            if (!TapTarget(w) || WidgetHidden(w, snapshot)) {
                continue;
            }
            std::array<s32, 4> rect = Intersect(w.rect, screen);
            if (w.scroll_clip[2] > 0 && w.scroll_clip[3] > 0) {
                rect = Intersect(rect, w.scroll_clip);
            }
            if (rect[2] <= 0 || rect[3] <= 0) {
                continue;
            }
            cover(root, rect[0], rect[1], rect[0] + rect[2], rect[1] + rect[3],
                  static_cast<s32>(i));
        }
        for (size_t p = 0; p < pre.size(); ++p) {
            reaches[p] = topmost[p] == static_cast<s32>(pre[p].index) ? 1 : 0;
        }
    }
    std::vector<Nav::Candidate> out;
    out.reserve(std::min<size_t>(pre.size(), 1024)); // r179 (05-6): solo los que alcanzan
    for (size_t p = 0; p < pre.size(); ++p) {
        if (reaches[p] == 0) {
            continue;
        }
        const size_t i = pre[p].index;
        const Widget& w = expanded[i];
        Nav::Candidate c;
        c.rect = w.rect;
        c.clip = w.scroll_clip;
        c.shown = pre[p].shown;
        c.source = sources[i];
        c.element = elements[i];
        c.id = w.id;
        c.template_id = page.widgets[sources[i]].id;
        c.scroll = w.scroll;
        out.push_back(std::move(c));
    }
    return out;
}

u64 ModRuntime::ReadNavPad() const {
    u64 raw = 0;
    for (const auto id : {Core::HID::NpadIdType::Player1, Core::HID::NpadIdType::Handheld}) {
        const auto* const controller = system.HIDCore().GetEmulatedController(id);
        if (controller != nullptr && controller->IsConnected()) {
            raw |= static_cast<u64>(controller->GetNpadButtons().raw);
        }
    }
    return raw;
}

void ModRuntime::LatchNavPad() const {
    for (const auto id : {Core::HID::NpadIdType::Player1, Core::HID::NpadIdType::Handheld}) {
        const auto* const controller = system.HIDCore().GetEmulatedController(id);
        if (controller != nullptr && controller->IsConnected()) {
            Core::HID::DSModPadGate::Latch(Service::HID::NpadIdTypeToIndex(id),
                                           static_cast<u64>(controller->GetNpadButtons().raw));
        }
    }
}

void ModRuntime::NavOff(const char* why) {
    if (nav_state.controller.Active()) {
        nav_state.controller.ForceOff();
        NavOutLine(std::format("DSMod nav: off ({})", why));
    }
    if (nav_state.gate_on) {
        LatchNavPad();
        Core::HID::DSModPadGate::Set(false);
        nav_state.gate_on = false;
    }
    nav_state.has_focus = false;
}

void ModRuntime::UpdateNav(StateSnapshot& snapshot) {
    if (!manifest.nav.enabled || current_page >= manifest.pages.size()) {
        NavOff("disabled");
        return;
    }
    // What the companion itself holds for the game (a tapped button action) goes through the
    // gate and is not read as navigation. Each held name is one button token (PressToken splits
    // and validates the chord before holding its parts).
    u64 pass = 0;
    for (const auto& held : held_buttons) {
        pass |= Nav::ButtonBit(held.name);
    }
    bool pass_left = false, pass_right = false;
    for (const auto& held : held_sticks) {
        (held.right ? pass_right : pass_left) = true;
    }
    const u64 raw = ReadNavPad();
    const u64 buttons = raw & ~pass;
    const auto ev = nav_state.controller.Step(buttons, NavSteadyMs(), manifest.nav.toggle_mask);
    if (ev.entered) {
        // Nothing to focus on this page: stay out (the game keeps its pad, the chord included).
        const Page& entry_page = manifest.pages[current_page];
        const auto entry_cands =
            NavCandidates(entry_page, snapshot, static_cast<s32>(canvas.Width()),
                          static_cast<s32>(canvas.Height()));
        if (Nav::Order(entry_cands, entry_page.nav_order).empty()) {
            nav_state.controller.ForceOff();
            NavOutLine(std::format("DSMod nav: not entered (page '{}' has nothing to focus)",
                                   BoundedForLog(entry_page.id))); // r178 (05-5)
            snapshot.ints["@nav.active"] = 0;
            return;
        }
        nav_state.has_focus = false;
        NavOutLine(std::format("DSMod nav: on (page '{}')", BoundedForLog(manifest.pages[current_page].id))); // r178 (05-5)
    }
    if (ev.left) {
        NavOutLine("DSMod nav: off");
        LatchNavPad(); // the chord / B stay hidden until released
        Core::HID::DSModPadGate::Set(false);
        nav_state.gate_on = false;
        nav_state.has_focus = false;
    }
    if (!nav_state.controller.Active()) {
        snapshot.ints["@nav.active"] = 0;
        return;
    }
    Core::HID::DSModPadGate::Set(true, pass, pass_left, pass_right);
    nav_state.gate_on = true;

    const Page& page = manifest.pages[current_page];
    if (nav_state.page != current_page) {
        nav_state.page = current_page; // a new page starts at its first widget
        nav_state.has_focus = false;
    }
    const s32 cw = static_cast<s32>(canvas.Width());
    const s32 ch = static_cast<s32>(canvas.Height());
    const bool ordered = !page.nav_order.empty();
    std::vector<Nav::Candidate> cands = NavCandidates(page, snapshot, cw, ch);
    std::vector<size_t> order = Nav::Order(cands, page.nav_order);
    std::optional<size_t> focus;
    const auto resolve = [&] {
        focus.reset();
        if (nav_state.has_focus) {
            focus = Nav::Find(cands, nav_state.source, nav_state.element);
            if (focus && std::find(order.begin(), order.end(), *focus) == order.end()) {
                focus.reset();
            }
            if (!focus) {
                // Gone (hidden, scrolled away): the nearest one takes over.
                const auto& r = nav_state.last_shown;
                focus = Nav::Nearest(cands, order, r[0] + r[2] / 2, r[1] + r[3] / 2);
            }
        }
        if (!focus) {
            focus = Nav::FirstFocus(cands, order, ordered);
        }
    };
    const auto rebuild = [&] {
        cands = NavCandidates(page, snapshot, cw, ch);
        order = Nav::Order(cands, page.nav_order);
        resolve();
    };
    const auto remember = [&] {
        if (focus) {
            nav_state.has_focus = true;
            nav_state.source = cands[*focus].source;
            nav_state.element = cands[*focus].element;
            nav_state.last_shown = cands[*focus].shown;
        }
    };
    // Moves the scroll region `id` by `delta` px; false when it is already at that end.
    const auto scroll_by = [&](const std::string& id, s32 delta) {
        const ScrollRegion* const region = FindScrollRegion(page, id);
        if (region == nullptr || delta == 0) {
            return false;
        }
        auto& st = scroll_state[id];
        const s32 max_offset = MeasureScroll(page, *region, snapshot).max_offset;
        const float before = st.offset;
        st.offset = std::clamp(st.offset + static_cast<float>(delta), 0.0f,
                               static_cast<float>(std::max(0, max_offset)));
        st.flinging = false;
        st.velocity = 0.0f;
        if (st.offset == before) {
            return false;
        }
        // r175 (05-3): como en PublishScroll, sin copiar la clave.
        snapshot.ints.insert_or_assign(ScrollOffsetKey(id),
                                       RoundedSaturating(st.offset)); // r39: NaN offset, lround UB
        return true;
    };
    resolve();
    const bool transition = page_anim.active || page_anim_request.has_value();
    if (ev.move != Nav::Dir::None && focus && !transition) {
        std::optional<size_t> target = ordered ? Nav::MoveOrdered(order, *focus, ev.move)
                                               : Nav::MoveGeometric(cands, order, *focus, ev.move);
        // The next row of a list is not materialised until it scrolls into view: scroll one row
        // and look again.
        const bool vertical = ev.move == Nav::Dir::Up || ev.move == Nav::Dir::Down;
        if (!ordered && vertical && !cands[*focus].scroll.empty()) {
            const std::string region_id = cands[*focus].scroll;
            const bool leaves_list = !target || cands[*target].scroll != region_id;
            const ScrollRegion* const region = FindScrollRegion(page, region_id);
            if (leaves_list && region != nullptr) {
                const s32 row = std::max(1, MeasureScroll(page, *region, snapshot).row_h);
                remember();
                if (scroll_by(region_id, ev.move == Nav::Dir::Down ? row : -row)) {
                    rebuild();
                    target = focus ? Nav::MoveGeometric(cands, order, *focus, ev.move)
                                   : std::nullopt;
                }
            }
        }
        if (target && target != focus) {
            focus = target;
            if (manifest.nav.haptic >= 0) {
                QueueHaptic(HapticKind::Tap, manifest.nav.haptic, -1, "nav move");
            }
        }
    }
    // Keep a focused list row wholly inside its viewport.
    if (focus && !cands[*focus].scroll.empty()) {
        const auto& c = cands[*focus];
        s32 delta = 0;
        if (c.rect[1] < c.clip[1]) {
            delta = c.rect[1] - c.clip[1];
        } else if (c.rect[1] + c.rect[3] > c.clip[1] + c.clip[3]) {
            delta = std::min(c.rect[1] + c.rect[3] - (c.clip[1] + c.clip[3]), c.rect[1] - c.clip[1]);
        }
        if (delta != 0) {
            remember();
            if (scroll_by(c.scroll, delta)) {
                rebuild();
            }
        }
    }
    remember();
    if (ev.activate && focus && !transition) {
        const auto& c = cands[*focus];
        const s32 x = c.shown[0] + c.shown[2] / 2;
        const s32 y = c.shown[1] + c.shown[3] / 2;
        NavOutLine(std::format("DSMod nav: A on '{}' -> tap ({},{})",
                               c.id.empty() ? std::format("#{}", c.source) : BoundedForLog(c.id), x, y)); // r178 (05-5)
        std::scoped_lock lk{tap_mutex};
        pending_taps.push_back(PendingTap{x, y, {}, {}});
    }
    snapshot.ints["@nav.active"] = 1;
    snapshot.ints["@nav.count"] = static_cast<s64>(order.size());
    s64 index = -1;
    std::array<s32, 4> shown{};
    if (focus) {
        shown = cands[*focus].shown;
        index = static_cast<s64>(std::find(order.begin(), order.end(), *focus) - order.begin());
    }
    snapshot.ints["@nav.index"] = index;
    snapshot.ints["@nav.x"] = shown[0];
    snapshot.ints["@nav.y"] = shown[1];
    snapshot.ints["@nav.w"] = shown[2];
    snapshot.ints["@nav.h"] = shown[3];
}

} // namespace Core::Mods
