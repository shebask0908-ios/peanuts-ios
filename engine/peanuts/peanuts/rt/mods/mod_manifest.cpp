// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Package discovery and manifest parsing: turns load/<TITLEID>/*/dualscreen/manifest.json plus
// its per-build data file into a Manifest.
//   - Discover (static): scans the title's mod folders in name order, skipping disabled add-ons,
//     checks title_id, applies the min_runtime gate (PackageMinRuntime; a package that needs a
//     newer runtime gets UpdateRequiredManifest instead), checks the format, parses the manifest
//     and loads <BUILD16>.json / its lower-case form / data.json. IdleManifest is the page for a
//     title without a package.
//   - ParseManifestJson and its Parse* helpers (points, derived, widgets, actions, haptics,
//     animations, page binds, scroll regions, map extras), ReadJson, ParseAddressToken.
//   - ParseDualScreenManifest / IsUsableDualScreenManifest: the same parser for tools and for
//     DiscoverModLoadPlan (mod_load_plan.cpp).
//   - ReloadManifest: the console "reload" -- re-parses in place and resets every cache the old
//     pages fed.
// Not here: reading the values a manifest describes (mod_state.cpp), running its actions
// (mod_actions.cpp), drawing its pages (mod_redraw.cpp, mod_ui.cpp).
// Flow: no per-frame stage. Discover runs once at title load, before Initialize, on the thread
// that loads the title; the parsers are pure functions of their JSON. ReloadManifest runs on the
// tick thread (DriveCmdImpl, mod_console.cpp) and holds guest_bridge_mutex for its whole body,
// plus asset_cache_mutex, map_state_mutex, gpu_composite_mutex, view_mutex and map_records_mutex
// around the resets the redraw worker could otherwise race.

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <format>
#include <exception> // r126 (05-6): std::exception below
#include <limits>
#include <memory> // r126 (05-6): std::shared_ptr/make_shared below
#include <mutex> // r126 (05-6): std::scoped_lock below
#include <optional> // r126 (05-6): std::optional/nullopt below
#include <ranges> // r126 (05-6): std::ranges below
#include <string> // r126 (05-6): std::stoll/stoul/to_string below
#include <utility> // r126 (05-6): std::move/pair below
#include <vector> // r126 (05-6): std::vector below
#include <sstream>
#include <string_view> // r125 (05-6)
#include <tuple>
#include <unordered_map> // r124 (05-7): ParseDerived name index
#include <unordered_set>
#include <stddef.h> // r130 (05-7): size_t below, not via transitive headers

#include <nlohmann/json.hpp>

#include <cstdlib>
#include "common/hex_util.h"
#include "common/logging.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/file_sys/vfs/vfs_types.h"
#include "core/hle/service/filesystem/filesystem.h"
#include "core/mods/mod_input_tokens.h"
#include "core/mods/mod_nx_assets.h"
#include "core/mods/mod_package_io.h"
#include "core/mods/mod_runtime.h"
#include "core/mods/mod_runtime_shared.h"
#include "core/mods/mod_settings.h"

namespace Core::Mods {

namespace {

// r109 (05-1): the title_id as the app and rt_scan_root read it -- Java blanks,
// an optional 0x/0X and 1-16 hex digits as a number. Discover compared the raw
// string upper-cased against the formatted title, so a package the app
// installed and showed (and rt_scan_root found) with "0x0100..." or blanks
// around it was skipped here and never loaded.
bool TitleIdMatches(std::string_view text, u64 title_id) {
    const auto blank = [](char c) {
        return c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '\f' || c == '\r' ||
               (c >= 0x1c && c <= 0x1f);
    };
    while (!text.empty() && blank(text.front())) text.remove_prefix(1);
    while (!text.empty() && blank(text.back())) text.remove_suffix(1);
    if (text.size() >= 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
        text.remove_prefix(2);
    }
    if (text.empty() || text.size() > 16) return false;
    u64 value = 0;
    for (const char c : text) {
        const int digit = (c >= '0' && c <= '9')   ? c - '0'
                          : (c >= 'a' && c <= 'f') ? c - 'a' + 10
                          : (c >= 'A' && c <= 'F') ? c - 'A' + 10
                                                   : -1;
        if (digit < 0) return false;
        value = value * 16 + static_cast<u64>(digit);
    }
    return value == title_id;
}

// r110 (05-2): the manifest format as the app judges it (r109, 05-2) --
// absent, or the integer 1. json.value("format", 1u) cast 1.9 and
// 4294967297 to 1u, so a package the app refused to install loaded
// here when it was placed in the root by hand.
bool ManifestFormatIsOne(const nlohmann::json& json) {
    const auto it = json.find("format");
    if (it == json.end()) {
        return true;
    }
    return (it->is_number_unsigned() && it->get<u64>() == 1) ||
           (it->is_number_integer() && it->get<s64>() == 1);
}

/// Manifests use human-readable #AARRGGBB, and the canvas now stores pixels as that same ARGB u32
/// (the aux UI is uploaded as B8G8R8A8_UNORM, whose little-endian bytes B,G,R,A ARE 0xAARRGGBB).
/// So this is the identity: no channel swap. It used to swap R and B, back when the upload was
/// R8G8B8A8 -- which is exactly what left the hardcoded map/marker colours wrong on Adreno until
/// the format was corrected. Kept as a named no-op so the call sites still read intentionally.
constexpr u32 ToPixelOrder(u32 argb) {
    return argb;
}

// r142 (05-5): the value itself, so ParseColorMap need not wrap each
// entry in a fresh object (copying it) for ParseColor to look up again.
u32 ParseColorValue(const nlohmann::json& value, u32 fallback) {
    if (value.is_number_unsigned()) {
        // r118 (05-10): get<u32> wrapped a wider colour onto
        // another one (0x1FF000000 read as opaque black).
        const u64 raw = value.get<u64>();
        return raw <= 0xFFFFFFFFu ? ToPixelOrder(static_cast<u32>(raw)) : fallback;
    }
    if (value.is_string()) {
        // r125 (05-6): judged in place -- the whole string was
        // copied (and its head erased) before the 8-digit check,
        // per widget/layer, as color_map's twin was before r124.
        std::string_view text = value.get_ref<const std::string&>();
        if (!text.empty() && text.front() == '#') {
            text.remove_prefix(1);
        }
        // r118 (05-10): stoul accepted a prefix ("12zz" as
        // 0x12) and a ninth digit wrapped in the cast.
        if (text.empty() || text.size() > 8 ||
            !std::ranges::all_of(text, [](unsigned char c) { return std::isxdigit(c); })) {
            return fallback;
        }
        // r142 (05-5): digits already judged hex above; stoul also
        // copied the view into a string just to parse it.
        u32 raw = 0;
        for (const char c : text) {
            const u32 digit = c >= '0' && c <= '9'   ? static_cast<u32>(c - '0')
                              : c >= 'a' && c <= 'f' ? static_cast<u32>(c - 'a' + 10)
                                                     : static_cast<u32>(c - 'A' + 10);
            raw = raw * 16 + digit;
        }
        return ToPixelOrder(text.size() <= 6 ? (0xFF000000u | raw) : raw);
    }
    return fallback;
}

u32 ParseColor(const nlohmann::json& j, const char* key, u32 fallback) {
    // r142 (05-5): one lookup, not contains + at.
    const auto it = j.find(key);
    return it == j.end() ? fallback : ParseColorValue(*it, fallback);
}

/// "value -> colour" table for a color_bind field, same shape/parsing convention as Widget's
/// text_map (decimal or "0x.."-prefixed integer keys), but ARGB colour values (number or
/// "#AARRGGBB"/"AARRGGBB" string, via ParseColor's own parsing) instead of text references. A
/// malformed entry is skipped with a warning, exactly like text_map's own malformed-entry handling.
std::shared_ptr<const std::unordered_map<s64, u32>> ParseColorMap(const nlohmann::json& j,
                                                                  const char* key) {
    const auto table = j.find(key); // r142 (05-5): was contains + at + at
    if (table == j.end() || !table->is_object()) {
        return nullptr;
    }
    auto map = std::make_shared<std::unordered_map<s64, u32>>();
    // r124 (05-9): no entry cap stood here or on text_map --
    // a 4 MiB manifest of minimal entries retained hundreds
    // of thousands of map entries per widget/layer. Same
    // order of bound as persist_flags (4096); past it the
    // rest are not read, as settings/preload already do.
    constexpr size_t kMaxColorMapEntries = 4096;
    // r144 (05-5): the cap counts retained entries, so bad
    // keys never reach it and each logged -- hundreds of
    // thousands of warnings from one crafted map (text_map
    // and persist_flags below are its twins). Same verdict;
    // only the first bad keys are spelled out.
    size_t bad_keys = 0;
    for (const auto& [text_key, value] : table->items()) {
        if (map->size() >= kMaxColorMapEntries) {
            LOG_WARNING(Core, "DSMod: {} passes {} entries, the rest ignored", key,
                        kMaxColorMapEntries);
            break;
        }
        const bool hex = text_key.starts_with("0x") || text_key.starts_with("-0x");
        char* end = nullptr;
        const long long ikey = std::strtoll(text_key.c_str(), &end, hex ? 16 : 10);
        if (end == text_key.c_str() || *end != '\0') {
            if (bad_keys < 20) { // r144 (05-5)
                LOG_WARNING(Core, "DSMod: {} entry '{}' ignored (bad key)", key,
                            BoundedTextForLog(text_key)); // r119 (05-9)
            }
            ++bad_keys;
            continue;
        }
        // r124 (05-9): a colour string past "#AARRGGBB" is
        // ParseColor's fallback; judged in place instead of
        // copying it into the wrap (and again in ParseColor).
        if (value.is_string() && value.get_ref<const std::string&>().size() > 9) {
            map->emplace(static_cast<s64>(ikey), 0u);
            continue;
        }
        map->emplace(static_cast<s64>(ikey), ParseColorValue(value, 0u));
    }
    if (bad_keys > 20) { // r144 (05-5)
        LOG_WARNING(Core, "DSMod: {} had {} more bad keys, not spelled out", key, bad_keys - 20);
    }
    return map;
}

/// j[key] when it is a string, else `fallback` (json::value throws on a wrong type; the runtime
/// 16/17 parsers use this instead so a mistyped key is ignored, not a failed package).
std::string StringOr(const nlohmann::json& j, const char* key, std::string fallback = {}) {
    if (const auto it = j.find(key); it != j.end() && it->is_string()) {
        return it->get<std::string>();
    }
    return fallback;
}

// r159 (05-2/05-8/05-10): StringOr copiaba entero el valor
// (artesanal, de megas) solo para juzgarlo contra literales
// o su tamaño; vista sobre el JSON, copia solo si se retiene.
std::string_view StringViewOr(const nlohmann::json& j, const char* key) {
    if (const auto it = j.find(key); it != j.end() && it->is_string()) {
        return it->get_ref<const std::string&>();
    }
    return {};
}

// r118 (05-6/05-7/05-8): the same for booleans -- value<bool> on a
// mistyped key threw and discarded the whole package.
bool BoolOr(const nlohmann::json& j, const char* key, bool fallback = false) {
    if (const auto it = j.find(key); it != j.end() && it->is_boolean()) {
        return it->get<bool>();
    }
    return fallback;
}

s64 ParseNumber(const nlohmann::json& value, s64 fallback = 0) {
    if (value.is_number_unsigned()) {
        // r118 (05-3): is_number_integer is also true for
        // unsigned past INT64_MAX and get<s64> wrapped it
        // negative -- a huge count/offset read as -1, as
        // r84 fixed in mod_settings/mod_persist but not here,
        // where every point/action/widget number passes.
        const u64 u = value.get<u64>();
        return u > static_cast<u64>(std::numeric_limits<s64>::max())
                   ? std::numeric_limits<s64>::max()
                   : static_cast<s64>(u);
    }
    if (value.is_number_integer()) {
        return value.get<s64>();
    }
    if (value.is_string()) {
        // r125 (05-6): as ParseColor -- copied whole before
        // stoll judged it, on every number in the manifest.
        const std::string& text = value.get_ref<const std::string&>();
        try {
            // "-0x2C" is a real offset -- Cheat Engine signatures routinely sit after the
            // value they identify. Testing for the prefix at position zero misses the sign and
            // silently parses it as zero, which reads back as "the field is right here".
            const size_t digits = (!text.empty() && (text[0] == '-' || text[0] == '+')) ? 1 : 0;
            const bool hex =
                text.compare(digits, 2, "0x") == 0 || text.compare(digits, 2, "0X") == 0;
            // r119 (05-1): stoll accepted a prefix -- "12zz"
            // read as 12, an offset the package never wrote
            // (r118 05-10's colour/pattern twin, in the number
            // every point/action passes through). Whole text,
            // blanks around it aside, or the fallback.
            size_t used = 0;
            const s64 parsed = static_cast<s64>(std::stoll(text, &used, hex ? 16 : 10));
            while (used < text.size() &&
                   (text[used] == ' ' || text[used] == '\t' || text[used] == '\r' ||
                    text[used] == '\n')) {
                ++used;
            }
            return used == text.size() ? parsed : fallback;
        } catch (const std::exception&) {
            return fallback;
        }
    }
    return fallback;
}

// r118 (05-1/05-2): a JSON number as s64 without the cast
// that was UB past the range (1e300) or the throw on a
// non-number: floats clamp in double first, as r55/r84 do.
s64 NumberToS64Clamped(const nlohmann::json& value, s64 fallback = 0) {
    if (value.is_number_float()) {
        const double d = value.get<double>();
        if (!std::isfinite(d)) {
            return fallback;
        }
        return static_cast<s64>(std::clamp(d, -9.0e18, 9.0e18));
    }
    if (value.is_number()) {
        return ParseNumber(value, fallback);
    }
    return fallback;
}

// Coordinates accept decimal JSON numbers; game addresses keep integer parsing.
// PNRT: a package's numbers are capped where they are read (rects and offsets at +-(1 << 20) as mod_ui_expand.cpp's Unbounded,
// canvases at 8192, counts and repeats below): a page, a list or a decode of any size the package asks for was allocated or
// looped over whole. The published packages stay far below every cap (rects 4000, canvas 1240x1080 and 1080x1620).
constexpr s64 PnrtMaxCoordinate = s64{1} << 20;
constexpr u32 PnrtMaxCanvas = 8192;
constexpr s64 PnrtMaxCount = 4096, PnrtMaxRepeat = 65536;
s32 ParseCoordinate(const nlohmann::json& value) {
    if (value.is_number_float()) {
        const double n = value.get<double>();
        if (!std::isfinite(n))
            return 0;
        return static_cast<s32>(std::round(std::clamp(n, -static_cast<double>(PnrtMaxCoordinate), // PNRT: capped
                                                      static_cast<double>(PnrtMaxCoordinate))));
    }
    return static_cast<s32>(std::clamp<s64>(ParseNumber(value), -PnrtMaxCoordinate, PnrtMaxCoordinate)); // PNRT: capped
}

// r55: los demás campos numéricos del paquete se leían con w.value<s32> sin capar. Un float
// enorme (1e300) ya era UB en la conversión a s32 dentro de nlohmann, y un entero extremo
// desbordaba después en la geometría (text_scale * 5, 2 * pad, x + text_inset, el ancho
// %0*lld de pad...). Se capa al leer, como los rects PNRT de arriba: el float se capa en
// double antes del cast y el entero en s64/u64. Un valor no numérico deja el defecto en vez
// de tirar la excepción que descartaba el paquete entero.
s32 ParseBoundedValue(const nlohmann::json& value, s32 fallback, s32 lo, s32 hi) {
    if (value.is_number_float()) {
        const double n = value.get<double>();
        if (!std::isfinite(n))
            return fallback;
        return static_cast<s32>(std::clamp(n, static_cast<double>(lo), static_cast<double>(hi)));
    }
    if (value.is_number_unsigned())
        return static_cast<s32>(std::clamp<u64>(value.get<u64>(), static_cast<u64>(std::max(lo, 0)),
                                                static_cast<u64>(std::max(hi, 0))));
    if (value.is_number_integer())
        return static_cast<s32>(std::clamp<s64>(value.get<s64>(), lo, hi));
    return fallback;
}
s32 ParseBoundedField(const nlohmann::json& object, const char* key, s32 fallback, s32 lo,
                      s32 hi) {
    // r142 (05-6): one lookup per field, not contains + at; this pair
    // of helpers reads nearly every number in the manifest.
    const auto it = object.find(key);
    return it == object.end() ? fallback : ParseBoundedValue(*it, fallback, lo, hi);
}
// r117 (05-6): widget float fields read with value<float> took
// 1e300 as inf (spin/follow_window/min_zoom/max_zoom/x_scale):
// fmod(inf) is NaN in the draw, ppw = rw/inf is 0 and the pan
// divides by it, and a zoom clamp against inf never lands. A
// non-number or a value not finite as float leaves the default,
// as ParseBoundedField does for integers.
float ParseFiniteFloatField(const nlohmann::json& object, const char* key, float fallback) {
    const auto it = object.is_object() ? object.find(key) : object.end();
    if (it == object.end() || !it->is_number()) {
        return fallback;
    }
    const float value = static_cast<float>(it->get<double>());
    return std::isfinite(value) ? value : fallback;
}
// r117 (05-4): a haptic/persist_flags entry logged with dump()
// wrote the whole entry -- megabytes of package data to the log,
// and dump() throws on invalid UTF-8 (a lone surrogate), which
// discarded the whole package instead of warning and going on
// (the r115 05-7 / r116 05-5 twin). Bounded, replace, no throw.
std::string BoundedJsonForLog(const nlohmann::json& value) {
    try {
        std::string text =
            value.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
        constexpr size_t kMax = 80;
        if (text.size() > kMax) {
            // r185 (05-10): substr+concat copiaba el prefijo y
            // creaba dos temporales; recorte en el sitio y
            // sufijo por piezas, mismo texto (total el original).
            const size_t total = text.size();
            text.resize(kMax);
            text += "... (";
            text += std::to_string(total);
            text += " bytes)";
        }
        return text;
    } catch (const std::exception&) {
        return "<unprintable>";
    }
}
// r119 (05-9): package strings logged whole (easing/fill/
// anim/transition/chord/expr/ids) -- controls spoofed log
// lines and a megabyte name flooded them, as BoundedJsonForLog
// already prevents for JSON values. Bounded, controls out.
std::string BoundedTextForLog(std::string_view text) {
    constexpr size_t kMax = 80;
    std::string out;
    // r140 (05-2): cota exacta del recorte más el sufijo de bytes.
    out.reserve(std::min(kMax, text.size()) + (text.size() > kMax ? 32 : 0));
    for (const char c : text.substr(0, kMax)) {
        out += (static_cast<unsigned char>(c) < 0x20 || c == 0x7f) ? '?' : c;
    }
    if (text.size() > kMax) {
        out += "... (" + std::to_string(text.size()) + " bytes)";
    }
    return out;
}
constexpr s32 PnrtMaxField = 1 << 20; // r55: tope de campos de geometría, como PnrtMaxCoordinate

// r163 (05-1): StringOr copiaba el «type» entero
// (artesanal, de megas) por point para juzgarlo contra
// literales; vista sobre el JSON, mismo veredicto.
ValueType ParseValueType(std::string_view text) {
    if (text == "u8")
        return ValueType::U8;
    if (text == "s8")
        return ValueType::S8;
    if (text == "u16")
        return ValueType::U16;
    if (text == "s16")
        return ValueType::S16;
    if (text == "u32")
        return ValueType::U32;
    if (text == "u64")
        return ValueType::U64;
    if (text == "s64")
        return ValueType::S64;
    if (text == "f32")
        return ValueType::F32;
    if (text == "bool")
        return ValueType::Bool;
    if (text == "string" || text == "utf16")
        return ValueType::Utf16String;
    if (text == "cstring")
        return ValueType::CString;
    if (text == "utf32")
        return ValueType::Utf32String;
    return ValueType::S32;
}

// r163 (05-2): idem por widget; ausente/no cadena es
// vacío y cae a Label, como el «label» de reserva.
WidgetType ParseWidgetType(std::string_view text) {
    if (text == "rect")
        return WidgetType::Rect;
    if (text == "value")
        return WidgetType::Value;
    if (text == "bar")
        return WidgetType::Bar;
    if (text == "button")
        return WidgetType::Button;
    if (text == "pips")
        return WidgetType::Pips;
    if (text == "image")
        return WidgetType::Image;
    if (text == "map")
        return WidgetType::Map;
    if (text == "chart")
        return WidgetType::Chart; // runtime 17
    return WidgetType::Label;
}

/// "48 8B ?? ?? 89" -> bytes plus a mask. Anything that is not two hex digits is a wildcard.
PatternFind ParsePattern(const nlohmann::json& def) {
    PatternFind find;
    if (!def.is_object()) {
        return find;
    }
    // r154 (05-3): StringOr copiaba el patrón entero (hasta
    // el manifiesto, 4 MiB) para escanearlo por vistas, y
    // «region» se copiaba para compararla con «heap». Vista
    // por referencia; ausente o no cadena es vacío, como
    // StringOr. El offset, con un find, no contains + at.
    const auto pattern_it = def.find("pattern");
    const std::string_view text =
        pattern_it != def.end() && pattern_it->is_string()
            ? std::string_view{pattern_it->get_ref<const std::string&>()}
            : std::string_view{};
    // r153 (05-5): istringstream copiaba cada token a un
    // std::string (un patrón inválido de megas copiaba su
    // primer token entero para rechazarlo por largo) y
    // std::stoul re-parseaba cada byte. Escaneo por
    // vistas con los mismos veredictos: blancos como el
    // stream, cualquier token con «?» es comodín, y el
    // resto ha de ser exactamente dos hex.
    find.bytes.reserve(std::min<size_t>(4096, text.size() / 3 + 1));
    find.mask.reserve(std::min<size_t>(4096, text.size() / 3 + 1));
    const std::string_view whole = text;
    size_t at = 0;
    while (true) {
        while (at < whole.size() &&
               std::isspace(static_cast<unsigned char>(whole[at])) != 0) {
            ++at;
        }
        if (at >= whole.size()) {
            break;
        }
        const size_t begin = at;
        while (at < whole.size() &&
               std::isspace(static_cast<unsigned char>(whole[at])) == 0) {
            ++at;
        }
        const std::string_view token = whole.substr(begin, at - begin);
        // r146 (05-4): el escaneo ya rechazaba agujas de más
        // de 4096 bytes, pero el parseo retenía el patrón
        // entero (hasta ~1,3M bytes de un manifiesto de
        // 4 MiB) por point/símbolo. Mismo veredicto, sin
        // retenerlo.
        if (find.bytes.size() >= 4096) {
            return {};
        }
        if (token.find('?') != std::string::npos) {
            find.bytes.push_back(0);
            find.mask.push_back(0);
            continue;
        }
        // r118 (05-10): a token is one byte -- "1FF" wrapped
        // to 0xFF and "1G" parsed as 0x01, so the scan looked
        // for bytes the package never wrote.
        const auto hex = [](char c) -> int {
            return c >= '0' && c <= '9'   ? c - '0'
                   : c >= 'a' && c <= 'f' ? c - 'a' + 10
                   : c >= 'A' && c <= 'F' ? c - 'A' + 10
                                          : -1;
        };
        if (token.size() != 2 || hex(token[0]) < 0 || hex(token[1]) < 0) {
            return {};
        }
        find.bytes.push_back(static_cast<u8>(hex(token[0]) * 16 + hex(token[1])));
        find.mask.push_back(1);
    }
    if (const auto offset_it = def.find("offset"); offset_it != def.end()) {
        find.offset = ParseNumber(*offset_it);
    }
    find.index = static_cast<u32>(ParseBoundedField( // r117 (05-3)
        def, "index", 0, 0, std::numeric_limits<s32>::max()));
    const auto region_it = def.find("region");
    find.heap = region_it != def.end() && region_it->is_string() &&
                region_it->get_ref<const std::string&>() == "heap";
    return find;
}

/// One token of a point's address chain: "main+0x1234" / "0x8000000" / "+0x10" (the first token
/// may also start with "abs"), or "static_fields" / "statics" (StaticFieldsToken).
// r154 (05-4): el token llegaba copiado (get<std::string> por
// hop, hasta 256 por point, y en «addr») y «mask» copiaba su
// cadena entera para strtoull. Vista/referencia, mismos bytes.
void ParseAddressToken(std::string_view token, DataPoint& point, bool first) {
    if (token == "static_fields" || token == "statics") {
        point.chain.push_back(StaticFieldsToken);
        return;
    }
    // r153 (05-6): rest copiaba el token entero y cada
    // erase(0, n) desplazaba el resto; vista hasta el
    // número, que es lo único que stoll necesita como
    // cadena. Mismos prefijos y mismo recorte de un
    // «+»/blanco inicial.
    std::string_view rest = token;
    if (rest.starts_with("main")) {
        point.base = BaseRegion::Main;
        rest.remove_prefix(4);
    } else if (first && rest.starts_with("abs")) {
        point.base = BaseRegion::Absolute;
        rest.remove_prefix(3);
    }
    if (!rest.empty() && (rest.front() == '+' || rest.front() == ' ')) {
        rest.remove_prefix(1);
    }
    if (rest.empty()) {
        point.chain.push_back(0);
        return;
    }
    try {
        const bool hex = rest.starts_with("0x") || rest.starts_with("0X");
        const std::string number{rest};
        // r125 (05-10): stoll accepted a prefix -- "main+0x10junk"
        // resolved as main+0x10, an address the package never
        // wrote (ParseNumber's r119 twin). Whole token, blanks
        // aside, or 0 as a token that does not parse.
        size_t used = 0;
        const s64 parsed = static_cast<s64>(std::stoll(number, &used, hex ? 16 : 10));
        while (used < rest.size() &&
               (rest[used] == ' ' || rest[used] == '\t' || rest[used] == '\r' ||
                rest[used] == '\n')) {
            ++used;
        }
        point.chain.push_back(used == rest.size() ? parsed : 0);
    } catch (const std::exception&) {
        point.chain.push_back(0);
    }
}

void ParsePoints(const nlohmann::json& points_json, Manifest& manifest) {
    // r145 (05-8): sin tope de cuenta, decenas de miles de points
    // mínimos se muestreaban por tick (count hasta 4096 cada uno);
    // mismo orden que flags/actions/enforce. Un nombre ya presente
    // no crece (emplace conserva el primero).
    constexpr size_t kMaxPoints = 4096;
    for (const auto& [name, def] : points_json.items()) {
        if (manifest.points.size() >= kMaxPoints &&
            !manifest.points.contains(name)) {
            break;
        }
        // r118 (05-8): a non-object point (or a mistyped
        // type/pointer/root/addr/hop/candidate) threw here
        // and discarded the whole package, where the
        // neighbouring parsers skip the entry. Skip it.
        if (!def.is_object()) {
            continue;
        }
        DataPoint point;
        point.type = ParseValueType(StringViewOr(def, "type")); // r163 (05-1)
        point.is_pointer = BoolOr(def, "pointer");
        point.root_bind = StringOr(def, "root");
        // r156 (05-1): player/array y sus campos se buscaban
        // dos veces cada uno (contains + at) por point (hasta
        // 4.096); un find por clave, mismo veredicto.
        const auto numero_o_cero = [](const nlohmann::json& j, const char* key) {
            const auto it = j.find(key);
            return it == j.end() ? s64{0} : ParseNumber(*it);
        };
        if (const auto player_it = def.find("player");
            player_it != def.end() && player_it->is_object()) {
            const auto& pl = *player_it;
            point.player.vtable = numero_o_cero(pl, "vtable");
            point.player.pos_offset = numero_o_cero(pl, "pos_offset");
            point.player.min_samples = ParseBoundedField(
                pl, "min_samples", 90, 0, std::numeric_limits<s32>::max());
            point.player.min_abs = ParseFiniteFloatField(pl, "min_abs", 1000.0f);
            if (point.chain.empty()) {
                point.chain.push_back(0);
            }
        }
        if (const auto array_it = def.find("array");
            array_it != def.end() && array_it->is_object()) {
            const auto& a = *array_it;
            point.array.vtable = numero_o_cero(a, "vtable");
            point.array.stride = numero_o_cero(a, "stride");
            point.array.index = numero_o_cero(a, "index");
            point.array.min_run = ParseBoundedField(
                a, "min_run", 8, 0, std::numeric_limits<s32>::max());
            if (point.chain.empty()) {
                point.chain.push_back(0);
            }
        }
        // r156 (05-2): count/shift/mask/bit/popcount/stride/
        // offset, contains + at (popcount tres veces) por
        // point; un find por clave, mismo veredicto.
        if (const auto count_it = def.find("count"); count_it != def.end()) {
            point.count = std::min(ParseNumber(*count_it), PnrtMaxCount); // PNRT: capped
        }
        point.count_bind = StringOr(def, "count_bind");
        // Integer post-read modifiers: shift, mask, bit (= shift n, mask 1), popcount.
        if (const auto shift_it = def.find("shift"); shift_it != def.end()) {
            point.shift = static_cast<s32>(std::clamp<s64>(ParseNumber(*shift_it), 0, 63));
        }
        if (const auto mask_it = def.find("mask"); mask_it != def.end()) {
            const auto& m = *mask_it;
            point.has_mask = true;
            if (m.is_number_unsigned()) {
                point.mask = m.get<u64>();
            } else if (m.is_number_integer()) {
                point.mask = static_cast<u64>(m.get<s64>());
            } else if (m.is_string()) {
                const std::string& text = m.get_ref<const std::string&>();
                const bool hex = text.rfind("0x", 0) == 0 || text.rfind("0X", 0) == 0;
                point.mask = std::strtoull(text.c_str(), nullptr, hex ? 16 : 10);
            }
        }
        if (const auto bit_it = def.find("bit"); bit_it != def.end()) {
            point.shift = static_cast<s32>(std::clamp<s64>(ParseNumber(*bit_it), 0, 63));
            point.has_mask = true;
            point.mask = 1;
        }
        if (const auto pop_it = def.find("popcount");
            pop_it != def.end() && pop_it->is_boolean()) {
            point.popcount = pop_it->get<bool>();
        }
        if (const auto stride_it = def.find("stride"); stride_it != def.end()) {
            point.stride = ParseNumber(*stride_it);
        }
        if (point.HasModifiers() && (point.type == ValueType::F32 || point.is_pointer)) {
            LOG_WARNING(Core, "DSMod: point '{}': shift/mask/bit/popcount ignored on a {} point",
                        BoundedTextForLog(name), // r178 (05-3)
                        point.is_pointer ? "pointer" : "f32");
            point.shift = 0;
            point.has_mask = false;
            point.popcount = false;
        }
        // r156 (05-3): ptr/addr/text_scan/find y list_next/
        // list_node_at/any/offset, contains + at por point y
        // por hop (hasta 256); un find por clave.
        const auto ptr_it = def.find("ptr");
        if (ptr_it != def.end() && ptr_it->is_array()) {
            bool first = true;
            for (const auto& hop : *ptr_it) {
                // r146 (05-3): sin tope de saltos, un point con
                // cientos de miles de hops en el manifiesto de
                // 4 MiB se re-recorría por elemento muestreado
                // (count hasta 4096) en cada tick. Una cadena
                // real es de un puñado de saltos; 256 sobra.
                // Cota defensiva nueva, no verificada contra
                // el paquete legítimo mayor.
                if (point.hops.size() >= 256 ||
                    point.chain.size() >= 256) {
                    break;
                }
                if (hop.is_object()) {
                    // Indexed hop: step into an array, optionally at an index the game itself
                    // chooses (index_bind), which is how you follow a selection.
                    ChainHop parsed;
                    parsed.offset = numero_o_cero(hop, "offset");
                    parsed.stride = numero_o_cero(hop, "stride");
                    // "index": "$i" means this hop walks with the array element being sampled,
                    // which is what turns one declaration into a whole inventory.
                    // r153 (05-10): «index» se buscaba hasta
                    // cuatro veces por hop (contains + tres
                    // at, cada uno un descenso del mapa) y
                    // get<std::string> copiaba el valor para
                    // compararlo con «$i». Una búsqueda y
                    // comparación por referencia.
                    if (const auto index_it = hop.find("index");
                        index_it != hop.end()) {
                        if (index_it->is_string() &&
                            index_it->get_ref<const std::string&>() == "$i") {
                            parsed.index_from_array = true;
                        } else {
                            parsed.index = ParseNumber(*index_it);
                        }
                    }
                    parsed.index_bind = StringOr(hop, "index_bind");
                    parsed.static_fields = BoolOr(hop, "static_fields");
                    if (const auto list_it = hop.find("list_next");
                        list_it != hop.end()) {
                        parsed.is_list = true;
                        parsed.list_next = ParseNumber(*list_it);
                        parsed.list_node_at = numero_o_cero(hop, "list_node_at");
                    }
                    point.hops.push_back(parsed);
                    point.chain.push_back(parsed.offset);
                    first = false;
                    continue;
                }
                if (!hop.is_string()) {
                    first = false;
                    continue;
                }
                ParseAddressToken(hop.get_ref<const std::string&>(), point, first);
                if (!first && !point.chain.empty()) {
                    ChainHop parsed;
                    if (point.chain.back() == StaticFieldsToken) {
                        parsed.static_fields = true;
                    } else {
                        parsed.offset = point.chain.back();
                    }
                    point.hops.push_back(parsed);
                }
                first = false;
            }
        } else if (const auto addr_it = def.find("addr");
                   addr_it != def.end() && addr_it->is_string()) {
            ParseAddressToken(addr_it->get_ref<const std::string&>(), point, true);
        }
        point.class_name = StringOr(def, "class_name");
        if (!point.class_name.empty() && point.chain.empty()) {
            point.chain.push_back(0);
        }
        if (const auto ts_it = def.find("text_scan");
            ts_it != def.end() && ts_it->is_object()) {
            const auto& ts = *ts_it;
            if (const auto any_it = ts.find("any");
                any_it != ts.end() && any_it->is_array()) {
                // r146 (05-5): candidatos sin tope de cuenta ni
                // de largo alimentaban el escaneo del heap
                // (256 MiB de palabras) y su autómata; un
                // manifiesto artesanal retenía megas de
                // candidatos. Cotas defensivas nuevas.
                size_t candidate_bytes = 0;
                for (const auto& c : *any_it) {
                    if (point.text_scan.candidates.size() >= 1024 ||
                        candidate_bytes >= 65536) {
                        break;
                    }
                    if (c.is_string()) {
                        const auto& text =
                            c.get_ref<const std::string&>();
                        if (text.size() > 1024 ||
                            candidate_bytes + text.size() > 65536) {
                            continue;
                        }
                        candidate_bytes += text.size();
                        point.text_scan.candidates.push_back(text);
                    }
                }
            }
            point.text_scan.offset = numero_o_cero(ts, "offset");
            if (point.chain.empty()) {
                point.chain.push_back(0);
            }
        }
        if (const auto find_it = def.find("find"); find_it != def.end()) {
            // A scanned address stands in for the chain's first hop, so a package can point at
            // code or data it located by shape rather than by a written-down address.
            point.find = ParsePattern(*find_it);
            if (point.chain.empty()) {
                point.chain.push_back(0);
            }
        }
        if (point.chain.empty()) {
            continue;
        }
        if (const auto offset_it = def.find("offset"); offset_it != def.end()) {
            point.offset = ParseNumber(*offset_it); // r156 (05-2)
        }
        manifest.points.emplace(name, std::move(point));
    }
}

/// "derived": [{"name", "terms": [[src, factor], ...], "add", "floor"|"round"} or
/// {"name", "hold_last_nonzero": src, "hold_gate": gate}]. An entry replaces an earlier one of
/// the same name, which is how the data file (parsed after the manifest) wins a clash.
void ParseDerived(const nlohmann::json& list, std::vector<DerivedPoint>& out) {
    if (!list.is_array()) {
        return;
    }
    // r124 (05-7): the same-name lookup below was a linear
    // find over `out` per entry -- a manifest of tens of
    // thousands of derived entries (4 MiB of minimal ones)
    // parsed quadratically, as settings did before r111.
    // Index by name once; replacement keeps its slot, as
    // the find did (the data file wins a clash in place).
    // r145 (05-9): sin tope de cuenta ni de términos/fuentes por
    // entrada, decenas de miles de derived se evaluaban por tick;
    // mismo orden que flags/actions. Reemplazar por nombre no crece.
    constexpr size_t kMaxDerived = 4096;
    constexpr size_t kMaxDerivedTerms = 4096;
    std::unordered_map<std::string, size_t> by_name;
    by_name.reserve(std::min(out.size() + list.size(), kMaxDerived));
    for (size_t i = 0; i < out.size(); ++i) {
        by_name.emplace(out[i].name, i);
    }
    const auto number = [](const nlohmann::json& v, f64 fallback) {
        // r119 (05-8): 1e999/overflow read as inf factor/add;
        // publish() then dropped the value silently. A
        // non-finite constant is the fallback, as elsewhere.
        if (!v.is_number()) {
            return fallback;
        }
        const f64 n = v.get<f64>();
        return std::isfinite(n) ? n : fallback;
    };
    for (const auto& d : list) {
        // r154 (05-5): «name» se buscaba tres veces por entrada
        // (contains + dos at) y en cada término objeto «point»
        // tres y «factor» dos (hasta 4.096 derivados x 4.096
        // términos). Un find por clave, mismo veredicto.
        if (!d.is_object()) {
            continue;
        }
        const auto name_it = d.find("name");
        if (name_it == d.end() || !name_it->is_string()) {
            continue;
        }
        DerivedPoint entry;
        entry.name = name_it->get<std::string>();
        if (entry.name.empty()) {
            continue;
        }
        if (out.size() >= kMaxDerived && !by_name.contains(entry.name)) {
            break;
        }
        // r156 (05-4): el resto de derived (terms/add/floor/
        // round/hold/any_eq/select/cmp/nonzero/countdown/
        // expr) buscaba cada clave dos o tres veces por
        // entrada (hasta 4.096) y get<f64> dos veces por
        // operando; un find y un get, mismo veredicto.
        if (const auto terms_it = d.find("terms");
            terms_it != d.end() && terms_it->is_array()) {
            for (const auto& t : *terms_it) {
                if (entry.terms.size() >= kMaxDerivedTerms) {
                    break;
                }
                if (t.is_string()) {
                    entry.terms.emplace_back(t.get<std::string>(), 1.0);
                } else if (t.is_array() && !t.empty() && t[0].is_string()) {
                    entry.terms.emplace_back(t[0].get<std::string>(),
                                             t.size() > 1 ? number(t[1], 1.0) : 1.0);
                } else if (t.is_object()) {
                    const auto point_it = t.find("point");
                    const std::string src =
                        point_it != t.end() && point_it->is_string()
                            ? point_it->get<std::string>()
                            : std::string{};
                    const auto factor_it = t.find("factor");
                    const f64 factor =
                        factor_it != t.end() ? number(*factor_it, 1.0) : 1.0;
                    if (!src.empty()) {
                        entry.terms.emplace_back(src, factor);
                    }
                }
            }
        }
        if (const auto add_it = d.find("add"); add_it != d.end()) {
            entry.add = number(*add_it, 0.0);
        }
        const auto bool_o_falso = [&d](const char* key) {
            const auto it = d.find(key);
            return it != d.end() && it->is_boolean() && it->get<bool>();
        };
        entry.floor = bool_o_falso("floor");
        entry.round = bool_o_falso("round");
        if (const auto hold_it = d.find("hold_last_nonzero");
            hold_it != d.end() && hold_it->is_string()) {
            entry.hold_last_nonzero = hold_it->get<std::string>();
        }
        if (const auto gate_it = d.find("hold_gate");
            gate_it != d.end() && gate_it->is_string()) {
            entry.hold_gate = gate_it->get<std::string>();
        }
        if (const auto any_it = d.find("any_eq");
            any_it != d.end() && any_it->is_object()) {
            const auto& a = *any_it;
            entry.any_eq_array = StringOr(a, "array"); // r119 (05-2): value<string> threw the package away
            const auto numero_o_cero = [](const nlohmann::json& j, const char* key) {
                const auto it = j.find(key);
                return it == j.end() ? s64{0} : ParseNumber(*it);
            };
            // r227 (05-2): count sin tope, gemelo del grave
            // r226 en slot_write; el bucle paraba al primer
            // elemento ausente, pero el producto derived x
            // count escaneaba millones de claves por tick.
            // Tope PnrtMaxCount+1, no PnrtMaxCount: un count
            // mayor que el array sigue siendo "falta" (el
            // elemento 4096 no existe), como hasta ahora.
            entry.any_eq_count = std::min(numero_o_cero(a, "count"), PnrtMaxCount + 1);
            entry.any_eq_value = numero_o_cero(a, "value");
        }
        if (const auto select_it = d.find("select");
            select_it != d.end() && select_it->is_string()) {
            entry.select = select_it->get<std::string>();
            entry.select_then = StringOr(d, "then"); // r119 (05-2)
            entry.select_else = StringOr(d, "else");
        }
        // "cmp": "eq"|"ne"|"ge"|"gt"|"le"|"lt" with "a"/"b", each either a JSON number (a
        // constant) or a string (a published name).
        if (const auto cmp_it = d.find("cmp");
            cmp_it != d.end() && cmp_it->is_string()) {
            entry.cmp_op = cmp_it->get<std::string>();
            const auto parse_operand = [](const nlohmann::json& v) {
                DerivedPoint::CmpOperand op;
                if (v.is_number()) {
                    const f64 n = v.get<f64>(); // r119 (05-8)
                    if (std::isfinite(n)) {
                        op.is_const = true;
                        op.const_value = n;
                    }
                } else if (v.is_string()) {
                    op.name = v.get<std::string>();
                }
                return op;
            };
            const auto operando = [&d, &parse_operand](const char* key) {
                const auto it = d.find(key);
                return it == d.end() ? DerivedPoint::CmpOperand{}
                                     : parse_operand(*it);
            };
            entry.cmp_a = operando("a");
            entry.cmp_b = operando("b");
        }
        // "all_nonzero"/"any_nonzero": [<published name>, ...].
        const auto all_it = d.find("all_nonzero");
        const auto any_nz_it = d.find("any_nonzero");
        if (all_it != d.end() && all_it->is_array()) {
            entry.nonzero_require_all = true;
            for (const auto& s : *all_it) {
                if (s.is_string() &&
                    entry.nonzero_sources.size() < kMaxDerivedTerms) {
                    entry.nonzero_sources.push_back(s.get<std::string>());
                }
            }
        } else if (any_nz_it != d.end() && any_nz_it->is_array()) {
            entry.nonzero_require_all = false;
            for (const auto& s : *any_nz_it) {
                if (s.is_string() &&
                    entry.nonzero_sources.size() < kMaxDerivedTerms) {
                    entry.nonzero_sources.push_back(s.get<std::string>());
                }
            }
        }
        // Runtime 16: "countdown": <target name or constant>, "now": <name> (default
        // "@clock.epoch") -> max(0, target - now).
        if (const auto cd_it = d.find("countdown"); cd_it != d.end()) {
            const auto& t = *cd_it;
            if (t.is_number()) {
                const f64 n = t.get<f64>(); // r119 (05-8)
                if (std::isfinite(n)) {
                    entry.countdown_target.is_const = true;
                    entry.countdown_target.const_value = n;
                }
            } else if (t.is_string()) {
                entry.countdown_target.name = t.get<std::string>();
            }
            if (t.is_number() || t.is_string()) {
                const auto now = StringOr(d, "now");
                entry.countdown_now = now.empty() ? std::string{"@clock.epoch"} : now;
            }
        }
        // Runtime 17: "expr": "<expression>" (mod_expr.h), compiled once here. A compile error is
        // logged and the value publishes 0.
        if (const auto expr_it = d.find("expr");
            expr_it != d.end() && expr_it->is_string()) {
            entry.expr = expr_it->get<std::string>();
            entry.expr_program = CompileExpr(entry.expr);
            if (!entry.expr_program->Ok()) {
                LOG_WARNING(Core, "DSMod: derived '{}': expr \"{}\": {} (publishes 0)",
                            BoundedTextForLog(entry.name), BoundedTextForLog(entry.expr),
                            BoundedTextForLog(entry.expr_program->error)); // r119 (05-9)
            }
        }
        if (const auto same = by_name.find(entry.name); same != by_name.end()) {
            out[same->second] = std::move(entry);
        } else {
            by_name.emplace(entry.name, out.size());
            out.push_back(std::move(entry));
        }
    }
}

/// "name" or "!name" -> a gate on a published value.
// r160 (05-9): el valor ya hallado, para que quien ya
// buscó la clave (anim/bind) no la re-busque con at().
PointGate ParseGateValue(const nlohmann::json& value) {
    PointGate gate;
    if (!value.is_string()) {
        return gate;
    }
    std::string_view text = value.get_ref<const std::string&>();
    if (!text.empty() && text.front() == '!') {
        gate.negate = true;
        text.remove_prefix(1);
    }
    gate.point.assign(text);
    return gate;
}

PointGate ParseGate(const nlohmann::json& j, const char* key) {
    // r154 (05-6): contains + dos at por gate y erase(begin)
    // desplazaba la cadena entera (un nombre de megas) tras
    // copiarla. Un find y asignar la vista sin el «!».
    const auto it = j.find(key);
    return it == j.end() ? PointGate{} : ParseGateValue(*it);
}

/// A drag-to-scroll region: page "scrolls" entry or a widget's inline "scroll" object.
std::optional<ScrollRegion> ParseScrollRegion(const nlohmann::json& j) {
    // r156 (05-5): id/rect/axes/rect_alt se buscaban dos o
    // tres veces (rect otra por componente) y axes se
    // copiaba entero para compararlo con tres nombres
    // cortos; un find por clave y vista, mismo veredicto.
    const auto id_it = j.find("id");
    const auto rect_it = j.find("rect");
    if (!j.is_object() || id_it == j.end() || !id_it->is_string() ||
        rect_it == j.end() || !rect_it->is_array() || rect_it->size() != 4) {
        LOG_WARNING(Core, "DSMod: scroll region needs a string \"id\" and a 4-number \"rect\"");
        return std::nullopt;
    }
    ScrollRegion r;
    r.id = id_it->get<std::string>();
    for (size_t i = 0; i < 4; ++i) {
        r.rect[i] = static_cast<s32>(std::clamp<s64>(ParseNumber((*rect_it)[i]), -PnrtMaxCoordinate, PnrtMaxCoordinate)); // PNRT: capped
    }
    r.count_bind = StringOr(j, "count_bind"); // r119 (05-3): value<T> threw the package away
    r.row_h = ParseBoundedField(j, "row_h", 0, 0, PnrtMaxField); // r55: capado al leer
    r.cols = ParseBoundedField(j, "cols", 1, 1, 65536); // r55
    r.pad = ParseBoundedField(j, "pad", 0, -4096, PnrtMaxField); // r55
    r.show = ParseGate(j, "show_bind");
    r.reset_bind = StringOr(j, "reset_bind"); // r119 (05-3)
    r.follow_bind = StringOr(j, "follow_bind");
    r.follow_open = BoolOr(j, "follow_open", false);
    r.fling = BoolOr(j, "fling", true);
    r.friction = std::clamp(ParseFiniteFloatField(j, "friction", 0.135f), 0.0001f, 0.99f); // r118 (05-5)
    r.bar_src = StringOr(j, "bar_src");
    r.bar_track_src = StringOr(j, "bar_track_src");
    r.bar_color = ParseColor(j, "bar", 0);
    r.bar_track = ParseColor(j, "bar_track", 0);
    r.bar_w = ParseBoundedField(j, "bar_w", 6, 1, 8192); // r55
    // Two-axis scrolling (runtime 22); every key optional.
    if (const auto axes_it = j.find("axes"); axes_it != j.end()) {
        const std::string_view axes =
            axes_it->is_string()
                ? std::string_view{axes_it->get_ref<const std::string&>()}
                : std::string_view{};
        if (axes == "x") {
            r.axes = ScrollRegion::AxisX;
        } else if (axes == "xy" || axes == "yx") {
            r.axes = ScrollRegion::AxisX | ScrollRegion::AxisY;
        } else if (axes != "y") {
            LOG_WARNING(Core, "DSMod: scroll region '{}': \"axes\" must be \"x\", \"y\" or \"xy\"; using y",
                        BoundedTextForLog(r.id)); // r119 (05-9)
        }
    }
    r.lock_axis = BoolOr(j, "lock_axis", false); // r119 (05-3)
    r.content_w = ParseBoundedField(j, "content_w", 0, 0, PnrtMaxField); // r55
    r.content_h = ParseBoundedField(j, "content_h", 0, 0, PnrtMaxField); // r55
    r.content_w_bind = StringOr(j, "content_w_bind"); // r119 (05-3)
    r.content_h_bind = StringOr(j, "content_h_bind");
    // "rect_alt" (runtime 25): this region's rect while canvas_alt is the active canvas
    // (ModRuntime::ApplyCanvasVariant). Absent = keeps `rect` on both. Same parsing and same
    // malformed handling as a widget's "rect_alt" above: anything but a 4-number array leaves it
    // unset rather than erroring the whole region out.
    if (const auto alt_it = j.find("rect_alt");
        alt_it != j.end() && alt_it->is_array() && alt_it->size() == 4) {
        std::array<s32, 4> alt{};
        for (size_t i = 0; i < 4; ++i) {
            alt[i] = ParseCoordinate((*alt_it)[i]);
        }
        r.rect_alt = alt;
    }
    if (r.rect[2] <= 0 || r.rect[3] <= 0) {
        LOG_WARNING(Core, "DSMod: scroll region '{}' has an empty rect", BoundedTextForLog(r.id));
    }
    return r;
}

/// "keep_min"/"keep_max": a number, or (repeat templates) "{i}", "{i}+N", "{i}-N" -- the value is
/// then the offset from the element index and `follows_index` is set.
s64 ParseKeepBound(const nlohmann::json& v, bool& follows_index) {
    follows_index = false;
    if (v.is_string()) {
        // r154 (05-7): copia entera, erase de espacios
        // desplazando y dos substr más, por bound. Una sola
        // cadena sin espacios construida en una pasada; el
        // resto es su vista y ParseNumber lee la misma
        // cadena de antes (con el «+» ya quitado si lo hay).
        const std::string& raw = v.get_ref<const std::string&>();
        std::string text;
        text.reserve(raw.size());
        for (const char c : raw) {
            if (c != ' ') {
                text.push_back(c);
            }
        }
        if (text.starts_with("{i}")) {
            follows_index = true;
            std::string_view rest{text};
            rest.remove_prefix(3);
            if (rest.empty()) {
                return 0;
            }
            if (rest.front() == '+') {
                rest.remove_prefix(1);
            }
            return ParseNumber(nlohmann::json(std::string{rest}), 0);
        }
        return ParseNumber(v, 0);
    }
    // r118 (05-2): get<long long> on 1e300 was UB and on a
    // bool/object threw the whole package away.
    return NumberToS64Clamped(v);
}

/// "light" / "click" / ... (also false / "none" = off); nullopt for anything else.
std::optional<HapticStrength> ParseHapticStrength(const nlohmann::json& v) {
    if (v.is_boolean()) {
        return v.get<bool>() ? HapticStrength::Light : HapticStrength::Off;
    }
    if (!v.is_string()) {
        return std::nullopt;
    }
    // r154 (05-8): get<std::string> copiaba el valor entero
    // (de megas en un manifiesto artesanal) para compararlo
    // con nombres cortos, en haptic y en easing; y easing /
    // haptic-override buscaban la clave dos y tres veces.
    const std::string& text = v.get_ref<const std::string&>();
    for (size_t i = 0; i < HapticStrengthNames.size(); ++i) {
        if (text == HapticStrengthNames[i]) {
            return static_cast<HapticStrength>(i);
        }
    }
    if (text == "none") {
        return HapticStrength::Off;
    }
    if (text == "tick") {
        return HapticStrength::Light;
    }
    if (text == "strong") {
        return HapticStrength::Heavy;
    }
    return std::nullopt;
}

/// A widget's / action's "haptic" key: -1 when absent (or not understood).
HapticOverride ParseHapticOverride(const nlohmann::json& j) {
    const auto it = j.find("haptic"); // r154 (05-8)
    if (it == j.end()) {
        return -1;
    }
    if (const auto strength = ParseHapticStrength(*it)) {
        return static_cast<HapticOverride>(*strength);
    }
    LOG_WARNING(Core, "DSMod: haptic '{}' not understood (off/light/click/confirm/heavy/reject)",
                BoundedJsonForLog(*it)); // r117 (05-4)
    return -1;
}

Easing ParseEasing(const nlohmann::json& j, const char* key, Easing fallback) {
    const auto it = j.find(key); // r154 (05-8)
    if (it == j.end() || !it->is_string()) {
        return fallback;
    }
    const std::string& text = it->get_ref<const std::string&>();
    if (text == "linear") {
        return Easing::Linear;
    }
    if (text == "ease_in") {
        return Easing::EaseIn;
    }
    if (text == "ease_out") {
        return Easing::EaseOut;
    }
    if (text == "ease_in_out") {
        return Easing::EaseInOut;
    }
    LOG_WARNING(Core, "DSMod: easing '{}' not understood (linear/ease_in/ease_out/ease_in_out)",
                BoundedTextForLog(text)); // r119 (05-9)
    return fallback;
}

/// "haptics": {...} (or true / false).
void ParseHaptics(const nlohmann::json& j, HapticsConfig& out) {
    if (j.is_boolean()) {
        out.enabled = j.get<bool>();
        return;
    }
    if (!j.is_object()) {
        return;
    }
    // r157 (05-1): contains+at por clave (enabled tres
    // veces, cada kind tres); un find por clave.
    const auto enabled_it = j.find("enabled");
    out.enabled = enabled_it == j.end() || !enabled_it->is_boolean() ||
                  enabled_it->get<bool>();
    if (const auto it = j.find("respect_system");
        it != j.end() && it->is_boolean()) {
        out.respect_system = it->get<bool>();
    }
    for (size_t k = 0; k < HapticKindNames.size(); ++k) {
        const auto it = j.find(HapticKindNames[k]);
        if (it == j.end()) {
            continue;
        }
        if (const auto strength = ParseHapticStrength(*it)) {
            out.strength[k] = *strength;
        } else {
            LOG_WARNING(Core, "DSMod: haptics.{} '{}' not understood", HapticKindNames[k],
                        BoundedJsonForLog(*it)); // r117 (05-4)
        }
    }
}

/// Manifest "nav" (runtime 17) and "haptics": {"nav": ...}. Absent = on for a package written for
/// runtime 17 or later (min_runtime >= 17), off for an older one so a published package keeps its
/// behaviour; "nav": true or an object (without "enabled": false) turns it on for any package.
/// (A min_runtime >= 17 given only in package.json is applied by the loader: NavDefaultOn.)
void ParseNav(const nlohmann::json& json, NavConfig& out) {
    out = NavConfig{};
    out.enabled = NavDefaultOn(&json, nullptr);
    // r157 (05-1): haptics/nav se buscaban hasta cinco
    // veces; un find por clave.
    if (const auto haptics_it = json.find("haptics");
        haptics_it != json.end() && haptics_it->is_object()) {
        if (const auto nav_haptic_it = haptics_it->find("nav");
            nav_haptic_it != haptics_it->end()) {
            if (const auto strength = ParseHapticStrength(*nav_haptic_it)) {
                out.haptic = static_cast<s8>(*strength);
            }
        }
    }
    const auto nav_it = json.find("nav");
    if (nav_it == json.end()) {
        return;
    }
    const auto& j = *nav_it;
    if (j.is_boolean()) {
        out.enabled = j.get<bool>();
        return;
    }
    if (!j.is_object()) {
        LOG_WARNING(Core, "DSMod: \"nav\" must be an object or a boolean");
        return;
    }
    out.enabled = true; // an explicit "nav" object opts in, whatever the package's min_runtime
    if (const auto it = j.find("enabled");
        it != j.end() && it->is_boolean()) {
        out.enabled = it->get<bool>();
    }
    if (const auto it = j.find("toggle");
        it != j.end() && it->is_string()) {
        // r157 (05-2): toggle se copiaba entero (artesanal,
        // de megas) antes de juzgar el acorde y otra vez si
        // valía; referencia y copia solo al quedarse.
        const std::string& text = it->get_ref<const std::string&>();
        if (const auto mask = Nav::ParseChord(text)) {
            out.toggle = text;
            out.toggle_mask = *mask;
        } else {
            LOG_WARNING(Core,
                        "DSMod: nav.toggle '{}' is not a chord of two or more buttons; using {}",
                        BoundedTextForLog(text), Nav::DefaultToggle); // r119 (05-9)
        }
    }
    out.color = ParseColor(j, "color", out.color);
    if (const auto it = j.find("frame");
        it != j.end() && it->is_number()) {
        out.frame = static_cast<s32>(std::clamp(it->get<f64>(), -1.0, 64.0));
    }
    if (const auto it = j.find("src");
        it != j.end() && it->is_string()) {
        out.src = it->get<std::string>();
    }
    if (const auto it = j.find("haptic"); it != j.end()) {
        if (const auto strength = ParseHapticStrength(*it)) {
            out.haptic = static_cast<s8>(*strength);
        }
    }
}

/// Runtime 16: image transforms and fills ("rotate", "rotate_bind", "pivot", "scale_bind",
/// "tint", "tint_bind", "tint_colors", "fill", "slice", "fill_dir", Bar "image"). Every key is
/// optional and its absence leaves the widget exactly as before runtime 16.
void ParseImageStyleKeys(const nlohmann::json& w, Widget& widget) {
    const auto number = [](const nlohmann::json& v) {
        return v.is_number() ? v.get<f64>() : static_cast<f64>(ParseNumber(v));
    };
    // r157 (05-3): contains+at por clave y widget; un find.
    if (const auto it = w.find("rotate");
        it != w.end() && it->is_number()) {
        const f64 deg = it->get<f64>();
        widget.rotate = std::isfinite(deg) ? static_cast<float>(std::fmod(deg, 360.0)) : 0.0f;
    }
    widget.rotate_bind = StringOr(w, "rotate_bind");
    widget.scale_bind = StringOr(w, "scale_bind");
    if (const auto it = w.find("pivot");
        it != w.end() && it->is_array() && it->size() == 2) {
        const f64 px = number((*it)[0]), py = number((*it)[1]);
        // r118 (05-5): finite as double is not finite as
        // float -- 1e300 entered as an inf pivot.
        const float fx = static_cast<float>(px), fy = static_cast<float>(py);
        if (std::isfinite(fx) && std::isfinite(fy)) {
            widget.pivot = {fx, fy};
            widget.has_pivot = true;
        }
    }
    if (const auto it = w.find("tint"); it != w.end()) {
        widget.tint = ParseColorValue(*it, 0xFFFFFFFFu); // r157 (05-3)
        widget.has_tint = true;
    }
    widget.tint_bind = StringOr(w, "tint_bind");
    if (const auto it = w.find("tint_colors");
        it != w.end() && it->is_array()) {
        for (const auto& c : *it) {
            // r157 (05-4): cada entrada se copiaba entera a
            // un objeto envoltorio (copia profunda de una
            // entrada artesanal) para que ParseColor la
            // buscara otra vez; el valor, como color_map.
            widget.tint_colors.push_back(ParseColorValue(c, 0xFFFFFFFFu));
        }
    }
    if (const auto it = w.find("fill");
        it != w.end() && it->is_string()) {
        // r157 (05-5): fill/fill_dir se copiaban enteros
        // por widget para compararlos con tres literales.
        const std::string& fill = it->get_ref<const std::string&>();
        if (fill == "tile") {
            widget.fill = ImageFill::Tile;
        } else if (fill == "slice") {
            widget.fill = ImageFill::Slice;
        } else if (fill != "stretch") {
            LOG_WARNING(Core, "DSMod: widget '{}': fill '{}' not understood; stretch",
                        BoundedTextForLog(widget.id), BoundedTextForLog(fill)); // r119 (05-9)
        }
    }
    if (const auto it = w.find("slice");
        it != w.end() && it->is_array() && it->size() == 4) {
        for (size_t i = 0; i < 4; ++i) {
            widget.slice[i] = static_cast<s32>(std::clamp<s64>(ParseNumber((*it)[i]), 0,
                                                               1 << 16));
        }
    }
    if (const auto it = w.find("fill_dir");
        it != w.end() && it->is_string()) {
        const std::string& dir = it->get_ref<const std::string&>(); // r157 (05-5)
        widget.fill_dir = dir == "left"   ? BarFillDir::Left
                          : dir == "up"   ? BarFillDir::Up
                          : dir == "down" ? BarFillDir::Down
                                          : BarFillDir::Right;
    }
    if (widget.type == WidgetType::Bar) {
        if (const auto it = w.find("image");
            it != w.end() && it->is_string()) {
            widget.fill_image = it->get<std::string>();
        }
    }
}

/// Runtime 17: a Chart widget's "samples", "interval_ms", "style", "min" and "max". `index` is the
/// widget's position on its page, naming the ring buffer when the widget has no id.
std::shared_ptr<const ChartSpec> ParseChartSpec(const nlohmann::json& w, const Widget& widget,
                                                const std::string& page_id, size_t index) {
    auto spec = std::make_shared<ChartSpec>();
    spec->key = widget.id.empty() ? page_id + "#" + std::to_string(index) : widget.id;
    // r157 (05-6): contains+at por clave (min/max cinco
    // búsquedas y dos get) y style copiado entero para
    // compararlo con «bar»; un find y referencia.
    if (const auto it = w.find("samples"); it != w.end()) {
        spec->samples = static_cast<u32>(std::clamp<s64>(ParseNumber(*it, 60), 2, 1024));
    }
    if (const auto it = w.find("interval_ms"); it != w.end()) {
        spec->interval_ms =
            static_cast<u32>(std::clamp<s64>(ParseNumber(*it, 1000), 16, 3600000));
    }
    if (const auto it = w.find("style");
        it != w.end() && it->is_string() &&
        it->get_ref<const std::string&>() == "bar") {
        spec->style = ChartSpec::Style::Bar;
    } else {
        spec->style = ChartSpec::Style::Line;
    }
    for (const auto& [key, has, out] :
         {std::tuple{"min", &spec->has_min, &spec->min}, std::tuple{"max", &spec->has_max, &spec->max}}) {
        if (const auto it = w.find(key);
            it != w.end() && it->is_number()) {
            const f64 value = it->get<f64>();
            if (std::isfinite(value)) {
                *has = true;
                *out = value;
            }
        }
    }
    return spec;
}

/// A widget's "anim" (null when absent or unusable).
std::shared_ptr<const WidgetAnim> ParseWidgetAnim(const nlohmann::json& w) {
    // r157 (05-7): contains+at por clave y widget.
    const auto anim_it = w.find("anim");
    if (anim_it == w.end() || !anim_it->is_object()) {
        return nullptr;
    }
    const auto& a = *anim_it;
    auto anim = std::make_shared<WidgetAnim>();
    // r160 (05-9): bind se buscaba en ParseGate y otra vez
    // con at() para la clave por defecto, por widget animado
    // (8.192 por página); un find. Gate no vacío implica
    // bind cadena no vacía tras el «!», como antes del at().
    const auto bind_it = a.find("bind");
    anim->gate = bind_it == a.end() ? PointGate{} : ParseGateValue(*bind_it);
    if (anim->gate.Empty()) {
        LOG_WARNING(Core, "DSMod: widget anim without a \"bind\" ignored");
        return nullptr;
    }
    if (const auto it = a.find("group");
        it != a.end() && it->is_string()) {
        anim->key = it->get<std::string>();
    } else {
        anim->key.assign(bind_it->get_ref<const std::string&>()); // r160 (05-9)
    }
    // r157 (05-7): from se copiaba entero para compararlo
    // con cinco literales; vista sobre el original.
    const auto from_it = a.find("from");
    const std::string_view from =
        from_it != a.end() && from_it->is_string()
            ? std::string_view{from_it->get_ref<const std::string&>()}
            : std::string_view{"right"};
    if (from == "left") {
        anim->from = WidgetAnim::From::Left;
    } else if (from == "top") {
        anim->from = WidgetAnim::From::Top;
    } else if (from == "bottom") {
        anim->from = WidgetAnim::From::Bottom;
    } else if (from == "fade") {
        anim->from = WidgetAnim::From::Fade;
    } else if (from.starts_with("widget:")) {
        // The group grows out of / shrinks into a named widget's rect instead of sliding in
        // from a box edge.
        anim->from = WidgetAnim::From::Widget;
        anim->origin_widget.assign(from.substr(7));
        if (anim->origin_widget.empty()) {
            LOG_WARNING(Core, "DSMod: anim from 'widget:' needs an id after the colon");
        }
    } else if (from != "right") {
        LOG_WARNING(Core,
                    "DSMod: anim from '{}' not understood (right/left/top/bottom/fade/widget:<id>)",
                    BoundedTextForLog(from)); // r119 (05-9)
    }
    if (const auto it = a.find("ms");
        it != a.end() && it->is_number()) {
        anim->ms = static_cast<u32>(std::clamp(it->get<f64>(), 0.0, 5000.0));
    }
    anim->easing = ParseEasing(a, "easing", Easing::EaseOut);
    if (const auto it = a.find("box");
        it != a.end() && it->is_array() && it->size() == 4) {
        for (size_t i = 0; i < 4; ++i) {
            // r84: cast s32 sin capar (gemelo r55): 2^32+5 envolvia a un box de 5 px
            anim->box[i] = static_cast<s32>(std::clamp<s64>(ParseNumber((*it)[i]),
                                                            -PnrtMaxCoordinate, PnrtMaxCoordinate));
        }
        anim->has_box = anim->box[2] > 0 && anim->box[3] > 0;
    }
    return anim;
}

/// One branch of a "page_binds" entry ("when_equal" / "when_not_equal"): the same transition keys
/// a `{"kind": "page", ...}` action takes, duplicated rather than shared with that parsing
/// block so this stays a small, anchored addition.
void ParsePageBindTarget(const nlohmann::json& t, PageBindTarget& out) {
    out.page = StringOr(t, "page"); // r119 (05-3)
    if (const auto it = t.find("transition");
        it != t.end() && it->is_string()) {
        // r157 (05-8): transition copiado entero para
        // compararlo con seis literales; referencia.
        const std::string& tr = it->get_ref<const std::string&>();
        if (tr == "slide_up") {
            out.transition = PageTransition::SlideUp;
        } else if (tr == "slide_down") {
            out.transition = PageTransition::SlideDown;
        } else if (tr == "grow") {
            out.transition = PageTransition::Grow;
        } else if (tr == "shrink") {
            out.transition = PageTransition::Shrink;
        } else if (tr == "fade") {
            out.transition = PageTransition::Fade;
        } else if (tr != "none") {
            LOG_WARNING(Core, "DSMod: page_binds transition '{}' not understood", BoundedTextForLog(tr));
        }
    }
    if (const auto it = t.find("duration_ms");
        it != t.end() && it->is_number()) {
        out.duration_ms = static_cast<u32>(std::clamp(it->get<f64>(), 0.0, 2000.0));
    }
    out.easing = ParseEasing(t, "easing", Easing::EaseOut);
    if (const auto it = t.find("shadow");
        it != t.end() && it->is_number()) {
        out.shadow = static_cast<float>(std::clamp(it->get<f64>(), 0.0, 1.0));
    }
    out.origin = StringOr(t, "origin"); // r119 (05-3)
}

/// An action value: integer, float, "$payload" (flagged separately) or "$name".
ActionValue ParseActionValue(const nlohmann::json& v) {
    ActionValue out;
    if (v.is_string()) {
        // r157 (05-8): el texto se copiaba entero y luego
        // otra vez sin el «$» al quedarse; referencia y
        // una sola copia, la retenida.
        const std::string& text = v.get_ref<const std::string&>();
        if (text.size() > 1 && text.front() == '$') {
            out.ref = text.substr(1);
        } else {
            out.value = ParseNumber(v);
        }
    } else if (v.is_boolean()) {
        out.value = v.get<bool>() ? 1 : 0;
    } else if (v.is_number_float()) {
        out.as_float = v.get<f64>();
        // r118 (05-1): 1e300 cast straight to s64 was UB.
        out.value = NumberToS64Clamped(v);
    } else {
        out.value = ParseNumber(v);
    }
    return out;
}

float JsonFloat(const nlohmann::json& j, const char* key, float fallback) {
    // r118 (05-4): 1e300 arrived as inf (overlay/label
    // coordinates, size_world/size_max, group min_zoom):
    // the r117 (05-6) widget fields were judged, these
    // map ones were not. Finite as float, or the default.
    return ParseFiniteFloatField(j, key, fallback);
}

void ParseFloatPair(const nlohmann::json& j, const char* key, float& a, float& b) {
    // r157 (05-9): siete búsquedas de la misma clave.
    if (const auto it = j.find(key);
        it != j.end() && it->is_array() && it->size() == 2 &&
        (*it)[0].is_number() && (*it)[1].is_number()) {
        const float x = static_cast<float>((*it)[0].get<f64>());
        const float y = static_cast<float>((*it)[1].get<f64>());
        if (std::isfinite(x) && std::isfinite(y)) {
            a = x;
            b = y;
        }
    }
}

/// Map widget "groups", "label_style" and tap keys; null when none is present.
std::shared_ptr<const MapWidgetExtras> ParseMapWidgetExtras(const nlohmann::json& w) {
    static constexpr std::array keys{"groups",
                                     "label_style",
                                     "on_map_tap",
                                     "on_marker_tap",
                                     "tap_enabled_bind",
                                     "marker_hit_px",
                                     "marker_tap_groups",
                                     "empty_tap_deselects",
                                     "view_rect_x0_bind",
                                     "view_rect_y0_bind",
                                     "view_rect_x1_bind",
                                     "view_rect_y1_bind",
                                     "view_rect_pad",
                                     "image_bind",
                                     "marker_rotate_bind",
                                     "view_rotate_bind",
                                     "marker_tint",
                                     "overlays"};
    if (std::ranges::none_of(keys, [&](const char* k) { return w.contains(k); })) {
        return nullptr;
    }
    auto extras = std::make_shared<MapWidgetExtras>();
    // r157 (05-10): tras el none_of de las 18 claves,
    // cada una se volvía a buscar con contains+at (y por
    // grupo/overlay hasta 4.096); un find por clave.
    if (const auto groups_it = w.find("groups");
        groups_it != w.end() && groups_it->is_object()) {
        for (const auto& [name, g] : groups_it->items()) {
            // r147 (05-7): sin tope, la firma de redraw
            // recorría todos los grupos por widget y tick.
            if (!g.is_object() || name.size() > 4096 ||
                extras->groups.size() >= 4096) {
                continue;
            }
            MapWidgetExtras::Group group;
            group.show = ParseGate(g, "show_bind");
            group.hide = ParseGate(g, "hide_bind");
            if (const auto hide_it = g.find("hide_in");
                hide_it != g.end() && hide_it->is_array()) {
                for (const auto& v : *hide_it) {
                    if (group.hide_in.size() >= 4096) {
                        break; // r147 (05-7)
                    }
                    group.hide_in.push_back(ParseNumber(v));
                }
                group.hide.negate = false;
            }
            group.opacity = std::clamp(JsonFloat(g, "opacity", 1.0f), 0.0f, 1.0f);
            group.min_zoom = std::max(0.0f, JsonFloat(g, "min_zoom", 0.0f));
            extras->groups[name] = std::move(group);
        }
    }
    if (const auto ls_it = w.find("label_style");
        ls_it != w.end() && ls_it->is_object()) {
        const auto& ls = *ls_it;
        auto& st = extras->label_style;
        st.text_scale = ParseBoundedField(ls, "text_scale", st.text_scale, 0, 1024); // r55
        st.color = ParseColor(ls, "color", st.color);
        st.outline_color = ParseColor(ls, "outline_color", st.outline_color);
        st.outline = ParseBoundedField(ls, "outline", st.outline, 0, 64); // r55
        st.opacity = std::clamp(JsonFloat(ls, "opacity", st.opacity), 0.0f, 1.0f);
        st.avoid_overlap = BoolOr(ls, "avoid_overlap", st.avoid_overlap);
    }
    extras->on_map_tap = StringOr(w, "on_map_tap");
    extras->on_marker_tap = StringOr(w, "on_marker_tap");
    extras->empty_tap_deselects = BoolOr(w, "empty_tap_deselects", true);
    extras->tap_enabled = ParseGate(w, "tap_enabled_bind");
    extras->marker_hit_px = ParseBoundedField(w, "marker_hit_px", 32, 32, 8192); // r55
    // Runtime 14: the bound default view rect (all four binds, or none takes effect).
    static constexpr std::array rect_keys{"view_rect_x0_bind", "view_rect_y0_bind",
                                          "view_rect_x1_bind", "view_rect_y1_bind"};
    for (size_t i = 0; i < rect_keys.size(); ++i) {
        extras->view_rect_binds[i] = StringOr(w, rect_keys[i]);
    }
    extras->view_rect_pad = std::max(0.0f, JsonFloat(w, "view_rect_pad", 0.0f));
    // Runtime 14: a bound base picture and world-space overlays.
    // A bind key must name a published value; a wrong type is skipped with a warning rather
    // than failing the whole manifest.
    const auto bind_name = [&w](const char* key) -> std::string {
        const auto it = w.find(key); // r157 (05-10)
        if (it == w.end()) {
            return {};
        }
        if (!it->is_string()) {
            LOG_WARNING(Core, "DSMod: map widget {} must be a name; ignored", key);
            return {};
        }
        return it->get<std::string>();
    };
    extras->image_bind = bind_name("image_bind");
    extras->marker_rotate_bind = bind_name("marker_rotate_bind");
    extras->view_rotate_bind = bind_name("view_rotate_bind"); // runtime 22
    extras->marker_tint = ParseColor(w, "marker_tint", 0xFFFFFFFFu);
    if (const auto overlays_it = w.find("overlays");
        overlays_it != w.end() && overlays_it->is_array()) {
        for (const auto& o : *overlays_it) {
            // r147 (05-7): firma y dibujo recorren overlays.
            if (!o.is_object() || extras->overlays.size() >= 4096) {
                continue;
            }
            MapWidgetExtras::Overlay ov;
            ov.src = StringOr(o, "src");
            ov.src_bind = StringOr(o, "src_bind");
            ov.src_detail_bind = StringOr(o, "src_detail_bind");
            ov.mask_bind = StringOr(o, "mask_bind"); // runtime 24
            if (const auto it = o.find("src_hold");
                it != o.end() && it->is_boolean()) {
                ov.src_hold = it->get<bool>(); // runtime 25
            }
            ov.detail_threshold = std::max(1.0f, JsonFloat(o, "detail_threshold", 210.0f));
            ov.x0 = JsonFloat(o, "x0", 0.0f);
            ov.y0 = JsonFloat(o, "y0", 0.0f);
            ov.x1 = JsonFloat(o, "x1", 0.0f);
            ov.y1 = JsonFloat(o, "y1", 0.0f);
            ov.show = ParseGate(o, "show_bind");
            ov.opacity = std::clamp(JsonFloat(o, "opacity", 1.0f), 0.0f, 1.0f);
            if ((ov.src.empty() && ov.src_bind.empty()) || ov.x0 == ov.x1 || ov.y0 == ov.y1) {
                LOG_WARNING(Core,
                            "DSMod: map overlay without src/src_bind or an empty box ignored");
                continue;
            }
            extras->overlays.push_back(std::move(ov));
        }
    }
    if (!extras->HasViewRect() &&
        std::ranges::any_of(extras->view_rect_binds, [](const auto& b) { return !b.empty(); })) {
        LOG_WARNING(Core, "DSMod: map widget has only some view_rect_*_bind keys; the view rect "
                          "needs all four and is ignored");
    }
    if (const auto tap_it = w.find("marker_tap_groups");
        tap_it != w.end() && tap_it->is_array()) {
        for (const auto& g : *tap_it) {
            // r147 (05-5/05-7): tope como las demás tablas.
            if (extras->marker_tap_groups.size() >= 4096) {
                break;
            }
            if (g.is_string() &&
                g.get_ref<const std::string&>().size() <= 4096) {
                extras->marker_tap_groups.push_back(g.get<std::string>());
            }
        }
    }
    return extras;
}

/// One map.areas object -> MapArea entries (emplace: an existing name keeps its entry). Pure;
/// shared by the inline manifest path and the module-provided "map.areas_src" (runtime 12).
void ParseMapAreasInto(const nlohmann::json& areas,
                       std::unordered_map<std::string, MapArea>& out) {
    // r118 (05-6): a malformed area/icon/layer/occluder
    // (non-object entry, mistyped geo/x/structural/gain,
    // a missing "t", a string in a triangle) threw here
    // and discarded the whole package, and 1e300 entered
    // as inf coordinates/boxes/gains. Skip the entry or
    // keep the default, as the neighbouring parsers do.
    if (!areas.is_object()) {
        return;
    }
    // r147 (05-6): ninguna lista de un área tenía tope de
    // cuenta (marcadores, etiquetas, dynamic_markers,
    // capas, categorías, polígonos, tris, camera_rects,
    // overview) ni de longitud de campo. Inline salen de
    // un manifiesto de 4 MiB, pero areas_src es JSON de
    // módulo de hasta 64 MiB: millones de marcadores se
    // recorrían en firma y dibujo por redraw, un polígono
    // de millones de coordenadas costaba filas x aristas
    // al construir su máscara y un campo bind enorme se
    // hasheaba por slot y tick. Topes generosos por área
    // y presupuestos totales de coordenadas/tris; cotas
    // defensivas, no verificadas contra el paquete
    // legítimo mayor: lo que pase se salta, como una
    // entrada malformada.
    constexpr size_t kMaxAreas = 4096;
    constexpr size_t kMaxMarkers = 16384;
    constexpr size_t kMaxLabels = 16384;
    constexpr size_t kMaxDynamicMarkers = 1024;
    constexpr size_t kMaxLayers = 1024;
    constexpr size_t kMaxCategories = 256;
    constexpr size_t kMaxOccluders = 4096;
    constexpr size_t kMaxCameraRects = 16384;
    constexpr size_t kMaxOverviewRegions = 256;
    constexpr size_t kMaxField = 4096;
    constexpr size_t kMaxIconName = 256;
    const auto too_long = [](size_t max, const std::string& s) {
        return s.size() > max;
    };
    const auto finite4 = [](const nlohmann::json& v, std::array<float, 4>& dst) {
        if (!v.is_array() || v.size() != 4) {
            return false;
        }
        std::array<float, 4> tmp{};
        for (size_t i = 0; i < 4; ++i) {
            if (!v[i].is_number()) {
                return false;
            }
            tmp[i] = static_cast<float>(v[i].get<double>());
            if (!std::isfinite(tmp[i])) {
                return false;
            }
        }
        dst = tmp;
        return true;
    };
    const auto finite6 = [](const nlohmann::json& v, std::array<float, 6>& dst) {
        if (!v.is_array() || v.size() != 6) {
            return false;
        }
        std::array<float, 6> tmp{};
        for (size_t i = 0; i < 6; ++i) {
            if (!v[i].is_number()) {
                return false;
            }
            tmp[i] = static_cast<float>(v[i].get<double>());
            if (!std::isfinite(tmp[i])) {
                return false;
            }
        }
        dst = tmp;
        return true;
    };
    for (const auto& [name, area] : areas.items()) {
        if (!area.is_object() || name.size() > kMaxField ||
            (out.size() >= kMaxAreas && !out.contains(name))) {
            continue;
        }
        MapArea entry;
        entry.geo = StringOr(area, "geo");
        entry.image = StringOr(area, "image");
        if (too_long(kMaxField, entry.geo) || too_long(kMaxField, entry.image)) {
            continue;
        }
        size_t tri_budget = 262144;  // overview+occluders+vignettes
        size_t poly_budget = 262144; // coordenadas de polígonos
        entry.no_pin = BoolOr(area, "no_pin");
        entry.follow_pad = ParseFiniteFloatField(area, "follow_pad", entry.follow_pad);
        entry.clamp_view = BoolOr(area, "clamp_view");
        // r158 (05-1): contains+at por clave (overview tres
        // búsquedas, t tres por región, min/max siete por
        // área); un find por clave.
        if (const auto overview_it = area.find("overview_regions");
            overview_it != area.end() && overview_it->is_array()) {
            entry.overview_regions.emplace();
            for (const auto& region : *overview_it) {
                if (!region.is_object() ||
                    entry.overview_regions->size() >= kMaxOverviewRegions) {
                    continue;
                }
                MapArea::OverviewRegion value;
                // r158 (05-1): kind se copiaba entero antes de
                // juzgarlo contra cuatro literales; referencia
                // y copia solo si vale (la que se queda).
                const auto kind_it = region.find("kind");
                const std::string_view kind =
                    kind_it != region.end() && kind_it->is_string()
                        ? std::string_view{kind_it->get_ref<const std::string&>()}
                        : std::string_view{};
                if (kind != "room" && kind != "station" && kind != "transport" &&
                    kind != "zone") {
                    continue;
                }
                value.kind = kind;
                const auto t_it = region.find("t");
                if (t_it == region.end() || !t_it->is_array()) {
                    continue;
                }
                for (const auto& triangle : *t_it) {
                    if (!triangle.is_array() || triangle.size() != 6 ||
                        !std::ranges::all_of(triangle, [](const nlohmann::json& v) {
                            return v.is_number();
                        })) {
                        continue;
                    }
                    const auto points = triangle.get<std::array<float, 6>>();
                    if (tri_budget == 0) {
                        break;
                    }
                    if (std::ranges::all_of(points, [](float v) { return std::isfinite(v); })) {
                        --tri_budget;
                        value.tris.push_back(points);
                    }
                }
                if (!value.tris.empty()) {
                    entry.overview_regions->push_back(std::move(value));
                }
            }
        }
        for (const auto& [key, fx, fy] :
             {std::tuple{"min", &entry.min_x, &entry.min_y},
              std::tuple{"max", &entry.max_x, &entry.max_y}}) {
            if (const auto it = area.find(key);
                it != area.end() && it->is_array() && it->size() == 2 &&
                (*it)[0].is_number() && (*it)[1].is_number()) {
                const float x = static_cast<float>((*it)[0].get<double>());
                const float y = static_cast<float>((*it)[1].get<double>());
                if (std::isfinite(x) && std::isfinite(y)) {
                    *fx = x;
                    *fy = y;
                }
            }
        }
        // r158 (05-2): contains+at por marcador (icons tres,
        // structural/collectible tres, bx/pb/hb dos);
        // un find por clave.
        if (const auto icons_it = area.find("icons");
            icons_it != area.end() && icons_it->is_array()) {
            for (const auto& m : *icons_it) {
                if (!m.is_object() || entry.markers.size() >= kMaxMarkers) {
                    continue;
                }
                MapMarker marker;
                marker.kind = StringOr(m, "k");
                marker.icon = StringOr(m, "i");
                marker.x = ParseFiniteFloatField(m, "x", 0.0f);
                marker.y = ParseFiniteFloatField(m, "y", 0.0f);
                marker.name = StringOr(m, "n");
                marker.vignette = StringOr(m, "v");
                marker.hidden = !marker.vignette.empty(); // hidden until dispel confirmed
                marker.show = ParseGate(m, "show_bind");
                marker.hide = ParseGate(m, "hide_bind");
                marker.group = StringOr(m, "group");
                marker.opacity = std::clamp(JsonFloat(m, "opacity", 1.0f), 0.0f, 1.0f);
                marker.size = ParseBoundedField(m, "size", 0, 0, PnrtMaxField); // r55
                // Explicit per-icon behaviour, in place of the old Door/Blockage/ Adquired
                // string conventions. Unset here, each is computed from `icon` at draw time
                // using that same convention -- see mod_types_map.h's MapMarker.
                if (const auto it = m.find("structural");
                    it != m.end() && it->is_boolean()) {
                    marker.structural = it->get<bool>();
                }
                marker.open_icon = StringOr(m, "open_icon");
                marker.collected_icon = StringOr(m, "collected_icon");
                if (const auto it = m.find("collectible");
                    it != m.end() && it->is_boolean()) {
                    marker.collectible = it->get<bool>();
                }
                std::array<float, 4> box{};
                if (const auto it = m.find("bx"); it != m.end() && finite4(*it, box)) {
                    marker.bx0 = box[0];
                    marker.by0 = box[1];
                    marker.bx1 = box[2];
                    marker.by1 = box[3];
                    marker.has_box = true;
                }
                if (const auto it = m.find("pb"); it != m.end() && finite4(*it, box)) {
                    marker.px0 = box[0];
                    marker.py0 = box[1];
                    marker.px1 = box[2];
                    marker.py1 = box[3];
                    marker.has_pulse_box = true;
                }
                if (const auto it = m.find("hb"); it != m.end() && finite4(*it, box)) {
                    marker.hx0 = box[0];
                    marker.hy0 = box[1];
                    marker.hx1 = box[2];
                    marker.hy1 = box[3];
                    marker.has_hint_box = true;
                }
                if (too_long(kMaxIconName, marker.icon) ||
                    too_long(kMaxIconName, marker.open_icon) ||
                    too_long(kMaxIconName, marker.collected_icon) ||
                    too_long(kMaxField, marker.kind) ||
                    too_long(kMaxField, marker.name) ||
                    too_long(kMaxField, marker.vignette) ||
                    too_long(kMaxField, marker.group) ||
                    too_long(kMaxField, marker.show.point) ||
                    too_long(kMaxField, marker.hide.point)) {
                    continue;
                }
                entry.markers.push_back(std::move(marker));
            }
        }
        // r158 (05-3): contains+at por marcador dinámico
        // (count/hide/bar_max dos, icon_by_kind/frames/pulse
        // tres, range siete); un find por clave.
        if (const auto dyn_it = area.find("dynamic_markers");
            dyn_it != area.end() && dyn_it->is_array()) {
            for (const auto& d : *dyn_it) {
                if (!d.is_object() ||
                    entry.dynamic_markers.size() >= kMaxDynamicMarkers) {
                    continue;
                }
                DynamicMarkerDef dm;
                dm.group = StringOr(d, "group");
                if (const auto it = d.find("count"); it != d.end()) {
                    dm.count = std::min(ParseNumber(*it), PnrtMaxCount); // PNRT: capped
                } else {
                    dm.count = 0;
                }
                dm.x = StringOr(d, "x");
                dm.y = StringOr(d, "y");
                dm.kind = StringOr(d, "kind");
                if (const auto it = d.find("hide_when_kind"); it != d.end()) {
                    dm.has_hide_kind = true;
                    dm.hide_when_kind = ParseNumber(*it);
                }
                if (const auto it = d.find("icon_by_kind");
                    it != d.end() && it->is_object()) {
                    for (const auto& [k, icon] : it->items()) {
                        if (dm.icon_by_kind.size() >= 4096) {
                            break;
                        }
                        if (icon.is_string() &&
                            icon.get_ref<const std::string&>().size() <= kMaxIconName) {
                            dm.icon_by_kind[ParseNumber(nlohmann::json(k))] =
                                icon.get<std::string>();
                        }
                    }
                }
                dm.icon_default = StringOr(d, "icon_default");
                dm.icon = StringOr(d, "icon");
                ParseFloatPair(d, "scale", dm.scale_x, dm.scale_y);
                ParseFloatPair(d, "offset", dm.offset_x, dm.offset_y);
                ParseFloatPair(d, "anchor", dm.anchor_x, dm.anchor_y);
                dm.size = ParseBoundedField(d, "size", 0, 0, PnrtMaxField); // r55
                dm.selected_size = ParseBoundedField(d, "selected_size", 0, 0, PnrtMaxField); // r55
                dm.selected_icon = StringOr(d, "selected_icon");
                dm.selected_icon_size = ParseBoundedField(d, "selected_icon_size", 0, 0, PnrtMaxField); // r55
                dm.opacity = std::clamp(JsonFloat(d, "opacity", 1.0f), 0.0f, 1.0f);
                dm.show = ParseGate(d, "show_bind");
                dm.hide = ParseGate(d, "hide_bind");
                // Runtime 14: per-slot pictures, world size, bar, dim and frame / tint.
                dm.icon_src_bind = StringOr(d, "icon_src_bind");
                dm.size_world = std::max(0.0f, JsonFloat(d, "size_world", 0.0f));
                dm.size_max = std::max(0.0f, JsonFloat(d, "size_max", 0.0f));
                dm.bar_bind = StringOr(d, "bar_bind");
                dm.bar_max_bind = StringOr(d, "bar_max_bind");
                if (const auto it = d.find("bar_max"); it != d.end()) {
                    dm.bar_max = ParseNumber(*it);
                } else {
                    dm.bar_max = 100;
                }
                dm.bar_color = ParseColor(d, "bar_color", dm.bar_color);
                dm.bar_bg = ParseColor(d, "bar_bg", dm.bar_bg);
                dm.bar_h = ParseBoundedField(d, "bar_h", 0, 0, PnrtMaxField); // r55
                dm.dim_bind = StringOr(d, "dim_bind");
                dm.frame_color_bind = StringOr(d, "frame_color_bind");
                dm.frame_px = ParseBoundedField(d, "frame_px", 0, 0, 8192); // r55
                dm.tint_bind = StringOr(d, "tint_bind");
                // Time-animated markers (runtime 22).
                if (const auto it = d.find("frames");
                    it != d.end() && it->is_array()) {
                    for (const auto& f : *it) {
                        if (f.is_string() && !f.get_ref<const std::string&>().empty() &&
                            f.get_ref<const std::string&>().size() <= kMaxField &&
                            dm.frames.size() < 256) {
                            dm.frames.push_back(f.get<std::string>());
                        }
                    }
                }
                dm.frame_ms = ParseBoundedField(d, "frame_ms", 100, 1, 60000); // r55: el clamp iba tras el cast
                if (const auto pulse_it = d.find("pulse");
                    pulse_it != d.end() && pulse_it->is_object()) {
                    const auto& p = *pulse_it;
                    dm.pulse.period_ms = ParseBoundedField(p, "period_ms", 1000, 1, 60000); // r55
                    const auto range = [&p](const char* key, float& lo, float& hi) {
                        if (const auto it = p.find(key);
                            it != p.end() && it->is_array() && it->size() == 2 &&
                            (*it)[0].is_number() && (*it)[1].is_number()) {
                            lo = std::clamp((*it)[0].get<float>(), 0.0f, 8.0f);
                            hi = std::clamp((*it)[1].get<float>(), 0.0f, 8.0f);
                        }
                    };
                    range("alpha", dm.pulse.alpha_lo, dm.pulse.alpha_hi);
                    range("scale", dm.pulse.scale_lo, dm.pulse.scale_hi);
                    // r158 (05-3): mode copiado entero para un
                    // literal; referencia (ausente/no cadena es
                    // «breathe», tampoco «grow»).
                    dm.pulse.grow = false;
                    if (const auto it = p.find("mode");
                        it != p.end() && it->is_string()) {
                        dm.pulse.grow =
                            it->get_ref<const std::string&>() == "grow";
                    }
                }
                if (too_long(kMaxField, dm.group) || too_long(kMaxField, dm.x) ||
                    too_long(kMaxField, dm.y) || too_long(kMaxField, dm.kind) ||
                    too_long(kMaxIconName, dm.icon) ||
                    too_long(kMaxIconName, dm.icon_default) ||
                    too_long(kMaxIconName, dm.selected_icon) ||
                    too_long(kMaxField, dm.icon_src_bind) ||
                    too_long(kMaxField, dm.bar_bind) ||
                    too_long(kMaxField, dm.bar_max_bind) ||
                    too_long(kMaxField, dm.dim_bind) ||
                    too_long(kMaxField, dm.frame_color_bind) ||
                    too_long(kMaxField, dm.tint_bind) ||
                    too_long(kMaxField, dm.show.point) ||
                    too_long(kMaxField, dm.hide.point)) {
                    continue;
                }
                if (dm.count > 0 && !dm.x.empty() && !dm.y.empty()) {
                    entry.dynamic_markers.push_back(std::move(dm));
                } else {
                    LOG_WARNING(Core,
                                "DSMod: area '{}': dynamic_markers entry without "
                                "count/x/y ignored",
                                BoundedTextForLog(name)); // r178 (05-3)
                }
            }
        }
        // r158 (05-4): contains+at por etiqueta (text/
        // text_src tres, color/outline dos y ParseColor
        // re-buscaba la clave); un find y el valor.
        if (const auto labels_it = area.find("labels");
            labels_it != area.end() && labels_it->is_array()) {
            for (const auto& l : *labels_it) {
                if (!l.is_object() || entry.labels.size() >= kMaxLabels) {
                    continue;
                }
                MapLabel label;
                if (const auto it = l.find("text");
                    it != l.end() && it->is_string()) {
                    label.text = it->get_ref<const std::string&>();
                }
                if (const auto it = l.find("text_src");
                    it != l.end() && it->is_string()) {
                    label.text_src = it->get_ref<const std::string&>();
                }
                label.x = JsonFloat(l, "x", 0.0f);
                label.y = JsonFloat(l, "y", 0.0f);
                label.show = ParseGate(l, "show_bind");
                label.hide = ParseGate(l, "hide_bind");
                label.group = StringOr(l, "group");
                label.opacity = std::clamp(JsonFloat(l, "opacity", 1.0f), 0.0f, 1.0f);
                label.text_scale = ParseBoundedField(l, "text_scale", 0, 0, 1024); // r55
                if (const auto it = l.find("color"); it != l.end()) {
                    label.color = ParseColorValue(*it, 0xFFFFFFFFu);
                }
                if (const auto it = l.find("outline_color"); it != l.end()) {
                    label.outline_color = ParseColorValue(*it, 0xFF000000u);
                }
                label.outline = ParseBoundedField(l, "outline", -1, -1, 64); // r55
                if (too_long(kMaxField, label.text) ||
                    too_long(kMaxField, label.text_src) ||
                    too_long(kMaxField, label.group) ||
                    too_long(kMaxField, label.show.point) ||
                    too_long(kMaxField, label.hide.point)) {
                    continue;
                }
                entry.labels.push_back(std::move(label));
            }
        }
        // r158 (05-5): contains+at por capa/categoría
        // (layers/room_categories tres, gain cuatro con la
        // re-búsqueda de ParseFiniteFloatField y dos get,
        // polys/bake/visited_map tres); un find por clave.
        if (const auto layers_it = area.find("layers");
            layers_it != area.end() && layers_it->is_array()) {
            for (const auto& l : *layers_it) {
                if (!l.is_object() || entry.layers.size() >= kMaxLayers) {
                    continue;
                }
                MapLayer layer;
                layer.geo = StringOr(l, "geo");
                layer.kind = StringOr(l, "kind");
                // r153 (05-4): un geo pasado de kMaxField se
                // descarta abajo, pero antes se copiaba en
                // minúsculas entero (hasta el manifiesto) y
                // se escaneaba seis veces, con una cadena
                // «.candidato.» asignada por candidato y
                // capa (hasta 1024). Solo se infiere el
                // kind de un geo que puede quedarse, y los
                // candidatos ya llevan sus puntos.
                if (layer.kind.empty() && !too_long(kMaxField, layer.geo)) {
                    // Legacy manifests used asset names as an implicit type. Keep those
                    // packages loadable while making new manifests explicit and generic.
                    // r183 (05-3): copia en minúsculas del geo
                    // entero y hasta seis find por capa (hasta
                    // 1.024); una pasada por los puntos con la
                    // misma prioridad (water manda, luego
                    // magnet/zone/heat/freeze, emmy es zone y
                    // si no hazard), sin copiar.
                    const std::string_view geo = layer.geo;
                    unsigned seen = 0; // water/magnet/zone/heat/freeze/emmy
                    const auto word_at = [&geo](size_t at, std::string_view word) {
                        if (at + word.size() + 1 > geo.size() ||
                            geo[at + word.size()] != '.') {
                            return false;
                        }
                        for (size_t k = 0; k < word.size(); ++k) {
                            if (std::tolower(static_cast<unsigned char>(geo[at + k])) !=
                                word[k]) {
                                return false;
                            }
                        }
                        return true;
                    };
                    for (size_t at = 0; at < geo.size() && !(seen & 1u); ++at) {
                        if (geo[at] != '.') {
                            continue;
                        }
                        const size_t start = at + 1;
                        if (word_at(start, "water")) {
                            seen |= 1u;
                        } else if (word_at(start, "magnet")) {
                            seen |= 2u;
                        } else if (word_at(start, "zone")) {
                            seen |= 4u;
                        } else if (word_at(start, "heat")) {
                            seen |= 8u;
                        } else if (word_at(start, "freeze")) {
                            seen |= 16u;
                        } else if (word_at(start, "emmy")) {
                            seen |= 32u;
                        }
                    }
                    layer.kind = (seen & 1u)    ? "water"
                                 : (seen & 2u)  ? "magnet"
                                 : (seen & 4u)  ? "zone"
                                 : (seen & 8u)  ? "heat"
                                 : (seen & 16u) ? "freeze"
                                 : (seen & 32u) ? "zone"
                                                : "hazard";
                }
                layer.color = ParseColor(l, "color", 0xFF808080u);
                // Generic colour-by-state (the color_bind/color_map primitive), and the
                // three behaviour flags that replace matching `kind` against a string
                // literal.
                layer.color_bind = StringOr(l, "color_bind");
                layer.color_map = ParseColorMap(l, "color_map");
                layer.category = StringOr(l, "category");
                layer.live_clip = BoolOr(l, "live_clip");
                layer.post_fog = BoolOr(l, "post_fog");
                if (const auto it = l.find("gain");
                    it != l.end() && it->is_number()) {
                    // ParseFiniteFloatField sobre el valor ya
                    // hallado: finito como float o el defecto.
                    const float gain = static_cast<float>(it->get<double>());
                    if (std::isfinite(gain)) {
                        layer.gain = gain;
                    }
                }
                if (!layer.geo.empty() && !too_long(kMaxField, layer.geo) &&
                    !too_long(kMaxField, layer.kind) &&
                    !too_long(kMaxField, layer.category) &&
                    !too_long(kMaxField, layer.color_bind)) {
                    entry.layers.push_back(std::move(layer));
                }
            }
        }
        const auto parse_polys = [&poly_budget](const auto& arr,
                                                std::vector<std::vector<float>>& out) {
            if (!arr.is_array()) {
                return;
            }
            out.reserve(out.size() + std::min(arr.size(), poly_budget / 6));
            for (const auto& poly : arr) {
                if (!poly.is_array() || poly.size() > poly_budget) {
                    continue; // r147 (05-6): presupuesto de coordenadas
                }
                poly_budget -= poly.size();
                std::vector<float> flat;
                flat.reserve(poly.size()); // r136 (05-4): un float por coordenada
                bool ok = true;
                for (const auto& c : poly) {
                    if (!c.is_number()) {
                        ok = false;
                        break;
                    }
                    const float v = static_cast<float>(c.template get<double>());
                    if (!std::isfinite(v)) {
                        ok = false;
                        break;
                    }
                    flat.push_back(v);
                }
                if (ok && flat.size() >= 6)
                    out.push_back(std::move(flat));
            }
        };
        // N named, ordered room categories, replacing gold_polys/transport_polys/emmy_polys
        // (a plain reshape of the same already-baked poly data). Array order = precedence,
        // highest first.
        if (const auto cats_it = area.find("room_categories");
            cats_it != area.end() && cats_it->is_array()) {
            for (const auto& rc : *cats_it) {
                if (!rc.is_object() ||
                    entry.room_categories.size() >= kMaxCategories) {
                    continue;
                }
                MapRoomCategory cat;
                cat.id = StringOr(rc, "id");
                if (cat.id.empty()) {
                    LOG_WARNING(Core,
                                "DSMod: area '{}': room_categories entry without an id "
                                "ignored",
                                BoundedTextForLog(name)); // r178 (05-3)
                    continue;
                }
                if (const auto it = rc.find("polys"); it != rc.end()) {
                    parse_polys(*it, cat.polys);
                }
                cat.color = ParseColor(rc, "color", 0u);
                cat.color_bind = StringOr(rc, "color_bind");
                cat.color_map = ParseColorMap(rc, "color_map");
                cat.class_gain = ParseFiniteFloatField(rc, "class_gain", 1.0f);
                cat.reveal_before_unlock = BoolOr(rc, "reveal_before_unlock");
                if (const auto bake_it = rc.find("bake");
                    bake_it != rc.end() && bake_it->is_object()) {
                    const auto& bk = *bake_it;
                    cat.bake.mode = StringOr(bk, "mode", "polys");
                    cat.bake.gain = ParseFiniteFloatField(bk, "gain", 1.0f);
                }
                // Per-category counterpart of map.style's visited_gain/
                // visited_tint/visited_amount -- see MapRoomCategory's own doc comment
                // (mod_types_map.h). Same field names/JSON keys as the style-level ones, same
                // no-op defaults, just scoped to this one category's matched cells.
                cat.visited_gain = ParseBoundedField(rc, "visited_gain", cat.visited_gain,
                                                     std::numeric_limits<s32>::min(),
                                                     std::numeric_limits<s32>::max()); // r55
                cat.visited_tint = ParseColor(rc, "visited_tint", cat.visited_tint);
                cat.visited_amount = ParseBoundedField(
                    rc, "visited_amount", cat.visited_amount,
                    std::numeric_limits<s32>::min(), std::numeric_limits<s32>::max());
                // "visited_map": {"<state>": {visited_gain/visited_tint/visited_amount}} --
                // per-state overrides keyed like color_map (MapRoomCategory::visited_map);
                // an omitted field falls back to the category-level value just parsed.
                if (const auto vm_it = rc.find("visited_map");
                    vm_it != rc.end() && vm_it->is_object()) {
                    auto vm = std::make_shared<
                        std::unordered_map<s64, MapRoomCategory::VisitedCorrection>>();
                    for (const auto& [text_key, value] : vm_it->items()) {
                        if (vm->size() >= 4096) {
                            break; // r147 (05-6)
                        }
                        const bool hex =
                            text_key.starts_with("0x") || text_key.starts_with("-0x");
                        char* end = nullptr;
                        const long long ikey =
                            std::strtoll(text_key.c_str(), &end, hex ? 16 : 10);
                        if (end == text_key.c_str() || *end != '\0' || !value.is_object()) {
                            LOG_WARNING(Core,
                                        "DSMod: area '{}' category '{}': visited_map "
                                        "entry '{}' ignored",
                                        BoundedTextForLog(name), BoundedTextForLog(cat.id), // r178 (05-3)
                                        BoundedTextForLog(text_key));
                            continue;
                        }
                        MapRoomCategory::VisitedCorrection vc{
                            ParseBoundedField(value, "visited_gain", cat.visited_gain,
                                              std::numeric_limits<s32>::min(),
                                              std::numeric_limits<s32>::max()), // r55
                            ParseColor(value, "visited_tint", cat.visited_tint),
                            ParseBoundedField(value, "visited_amount", cat.visited_amount,
                                              std::numeric_limits<s32>::min(),
                                              std::numeric_limits<s32>::max())};
                        vm->insert_or_assign(static_cast<s64>(ikey), vc);
                    }
                    cat.visited_map = std::move(vm);
                }
                if (too_long(kMaxField, cat.id) ||
                    too_long(kMaxField, cat.color_bind) ||
                    too_long(kMaxField, cat.bake.mode)) {
                    continue;
                }
                entry.room_categories.push_back(std::move(cat));
            }
        }
        // r158 (05-6): contains+at por oclusor/viñeta
        // (occluders tres, t tres); un find por clave.
        if (const auto occluders_it = area.find("occluders");
            occluders_it != area.end() && occluders_it->is_array()) {
            for (const auto& oc : *occluders_it) {
                const auto t_it = oc.is_object() ? oc.find("t") : oc.end();
                if (!oc.is_object() || t_it == oc.end() || !t_it->is_array() ||
                    entry.occluders.size() >= kMaxOccluders) {
                    continue;
                }
                MapArea::MapOccluder o;
                o.name = StringOr(oc, "n");
                for (const auto& tr : *t_it) {
                    std::array<float, 6> tri{};
                    if (tri_budget == 0) {
                        break;
                    }
                    if (finite6(tr, tri)) {
                        --tri_budget;
                        o.tris.push_back(tri);
                    }
                }
                if (!o.name.empty() && !o.tris.empty() &&
                    !too_long(kMaxField, o.name)) {
                    entry.occluders.push_back(std::move(o));
                }
            }
        }
        // r158 (05-6): contains+at por oclusor/viñeta
        // (vignettes tres, t tres); un find por clave.
        if (const auto vignettes_it = area.find("vignettes");
            vignettes_it != area.end() && vignettes_it->is_array()) {
            for (const auto& vg : *vignettes_it) {
                const auto t_it = vg.is_object() ? vg.find("t") : vg.end();
                if (!vg.is_object() || t_it == vg.end() || !t_it->is_array() ||
                    entry.vignettes.size() >= kMaxOccluders) {
                    continue;
                }
                MapArea::MapOccluder v;
                v.name = StringOr(vg, "n");
                for (const auto& tr : *t_it) {
                    std::array<float, 6> tri{};
                    if (tri_budget == 0) {
                        break;
                    }
                    if (finite6(tr, tri)) {
                        --tri_budget;
                        v.tris.push_back(tri);
                    }
                }
                if (!v.name.empty() && !v.tris.empty() &&
                    !too_long(kMaxField, v.name)) {
                    entry.vignettes.push_back(std::move(v));
                }
            }
        }
        if (const auto rects_it = area.find("camera_rects");
            rects_it != area.end() && rects_it->is_array()) {
            for (const auto& r : *rects_it) {
                if (entry.camera_rects.size() >= kMaxCameraRects) {
                    break;
                }
                std::array<float, 4> rect{};
                if (finite4(r, rect)) {
                    entry.camera_rects.push_back(rect);
                }
            }
        }
        out.emplace(name, std::move(entry));
    }
}

// r152 (05-2): clock and host key discovery walked the whole
// JSON twice and scanned every string/key five times between
// them (two clock needles, three host needles) on a manifest
// of up to 4 MiB, at every package load and again for the data
// file. One walk, one scan per text: each '@' is checked
// against the needles still needed. Same verdicts, including
// the "countdown" object key counting as clock only.
std::pair<bool, bool> JsonReferencesClockHostKeys(const nlohmann::json& json, bool need_clock,
                                                  bool need_host) {
    bool clock = !need_clock;
    bool host = !need_host;
    const auto scan = [&](std::string_view text) {
        for (size_t at = text.find('@'); at != std::string_view::npos && !(clock && host);
             at = text.find('@', at + 1)) {
            const std::string_view rest = text.substr(at);
            // r164 (05-1): cada «@» probaba los cinco
            // prefijos en orden; la segunda letra deja
            // un solo candidato, mismo veredicto.
            if (rest.size() >= 2) {
                switch (rest[1]) {
                case 'c':
                case 'g':
                    if (!clock && rest.starts_with(rest[1] == 'c' ? "@clock." : "@game.")) {
                        clock = true;
                    }
                    break;
                case 'd':
                case 'p':
                case 's':
                    if (!host &&
                        rest.starts_with(rest[1] == 'd'   ? "@device."
                                         : rest[1] == 'p' ? "@perf."
                                                          : "@screen.")) {
                        host = true;
                    }
                    break;
                default:
                    break;
                }
            }
        }
    };
    std::vector<const nlohmann::json*> stack{&json};
    while (!stack.empty() && !(clock && host)) {
        const nlohmann::json& at = *stack.back();
        stack.pop_back();
        if (at.is_string()) {
            scan(at.get_ref<const std::string&>());
        } else if (at.is_object()) {
            stack.reserve(stack.size() + at.size());
            for (const auto& [key, value] : at.items()) {
                if (!clock && key == "countdown") {
                    clock = true;
                }
                scan(key);
                stack.push_back(&value);
            }
        } else if (at.is_array()) {
            stack.reserve(stack.size() + at.size());
            for (const auto& value : at) {
                stack.push_back(&value);
            }
        }
    }
    return {clock, host};
}

void ParseManifestJson(const nlohmann::json& json, Manifest& manifest) {
    manifest.format = ManifestFormatIsOne(json) ? 1u : 0u; // r110 (05-2)
    manifest.name = StringOr(json, "name", "dual screen mod"); // r119 (05-4): value<T>/get<T> here threw the whole package away on one mistyped key
    // r117 (05-3): value<u32> wrapped a negative to ~4 billion
    // (canvas -1 became the 8192 cap, view_idle_ms -1 never
    // idles) and a float past u32 was UB in nlohmann's cast, as
    // r55 fixed for s32 fields. Bounded at the read, same caps.
    manifest.poll_hz = static_cast<u32>(
        ParseBoundedField(json, "poll_hz", 60, 0, std::numeric_limits<s32>::max()));
    manifest.canvas_w = static_cast<u32>(ParseBoundedField(json, "canvas_w", 0, 0, PnrtMaxCanvas));
    manifest.canvas_h = static_cast<u32>(ParseBoundedField(json, "canvas_h", 0, 0, PnrtMaxCanvas));
    // "canvas_alt" (runtime 25): {"w", "h", "when": "portrait" (default) | "narrow"}. Malformed,
    // not an object, or zero w/h is ignored (logged), leaving canvas selection exactly as before.
    // r158 (05-7): contains+at en la cabecera del
    // manifiesto (canvas_alt/font_page_h/tables/
    // frame_hook/haptics/anim_hz/preload, de dos a tres
    // búsquedas) y frame_hook/when copiados enteros para
    // juzgarlos; un find y referencia.
    if (const auto ca_it = json.find("canvas_alt"); ca_it != json.end()) {
        const auto& ca = *ca_it;
        const u32 alt_w = ca.is_object()
                              ? static_cast<u32>(ParseBoundedField(ca, "w", 0, 0, PnrtMaxCanvas))
                              : 0u; // r117 (05-3)
        const u32 alt_h = ca.is_object()
                              ? static_cast<u32>(ParseBoundedField(ca, "h", 0, 0, PnrtMaxCanvas))
                              : 0u;
        if (ca.is_object() && alt_w != 0 && alt_h != 0) {
            manifest.canvas_alt_w = alt_w;
            manifest.canvas_alt_h = alt_h;
            const auto when_it = ca.find("when");
            manifest.canvas_alt_when =
                when_it != ca.end() && when_it->is_string() &&
                        when_it->get_ref<const std::string&>() == "narrow"
                    ? CanvasAltWhen::Narrow
                    : CanvasAltWhen::Portrait;
        } else {
            LOG_WARNING(Core,
                        "DSMod: canvas_alt needs an object with non-zero 'w' and 'h'; ignored");
        }
    }
    manifest.debug_page = Common::DSMod::DevToolsEnabled && BoolOr(json, "debug_page", false);
    manifest.font_metrics_src = StringOr(json, "font");
    manifest.font_atlas_src = StringOr(json, "font_atlas");
    if (const auto it = json.find("font_page_h");
        it != json.end() && it->is_number_unsigned()) {
        manifest.font_page_h =
            static_cast<u32>(std::min<u64>(it->get<u64>(), 65535)); // runtime 17
    }
    NxAssets::ParseManifestExtras(json, manifest); // "composites", long font keys
    if (const auto tables_it = json.find("tables");
        tables_it != json.end() && tables_it->is_object()) {
        // r147 (05-7): sin tope de tablas ni de valores
        // totales retenidos; presupuesto total como las
        // demás tablas (4096 tablas, 262144 valores).
        size_t table_values_left = 262144;
        for (const auto& [tname, arr] : tables_it->items()) {
            if (!arr.is_array() || tname.size() > 4096 ||
                manifest.tables.size() >= 4096)
                continue;
            std::vector<std::string> vals;
            vals.reserve(std::min(arr.size(), table_values_left));
            for (const auto& v : arr) {
                if (table_values_left == 0) {
                    break;
                }
                --table_values_left;
                vals.push_back(v.is_string() &&
                                       v.get_ref<const std::string&>().size() <= 4096
                                   ? v.get<std::string>()
                                   : std::string{});
            }
            size_t longest = 0;
            for (const auto& v : vals)
                longest = std::max(longest, v.size());
            if (manifest.tables.emplace(tname, std::move(vals)).second)
                manifest.table_max_len[tname] = longest;
        }
    }
    manifest.find_spec = StringOr(json, "find");
    manifest.trace_target = StringOr(json, "trace");
    manifest.dump_registry = Common::DSMod::DevToolsEnabled && BoolOr(json, "dump_registry", false);
    // r152 (05-2): one fused walk (the data file may add to it).
    std::tie(manifest.uses_clock_keys, manifest.uses_host_keys) =
        JsonReferencesClockHostKeys(json, true, true);
    manifest.module_tick_hidden = BoolOr(json, "module_tick_hidden", manifest.module_tick_hidden);
    manifest.describe_string = StringOr(json, "describe");
    if (const auto it = json.find("frame_hook");
        it != json.end() && it->is_string()) {
        const std::string& hook = it->get_ref<const std::string&>();
        if (!hook.empty() && hook.front() == '$') {
            manifest.frame_hook_symbol = hook.substr(1);
        } else {
            DataPoint hook_point;
            ParseAddressToken(hook, hook_point, true);
            manifest.frame_hook = hook_point.chain.empty() ? 0 : hook_point.chain.front();
        }
    }
    manifest.background = ParseColor(json, "background", ToPixelOrder(manifest.background));
    if (const auto it = json.find("haptics"); it != json.end()) {
        ParseHaptics(*it, manifest.haptics);
    }
    // "nav" (runtime 17): controller navigation of the second screen (mod_nav.cpp).
    ParseNav(json, manifest.nav);
    if (const auto it = json.find("anim_hz");
        it != json.end() && it->is_number()) {
        manifest.anim_hz =
            static_cast<u32>(std::clamp(it->get<f64>(), 1.0, 240.0));
    }
    // "preload": picture sources to decode once the package is up (PumpNxAssets).
    if (const auto preload_it = json.find("preload");
        preload_it != json.end() && preload_it->is_array()) {
        for (const auto& p : *preload_it) {
            // r123 (05-9): each source was copied twice and its
            // length never judged -- one megabyte source stayed
            // retained in preload. Judged in place, copied once,
            // bounded as package paths elsewhere (1024 bytes).
            if (!p.is_string() || manifest.preload.size() >= 1024) {
                continue;
            }
            const auto& source = p.get_ref<const std::string&>();
            if (!source.empty() && source.size() <= 1024) {
                manifest.preload.push_back(source);
            }
        }
    }
    // "page_binds" -- edge-triggered automatic page switches. Absent/empty = no behaviour change
    // for every package that predates this.
    // r158 (05-8): contains+at por page_bind (page_binds
    // tres, point seis, equals cinco, when_* tres);
    // un find por clave.
    if (const auto binds_it = json.find("page_binds");
        binds_it != json.end() && binds_it->is_array()) {
        // r125 (05-9): no cap stood here or on enforce -- both
        // are walked every tick (DrivePageBinds/ApplyEnforceRules),
        // so a 4 MiB manifest of minimal entries made hundreds
        // of thousands of per-tick rules. Same bound as the
        // neighbouring maps (4096); the rest are not read.
        constexpr size_t kMaxPageBinds = 4096;
        for (const auto& b : *binds_it) {
            if (manifest.page_binds.size() >= kMaxPageBinds) {
                LOG_WARNING(Core, "DSMod: page_binds passes {} entries, the rest ignored",
                            kMaxPageBinds);
                break;
            }
            const auto point_it = b.is_object() ? b.find("point") : b.end();
            const auto equals_it = b.is_object() ? b.find("equals") : b.end();
            if (!b.is_object() || point_it == b.end() || !point_it->is_string() ||
                equals_it == b.end()) {
                LOG_WARNING(Core,
                            "DSMod: page_binds entry needs a string \"point\" and \"equals\"");
                continue;
            }
            // r125 (05-9): the point name copied whole, however
            // long; a name past any point's (preload's bound)
            // can never bind.
            if (point_it->get_ref<const std::string&>().size() > 1024) {
                continue;
            }
            PageBind bind;
            bind.point = point_it->get_ref<const std::string&>();
            bind.equals = equals_it->is_number_float()
                              ? equals_it->get<f64>()
                              : static_cast<f64>(ParseNumber(*equals_it));
            bind.ready = ParseGate(b, "ready_bind");
            if (const auto it = b.find("when_equal");
                it != b.end() && it->is_object()) {
                ParsePageBindTarget(*it, bind.when_equal);
            }
            if (const auto it = b.find("when_not_equal");
                it != b.end() && it->is_object()) {
                ParsePageBindTarget(*it, bind.when_not_equal);
            }
            if (bind.when_equal.page.empty() && bind.when_not_equal.page.empty()) {
                LOG_WARNING(
                    Core,
                    "DSMod: page_binds on '{}' has no when_equal.page / when_not_equal.page, "
                    "ignored",
                    BoundedTextForLog(bind.point)); // r119 (05-9)
                continue;
            }
            manifest.page_binds.push_back(std::move(bind));
        }
    }

    // r158 (05-9): contains+at por página/widget
    // (pages/scrolls/widgets tres, src_names/
    // src_thresholds/hidden_icons/label_offset/names
    // tres, le/keep_*/hide_eq dos, marker_*/src_rect/
    // empty_rect hasta nueve, src_hold/rect/rect_alt
    // tres o más) y align copiado entero para dos
    // literales; un find por clave y referencia.
    if (const auto pages_it = json.find("pages");
        pages_it != json.end() && pages_it->is_array()) {
        // r118 (05-9): a non-array "pages", a non-object
        // page/widget, a mistyped widget key or a
        // non-string names/src_names/hidden_icons entry
        // threw and discarded the whole package; shake/
        // drag_scale took 1e300 as inf and src_rect/
        // empty_rect/drag_under_src_rect/mirror took inf
        // or threw on a string. Skip/default, as neighbours.
        // r145 (05-10): sin tope de páginas/widgets, una página
        // artesanal con decenas de miles de widgets mínimos se
        // expandía/recorría por tick/redraw. Cotas generosas nuevas,
        // no verificadas contra el paquete legítimo mayor.
        constexpr size_t kMaxPages = 512;
        constexpr size_t kMaxWidgetsPerPage = 8192;
        constexpr size_t kMaxScrollsPerPage = 1024;
        for (const auto& page_json : *pages_it) {
            if (manifest.pages.size() >= kMaxPages) {
                break;
            }
            if (!page_json.is_object()) {
                continue;
            }
            Page page;
            page.id = StringOr(page_json, "id");
            page.title = StringOr(page_json, "title");
            if (const auto scrolls_it = page_json.find("scrolls");
                scrolls_it != page_json.end() && scrolls_it->is_array()) {
                for (const auto& sj : *scrolls_it) {
                    if (page.scrolls.size() >= kMaxScrollsPerPage) {
                        break;
                    }
                    if (auto region = ParseScrollRegion(sj)) {
                        if (FindScrollRegion(page, region->id) != nullptr) {
                            LOG_WARNING(Core, "DSMod: page '{}' repeats scroll id '{}'", BoundedTextForLog(page.id),
                                        BoundedTextForLog(region->id)); // r119 (05-9)
                            continue;
                        }
                        page.scrolls.push_back(std::move(*region));
                    }
                }
            }
            // r146 (05-1): repeat estaba acotado por widget
            // (65536) y los widgets por página (8192), pero el
            // producto no: 8192 plantillas mínimas con
            // repeat=65536 expandían 536M clones por
            // redraw/tick/nav (bad_alloc sin capturar fuera
            // del worker de redraw). Presupuesto total de
            // elementos por página, 4x el repeat máximo de
            // una plantilla; cota defensiva nueva, no
            // verificada contra la página legítima mayor.
            s64 page_repeat_budget = 262144;
            if (const auto widgets_it = page_json.find("widgets");
                widgets_it != page_json.end() && widgets_it->is_array()) {
                for (const auto& w : *widgets_it) {
                    if (page.widgets.size() >= kMaxWidgetsPerPage) {
                        break;
                    }
                    if (!w.is_object()) {
                        continue;
                    }
                    Widget widget;
                    widget.type = ParseWidgetType(StringViewOr(w, "type")); // r163 (05-2)
                    widget.src = StringOr(w, "src");
                    widget.x_bind = StringOr(w, "x_bind");
                    widget.y_bind = StringOr(w, "y_bind");
                    widget.x_scale = ParseFiniteFloatField(w, "x_scale", 1.0f); // r117 (05-6)
                    widget.y_scale = ParseFiniteFloatField(w, "y_scale", 1.0f);
                    widget.fill_bind = StringOr(w, "fill_bind");
                    widget.bind_text = StringOr(w, "bind_text");
                    widget.src_bind = StringOr(w, "src_bind");
                    // r149 (05-3): src_names/src_thresholds/names
                    // had no count or length cap (hidden_icons
                    // already did): a crafted manifest declared
                    // hundreds of thousands of entries in one
                    // widget, scanned linearly per draw
                    // (src_thresholds) and copied whole into
                    // every repeat clone. Same order of cap as
                    // hidden_icons; defensive, not verified
                    // against the largest legitimate package --
                    // entries past the cap are dropped, as with
                    // hidden_icons.
                    if (const auto it = w.find("src_names");
                        it != w.end() && it->is_array()) {
                        for (const auto& n : *it) {
                            if (widget.src_names.size() >= 4096) {
                                break;
                            }
                            if (n.is_string() &&
                                n.get_ref<const std::string&>().size() <= 1024) {
                                widget.src_names.push_back(n.get<std::string>());
                            }
                        }
                    }
                    if (const auto it = w.find("src_thresholds");
                        it != w.end() && it->is_array()) {
                        for (const auto& trow : *it) {
                            if (widget.src_thresholds.size() >= 4096) {
                                break;
                            }
                            if (!trow.is_object()) {
                                continue;
                            }
                            std::string src = StringOr(trow, "src");
                            if (src.size() <= 1024) {
                                const auto le_it = trow.find("le");
                                widget.src_thresholds.emplace_back(
                                    le_it != trow.end()
                                        ? NumberToS64Clamped(*le_it)
                                        : 0,
                                    std::move(src));
                            }
                        }
                    }
                    widget.table = StringOr(w, "table");
                    widget.src_format = StringOr(w, "src_format");
                    widget.hide_bind = StringOr(w, "hide_bind");
                    {
                        const auto al_it = w.find("align");
                        const std::string_view al =
                            al_it != w.end() && al_it->is_string()
                                ? std::string_view{
                                      al_it->get_ref<const std::string&>()}
                                : std::string_view{"left"};
                        widget.align = al == "center" ? 1 : al == "right" ? 2 : 0;
                    }
                    widget.flip_x = BoolOr(w, "flip_x", false);
                    widget.flip_y = BoolOr(w, "flip_y", false);
                    widget.spin = ParseFiniteFloatField(w, "spin", 0.0f); // r117 (05-6)
                    widget.shake = ParseFiniteFloatField(w, "shake", 0.0f);
                    widget.need_bind = StringOr(w, "need_bind");
                    widget.suffix = StringOr(w, "suffix");
                    widget.area_label = BoolOr(w, "area_label", true);
                    if (const auto it = w.find("hidden_icons");
                        it != w.end() && it->is_array()) {
                        for (const auto& n : *it) {
                            if (widget.hidden_icons.size() >= 4096) {
                                break; // r147 (05-5)
                            }
                            if (n.is_string() &&
                                n.get_ref<const std::string&>().size() <= 256) {
                                widget.hidden_icons.push_back(n.get<std::string>());
                            }
                        }
                    }
                    widget.pill = BoolOr(w, "pill", false);
                    widget.frame = ParseBoundedField(w, "frame", 2, 0, 8192); // r55
                    widget.border = ParseBoundedField(w, "border", 3, 0, 8192); // r55
                    widget.text_inset = ParseBoundedField(w, "text_inset", 12, -PnrtMaxField, PnrtMaxField); // r55
                    widget.gap = ParseBoundedField(w, "gap", -1, -1, PnrtMaxField); // r55
                    if (const auto lo_it = w.find("label_offset");
                        lo_it != w.end() && lo_it->is_array() && lo_it->size() == 2) {
                        const auto& lo = *lo_it;
                        widget.label_offset = {ParseCoordinate(lo[0]), // r55: como rect
                                               ParseCoordinate(lo[1])};
                    }
                    widget.pulse = BoolOr(w, "pulse", false);
                    if (const auto it = w.find("keep_min"); it != w.end())
                        widget.keep_min = ParseKeepBound(*it, widget.keep_min_i);
                    if (const auto it = w.find("keep_max"); it != w.end())
                        widget.keep_max = ParseKeepBound(*it, widget.keep_max_i);
                    if (const auto it = w.find("hide_eq");
                        it != w.end() && it->is_number()) {
                        // r118 (05-2): as keep_min/keep_max.
                        widget.hide_eq = NumberToS64Clamped(*it);
                        widget.hide_eq_on = true;
                    }
                    widget.area_bind = StringOr(w, "area_bind");
                    widget.marker_x_bind = StringOr(w, "marker_x_bind");
                    widget.marker_y_bind = StringOr(w, "marker_y_bind");
                    widget.marker_scale = ParseFiniteFloatField(w, "marker_scale", 1.0f); // r117 (05-6)
                    widget.marker_icon = StringOr(w, "marker_icon");
                    widget.actor_x_bind = StringOr(w, "actor_x_bind");
                    widget.actor_y_bind = StringOr(w, "actor_y_bind");
                    widget.actor_icon = StringOr(w, "actor_icon");
                    widget.actor_reveal_required = BoolOr(w, "actor_reveal_required", false);
                    widget.follow_window = ParseFiniteFloatField(w, "follow_window", 0.0f); // r117 (05-6)
                    widget.marker_src = StringOr(w, "marker_src");
                    for (const auto& [key, target] :
                         {std::pair{"marker_size", &widget.marker_size},
                          std::pair{"marker_anchor", &widget.marker_anchor}}) {
                        if (const auto it = w.find(key);
                            it != w.end() && it->is_array() && it->size() == 2 &&
                            (*it)[0].is_number() && (*it)[1].is_number()) {
                            // r117 (05-1): 1e300 arrived as inf;
                            // DrawMarkerPicture's u0 = (l-qx)/mw
                            // was inf/inf and the NaN cast to s32
                            // in the DrawImageRegion arguments.
                            // Not finite as float: keep the default.
                            const float a = static_cast<float>((*it)[0].get<double>());
                            const float b = static_cast<float>((*it)[1].get<double>());
                            if (std::isfinite(a) && std::isfinite(b)) {
                                (*target)[0] = a;
                                (*target)[1] = b;
                            }
                        }
                    }
                    widget.view_idle_ms = static_cast<u32>(ParseBoundedField( // r117 (05-3)
                        w, "view_idle_ms", 0, 0, std::numeric_limits<s32>::max()));
                    widget.room_bind = StringOr(w, "room_bind");
                    widget.area = StringOr(w, "area");
                    widget.empty_src = StringOr(w, "empty_src");
                    for (const auto& [key, target] :
                         {std::pair{"src_rect", &widget.src_rect},
                          std::pair{"empty_rect", &widget.empty_rect}}) {
                        if (const auto it = w.find(key);
                            it != w.end() && it->is_array() && it->size() == 4 &&
                            std::ranges::all_of(*it, [](const nlohmann::json& v) {
                                return v.is_number() &&
                                       std::isfinite(static_cast<float>(v.get<double>()));
                            })) {
                            for (size_t i = 0; i < 4; ++i) {
                                (*target)[i] = static_cast<float>((*it)[i].get<double>());
                            }
                        }
                    }
                    widget.src_fade_ms =
                        ParseBoundedField(w, "src_fade_ms", 0, 0, 1000); // r55
                    widget.src_fade_bind = StringOr(w, "src_fade_bind");
                    // "src_hold" (runtime 25): false = no last-known-good hold / cross-fade.
                    if (const auto it = w.find("src_hold");
                        it != w.end() && it->is_boolean()) {
                        widget.src_hold = it->get<bool>();
                    }
                    if (const auto it = w.find("rect");
                        it != w.end() && it->is_array() && it->size() == 4) {
                        for (size_t i = 0; i < 4; ++i) {
                            widget.rect[i] = ParseCoordinate((*it)[i]);
                        }
                    }
                    // "rect_alt" (runtime 25): this widget's rect while canvas_alt is the active
                    // canvas (ModRuntime::ApplyCanvasVariant). Absent = keeps `rect` on both.
                    if (const auto it = w.find("rect_alt");
                        it != w.end() && it->is_array() && it->size() == 4) {
                        std::array<s32, 4> alt{};
                        for (size_t i = 0; i < 4; ++i) {
                            alt[i] = ParseCoordinate((*it)[i]);
                        }
                        widget.rect_alt = alt;
                    }
                    widget.text = StringOr(w, "text");
                    widget.bind = StringOr(w, "bind");
                    if (const auto it = w.find("names");
                        it != w.end() && it->is_array()) {
                        for (const auto& n : *it) {
                            if (widget.names.size() >= 4096) {
                                break; // r149 (05-3): as src_names above
                            }
                            if (n.is_string() &&
                                n.get_ref<const std::string&>().size() <= 1024) {
                                widget.names.push_back(n.get<std::string>());
                            }
                        }
                    }
                    widget.pad = ParseBoundedField(w, "pad", 0, -4096, 4096); // r55: también es el ancho %0*lld
                    widget.div = ParseBoundedField(w, "div", 1, std::numeric_limits<s32>::min(),
                                                   std::numeric_limits<s32>::max()); // r55
                    widget.mul = ParseBoundedField(w, "mul", 1, std::numeric_limits<s32>::min(),
                                                   std::numeric_limits<s32>::max()); // r55
                    widget.add = ParseBoundedField(w, "add", 0, std::numeric_limits<s32>::min(),
                                                   std::numeric_limits<s32>::max()); // r55
                    widget.max_bind = StringOr(w, "max_bind");
                    widget.max_sep = StringOr(w, "max_sep");
                    // r158 (05-10): contains+at en el resto
                    // del widget (max/max_const/outline dos y
                    // ParseColor re-buscaba, rise/slant tres,
                    // repeat/repeat_*/scroll* dos o tres,
                    // view_*_bind seis, pan_bounds/payload
                    // dos, drag_under_* hasta nueve, text_map
                    // tres, wrap_width_alt dos y ParseBounded
                    // re-buscaba, r17_flag/input_block tres,
                    // group_sep tres, mirror nueve, nav_order
                    // tres) y scroll_follow/icon_style
                    // copiados enteros para literales; un
                    // find por clave y referencia.
                    if (const auto it = w.find("max"); it != w.end()) {
                        widget.max_const = ParseNumber(*it);
                    } else if (const auto it = w.find("max_const");
                               it != w.end()) {
                        widget.max_const = ParseNumber(*it);
                    }
                    widget.color = ParseColor(w, "color", ToPixelOrder(widget.color));
                    widget.bg = ParseColor(w, "bg", ToPixelOrder(widget.bg));
                    if (const auto it = w.find("outline"); it != w.end()) {
                        widget.text_outline = ParseColorValue(*it, 0u);
                        widget.text_outline_px =
                            ParseBoundedField(w, "outline_px", 2, 0, 12); // r55
                    }
                    if (const auto it = w.find("rise");
                        it != w.end() && it->is_number())
                        widget.text_rise = std::clamp(it->get<float>(), -8.0f, 8.0f);
                    // Leaning text (runtime 22): "slant_deg", or the common
                    // 9 degree "italic": true.
                    if (const auto it = w.find("slant_deg");
                        it != w.end() && it->is_number()) {
                        widget.text_slant =
                            std::clamp(it->get<float>(), -30.0f, 30.0f);
                    } else if (BoolOr(w, "italic", false)) {
                        widget.text_slant = 9.0f;
                    }
                    widget.text_scale = ParseBoundedField(w, "text_scale", 3, 0, 1024); // r55
                    widget.on_tap = StringOr(w, "on_tap");
                    widget.on_hold = StringOr(w, "on_hold");
                    widget.hold_ms = ParseBoundedField(w, "hold_ms", 0, 0, 3600000); // r55
                    widget.on_swipe_left = StringOr(w, "on_swipe_left");
                    widget.on_swipe_right = StringOr(w, "on_swipe_right");
                    widget.on_swipe_up = StringOr(w, "on_swipe_up");
                    widget.on_swipe_down = StringOr(w, "on_swipe_down");
                    widget.on_pan = StringOr(w, "on_pan");
                    widget.on_pinch = StringOr(w, "on_pinch");
                    widget.swipe_px = ParseBoundedField(w, "swipe_px", 0, 0, PnrtMaxField); // r55
                    widget.id = StringOr(w, "id");
                    if (const auto it = w.find("repeat"); it != w.end()) {
                        widget.repeat = std::min(ParseNumber(*it), PnrtMaxRepeat); // PNRT: capped
                    } else {
                        widget.repeat = 0;
                    }
                    if (widget.repeat > 0) { // r146 (05-1): presupuesto de página
                        widget.repeat = std::min(widget.repeat, page_repeat_budget);
                        page_repeat_budget -= widget.repeat;
                    }
                    widget.repeat_bind = StringOr(w, "repeat_bind");
                    widget.repeat_div = ParseBoundedField(w, "repeat_div", 1,
                                                          std::numeric_limits<s32>::min(),
                                                          std::numeric_limits<s32>::max()); // r55
                    widget.repeat_cols = ParseBoundedField(w, "repeat_cols", 0, 0, 65536); // r55
                    if (const auto it = w.find("repeat_row_dy"); it != w.end()) {
                        widget.repeat_row_dy = ParseCoordinate(*it);
                    } else {
                        widget.repeat_row_dy = 0;
                    }
                    widget.pack = BoolOr(w, "pack", false);
                    if (const auto scroll_it = w.find("scroll");
                        scroll_it != w.end()) {
                        // A region id, or an inline region definition (first one wins per id).
                        const auto& sv = *scroll_it;
                        if (sv.is_string()) {
                            widget.scroll = sv.get<std::string>();
                        } else if (auto region = ParseScrollRegion(sv)) {
                            widget.scroll = region->id;
                            // r148 (05-8): la inline saltaba el
                            // tope por página de las declaradas;
                            // con 8192 widgets la página pasaba
                            // de 9000 regiones y FindScrollRegion
                            // es lineal por widget/tick.
                            if (page.scrolls.size() < kMaxScrollsPerPage &&
                                FindScrollRegion(page, region->id) == nullptr) {
                                page.scrolls.push_back(std::move(*region));
                            }
                        }
                    }
                    if (const auto it = w.find("scroll_follow"); it != w.end()) {
                        const std::string_view f =
                            it->is_string()
                                ? std::string_view{it->get_ref<const std::string&>()}
                                : std::string_view{};
                        if (f == "x") {
                            widget.scroll_follow = ScrollRegion::AxisX;
                        } else if (f == "y") {
                            widget.scroll_follow = ScrollRegion::AxisY;
                        } else if (f != "xy" && f != "yx") {
                            LOG_WARNING(Core,
                                        "DSMod: widget '{}': \"scroll_follow\" must be \"x\", \"y\" or "
                                        "\"xy\"; using xy",
                                        BoundedTextForLog(widget.id)); // r178 (05-3)
                        }
                    }
                    if (const auto it = w.find("repeat_dx"); it != w.end()) {
                        widget.repeat_dx = ParseCoordinate(*it);
                    } else {
                        widget.repeat_dx = 0;
                    }
                    if (const auto it = w.find("repeat_dy"); it != w.end()) {
                        widget.repeat_dy = ParseCoordinate(*it);
                    } else {
                        widget.repeat_dy = 0;
                    }
                    widget.pan_zoom = BoolOr(w, "pan_zoom", false);
                    widget.min_zoom = ParseFiniteFloatField(w, "min_zoom", 1.0f); // r117 (05-6)
                    widget.max_zoom = ParseFiniteFloatField(w, "max_zoom", 8.0f);
                    if (widget.min_zoom <= 0.0f) {
                        widget.min_zoom = 1.0f;
                    }
                    if (widget.max_zoom < widget.min_zoom) {
                        widget.max_zoom = widget.min_zoom;
                    }
                    // Bound default view (runtime 15, mod_view_default.h):
                    // a non-map pan_zoom widget only (a map has view_rect_*_bind).
                    if (w.find("view_zoom_bind") != w.end() ||
                        w.find("view_cx_bind") != w.end() ||
                        w.find("view_cy_bind") != w.end()) {
                        ViewDefaultBinds vd;
                        vd.zoom_bind = StringOr(w, "view_zoom_bind");
                        vd.cx_bind = StringOr(w, "view_cx_bind");
                        vd.cy_bind = StringOr(w, "view_cy_bind");
                        vd.reset_bind = StringOr(w, "view_reset_bind");
                        if (!widget.pan_zoom || widget.type == WidgetType::Map ||
                            vd.zoom_bind.empty() || vd.cx_bind.empty() || vd.cy_bind.empty()) {
                            LOG_WARNING(Core,
                                        "DSMod: widget '{}': view_zoom_bind / view_cx_bind / "
                                        "view_cy_bind need all three on a non-map pan_zoom "
                                        "widget; ignored",
                                        BoundedTextForLog(widget.id)); // r178 (05-3)
                        } else {
                            widget.view_default =
                                std::make_shared<const ViewDefaultBinds>(std::move(vd));
                        }
                    }
                    // Image "pan_bounds" {u0, v0, u1, v1}: the part of the src_rect picture the
                    // pan / zoom window may show (fractions, each clamped to 0..1). Older runtimes
                    // ignore the key.
                    if (const auto pb_it = w.find("pan_bounds");
                        pb_it != w.end()) {
                        const auto& pb = *pb_it;
                        std::array<float, 4> bounds{0.0f, 0.0f, 1.0f, 1.0f};
                        bool numbers = pb.is_array() && pb.size() == 4;
                        for (size_t i = 0; numbers && i < 4; ++i) {
                            numbers = pb[i].is_number();
                            if (numbers) {
                                bounds[i] =
                                    std::clamp(static_cast<float>(pb[i].get<double>()), 0.0f, 1.0f);
                            }
                        }
                        if (!numbers) {
                            LOG_WARNING(Core,
                                        "DSMod: widget '{}': pan_bounds needs four numbers "
                                        "[u0, v0, u1, v1]; ignored",
                                        BoundedTextForLog(widget.id)); // r178 (05-3)
                        } else if (bounds[2] <= bounds[0] || bounds[3] <= bounds[1]) {
                            LOG_WARNING(Core,
                                        "DSMod: widget '{}': pan_bounds [{}, {}, {}, {}] is empty "
                                        "or inverted (u1 <= u0 or v1 <= v0); ignored",
                                        BoundedTextForLog(widget.id), bounds[0], bounds[1], bounds[2], bounds[3]); // r178 (05-3)
                        } else if (widget.type != WidgetType::Image || !widget.pan_zoom) {
                            LOG_WARNING(Core,
                                        "DSMod: widget '{}': pan_bounds needs a pan_zoom image "
                                        "widget; ignored",
                                        BoundedTextForLog(widget.id)); // r178 (05-3)
                        } else {
                            widget.pan_bounds = bounds;
                        }
                    }
                    // Tap-select / drag-and-drop.
                    if (const auto pv_it = w.find("payload");
                        pv_it != w.end()) {
                        const auto& pv = *pv_it;
                        if (pv.is_string()) {
                            widget.payload = pv.get<std::string>();
                        } else if (pv.is_number_integer()) {
                            widget.payload = std::to_string(pv.get<s64>());
                        } else if (pv.is_number()) {
                            // r55: 1e300 convertido a s64 era UB; se capa en double antes.
                            widget.payload = std::to_string(static_cast<s64>(
                                std::clamp(pv.get<f64>(), -9.0e18, 9.0e18)));
                        }
                    }
                    widget.select_group = StringOr(w, "select_group");
                    widget.draggable = BoolOr(w, "draggable", false);
                    widget.drag_scale = ParseFiniteFloatField(w, "drag_scale", 1.15f);
                    widget.drop_action = StringOr(w, "drop_action");
                    widget.accept_group = StringOr(w, "accept_group");
                    widget.highlight_src = StringOr(w, "highlight_src");
                    widget.highlight_color = ParseColor(w, "highlight_color", 0u);
                    // Drag ghost underlay.
                    widget.drag_under_src = StringOr(w, "drag_under_src");
                    if (const auto it = w.find("drag_under_src_rect");
                        it != w.end() && it->is_array() && it->size() == 4 &&
                        std::ranges::all_of(*it,
                                            [](const nlohmann::json& v) {
                                                return v.is_number() &&
                                                       std::isfinite(static_cast<float>(
                                                           v.get<double>()));
                                            })) {
                        for (size_t i = 0; i < 4; ++i) {
                            widget.drag_under_src_rect[i] =
                                static_cast<float>((*it)[i].get<double>());
                        }
                    }
                    if (const auto it = w.find("drag_under_rect");
                        it != w.end() && it->is_array() && it->size() == 4) {
                        for (size_t i = 0; i < 4; ++i) {
                            widget.drag_under_rect[i] =
                                ParseCoordinate((*it)[i]); // r55: como rect
                        }
                    }
                    widget.drag_under_tint = ParseColor(w, "drag_under_tint", 0xFFFFFFFFu);
                    widget.drag_under_color = ParseColor(w, "drag_under_color", 0u);
                    // Text by key and multi-line labels.
                    widget.text_src = StringOr(w, "text_src");
                    widget.text_bind = StringOr(w, "text_bind");
                    if (const auto text_map_it = w.find("text_map");
                        text_map_it != w.end() && text_map_it->is_object()) {
                        auto map = std::make_shared<std::unordered_map<s64, std::string>>();
                        // r124 (05-9): as ParseColorMap -- entry
                        // and value caps; a megabyte value was
                        // copied and retained whole per entry.
                        constexpr size_t kMaxTextMapEntries = 4096;
                        constexpr size_t kMaxTextMapValue = 4096;
                        size_t bad_entries = 0; // r144 (05-5): as ParseColorMap
                        for (const auto& [key, ref] : text_map_it->items()) {
                            if (map->size() >= kMaxTextMapEntries) {
                                LOG_WARNING(Core,
                                            "DSMod: text_map passes {} entries, the rest "
                                            "ignored",
                                            kMaxTextMapEntries);
                                break;
                            }
                            const bool hex = key.starts_with("0x") || key.starts_with("-0x");
                            char* end = nullptr;
                            const long long value = std::strtoll(key.c_str(), &end, hex ? 16 : 10);
                            if (!ref.is_string() || end == key.c_str() || *end != '\0' ||
                                ref.get_ref<const std::string&>().size() > kMaxTextMapValue) {
                                // r123 (05-8): package key logged whole.
                                if (bad_entries < 20) { // r144 (05-5)
                                    LOG_WARNING(Core, "DSMod: text_map entry '{}' ignored",
                                                BoundedTextForLog(key));
                                }
                                ++bad_entries;
                                continue;
                            }
                            map->emplace(static_cast<s64>(value),
                                         ref.get_ref<const std::string&>());
                        }
                        if (bad_entries > 20) { // r144 (05-5)
                            LOG_WARNING(Core,
                                        "DSMod: text_map had {} more bad entries, not "
                                        "spelled out",
                                        bad_entries - 20);
                        }
                        widget.text_map = std::move(map);
                    }
                    widget.wrap_width = ParseBoundedField(w, "wrap_width", 0, 0, PnrtMaxField); // r55
                    // "wrap_width_alt" (runtime 25): the same field while canvas_alt is active
                    // (ApplyCanvasVariant swaps it in alongside rect_alt, mod_redraw.cpp).
                    // Absent or non-number leaves it unset -- unchanged from runtime <= 24.
                    if (const auto it = w.find("wrap_width_alt");
                        it != w.end() && it->is_number()) {
                        widget.wrap_width_alt =
                            ParseBoundedValue(*it, 0, 0, PnrtMaxField); // r55
                    }
                    widget.max_lines = ParseBoundedField(w, "max_lines", 0, 0, 65536); // r55
                    widget.line_gap = ParseBoundedField(w, "line_gap", -1, -1, PnrtMaxField); // r55
                    if (const auto it = w.find("icon_style");
                        it != w.end() && it->is_string()) {
                        widget.icon_silhouette =
                            it->get_ref<const std::string&>() == "silhouette";
                    } else {
                        widget.icon_silhouette = false;
                    }
                    widget.color_markup = BoolOr(w, "color_markup", false);
                    widget.outline_copy = BoolOr(w, "outline_copy", false);
                    // Runtime 17: text-sized Label/Button boxes and grouped Value numbers.
                    const auto r17_flag = [&w](const char* key) {
                        const auto it = w.find(key);
                        return it != w.end() && it->is_boolean() && it->get<bool>();
                    };
                    widget.auto_w = r17_flag("auto_w");
                    widget.fit_text = r17_flag("fit_text");
                    widget.text_min_scale =
                        ParseBoundedField(w, "text_min_scale", 1, 1, 128); // r55
                    widget.text_center_h =
                        ParseBoundedField(w, "text_center_h", 0, 0, 16384); // r55
                    widget.group = r17_flag("group");
                    if (const auto it = w.find("group_sep");
                        it != w.end() && it->is_string()) {
                        widget.group_sep = it->get_ref<const std::string&>();
                    }
                    widget.tap_block = BoolOr(w, "tap_block", false);
                    // A tap-only block let a drag on a panel pan the map underneath; both keys
                    // now own the whole gesture.
                    widget.input_block = widget.tap_block || r17_flag("input_block");
                    widget.haptic = ParseHapticOverride(w);
                    widget.anim = ParseWidgetAnim(w);
                    ParseImageStyleKeys(w, widget); // runtime 16
                    if (widget.type == WidgetType::Chart) {
                        widget.chart = ParseChartSpec(w, widget, page.id, page.widgets.size());
                    }
                    if (widget.type == WidgetType::Map) {
                        widget.map_extras = ParseMapWidgetExtras(w);
                    }
                    page.widgets.push_back(std::move(widget));
                }
            }
            if (const auto mirror_it = page_json.find("mirror");
                mirror_it != page_json.end() && mirror_it->is_array() &&
                mirror_it->size() == 4 &&
                std::ranges::all_of(*mirror_it, [](const nlohmann::json& v) {
                    return v.is_number() && std::isfinite(static_cast<float>(v.get<double>()));
                })) {
                page.mirror = true;
                for (size_t i = 0; i < 4; ++i) {
                    page.mirror_rect[i] =
                        static_cast<float>((*mirror_it)[i].get<double>());
                }
            }
            page.no_auto_leave = BoolOr(page_json, "no_auto_leave", false);
            if (const auto nav_it = page_json.find("nav_order");
                nav_it != page_json.end() && nav_it->is_array()) {
                for (const auto& id : *nav_it) {
                    // r123 (05-10): retained without bound and
                    // walked on every navigation tick; cap the
                    // count (not the id length: a long widget id
                    // must still match), judged before copying.
                    if (page.nav_order.size() >= 8192) {
                        break;
                    }
                    if (id.is_string()) {
                        page.nav_order.push_back(
                            id.get_ref<const std::string&>());
                    }
                }
            }
            manifest.pages.push_back(std::move(page));
        }
    }

    // r159 (05-1): contains+at por clave (il2cpp tres,
    // name/methods/method_count dos cada una); un find.
    if (const auto il2cpp_it = json.find("il2cpp");
        il2cpp_it != json.end() && il2cpp_it->is_object()) { // r119 (05-4)
        const auto& layout = *il2cpp_it;
        if (const auto it = layout.find("name"); it != layout.end()) {
            manifest.il2cpp.name = ParseNumber(*it);
        }
        if (const auto it = layout.find("methods"); it != layout.end()) {
            manifest.il2cpp.methods = ParseNumber(*it);
        }
        if (const auto it = layout.find("method_count"); it != layout.end()) {
            manifest.il2cpp.method_count = ParseNumber(*it);
        }
        LOG_INFO(Core, "DSMod: Il2CppClass layout name={:X} methods={:X} count={:X}",
                 manifest.il2cpp.name, manifest.il2cpp.methods, manifest.il2cpp.method_count);
    }
    if (const auto gate_it = json.find("enforce_gate"); // r159 (05-1)
        gate_it != json.end() && gate_it->is_object()) {
        manifest.enforce_gate = StringOr(*gate_it, "point"); // r119 (05-4)
        manifest.enforce_gate_max = ParseBoundedField( // r117 (05-3)
            *gate_it, "max", 64, std::numeric_limits<s32>::min(),
            std::numeric_limits<s32>::max());
    }
    // Which point name means "a real game session is active" for InGameplayHonest() (the baseline
    // every RE search tool gates on). Default "energy" -- unset, this is byte-for-byte the old
    // hardcoded behaviour.
    if (const auto gp_it = json.find("gameplay_point"); // r159 (05-1)
        gp_it != json.end() && gp_it->is_string()) {
        manifest.gameplay_point = gp_it->get_ref<const std::string&>();
    }
    // r159 (05-2): contains+at (map dos, zone_area/rooms
    // tres cada una); un find por clave.
    if (const auto map_it = json.find("map"); map_it != json.end()) {
        const auto& map_json = *map_it;
        // r117 (05-10): a malformed entry here threw and
        // discarded the whole package (stoll on a non-numeric
        // zone key, get<string> on a number, value() on a
        // non-object room), where the neighbouring parsers warn
        // and skip the entry. Skip it; the rest still loads.
        if (map_json.is_object()) {
            if (const auto za_it = map_json.find("zone_area");
                za_it != map_json.end() && za_it->is_object()) {
            for (const auto& [zone, area] : za_it->items()) {
                // r147 (05-7): deuda de r146, sin tope.
                if (!area.is_string() || manifest.zone_area.size() >= 4096 ||
                    area.get_ref<const std::string&>().size() > 4096) {
                    continue;
                }
                try {
                    size_t used = 0;
                    const s64 zone_id = std::stoll(zone, &used);
                    if (used == zone.size()) {
                        manifest.zone_area[zone_id] = area.get<std::string>();
                    }
                } catch (const std::exception&) {
                    continue;
                }
            }
            }
        }
        if (map_json.is_object()) {
            if (const auto rooms_it = map_json.find("rooms");
                rooms_it != map_json.end() && rooms_it->is_object()) {
            for (const auto& [name, room] : rooms_it->items()) {
                if (!room.is_object() || name.size() > 4096 ||
                    manifest.map_rooms.size() >= 16384) {
                    continue; // r147 (05-7): deuda de r146
                }
                MapRoom entry;
                // r159 (05-2): area/sprite se copiaban enteros
                // antes de juzgar su tamaño (16.384 rooms);
                // vista y copia solo si valen.
                const std::string_view area = StringViewOr(room, "area"); // r118 (05-7)
                const std::string_view sprite = StringViewOr(room, "sprite");
                if (area.size() > 4096 || sprite.size() > 4096) {
                    continue;
                }
                entry.area = area;
                entry.sprite = sprite;
                entry.x = ParseFiniteFloatField(room, "x", 0.0f); // r117 (05-6)
                entry.y = ParseFiniteFloatField(room, "y", 0.0f);
                entry.w = ParseFiniteFloatField(room, "w", 0.0f);
                entry.h = ParseFiniteFloatField(room, "h", 0.0f);
                manifest.map_rooms.emplace(name, std::move(entry)); // r159 (05-2)
            }
            }
        }
        LOG_INFO(Core, "DSMod: map has {} rooms across {} zones", manifest.map_rooms.size(),
                 manifest.zone_area.size());
    }
    // r159 (05-3): map se buscaba tres veces y areas/
    // areas_src dos cada una, y areas otra vez al final;
    // un find por clave, reutilizado.
    const auto map2_it = json.find("map");
    const bool map2_object = map2_it != json.end() && map2_it->is_object();
    const auto areas_it = map2_object ? map2_it->find("areas") : json.end();
    const auto areas_src_it = map2_object ? map2_it->find("areas_src") : json.end();
    if (map2_object &&
        (areas_it != map2_it->end() || areas_src_it != map2_it->end())) {
        const auto& mj = *map2_it;
        manifest.icon_atlas = StringOr(mj, "atlas"); // r118 (05-7)
        // Runtime 12: the module generates the areas (asset-free package); the inline "areas"
        // are the authored template shown until the module's data is installed.
        manifest.map_areas_src =
            areas_src_it != mj.end() && areas_src_it->is_string()
                ? areas_src_it->get_ref<const std::string&>()
                : std::string{};
        manifest.icon_cell = ParseBoundedField(mj, "cell", 0, 0, 8192); // r55
        // map.style overrides the renderer palette / sizes; anything omitted keeps its default.
        if (const auto style_it = mj.find("style"); // r159 (05-3)
            style_it != mj.end() && style_it->is_object()) {
            // r118 (05-7): style fields read with value<T>
            // threw on a mistyped key (discarding the
            // package), took 1e300 as inf gains/grid/pulse,
            // wrapped negative fade_ticks/periods to ~4
            // billion and cast huge floats to int (UB).
            const auto& st = *style_it;
            auto& s = manifest.map_style;
            s.opacity = std::clamp(ParseFiniteFloatField(st, "opacity", s.opacity), 0.0f, 1.0f);
            s.room_fill = ParseColor(st, "room_fill", s.room_fill);
            // r159 (05-4): contains y ParseColor re-buscaba;
            // un find y ParseColorValue sobre el valor.
            if (const auto it = st.find("room_class_color"); it != st.end()) {
                s.room_class_color = ParseColorValue(*it, s.room_fill);
            }
            s.border = ParseColor(st, "border", s.border);
            s.revealed_dim = ParseBoundedField(st, "revealed_dim", s.revealed_dim, std::numeric_limits<s32>::min(),
                                       std::numeric_limits<s32>::max());
            s.visited_gain = ParseBoundedField(st, "visited_gain", s.visited_gain,
                                               std::numeric_limits<s32>::min(),
                                               std::numeric_limits<s32>::max()); // r55
            s.visited_tint = ParseColor(st, "visited_tint", s.visited_tint);
            s.visited_amount = ParseBoundedField(st, "visited_amount", s.visited_amount, std::numeric_limits<s32>::min(),
                                       std::numeric_limits<s32>::max());
            s.hazard_tint = ParseBoundedField(st, "hazard_tint", s.hazard_tint, std::numeric_limits<s32>::min(),
                                       std::numeric_limits<s32>::max());
            s.water_tint = ParseBoundedField(st, "water_tint", s.water_tint, std::numeric_limits<s32>::min(),
                                       std::numeric_limits<s32>::max());
            s.fade_ticks = static_cast<u32>(ParseBoundedField(
                st, "fade_ticks", static_cast<s32>(std::min<u32>(s.fade_ticks, 0x7FFFFFFFu)), 0,
                std::numeric_limits<s32>::max()));
            s.item_icon = ParseBoundedField(st, "item_icon", s.item_icon, 0, 65536); // r55
            s.door_icon = ParseBoundedField(st, "door_icon", s.door_icon, 0, 65536); // r55
            s.marker_icon = ParseBoundedField(st, "marker_icon", s.marker_icon, 0, 65536); // r55
            s.raster_px =
                ParseBoundedField(st, "raster_px", s.raster_px, 256, 8192); // r55
            s.reveal_required = BoolOr(st, "reveal_required", s.reveal_required);
            s.wall_color = ParseColor(st, "wall_color", s.wall_color);
            // station_color/transport_color/zone_active_color/zone_inactive_color/
            // zone_class_scale/zone_color_gain moved to per-category fields on
            // map.areas.<a>.room_categories[].
            s.category_dim_before_unlock =
                ParseFiniteFloatField(st, "category_dim_before_unlock",
                                      s.category_dim_before_unlock);
            s.hazard_gain = ParseFiniteFloatField(st, "hazard_gain", s.hazard_gain);
            s.water_gain = ParseFiniteFloatField(st, "water_gain", s.water_gain);
            s.water_clip_live = BoolOr(st, "water_clip_live", s.water_clip_live);
            s.water_full_visible = BoolOr(st, "water_full_visible", s.water_full_visible);
            s.occluder_color = ParseColor(st, "occluder_color", s.occluder_color);
            s.grid_tile_world_size = std::max(
                1.0f, ParseFiniteFloatField(st, "grid_tile_world_size", s.grid_tile_world_size));
            // r159 (05-4): marker_colors tres búsquedas y
            // cada color se copiaba a un objeto nuevo para
            // que ParseColor lo re-buscara; valor directo.
            if (const auto colors_it = st.find("marker_colors");
                colors_it != st.end() && colors_it->is_array()) {
                const auto& colors = *colors_it;
                for (size_t i = 0; i < s.marker_colors.size() && i < colors.size(); ++i) {
                    s.marker_colors[i] =
                        ParseColorValue(colors[i], s.marker_colors[i]);
                }
            }
            s.marker_back_color = ParseColor(st, "marker_back_color", s.marker_back_color);
            s.marker_glyph_color = ParseColor(st, "marker_glyph_color", s.marker_glyph_color);
            s.marker_pulse_color = ParseColor(st, "marker_pulse_color", s.marker_pulse_color);
            s.marker_pulse_gain = std::max(
                0.0f, ParseFiniteFloatField(st, "marker_pulse_gain", s.marker_pulse_gain));
            // Formerly the two hardcoded literals at the pulse composite call site
            // (GeometryMapDraw::DrawBaseLayer, mod_ui_map_widget.cpp)
            // -- see MapStyle's own doc comment.
            s.marker_pulse_peak = std::clamp(
                ParseFiniteFloatField(st, "marker_pulse_peak", s.marker_pulse_peak), 0.0f, 1.0f);
            s.marker_pulse_period = std::max<u32>(
                2u, static_cast<u32>(ParseBoundedField(
                        st, "marker_pulse_period",
                        static_cast<s32>(std::min<u32>(s.marker_pulse_period, 0x7FFFFFFFu)), 0,
                        std::numeric_limits<s32>::max())));
            s.custom_marker_icon = StringOr(st, "custom_marker_icon", s.custom_marker_icon);
            s.custom_marker_back_icon =
                StringOr(st, "custom_marker_back_icon", s.custom_marker_back_icon);
            s.door_prefix = StringOr(st, "door_prefix", s.door_prefix);
            if (const auto prefixes_it = st.find("structural_prefixes"); // r159 (05-4)
                prefixes_it != st.end() && prefixes_it->is_array()) {
                s.structural_prefixes.clear();
                for (const auto& prefix : *prefixes_it) {
                    if (s.structural_prefixes.size() >= 4096) {
                        break; // r147 (05-5)
                    }
                    if (prefix.is_string() &&
                        prefix.get_ref<const std::string&>().size() <= 256) {
                        s.structural_prefixes.push_back(prefix.get<std::string>());
                    }
                }
            }
            s.door_closed_suffix = StringOr(st, "door_closed_suffix", s.door_closed_suffix);
            s.door_open_suffix = StringOr(st, "door_open_suffix", s.door_open_suffix);
            s.door_opened_left = StringOr(st, "door_opened_left", s.door_opened_left);
            s.door_opened_right = StringOr(st, "door_opened_right", s.door_opened_right);
            s.collected_suffix = StringOr(st, "collected_suffix", s.collected_suffix);
            s.collected_fallback = StringOr(st, "collected_fallback", s.collected_fallback);
            s.collectible_kind = StringOr(st, "collectible_kind", s.collectible_kind);
            s.item_blink_period = std::max<u32>(
                2u, static_cast<u32>(ParseBoundedField(
                        st, "item_blink_period",
                        static_cast<s32>(std::min<u32>(s.item_blink_period, 0x7FFFFFFFu)), 0,
                        std::numeric_limits<s32>::max())));
            s.item_blink_low =
                std::clamp(ParseFiniteFloatField(st, "item_blink_low", s.item_blink_low), 0.0f, 1.0f);
            s.player_blink_period = std::max<u32>(
                2u, static_cast<u32>(ParseBoundedField(
                        st, "player_blink_period",
                        static_cast<s32>(std::min<u32>(s.player_blink_period, 0x7FFFFFFFu)), 0,
                        std::numeric_limits<s32>::max())));
            s.player_blink_low = std::clamp(
                ParseFiniteFloatField(st, "player_blink_low", s.player_blink_low), 0.0f, 1.0f);
            s.pin_outer = ParseBoundedField(st, "pin_outer", s.pin_outer, 0, 256); // r55
            s.pin_inner = ParseBoundedField(st, "pin_inner", s.pin_inner, 0, 256); // r55
            s.pin_core = ParseBoundedField(st, "pin_core", s.pin_core, 0, 256); // r55
        }
        // r159 (05-5): icons tres búsquedas e ink cuatro
        // por celda (16.384); un find por clave.
        if (const auto icons_it = mj.find("icons");
            icons_it != mj.end() && icons_it->is_object()) {
            for (const auto& [name, cell] : icons_it->items()) {
                // r147 (05-7): sin tope; y una celda no objeto
                // o un ink no array lanzaba en nlohmann y
                // tumbaba el paquete entero.
                if (!cell.is_object() || name.size() > 256 ||
                    manifest.icon_cells.size() >= 16384) {
                    continue;
                }
                manifest.icon_cells[name] = {ParseBoundedField(cell, "r", 0, 0, 65536), // r55
                                             ParseBoundedField(cell, "c", 0, 0, 65536)};
                if (const auto ink_it = cell.find("ink");
                    ink_it != cell.end() && ink_it->is_array() &&
                    ink_it->size() == 4) {
                    const auto& ink = *ink_it;
                    manifest.icon_ink[name] = {
                        ParseBoundedValue(ink[0], 0, 0, 255), ParseBoundedValue(ink[1], 0, 0, 255),
                        ParseBoundedValue(ink[2], 0, 0, 255),
                        ParseBoundedValue(ink[3], 0, 0, 255)}; // r55
                }
            }
        }
        if (areas_it != mj.end()) { // r159 (05-5)
            ParseMapAreasInto(*areas_it, manifest.map_areas);
        }
        LOG_INFO(Core, "DSMod: geometry map with {} areas, {} icon cells",
                 manifest.map_areas.size(), manifest.icon_cells.size());
    }
    // r159 (05-6): contains+at por tabla (sprite_map y
    // flags tres búsquedas cada una); un find.
    if (const auto sprite_it = json.find("sprite_map");
        sprite_it != json.end() && sprite_it->is_object()) { // r117 (05-10)
        for (const auto& [key, value] : sprite_it->items()) {
            // r147 (05-7): deuda de r146, sin tope.
            if (value.is_string() && key.size() <= 4096 &&
                value.get_ref<const std::string&>().size() <= 4096 &&
                manifest.sprite_map.size() < 4096) {
                manifest.sprite_map[key] = value.get<std::string>();
            }
        }
    }
    if (const auto flags_it = json.find("flags");
        flags_it != json.end() && flags_it->is_object()) { // r119 (05-4): items() on a non-object threw
        // r144 (05-6): no count or name bound stood here, unlike
        // persist_flags/settings -- a crafted manifest retained
        // hundreds of thousands of flags (or one megabyte name),
        // copied whole into the runtime flags at load. Same
        // bounds as persist_flags (4096 names of 256 bytes);
        // settings still seeds its own defaults after this.
        constexpr size_t kMaxFlags = 4096;
        bool flags_over = false;
        size_t bad_flag_names = 0;
        for (const auto& [name, value] : flags_it->items()) {
            if (manifest.flag_defaults.size() >= kMaxFlags) {
                flags_over = true;
                break;
            }
            if (name.empty() || name.size() > 256) {
                if (bad_flag_names < 20) {
                    LOG_WARNING(Core, "DSMod: \"flags\" name '{}' is not a flag name",
                                BoundedTextForLog(name));
                }
                ++bad_flag_names;
                continue;
            }
            // Flags are ints: true/false stay 1/0, a number is a multi-state value.
            manifest.flag_defaults[name] =
                value.is_boolean() ? (value.get<bool>() ? 1 : 0) : ParseNumber(value);
        }
        if (flags_over) {
            LOG_WARNING(Core, "DSMod: \"flags\" passes {} names, the rest ignored", kMaxFlags);
        }
        if (bad_flag_names > 20) {
            LOG_WARNING(Core, "DSMod: \"flags\" had {} more bad names, not spelled out",
                        bad_flag_names - 20);
        }
    }
    // r159 (05-7): persist_flags dos búsquedas, get_ref
    // tres veces por entrada (4.096) y contains+insert
    // dos sondas del conjunto; un find, una referencia y
    // una sonda (insert ya dice si estaba).
    if (const auto persist_it = json.find("persist_flags");
        persist_it != json.end()) {
        // Runtime flags kept across sessions (mod_persist.h): restored at load over "flags".
        const auto& list = *persist_it;
        if (!list.is_array()) {
            LOG_WARNING(Core, "DSMod: \"persist_flags\" must be an array of flag names");
        } else {
            // Seen names in a set (r111, 05-6): the find over the
            // names so far made tens of thousands of persisted
            // flags quadratic at load, for the same verdict.
            constexpr size_t kMaxPersistFlags = 4096;
            // r179 (05-9): vistas sobre persist_flags/JSON
            // sin copiar cada nombre al conjunto; capacidad
            // reservada para que push_back no las invalide.
            if (manifest.persist_flags.size() < kMaxPersistFlags) {
                manifest.persist_flags.reserve(
                    manifest.persist_flags.size() +
                    std::min(list.size(), kMaxPersistFlags - manifest.persist_flags.size()));
            }
            std::unordered_set<std::string_view> seen_persist{manifest.persist_flags.begin(),
                                                              manifest.persist_flags.end()};
            // r141 (05-3): a lo sumo kMaxPersistFlags nombres nuevos.
            seen_persist.reserve(manifest.persist_flags.size() +
                                 std::min(list.size(), kMaxPersistFlags));
            // r123 (05-6): no count or length bound -- tens of
            // thousands of names (or one of megabytes) rode into
            // Pick/dump on every flag change. Flag bound as in
            // settings (256 bytes); count bounded so the saved
            // JSON stays well under its cap with settings added.
            bool persist_over = false;
            size_t bad_names = 0; // r144 (05-5): as ParseColorMap
            for (const auto& entry : list) {
                if (!entry.is_string()) {
                    if (bad_names < 20) {
                        LOG_WARNING(Core,
                                    "DSMod: \"persist_flags\" entry {} is not a flag name",
                                    BoundedJsonForLog(entry)); // r117 (05-4)
                    }
                    ++bad_names;
                    continue;
                }
                const auto& name = entry.get_ref<const std::string&>();
                if (name.empty() || name.size() > 256) {
                    if (bad_names < 20) {
                        LOG_WARNING(Core,
                                    "DSMod: \"persist_flags\" entry {} is not a flag name",
                                    BoundedJsonForLog(entry)); // r117 (05-4)
                    }
                    ++bad_names;
                    continue;
                }
                if (!seen_persist.insert(name).second) {
                    continue;
                }
                if (manifest.persist_flags.size() >= kMaxPersistFlags) {
                    persist_over = true;
                    break;
                }
                manifest.persist_flags.push_back(name);
            }
            if (persist_over) {
                LOG_WARNING(Core,
                            "DSMod: \"persist_flags\" passes {} names, the rest ignored",
                            kMaxPersistFlags);
            }
            if (bad_names > 20) { // r144 (05-5)
                LOG_WARNING(Core,
                            "DSMod: \"persist_flags\" had {} more bad names, not spelled out",
                            bad_names - 20);
            }
        }
    }
    // r159 (05-8): derived/enforce contains+at, y cada
    // regla copiaba action entero antes de juzgar si
    // estaba vacío (y flag aunque se descartara);
    // un find y vista, descarte antes de copiar.
    if (const auto derived_it = json.find("derived"); derived_it != json.end()) {
        ParseDerived(*derived_it, manifest.derived);
    }
    if (const auto enforce_it = json.find("enforce");
        enforce_it != json.end() && enforce_it->is_array()) { // r117 (05-10)
        constexpr size_t kMaxEnforceRules = 4096; // r125 (05-9): as page_binds
        for (const auto& e : *enforce_it) {
            if (manifest.enforce.size() >= kMaxEnforceRules) {
                LOG_WARNING(Core, "DSMod: enforce passes {} entries, the rest ignored",
                            kMaxEnforceRules);
                break;
            }
            if (!e.is_object()) {
                continue;
            }
            const std::string_view action_name = StringViewOr(e, "action"); // r119 (05-6)
            if (action_name.empty()) {
                continue;
            }
            EnforceRule rule;
            rule.action = action_name;
            rule.every_ms = static_cast<u32>(ParseBoundedField( // r117 (05-3)
                e, "every_ms", 500, 0, std::numeric_limits<s32>::max()));
            rule.flag = StringOr(e, "flag");
            rule.flag_value = BoolOr(e, "value", true);
            manifest.enforce.push_back(std::move(rule));
        }
    }
    // r159 (05-9): contains+at por clave (sequences tres,
    // steps cuatro por secuencia, reject/expect/args dos
    // o tres por paso: 4.096 x 4.096) y else_step se
    // re-buscaba si venían reject y expect; un find.
    if (const auto sequences_it = json.find("sequences");
        sequences_it != json.end() && sequences_it->is_object()) { // r117 (05-10)
        // r146 (05-8): sequences sin tope de cuenta, pasos ni
        // args, a diferencia de actions/enforce (4096): un
        // manifiesto de 4 MiB retenía decenas de miles de
        // secuencias con miles de pasos, sondeadas por
        // every_ms. Mismo orden de cota que las vecinas;
        // args de una llamada guest son un puñado.
        constexpr size_t kMaxSequences = 4096;
        constexpr size_t kMaxSequenceSteps = 4096;
        constexpr size_t kMaxCallArgs = 64;
        for (const auto& [name, sj] : sequences_it->items()) {
            if (manifest.sequences.size() >= kMaxSequences &&
                !manifest.sequences.contains(name)) {
                LOG_WARNING(Core, "DSMod: sequences passes {} entries, the rest ignored",
                            kMaxSequences);
                break;
            }
            const auto steps_it = sj.is_object() ? sj.find("steps") : sj.end();
            if (steps_it == sj.end() || !steps_it->is_array()) {
                continue;
            }
            CallSequence sequence;
            sequence.every_ms = static_cast<u32>(ParseBoundedField( // r117 (05-3)
                sj, "every_ms", 0, 0, std::numeric_limits<s32>::max()));
            sequence.flag = StringOr(sj, "flag");
            sequence.out = StringOr(sj, "out");
            for (const auto& st : *steps_it) {
                if (sequence.steps.size() >= kMaxSequenceSteps) {
                    break;
                }
                if (!st.is_object()) {
                    continue;
                }
                CallStep step;
                step.fn = StringOr(st, "fn");
                step.ret_float = BoolOr(st, "float", false);
                step.save = StringOr(st, "save");
                step.out = StringOr(st, "out");
                step.out_addr = StringOr(st, "out_addr");
                step.out_text = StringOr(st, "out_text");
                bool else_done = false;
                const auto parse_else = [&]() {
                    if (!else_done) {
                        else_done = true;
                        step.else_step = ParseBoundedField(
                            st, "else_step", -1,
                            std::numeric_limits<s32>::min(),
                            std::numeric_limits<s32>::max());
                    }
                };
                if (const auto it = st.find("reject"); it != st.end()) {
                    step.has_reject = true;
                    step.reject = ParseNumber(*it);
                    parse_else();
                }
                if (const auto it = st.find("expect"); it != st.end()) {
                    step.has_expect = true;
                    step.expect = ParseNumber(*it);
                    parse_else();
                }
                if (const auto args_it = st.find("args");
                    args_it != st.end() && args_it->is_array()) {
                    for (const auto& a : *args_it) {
                        if (step.args.size() >= kMaxCallArgs) {
                            break;
                        }
                        step.args.push_back(a.is_string() ? a.get<std::string>()
                                                          : std::to_string(ParseNumber(a)));
                    }
                }
                sequence.steps.push_back(std::move(step));
            }
            manifest.sequences[name] = std::move(sequence);
        }
        LOG_INFO(Core, "DSMod: {} call sequence(s) declared", manifest.sequences.size());
    }
    // r159 (05-10): contains+at por clave en actions y
    // cada tipo (4.096 acciones, writes 4.096 por
    // acción), kind/fn/transition copiados enteros para
    // juzgarlos y argument re-buscado tras su find;
    // un find por clave y vistas.
    if (const auto actions_it = json.find("actions");
        actions_it != json.end() && actions_it->is_object()) { // r119 (05-5)
        // r144 (05-7): no cap on retained actions, and every
        // publish walks all of them hunting SlotWrite
        // (mod_input) -- hundreds of thousands of minimal
        // crafted actions were walked per tick. Same bound as
        // the other per-tick tables (page_binds/enforce, 4096);
        // settings still adds its own rows after this.
        constexpr size_t kMaxActions = 4096;
        for (const auto& [name, a] : actions_it->items()) {
            if (manifest.actions.size() >= kMaxActions) {
                LOG_WARNING(Core, "DSMod: actions passes {} entries, the rest ignored",
                            kMaxActions);
                break;
            }
            if (!a.is_object()) {
                continue;
            }
            Action action;
            action.name = name;
            action.enabled = ParseGate(a, "enabled_bind");
            action.haptic = ParseHapticOverride(a);
            const std::string_view kind = StringViewOr(a, "kind");
            // "value": integer, float, "$payload", or "$<name>" (map/marker context, published).
            const auto parse_value = [&action](const nlohmann::json& v) {
                // r155 (05-7): copia entera para comparar con
                // «$payload» (un valor artesanal de megas por
                // acción); por referencia, mismo veredicto.
                if (v.is_string() && v.get_ref<const std::string&>() == "$payload") {
                    action.value_from_payload = true;
                    return;
                }
                const ActionValue parsed = ParseActionValue(v);
                action.value = parsed.value;
                action.value_float = parsed.as_float;
                action.value_ref = parsed.ref;
            };
            if (kind == "write") {
                action.kind = ActionKind::Write;
                action.point = StringOr(a, "point");
                if (const auto it = a.find("value"); it != a.end()) {
                    parse_value(*it);
                }
                action.swap_point = StringOr(a, "swap_point");
            } else if (kind == "slot_write") {
                action.kind = ActionKind::SlotWrite;
                action.slot = StringOr(a, "slot");
                { const auto it = a.find("count");
                  // r226 (05-1): sin tope, un count enorme
                  // hacia escanear slot_write sin fin en el
                  // tick; el mismo tope que el count de un
                  // punto (PnrtMaxCount).
                  action.count = it == a.end() ? 0
                      : std::min(ParseNumber(*it), PnrtMaxCount); }
                { const auto it = a.find("free_value");
                  action.free_value = it == a.end() ? 0 : ParseNumber(*it); }
                action.select = StringOr(a, "select");
                if (const auto writes_it = a.find("writes");
                    writes_it != a.end() && writes_it->is_array()) {
                    for (const auto& wr : *writes_it) {
                        // r148 (05-9): sin tope por acción, una
                        // sola retenía ~170k writes mínimos y al
                        // ejecutarla se reservaban/planificaban
                        // todos. Cota defensiva, no verificada
                        // contra el paquete legítimo mayor.
                        if (action.writes.size() >= 4096) {
                            break;
                        }
                        if (!wr.is_object()) {
                            continue;
                        }
                        const auto point_it = wr.find("point");
                        const auto value_it = wr.find("value");
                        if (point_it != wr.end() && point_it->is_string() &&
                            point_it->get_ref<const std::string&>().size() <= 1024 &&
                            value_it != wr.end()) {
                            action.writes.emplace_back(
                                point_it->get_ref<const std::string&>(),
                                ParseActionValue(*value_it));
                        }
                    }
                }
            } else if (kind == "map_select") {
                action.kind = ActionKind::MapSelect;
                action.group = StringOr(a, "group");
                action.value = -1;
                if (const auto it = a.find("value"); it != a.end()) {
                    parse_value(*it);
                }
            } else if (kind == "button") {
                action.kind = ActionKind::Button;
                action.button = StringOr(a, "button");
                // r84: value<u32> con un float/string tiraba (paquete descartado) y un
                // entero enorme dejaba frames/repeat/gap/hold_map sin tope util
                action.frames = static_cast<u32>(ParseBoundedField(a, "frames", 4, 0, 36000));
                action.repeat = static_cast<u32>(ParseBoundedField(a, "repeat", 1, 0, 255));
                action.button_neg = StringOr(a, "button_neg");
                // RunAction skips a chord that does not parse; say so once, here, rather than on
                // every tap or enforce tick.
                const auto valid_chord = [](std::string_view chord) {
                    return InputTokens::ParseChord(chord, [](std::string_view button) {
                               bool ok{};
                               ParseButton(std::string{button}, ok);
                               return ok;
                           }).has_value();
                };
                for (const auto* chord : {&action.button, &action.button_neg}) {
                    if ((chord == &action.button || !chord->empty()) && !valid_chord(*chord)) {
                        LOG_WARNING(Core,
                                    "DSMod: action '{}': input chord '{}' not understood; the "
                                    "action is skipped (a positive axis before another token "
                                    "needs \"++\", e.g. \"LX++A\")",
                                    BoundedTextForLog(name), BoundedTextForLog(*chord)); // r119 (05-9)
                    }
                }
                action.counter = StringOr(a, "counter");
                { const auto it = a.find("target");
                  action.target = it == a.end() ? 0 : ParseNumber(*it); }
                { const auto it = a.find("modulo");
                  action.modulo = it == a.end() ? 0 : ParseNumber(*it); }
                if (const auto it = a.find("delta"); it != a.end()) {
                    action.delta = ParseNumber(*it);
                    action.use_delta = true;
                }
                action.gap = static_cast<u32>(ParseBoundedField(a, "gap", 18, 0, 36000));
                if (const auto hold_it = a.find("hold_map");
                    hold_it != a.end() && hold_it->is_array()) {
                    for (const auto& h : *hold_it) {
                        if (action.hold_map.size() >= 4096) { // r148 (05-9)
                            break;
                        }
                        action.hold_map.push_back(
                            static_cast<u32>(ParseBoundedValue(h, 2, 0, 36000)));
                    }
                }
            } else if (kind == "call") {
                action.kind = ActionKind::Call;
                DataPoint fn_point;
                if (const auto fn_it = a.find("fn");
                    fn_it != a.end() && fn_it->is_string()) {
                    const std::string_view fn =
                        fn_it->get_ref<const std::string&>();
                    if (!fn.empty() && fn.front() == '$') {
                        action.call_fn_symbol = fn.substr(1);
                    } else {
                        ParseAddressToken(fn, fn_point, true);
                        action.call_fn = fn_point.chain.empty() ? 0 : fn_point.chain.front();
                    }
                }
                if (const auto args_it = a.find("args");
                    args_it != a.end() && args_it->is_array()) {
                    for (const auto& arg : *args_it) {
                        if (action.args.size() >= 64) { // r146 (05-8)
                            break;
                        }
                        action.args.push_back(arg.is_string() ? arg.get<std::string>()
                                                              : std::to_string(ParseNumber(arg)));
                    }
                }
            } else if (kind == "module") {
                action.kind = ActionKind::Module;
                action.module_action = StringOr(a, "action");
                // r155 (05-7): idem, y un find no contains+at+at.
                if (const auto arg = a.find("argument");
                    arg != a.end() && arg->is_string() &&
                    arg->get_ref<const std::string&>() == "$payload") {
                    action.value_from_payload = true;
                } else {
                    // r119 (05-5, grave): value<s64> on 1e300 was
                    // UB in nlohmann's cast, on a string it threw.
                    action.value = arg != a.end()
                                       ? NumberToS64Clamped(*arg)
                                       : s64{0};
                }
            } else if (kind == "sequence") {
                action.kind = ActionKind::Sequence;
                action.sequence = StringOr(a, "sequence");
            } else if (kind == "page") {
                action.kind = ActionKind::Page;
                action.page = StringOr(a, "page");
                if (const auto tr_it = a.find("transition");
                    tr_it != a.end() && tr_it->is_string()) {
                    const std::string_view tr =
                        tr_it->get_ref<const std::string&>();
                    if (tr == "slide_up") {
                        action.transition = PageTransition::SlideUp;
                    } else if (tr == "slide_down") {
                        action.transition = PageTransition::SlideDown;
                    } else if (tr == "grow") {
                        action.transition = PageTransition::Grow;
                    } else if (tr == "shrink") {
                        action.transition = PageTransition::Shrink;
                    } else if (tr == "fade") {
                        action.transition = PageTransition::Fade;
                    } else if (tr != "none") {
                        LOG_WARNING(Core, "DSMod: page transition '{}' not understood", BoundedTextForLog(tr));
                    }
                }
                if (const auto it = a.find("duration_ms");
                    it != a.end() && it->is_number()) {
                    action.duration_ms =
                        static_cast<u32>(std::clamp(it->get<f64>(), 0.0, 2000.0));
                }
                action.easing = ParseEasing(a, "easing", Easing::EaseOut);
                if (const auto it = a.find("shadow");
                    it != a.end() && it->is_number()) {
                    action.shadow =
                        static_cast<float>(std::clamp(it->get<f64>(), 0.0, 1.0));
                }
                // Grow/Shrink only; harmless on slide_up/slide_down, just unused.
                action.origin = StringOr(a, "origin");
            } else if (kind == "flag" || kind == "set_value") {
                action.kind = ActionKind::Flag;
                action.flag = StringOr(a, "flag");
                action.flag_value = -1;
                if (const auto value_it = a.find("value"); value_it != a.end()) {
                    const auto& v = *value_it;
                    if (v.is_boolean()) {
                        action.flag_value = v.get<bool>() ? 1 : 0;
                    } else {
                        parse_value(v);
                        action.flag_has_int = true;
                        action.flag_int = action.value;
                    }
                }
                { const auto it = a.find("cycle");
                  action.cycle = it == a.end() ? 0 : ParseNumber(*it); }
            } else if (kind == "view_reset") {
                action.kind = ActionKind::ViewReset;
                action.view = StringOr(a, "view");
            } else if (kind == "view_zoom_step") {
                // Runtime 25: a generic map/image pan_zoom "+/-" step, clamped to the widget's own
                // zoom limits and centred on the view's current centre (mod_view_default.h's
                // GlideViewZoomStep, RunAction). A package using it should declare
                // "min_runtime": 25, same as every other runtime-25-only feature.
                action.kind = ActionKind::ViewZoomStep;
                action.view = StringOr(a, "view");
                if (const auto factor_it = a.find("factor");
                    factor_it != a.end() && factor_it->is_number()) {
                    // r116 (05-9): 1e300 is a positive f64 but inf
                    // as the float GlideViewZoomStep takes (its
                    // header is not in this tree, so no clamp
                    // there can be relied on). Only a factor that
                    // stays finite as float is taken; the action
                    // then refuses as non-positive at run time.
                    const f64 factor = factor_it->get<f64>();
                    if (std::isfinite(static_cast<float>(factor))) {
                        action.zoom_factor = factor;
                    }
                }
            }
            if (action.kind != ActionKind::None) {
                manifest.actions.emplace(name, std::move(action));
            }
        }
    }
    if (const auto settings_it = json.find("settings"); // r159 (05-10)
        settings_it != json.end()) {
        // Runtime 17: the built-in "@settings" page (mod_settings.h). Last: it reads the canvas,
        // pages, actions, "flags" and "persist_flags" parsed above.
        ApplySettings(ParseSettings(*settings_it), manifest);
    }
}


} // namespace

bool ParseMapAreasJson(const nlohmann::json& areas,
                       std::unordered_map<std::string, MapArea>& out) noexcept {
    try {
        if (!areas.is_object()) {
            return false;
        }
        ParseMapAreasInto(areas, out);
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

bool ParseDualScreenManifest(const nlohmann::json& json, Manifest& out) noexcept {
    try {
        ParseManifestJson(json, out);
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

bool PrepareDualScreenManifestReload(const nlohmann::json& json, const Manifest& current,
                                     Manifest& out) noexcept {
    try {
        if (!json.is_object()) {
            return false;
        }
        if (const auto title = json.find("title_id"); title != json.end()) {
            if (!title->is_string()) {
                return false;
            }
            if (!TitleIdMatches(title->get_ref<const std::string&>(), current.title_id)) { // r155 (05-7)
                return false;
            }
        }
        Manifest candidate = current;
        candidate.pages.clear();
        candidate.actions.clear();
        candidate.tables.clear();
        candidate.table_max_len.clear();
        candidate.derived.clear();
        candidate.page_binds.clear();
        // r116 (05-2/05-3): candidate = current kept every other
        // collection ParseManifestJson accumulates into (preload,
        // map rooms/zones, icons, map areas, sprite_map, flag
        // defaults, persist_flags, enforce, sequences) and every
        // scalar it only sets when present (canvas_alt,
        // font_page_h, module_tick_hidden, frame_hook/_symbol,
        // background, anim_hz, enforce_gate, gameplay_point,
        // il2cpp, the map icon/atlas/style fields, haptics), so a
        // reload without those keys kept the old manifest's alive
        // and one with them duplicated preload/enforce/persist
        // entries; settings defaults also entered with try_emplace
        // over the old flag_defaults, so a changed default never
        // took. Clear/reset exactly what the manifest parse owns,
        // to a fresh Manifest's defaults; identity (title_id,
        // asset_dir, mod_dir_name, running_build_id, data_file,
        // build_id_file, valid) stays.
        // map_rooms/zone_area/il2cpp/sprite_map/derived can also
        // come from the data file: ReloadManifest now re-parses
        // that file whole after the swap (as Discover does)
        // instead of re-adding only points/derived/sprite_map,
        // so the data side is rebuilt too and nothing of either
        // old file survives a key's removal.
        {
            const Manifest fresh;
            candidate.preload.clear();
            candidate.icon_cells.clear();
            candidate.icon_ink.clear();
            candidate.map_areas.clear();
            candidate.sprite_map.clear();
            candidate.flag_defaults.clear();
            candidate.persist_flags.clear();
            candidate.enforce.clear();
            candidate.sequences.clear();
            candidate.canvas_alt_w = fresh.canvas_alt_w;
            candidate.canvas_alt_h = fresh.canvas_alt_h;
            candidate.canvas_alt_when = fresh.canvas_alt_when;
            candidate.font_page_h = fresh.font_page_h;
            candidate.module_tick_hidden = fresh.module_tick_hidden;
            candidate.frame_hook = fresh.frame_hook;
            candidate.frame_hook_symbol = fresh.frame_hook_symbol;
            candidate.background = fresh.background;
            candidate.anim_hz = fresh.anim_hz;
            candidate.enforce_gate = fresh.enforce_gate;
            candidate.enforce_gate_max = fresh.enforce_gate_max;
            candidate.gameplay_point = fresh.gameplay_point;
            candidate.icon_atlas = fresh.icon_atlas;
            candidate.map_areas_src = fresh.map_areas_src;
            candidate.icon_cell = fresh.icon_cell;
            candidate.map_style = fresh.map_style;
            candidate.haptics = fresh.haptics;
            candidate.map_rooms.clear();
            candidate.zone_area.clear();
            candidate.il2cpp = fresh.il2cpp;
            candidate.points.clear();
            candidate.spies.clear();
            candidate.patches.clear();
            candidate.symbols.clear();
            candidate.metadata_anchor = fresh.metadata_anchor;
        }
        ParseManifestJson(json, candidate);
        if (candidate.format != 1 || (!candidate.debug_page && candidate.pages.empty())) {
            return false;
        }
        out = std::move(candidate);
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

bool IsUsableDualScreenManifest(const nlohmann::json& json) noexcept {
    try {
        Manifest candidate;
        ParseManifestJson(json, candidate);
        // Discover appends this page after parsing, so a debug-only package is usable too.
        return candidate.format == 1 &&
               (candidate.debug_page || !candidate.pages.empty()); // r110 (05-2)
    } catch (const std::exception&) {
        return false;
    }
}

// r103: the per-build data file's parse, shared by Discover and by the load plan's package
// selection (IsUsableDualScreenPackage below). It throws on malformed data, as it did inline
// in Discover: that throw is what discards a package there, so the selection that installs
// the guest helper/mailbox must run the very same parse or the two can pick different
// packages (plan from a package whose data file Discover rejects, page from the next).
void ParsePackageDataJson(const nlohmann::json& data_json_value, Manifest& manifest,
                          const std::string& candidate) {
    const auto* const data_json = &data_json_value;
    manifest.data_file = candidate;
    // r152 (05-2): fused, and only for what is still missing.
    if (!manifest.uses_clock_keys || !manifest.uses_host_keys) {
        const auto [clock, host] = JsonReferencesClockHostKeys(
            *data_json, !manifest.uses_clock_keys, !manifest.uses_host_keys);
        manifest.uses_clock_keys = manifest.uses_clock_keys || clock;
        manifest.uses_host_keys = manifest.uses_host_keys || host;
    }
    // r160 (05-1): gemelo de datos de r159: points/derived/
    // map contains+at; un find por clave.
    if (const auto points_it = data_json->find("points");
        points_it != data_json->end()) {
        ParsePoints(*points_it, manifest);
    }
    if (const auto derived_it = data_json->find("derived");
        derived_it != data_json->end()) {
        ParseDerived(*derived_it, manifest.derived);
    }
    // Symbols let a manifest stay version-independent: only this file changes per
    // build.
    if (const auto map_it = data_json->find("map"); map_it != data_json->end()) {
        const auto& map_json = *map_it;
        // r117 (05-10): a malformed entry here threw and
        // discarded the whole package (stoll on a non-numeric
        // zone key, get<string> on a number, value() on a
        // non-object room), where the neighbouring parsers warn
        // and skip the entry. Skip it; the rest still loads.
        if (map_json.is_object()) {
            if (const auto za_it = map_json.find("zone_area");
                za_it != map_json.end() && za_it->is_object()) {
            for (const auto& [zone, area] : za_it->items()) {
                // r147 (05-7): deuda de r146, sin tope.
                if (!area.is_string() || manifest.zone_area.size() >= 4096 ||
                    area.get_ref<const std::string&>().size() > 4096) {
                    continue;
                }
                try {
                    size_t used = 0;
                    const s64 zone_id = std::stoll(zone, &used);
                    if (used == zone.size()) {
                        manifest.zone_area[zone_id] = area.get<std::string>();
                    }
                } catch (const std::exception&) {
                    continue;
                }
            }
            }
        }
        if (map_json.is_object()) {
            if (const auto rooms_it = map_json.find("rooms");
                rooms_it != map_json.end() && rooms_it->is_object()) {
            for (const auto& [name, room] : rooms_it->items()) {
                if (!room.is_object() || name.size() > 4096 ||
                    manifest.map_rooms.size() >= 16384) {
                    continue; // r147 (05-7): deuda de r146
                }
                MapRoom entry;
                // r159 (05-2): area/sprite se copiaban enteros
                // antes de juzgar su tamaño (16.384 rooms);
                // vista y copia solo si valen.
                const std::string_view area = StringViewOr(room, "area"); // r118 (05-7)
                const std::string_view sprite = StringViewOr(room, "sprite");
                if (area.size() > 4096 || sprite.size() > 4096) {
                    continue;
                }
                entry.area = area;
                entry.sprite = sprite;
                entry.x = ParseFiniteFloatField(room, "x", 0.0f); // r117 (05-6)
                entry.y = ParseFiniteFloatField(room, "y", 0.0f);
                entry.w = ParseFiniteFloatField(room, "w", 0.0f);
                entry.h = ParseFiniteFloatField(room, "h", 0.0f);
                manifest.map_rooms.emplace(name, std::move(entry)); // r159 (05-2)
            }
            }
        }
        LOG_INFO(Core, "DSMod: map has {} rooms across {} zones",
                 manifest.map_rooms.size(), manifest.zone_area.size());
    }
    // r160 (05-2): sprite_map tres búsquedas; un find.
    if (const auto sprite_it = data_json->find("sprite_map");
        sprite_it != data_json->end() && sprite_it->is_object()) { // r117 (05-10)
        for (const auto& [key, value] : sprite_it->items()) {
            if (value.is_string() && key.size() <= 4096 &&
                value.get_ref<const std::string&>().size() <= 4096 &&
                manifest.sprite_map.size() < 4096) {
                manifest.sprite_map[key] = value.get<std::string>();
            }
        }
    }
    // r119 (05-7): the data file's spies/patches/symbols/
    // anchor/il2cpp read with at()/value()/get<string> and
    // items() on non-containers: one mistyped entry threw
    // and discarded the whole package, and a patch word
    // parsed by prefix/wrapped ("1FF000000" -> 0xFF000000,
    // "zz" -> 0) writing a word the package never wrote.
    // Skip the entry, as the manifest neighbours do; the
    // load-plan selection runs this same parse (r103), so
    // the two still pick the same package.
    // r160 (05-3): metadata_anchor tres búsquedas y copia
    // entera para ParseAddressToken (vista); un find y vista.
    if (const auto anchor_it = data_json->find("metadata_anchor");
        anchor_it != data_json->end() && anchor_it->is_string()) {
        DataPoint anchor;
        ParseAddressToken(anchor_it->get_ref<const std::string&>(), anchor, true);
        manifest.metadata_anchor = anchor.chain.empty() ? 0 : anchor.chain.front();
    }
    // r146 (05-9): spies/patches/symbols del data file sin
    // tope de cuenta (ni de palabras por parche), a
    // diferencia de points/actions (4096): decenas de
    // miles de entradas mínimas se retenían y los parches
    // se recorrían/logueaban al aplicar. Mismo orden de
    // cota; presupuesto total de palabras de parche.
    constexpr size_t kMaxDataEntries = 4096;
    // r160 (05-4): spies tres búsquedas; un find.
    if (const auto spies_it = data_json->find("spies");
        spies_it != data_json->end() && spies_it->is_array()) {
        for (const auto& spy : *spies_it) {
            if (manifest.spies.size() >= kMaxDataEntries) {
                break;
            }
            if (!spy.is_object()) {
                continue;
            }
            // r160 (05-4): name/symbol se copiaban enteros
            // antes de juzgar si estaban vacíos (4.096);
            // vistas y copia solo si se retiene.
            const std::string_view name = StringViewOr(spy, "name");
            const std::string_view symbol = StringViewOr(spy, "symbol");
            const u32 reg = static_cast<u32>(ParseBoundedField( // r117 (05-3)
                spy, "reg", 0, 0, std::numeric_limits<s32>::max()));
            if (!name.empty() && !symbol.empty()) {
                SpyPoint point;
                point.name = name;
                point.symbol = symbol;
                point.reg = reg;
                manifest.spies.push_back(std::move(point));
            }
        }
        LOG_INFO(Core, "DSMod: {} spy point(s) declared", manifest.spies.size());
    }
    // r160 (05-5): patches tres búsquedas; un find.
    if (const auto patches_it = data_json->find("patches");
        patches_it != data_json->end() && patches_it->is_array()) {
        size_t patch_words_budget = 262144; // r146 (05-9)
        for (const auto& pj : *patches_it) {
            if (manifest.patches.size() >= kMaxDataEntries ||
                patch_words_budget == 0) {
                break;
            }
            if (!pj.is_object()) {
                continue;
            }
            // r160 (05-5): at/write contains+at y at otra vez
            // al parsear, por parche (4.096); un find por clave
            // y vista para ParseAddressToken.
            const auto at_it = pj.find("at");
            const auto write_it = pj.find("write");
            if (at_it == pj.end() || !at_it->is_string() ||
                write_it == pj.end() || !write_it->is_array()) {
                continue;
            }
            GuestPatch patch;
            DataPoint at_point;
            ParseAddressToken(at_it->get_ref<const std::string&>(), at_point, true);
            patch.at = at_point.chain.empty() ? 0 : at_point.chain.front();
            patch.why = StringOr(pj, "why");
            patch.optional = BoolOr(pj, "optional", false);
            bool words_ok = true;
            for (const auto& word : *write_it) { // r160 (05-5)
                if (patch.words.size() >= 4096 ||
                    patch.words.size() >= patch_words_budget) {
                    words_ok = false;
                    break;
                }
                if (!word.is_string()) {
                    words_ok = false;
                    break;
                }
                // r160 (05-5): cada palabra se copiaba entera
                // y erase(0,2) la desplazaba antes de juzgar
                // su tamaño; vista, prefijo por remove_prefix
                // y valor hex a mano tras validar (<=8 hex,
                // el mismo u32 que stoul).
                std::string_view text = word.get_ref<const std::string&>();
                if (text.starts_with("0x") || text.starts_with("0X")) {
                    text.remove_prefix(2);
                }
                if (text.empty() || text.size() > 8 ||
                    !std::ranges::all_of(text, [](unsigned char c) { return std::isxdigit(c); })) {
                    words_ok = false;
                    break;
                }
                u32 value = 0;
                for (const unsigned char c : text) {
                    value = value * 16 +
                            static_cast<u32>(c <= '9' ? c - '0'
                                             : c <= 'F' ? c - 'A' + 10
                                                        : c - 'a' + 10);
                }
                patch.words.push_back(value);
            }
            if (words_ok && patch.at != 0 && !patch.words.empty()) {
                patch_words_budget -= patch.words.size();
                manifest.patches.push_back(std::move(patch));
            }
        }
        LOG_INFO(Core, "DSMod: {} code patch(es) declared", manifest.patches.size());
    }
    // r160 (05-6): il2cpp tres búsquedas y name/methods/
    // method_count contains+at; un find por clave.
    if (const auto il2cpp_it = data_json->find("il2cpp");
        il2cpp_it != data_json->end() && il2cpp_it->is_object()) {
        const auto& layout = *il2cpp_it;
        if (const auto it = layout.find("name"); it != layout.end()) {
            manifest.il2cpp.name = ParseNumber(*it);
        }
        if (const auto it = layout.find("methods"); it != layout.end()) {
            manifest.il2cpp.methods = ParseNumber(*it);
        }
        if (const auto it = layout.find("method_count"); it != layout.end()) {
            manifest.il2cpp.method_count = ParseNumber(*it);
        }
        LOG_INFO(Core, "DSMod: Il2CppClass layout name={:X} methods={:X} count={:X}",
                 manifest.il2cpp.name, manifest.il2cpp.methods,
                 manifest.il2cpp.method_count);
    }
    // r160 (05-7): symbols tres búsquedas; un find. Y al
    // tope, contains+operator[] hasheaban dos veces por
    // símbolo (4.096): find solo al tope (bajo el tope el
    // emplace de abajo es la única sonda), mismo corte.
    if (const auto symbols_it = data_json->find("symbols");
        symbols_it != data_json->end() && symbols_it->is_object()) {
        for (const auto& [name, value] : symbols_it->items()) {
            const bool at_cap = manifest.symbols.size() >= kMaxDataEntries;
            auto existing = at_cap ? manifest.symbols.find(name)
                                   : manifest.symbols.end();
            if (at_cap && existing == manifest.symbols.end()) {
                break;
            }
            Manifest::Symbol symbol;
            if (value.is_string()) {
                DataPoint sym;
                ParseAddressToken(value.get_ref<const std::string&>(), sym, true); // r160 (05-7)
                symbol.address = sym.chain.empty() ? 0 : sym.chain.front();
            } else if (value.is_object()) {
                // r160 (05-7): class/find/address contains+at
                // (y at otra vez) por símbolo; un find y vista.
                if (const auto class_it = value.find("class");
                    class_it != value.end() && class_it->is_string()) {
                    DataPoint cls;
                    ParseAddressToken(class_it->get_ref<const std::string&>(), cls,
                                      true);
                    symbol.class_slot = cls.chain.empty() ? 0 : cls.chain.front();
                }
                symbol.method = StringOr(value, "method");
                if (const auto find_it = value.find("find");
                    find_it != value.end()) {
                    symbol.find = ParsePattern(*find_it);
                }
                symbol.class_name = StringOr(value, "class_name");
                if (const auto address_it = value.find("address");
                    address_it != value.end() && address_it->is_string()) {
                    DataPoint addr;
                    ParseAddressToken(address_it->get_ref<const std::string&>(), addr,
                                      true);
                    symbol.address = addr.chain.empty() ? 0 : addr.chain.front();
                }
            }
            if (existing != manifest.symbols.end()) { // r160 (05-7)
                existing->second = std::move(symbol);
            } else {
                manifest.symbols.emplace(name, std::move(symbol));
            }
        }
    }
    manifest.build_id_file = candidate;
}

bool IsUsableDualScreenPackage(const nlohmann::json& manifest_json,
                               const FileSys::VirtualDir& ds_dir,
                               const std::string& build_id_short) noexcept {
    // r103: IsUsableDualScreenManifest plus the data file Discover would parse for this
    // build, in Discover's own candidate order. The load plan's selection uses this, so a
    // package Discover would skip for bad data cannot contribute its load plan either.
    try {
        Manifest candidate;
        ParseManifestJson(manifest_json, candidate);
        if (candidate.format != 1) { // r110 (05-2)
            return false;
        }
        if (!candidate.debug_page && candidate.pages.empty()) {
            return false;
        }
        if (!ds_dir) {
            return false;
        }
        std::string build_id_lower = build_id_short;
        std::ranges::transform(build_id_lower, build_id_lower.begin(), [](unsigned char c) {
            return static_cast<char>(std::tolower(c));
        });
        for (const auto& name :
             {build_id_short + ".json", build_id_lower + ".json", std::string{"data.json"}}) {
            const auto data_json = ReadPackageJson(ds_dir->GetFile(name));
            if (!data_json) {
                continue;
            }
            ParsePackageDataJson(*data_json, candidate, name);
            break;
        }
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

bool NavDefaultOn(const nlohmann::json* manifest, const nlohmann::json* package) noexcept {
    // (A package needing more than this runtime is gated before it is parsed.)
    return PackageMinRuntime(manifest, package) >= 17;
}

u32 PackageMinRuntime(const nlohmann::json* manifest, const nlohmann::json* package) noexcept {
    const auto one = [](const nlohmann::json* json) -> u32 {
        if (json == nullptr || !json->is_object()) {
            return 0;
        }
        const auto it = json->find("min_runtime");
        if (it == json->end() || it->is_null()) {
            return 0;
        }
        if (it->is_number_unsigned()) {
            const auto v = it->get<u64>();
            return v > std::numeric_limits<u32>::max() ? std::numeric_limits<u32>::max()
                                                       : static_cast<u32>(v);
        }
        if (it->is_number_integer()) {
            // Parsed text gives a non-negative number as unsigned; JSON built in code may hold a
            // signed one.
            const s64 v = it->get<s64>();
            return v < 0 ? std::numeric_limits<u32>::max()
                         : static_cast<u32>(std::min<s64>(v, std::numeric_limits<u32>::max()));
        }
        if (it->is_string()) {
            const auto& text = it->get_ref<const std::string&>();
            u64 v = 0;
            if (text.empty() || text.size() > 9) {
                return std::numeric_limits<u32>::max();
            }
            for (const char c : text) {
                if (c < '0' || c > '9') {
                    return std::numeric_limits<u32>::max();
                }
                v = v * 10 + static_cast<u64>(c - '0');
            }
            return static_cast<u32>(v);
        }
        return std::numeric_limits<u32>::max(); // float, object, array, bool: unknown -> gate
    };
    try {
        return std::max(one(manifest), one(package));
    } catch (...) {
        return std::numeric_limits<u32>::max();
    }
}

Manifest ModRuntime::UpdateRequiredManifest(u64 title_id, u32 required,
                                            const std::string& mod_dir) {
    // Built-in page, drawn with the runtime's own font (nothing of the package is loaded: its
    // widgets, font or module may use features this runtime does not have).
    Manifest m;
    m.title_id = title_id;
    m.name = "update required";
    m.mod_dir_name = mod_dir;
    m.canvas_w = 1240;
    m.canvas_h = 1080;
    m.background = 0xFF101014u;
    Page page;
    page.id = "update_required";
    page.title = "ACTUALIZA EDEN DUO"; // r132 (05-10): interfaz en español
    const auto label = [&page](std::string id, s32 y, std::string text, s32 scale, u32 color) {
        Widget w;
        w.type = WidgetType::Label;
        w.id = std::move(id);
        w.rect = {620, y, 0, 0};
        w.align = 1;
        w.text = std::move(text);
        w.text_scale = scale;
        w.color = color;
        page.widgets.push_back(std::move(w));
    };
    Widget band;
    band.type = WidgetType::Rect;
    band.id = "update_band";
    band.rect = {0, 300, 1240, 12};
    band.bg = 0xFFE0202Au;
    band.color = 0;
    page.widgets.push_back(std::move(band));
    label("update_title", 360, "ACTUALIZA EDEN DUO", 14, 0xFFFFFFFFu);
    label("update_line1", 500, "Este paquete necesita un Eden Duo más nuevo", 7, 0xFFE6ECF2u);
    const std::string runtime =
        required == std::numeric_limits<u32>::max()
            ? std::format("runtime ?, tienes {}", DualScreenRuntimeVersion)
            : std::format("runtime {}, tienes {}", required, DualScreenRuntimeVersion);
    label("update_line2", 580, runtime, 7, 0xFFFFC040u);
    label("update_line3", 660, "Actualiza Eden Duo para usarlo.", 7, 0xFFE6ECF2u);
    std::string dir = mod_dir.substr(0, 60);
    label("update_package", 800, dir, 4, 0xFF8890A0u);
    m.pages.push_back(std::move(page));
    m.valid = true;
    return m;
}

std::optional<Manifest> ModRuntime::IdleManifest(u64 title_id) {
    // A title with no dual-screen package still owns the second screen: black, with the game's
    // own icon (from its control data) dimmed in the middle -- a quiet placeholder rather than
    // a duplicate of the top screen. The canvas is the panel's own size; the icon sits square
    // in the centre at a third of the shorter side.
    Manifest m;
    m.title_id = title_id;
    m.name = "idle";
    m.mod_dir_name = "(none)";
    m.background = 0xFF000000u;
    Page page;
    page.id = "idle";
    Widget back;
    back.type = WidgetType::Rect;
    back.rect = {0, 0, 0, 0}; // resolved to the whole canvas at draw time (see RenderPage)
    back.bg = 0xFF000000u;
    back.color = 0;
    back.id = "idle_back";
    page.widgets.push_back(std::move(back));
    // Eden Duo "No Companion: Black": the same page, black only.
    if (VideoCore::DSMod::SecondScreenOptions::WithoutCompanion() ==
        VideoCore::DSMod::NoCompanion::Black) {
        m.pages.push_back(std::move(page));
        m.valid = true;
        LOG_INFO(Core, "DSMod: title {:016X} has no package; the second screen stays black",
                 title_id);
        return m;
    }
    Widget icon;
    icon.type = WidgetType::Image;
    icon.src = "icon:";
    icon.rect = {0, 0, 0, 0}; // resolved at draw time: centred square
    icon.color = 0xFF505050u; // dimmed
    icon.id = "idle_icon";
    page.widgets.push_back(std::move(icon));
    m.pages.push_back(std::move(page));
    m.valid = true;
    LOG_INFO(Core, "DSMod: title {:016X} has no package; the second screen shows its icon dimmed",
             title_id);
    return m;
}

std::optional<Manifest> ModRuntime::Discover(System& system, u64 title_id,
                                             const std::array<u8, 0x20>& build_id) {
    auto load_dir = system.GetFileSystemController().GetModificationLoadRoot(title_id);
    if (!load_dir) {
        LOG_INFO(Core, "DSMod: no mod load root for title {:016X}", title_id);
        return std::nullopt;
    }
    const auto& disabled = Settings::values.disabled_addons[title_id];

    auto build_id_full = Common::HexToString(build_id, true);
    while (build_id_full.size() > 16 && build_id_full.back() == '0') {
        build_id_full.pop_back();
    }
    const auto build_id_short = build_id_full.substr(0, std::min<size_t>(16, build_id_full.size()));

    auto subdirs = load_dir->GetSubdirectories();
    std::ranges::sort(subdirs,
                      [](const auto& a, const auto& b) { return a->GetName() < b->GetName(); });
    {
        // r160 (05-10): los listados de Discover crecían sin
        // reserva (recopia al crecer) y el de dualscreen
        // creaba un temporal por archivo (nombre + " ");
        // reserva por los largos y append sin temporal,
        // mismos bytes de log.
        // r178 (05-4): el listado entero (subcarpetas sin
        // tope) se construia y volcaba solo para el log;
        // prefijo de 80 bytes y total, como BoundedTextForLog.
        std::string names;
        size_t names_total = 0;
        bool first_name = true;
        for (const auto& subdir : subdirs) {
            const std::string piece_storage{subdir->GetName()}; // r178 (05-4): GetName puede ir por valor
            const std::string_view piece{piece_storage};
            names_total += (first_name ? 0 : 2) + piece.size();
            // r179 (05-5): joined copiaba la pieza entera
            // para un prefijo de 80; prefijo directo.
            if (names.size() < 80) {
                if (!first_name) {
                    names.append(", ", 0, std::min<size_t>(2, 80 - names.size()));
                }
                if (names.size() < 80) {
                    names.append(piece.substr(0, 80 - names.size()));
                }
            }
            first_name = false;
        }
        names = BoundedTextForLog(names);
        if (names_total > 80) {
            names += "... (" + std::to_string(names_total) + " bytes)";
        }
        LOG_INFO(Core, "DSMod: scanning '{}' for title {:016X}: [{}], {} disabled add-on(s)",
                 BoundedTextForLog(load_dir->GetFullPath()), title_id, names, disabled.size());
    }

    // r148 (05-10): find lineal por subcarpeta; subcarpetas ×
    // deshabilitados de settings artesanales al descubrir.
    const std::unordered_set<std::string_view> disabled_set{disabled.begin(), disabled.end()};
    for (const auto& subdir : subdirs) {
        if (disabled_set.contains(subdir->GetName())) {
            if (subdir->GetSubdirectory("dualscreen")) {
                LOG_INFO(Core, "DSMod: '{}' skipped: turned off in Add-ons", BoundedTextForLog(subdir->GetName())); // r178 (05-4)
            }
            continue;
        }
        const auto ds_dir = subdir->GetSubdirectory("dualscreen");
        if (!ds_dir) {
            LOG_INFO(Core, "DSMod: '{}' skipped: no dualscreen/ folder", BoundedTextForLog(subdir->GetName())); // r178 (05-4)
            continue;
        }
        try {
            const auto manifest_json = ReadPackageJson(ds_dir->GetFile("manifest.json"));
            if (!manifest_json) {
                continue;
            }
            if (!manifest_json->is_object()) {
                LOG_WARNING(Core, "DSMod: '{}' uses an unsupported package format",
                            BoundedTextForLog(subdir->GetName())); // r178 (05-4)
                continue;
            }
            // r155 (05-7): un find y por referencia, no
            // contains+at y copia del title_id por candidata.
            if (const auto id_it = manifest_json->find("title_id");
                id_it != manifest_json->end()) {
                const auto& id = *id_it;
                if (!id.is_string()) {
                    LOG_WARNING(Core, "DSMod: '{}' has an invalid title ID", BoundedTextForLog(subdir->GetName())); // r178 (05-4)
                    continue;
                }
                if (!TitleIdMatches(id.get_ref<const std::string&>(), title_id)) {
                    LOG_WARNING(Core, "DSMod: '{}' belongs to a different title",
                                BoundedTextForLog(subdir->GetName())); // r178 (05-4)
                    continue;
                }
            }
            // Compatibility gate, on the raw JSON and before anything else is interpreted: a
            // package for a newer runtime may use keys, formats or module features this build
            // cannot parse. It is selected (it is the user's package for this game) but replaced
            // by the built-in "update Eden" page.
            const auto package_file = subdir->GetFile("package.json");
            const auto package_json = ReadPackageJson(package_file);
            if (package_file && (!package_json || !package_json->is_object())) {
                LOG_WARNING(Core, "DSMod: malformed package metadata in {}", BoundedTextForLog(subdir->GetName())); // r178 (05-4)
                continue;
            }
            {
                const u32 required =
                    PackageMinRuntime(&*manifest_json, package_json ? &*package_json : nullptr);
                if (required > DualScreenRuntimeVersion) {
                    LOG_WARNING(
                        Core,
                        "DSMod: '{}' needs dual-screen runtime {} (this Eden has {}): "
                        "This package needs a newer Eden (runtime {}, have {}). Update Eden.",
                        BoundedTextForLog(subdir->GetName()), required, DualScreenRuntimeVersion, required, // r178 (05-4)
                        DualScreenRuntimeVersion);
                    return UpdateRequiredManifest(title_id, required, subdir->GetName());
                }
            }
            if (!ManifestFormatIsOne(*manifest_json)) { // r110 (05-2)
                LOG_WARNING(Core, "DSMod: '{}' uses an unsupported package format",
                            BoundedTextForLog(subdir->GetName())); // r178 (05-4)
                continue;
            }
            Manifest manifest;
            manifest.title_id = title_id;
            manifest.running_build_id = Common::HexToString(build_id, true);
            manifest.mod_dir_name = subdir->GetName();
            manifest.asset_dir = ds_dir;
            ParseManifestJson(*manifest_json, manifest);
            if (!manifest_json->contains("nav") && package_json &&
                NavDefaultOn(&*manifest_json, &*package_json)) {
                manifest.nav.enabled = true; // min_runtime >= 17 declared in package.json
            }

            // Per-build data file, named like the cheat convention: first 8 bytes of the build id.
            // Cheat files use both cases in the wild (Eden's own loader probes upper then lower),
            // and the VFS compares names exactly even on a case-insensitive filesystem.
            std::string build_id_lower = build_id_short;
            std::ranges::transform(build_id_lower, build_id_lower.begin(), [](unsigned char c) {
                return static_cast<char>(std::tolower(c));
            });
            {
                const auto& files = ds_dir->GetFiles(); // r160 (05-10)
                // r178 (05-4): idem, listado de dualscreen/.
                std::string listing;
                size_t listing_total = 0;
                for (const auto& f : files) {
                    const std::string piece_storage{f->GetName()};
                    const std::string_view piece{piece_storage};
                    listing_total += piece.size() + 1;
                    // r179 (05-5): idem, sin copiar la pieza.
                    if (listing.size() < 80) {
                        listing.append(piece.substr(0, 80 - listing.size()));
                        if (listing.size() < 80) {
                            listing += ' ';
                        }
                    }
                }
                listing = BoundedTextForLog(listing);
                if (listing_total > 80) {
                    listing += "... (" + std::to_string(listing_total) + " bytes)";
                }
                LOG_INFO(Core, "DSMod: '{}/dualscreen' contains [{}], looking for '{}.json'",
                         BoundedTextForLog(subdir->GetName()), listing, build_id_short);
            }
            for (const auto& candidate :
                 {build_id_short + ".json", build_id_lower + ".json", std::string{"data.json"}}) {
                const auto data_json = ReadPackageJson(ds_dir->GetFile(candidate));
                if (!data_json) {
                    continue;
                }
                ParsePackageDataJson(*data_json, manifest, candidate);
                break;
            }

            if (manifest.debug_page) {
                Page debug;
                debug.id = "__debug";
                debug.title = "DEPURAR OFFSETS"; // r132 (05-10)
                manifest.pages.push_back(std::move(debug));
            }
            manifest.valid = !manifest.pages.empty();
            if (!manifest.valid) {
                LOG_WARNING(Core, "DSMod: '{}' has no pages, ignoring", BoundedTextForLog(manifest.mod_dir_name)); // r178 (05-4)
                continue;
            }
            LOG_INFO(Core,
                     "DSMod: loaded '{}' ({} pages, {} points, data file '{}') for title {:016X}",
                     BoundedTextForLog(manifest.mod_dir_name), manifest.pages.size(), manifest.points.size(), // r178 (05-4)
                     manifest.build_id_file.empty() ? "none" : manifest.build_id_file, title_id);
            return manifest;
        } catch (const std::exception& error) {
            LOG_WARNING(Core, "DSMod: ignoring invalid package '{}': {}",
                        BoundedTextForLog(subdir->GetName()), BoundedTextForLog(error.what())); // r178 (05-4)
        }
    }
    LOG_INFO(Core, "DSMod: title {:016X} has no dual-screen package ({} mod dirs scanned)",
             title_id, subdirs.size());
    return std::nullopt;
}

#if EDEN_DSMOD_BUILD_DEV_TOOLS
/// Console "reload" (dev-tools builds only).
void ModRuntime::ReloadManifest() {
    std::scoped_lock bridge_lock{guest_bridge_mutex};
    if (system.GetDualScreenGuestMailbox().second != 0) {
        LOG_WARNING(Core,
                    "DSMod: restart the game to replace a package with installed guest hooks");
        return;
    }
    if (call_state != CallState::Idle || !spy_armed.empty()) {
        LOG_WARNING(Core, "DSMod reload skipped: guest bridge is active; retry after it completes");
        return;
    }
    if (!manifest.asset_dir) {
        LOG_WARNING(Core, "DSMod reload: no asset dir");
        return;
    }
    const auto mj = ReadPackageJson(manifest.asset_dir->GetFile("manifest.json"));
    if (!mj || !mj->is_object()) {
        // Nothing may change then: the data file's "derived" would otherwise be appended to the
        // old list, and every cache below would be dropped for a package that did not reload.
        LOG_WARNING(Core, "DSMod reload skipped: manifest.json does not parse");
        return;
    }
    const auto package_parent = manifest.asset_dir->GetParentDirectory();
    const auto package_file = package_parent ? package_parent->GetFile("package.json") : nullptr;
    const auto package_json = ReadPackageJson(package_file);
    if (package_file && (!package_json || !package_json->is_object())) {
        LOG_WARNING(Core, "DSMod reload skipped: invalid package.json");
        return;
    }
    if (const u32 required = PackageMinRuntime(&*mj, package_json ? &*package_json : nullptr);
        required > DualScreenRuntimeVersion) {
        LOG_WARNING(Core, "DSMod reload skipped: package needs runtime {} (have {}); restart",
                    required, DualScreenRuntimeVersion);
        return;
    }
    Manifest replacement;
    if (!PrepareDualScreenManifestReload(*mj, manifest, replacement)) {
        LOG_WARNING(Core, "DSMod reload skipped: invalid or unusable manifest.json");
        return;
    }
    // Validate the complete replacement before stopping a worker or shutting down the module.
    // Do not destroy an instance during a competing pause/resume transition.
    // Its destructor may need the write service to release temporary native input.
    if (!RunWithGuestStopped([this] {
            StopRedrawWorker();
            ShutdownGameModule();
        })) {
        LOG_WARNING(Core, "DSMod reload deferred: guest suspension is busy; retry reload");
        return;
    }
    // r221 (05-1): current_page y settings_return_page son
    // indices del manifiesto viejo; tras la recarga solo se
    // acotaba current_page, asi que reordenar/quitar paginas
    // dejaba al jugador en otra pagina y el «volver» de
    // ajustes apuntaba a la que ocupara ese indice (ABA).
    // Se guardan los id y se remapean tras el data file.
    const std::optional<std::string> old_current_id =
        current_page < manifest.pages.size()
            ? std::optional<std::string>{manifest.pages[current_page].id}
            : std::nullopt;
    const std::optional<std::string> old_return_id =
        settings_return_page < manifest.pages.size()
            ? std::optional<std::string>{manifest.pages[settings_return_page].id}
            : std::nullopt;
    {
        manifest = std::move(replacement);
        // Runtime 25: the freshly parsed widgets are the authored default, not whatever the old
        // manifest's canvas_alt last swapped them to -- forget the old debounce state so
        // SelectCanvas re-derives and re-applies it from scratch (mod_redraw.cpp).
        canvas_alt_active = false;
        canvas_alt_pending = false;
        derived_order_list = nullptr;
        shared_page.reset();
        if (!mj->contains("nav")) {
            // As Discover: a min_runtime >= 17 in package.json (next to dualscreen/) turns the
            // default navigation on too.
            const auto parent = manifest.asset_dir->GetParentDirectory();
            const auto pj = parent ? ReadPackageJson(parent->GetFile("package.json")) : std::nullopt;
            if (pj && NavDefaultOn(&*mj, &*pj)) {
                manifest.nav.enabled = true;
            }
        }
    }
    if (!manifest.data_file.empty()) {
        // r116 (05-2): the whole data file, as Discover parses it
        // over the manifest -- re-adding only points/derived/
        // sprite_map left the old file's rooms, zones, symbols,
        // spies, patches and il2cpp layout in place (Prepare
        // cleared them with the manifest's own), so a reload
        // could neither drop nor change them. A data file that
        // no longer parses leaves the manifest-only package a
        // cold start would also get past Discover's skip... it
        // would skip the package there; here the manifest is
        // already swapped, so say so and keep it manifest-only
        // rather than throwing through the tick.
        if (const auto dj = ReadPackageJson(manifest.asset_dir->GetFile(manifest.data_file))) {
            try {
                // r217 (05-2): ParsePackageDataJson mutates in place,
                // section by section; a throw midway (a bad zone id, an
                // allocation) left the points/derived/map/patches parsed
                // so far in the live manifest while the log said
                // "manifest alone". Parse into a copy and commit whole.
                Manifest with_data = manifest;
                ParsePackageDataJson(*dj, with_data, manifest.data_file);
                manifest = std::move(with_data);
            } catch (const std::exception& error) {
                LOG_WARNING(Core, "DSMod reload: data file '{}' does not parse ({}); "
                                  "continuing with the manifest alone",
                            BoundedTextForLog(manifest.data_file), BoundedTextForLog(error.what())); // r178 (05-4)
            }
        }
    }
    {
        // This console-"reload"-triggered reset is a tick-thread writer of image_cache outside
        // GetImage's own call chain -- guard it the same way every other image_cache touch is
        // guarded.
        std::scoped_lock ilk{asset_cache_mutex};
        image_cache.clear();
        image_failed.clear(); // r228 (05-1): con su cerrojo, como image_cache
    }
    map_water_solid.clear();
    map_water_pixels.clear();
    ResetNxAssets();
    canvas.SetFont(nullptr, nullptr);
    canvas.SetFontPages(nullptr);
    font_metrics = {};
    font_ready = false;
    DropFontPages(); // runtime 17 paged font
    font_module_attempts = 0;
    font_retry_tick = 0;
    font_epoch = {};
    font_redecode = false;
    {
        // Same reasoning as above, for the map_state_mutex cluster.
        std::scoped_lock mlk{map_state_mutex};
        map_geometry.clear();
        map_category.clear();
        map_walls.clear();
        map_occ_dead.clear();
        map_vig_dispelled.clear();
        map_door_open.clear();
        map_item_picked.clear();
        map_item_unveiled.clear();
        map_item_veiled.clear();
        map_visited.clear();
        game_vis_areas.clear();
        water_boxes.clear();
        map_border.clear();
        map_composite_memo.clear(); // PNRT: the memo's composites were built from the manifest that is going
        map_unlocked = map_zone_inactive = map_zone_alert = false;
        ++water_gen;
        ++zone_gen;
        ++wall_gen;
        ++marker_gen;
    }
    live_scenario.clear();
    last_in_game = -1;
    {
        // This console-"reload"-triggered reset is a tick-thread writer of the
        // PublishGpuComposite bookkeeping OUTSIDE that function's own call chain -- the same class
        // of hazard already guarded for `image_cache`/`map_state_mutex` above, real for these
        // fields too because PublishGpuComposite can run on the redraw worker.
        std::scoped_lock composite_lock{gpu_composite_mutex};
        last_atlas_key.clear();
        last_atlas_image.reset();
        last_hud_hash_valid = false;
        hud_slot_canvas = nullptr;
        map_pub_current.reset();
        map_pub_previous.reset();
        map_pub_epoch = 0;
        last_map_key.clear();
        last_pulse_key.clear();
        last_pulse_present = false;
        last_map_fade_epoch = std::numeric_limits<u64>::max();
    }
    ui_signature_valid = false;
    widget_sig_page = ~size_t{0}; // a hot-reload can change widget definitions/order outright
    sequence_last_run.clear();
    // r228 (05-3): los valores spy/sequence del manifiesto
    // viejo se seguian publicando cada tick (SampleState) y
    // el modulo podia leer textos viejos por __sequence:
    // tras recargar sin esas definiciones. Fuera con el resto
    // del estado del manifiesto anterior.
    spy_values.clear();
    sequence_values.clear();
    sequence_addresses.clear();
    sequence_texts.clear();
    {
        std::scoped_lock view_lock{view_mutex};
        view_state.clear();
        map_follow_state.clear();
        ++follow_state_epoch;
    }
    {
        const auto remap =
            [this](const std::optional<std::string>& id) -> std::optional<size_t> {
            if (!id) {
                return std::nullopt;
            }
            for (size_t i = 0; i < manifest.pages.size(); ++i) {
                if (manifest.pages[i].id == *id) {
                    return i;
                }
            }
            return std::nullopt;
        };
        if (const auto at = remap(old_current_id)) {
            current_page = *at;
        } else if (!manifest.pages.empty() && current_page >= manifest.pages.size()) {
            current_page = manifest.pages.size() - 1;
        }
        settings_return_page = remap(old_return_id).value_or(0);
    }
    interact_groups_ready = false;
    map_groups_ready = false;
    map_draw_records.clear();
    {
        // Reset both halves of the map_records_mutex-guarded pair together.
        std::scoped_lock rlk{map_records_mutex};
        map_draw_records_published.clear();
        map_records_page = ~size_t{0};
    }
    derived_index.clear();
    derived_held.clear();
    // Caches keyed by the old manifest's objects or its symbols.
    text_scan_cache.clear();
    text_scan_attempt.clear();
    entry_array_cache.clear();
    entry_array_cursor.clear(); // r130 (06-5): sweep state of the old manifest's specs, as the cache above
    entry_array_swept_tick.clear(); // r130 (06-5)
    pattern_cache.clear();
    symbol_cache.clear();
    method_info_cache.clear();
    // r131 (05-10): the IL2CPP class caches are keyed by the old
    // manifest's class names and layout too -- a kept miss tick
    // suppressed the retry, a kept cursor resumed mid-module
    // instead of the whole first lap, and a kept slot/name
    // address was served without revalidation.
    class_slot_cache.clear();
    class_name_address_cache.clear();
    class_slot_miss_tick.clear();
    class_slot_cursor.clear();
    class_slot_slice_tick.clear();
    // r131 (06-1): SelectLiveInventory's state is not keyed by
    // spec at all -- with a changed stride/value offset the
    // confirmed selection was returned on the vtable test
    // alone, and the hash baseline/cursor were the old spec's.
    entry_inv_confirmed = {};
    entry_inv_sel = {};
    entry_inv_first = {};
    entry_inv_cursor = {};
    entry_inv_swept_tick = {};
    entry_inv_confirm_tick = {};
    entry_inv_confirm_hash = {};
    entry_inv_frozen_checks = {};
    entry_inv_hash.clear();
    entry_inv_scan_now.clear();
    page_bind_state.clear(); // re-arm cold against the fresh manifest.page_binds
    chart_sampler.Reset();   // runtime 17: chart keys follow the new pages
    ResetInteraction("reload");
    CancelAnimations("reload");
    LOG_INFO(Core, "DSMod reloaded: {} pages, {} points, {} derived", manifest.pages.size(),
             manifest.points.size(), manifest.derived.size());
    InitializeGameModule();
}
#endif

} // namespace Core::Mods
