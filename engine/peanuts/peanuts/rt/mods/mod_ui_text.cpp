// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Text: the built-in 3x5 font, UTF-8 decoding (a byte that is not well-formed UTF-8 draws as
// Latin-1), the plain stand-in for a code point a font lacks, and the Canvas text calls:
// MeasureText, LayoutText (wrap, max_lines, ellipsis; cached per canvas), DrawTextBlock,
// DrawTextAligned, DrawText, FindGlyph, inline icons from a second font (TextIconBase code
// points), and colour tags ("{c:#AARRGGBB}".."{/c}", SetColorMarkup). With a game font set, a
// glyph is an alpha mask blitted by DrawImageRegion (mod_ui_image.cpp) in the caller's colour;
// the built-in font draws FillRect cells.
// Not here: the map's label bitmaps (mod_ui_map_widget.cpp), text bounds for dirty rects
// (WidgetTextBounds, mod_ui_widget_state.cpp).

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <memory>
#include <string>
#include <string_view>
#include <vector>
#include <stddef.h> // r129 (05-4): direct, not via transitive headers
#include <utility> // r129 (05-4): direct, not via transitive headers

#include "common/cityhash.h"
#include "core/mods/mod_font_pages.h"
#include "core/mods/mod_msbt.h"
#include "core/mods/mod_ui.h"

namespace Core::Mods {

namespace {
// r86: DrawText/DrawIcon cast pen/baseline/glyph sizes straight from f32 to s32: an
// extreme manifest scale (or a font with line_height 0, which HasFont does not refuse)
// made ratio/pen inf or NaN and the cast UB, where MeasureText already saturated.
// Every pixel cast goes through here; non-finite is 0, finite clamps to +-2^29.
s32 SatPx(f32 v) {
    if (!std::isfinite(v)) {
        return 0;
    }
    return static_cast<s32>(std::clamp(v, -536870912.0f, 536870912.0f));
}
// 3x5 bitmap font, 3 bits per row, MSB = leftmost pixel.
const std::array<u8, 5>& Glyph(char c) {
    static const std::array<std::array<u8, 5>, 10> digits{{{7, 5, 5, 5, 7},
                                                           {2, 6, 2, 2, 7},
                                                           {7, 1, 7, 4, 7},
                                                           {7, 1, 7, 1, 7},
                                                           {5, 5, 7, 1, 1},
                                                           {7, 4, 7, 1, 7},
                                                           {7, 4, 7, 5, 7},
                                                           {7, 1, 1, 1, 1},
                                                           {7, 5, 7, 5, 7},
                                                           {7, 5, 7, 1, 7}}};
    static const std::array<std::array<u8, 5>, 26> letters{
        {{2, 5, 7, 5, 5}, {6, 5, 6, 5, 6}, {7, 4, 4, 4, 7}, {6, 5, 5, 5, 6}, {7, 4, 7, 4, 7},
         {7, 4, 7, 4, 4}, {7, 4, 5, 5, 7}, {5, 5, 7, 5, 5}, {7, 2, 2, 2, 7}, {1, 1, 1, 5, 7},
         {5, 5, 6, 5, 5}, {4, 4, 4, 4, 7}, {5, 7, 7, 5, 5}, {6, 5, 5, 5, 5}, {7, 5, 5, 5, 7},
         {7, 5, 7, 4, 4}, {7, 5, 5, 7, 1}, {7, 5, 6, 5, 5}, {7, 4, 7, 1, 7}, {7, 2, 2, 2, 2},
         {5, 5, 5, 5, 7}, {5, 5, 5, 5, 2}, {5, 5, 7, 7, 5}, {5, 5, 2, 5, 5}, {5, 5, 2, 2, 2},
         {7, 1, 2, 4, 7}}};
    static const std::array<u8, 5> colon{0, 2, 0, 2, 0};
    static const std::array<u8, 5> dash{0, 0, 7, 0, 0};
    static const std::array<u8, 5> dot{0, 0, 0, 0, 2};
    static const std::array<u8, 5> slash{1, 1, 2, 4, 4};
    static const std::array<u8, 5> percent{5, 1, 2, 4, 5};
    static const std::array<u8, 5> plus{0, 2, 7, 2, 0};
    static const std::array<u8, 5> comma{0, 0, 0, 2, 4};
    static const std::array<u8, 5> space{0, 0, 0, 0, 0};

    if (c >= '0' && c <= '9') {
        return digits[static_cast<size_t>(c - '0')];
    }
    if (c >= 'A' && c <= 'Z') {
        return letters[static_cast<size_t>(c - 'A')];
    }
    if (c >= 'a' && c <= 'z') {
        return letters[static_cast<size_t>(c - 'a')];
    }
    switch (c) {
    case ':':
        return colon;
    case '-':
        return dash;
    case '.':
        return dot;
    case '/':
        return slash;
    case '%':
        return percent;
    case '+':
        return plus;
    case ',':
        return comma;
    default:
        return space;
    }
}

/// Next codepoint of a UTF-8 string, advancing `i`. Manifest text is UTF-8 ("Dampé's Shack"); a
/// byte that does not start a well-formed sequence is taken as Latin-1 on its own, so a string
/// that was written byte-wise still draws as before.
char32_t NextCodepoint(std::string_view text, size_t& i) {
    const auto b0 = static_cast<unsigned char>(text[i]);
    size_t len = 0;
    char32_t cp = 0;
    if ((b0 & 0xE0) == 0xC0) {
        len = 2;
        cp = b0 & 0x1F;
    } else if ((b0 & 0xF0) == 0xE0) {
        len = 3;
        cp = b0 & 0x0F;
    } else if ((b0 & 0xF8) == 0xF0) {
        len = 4;
        cp = b0 & 0x07;
    }
    if (len == 0 || i + len > text.size()) {
        ++i;
        return b0;
    }
    for (size_t k = 1; k < len; ++k) {
        const auto b = static_cast<unsigned char>(text[i + k]);
        if ((b & 0xC0) != 0x80) {
            ++i;
            return b0;
        }
        cp = (cp << 6) | (b & 0x3F);
    }
    static constexpr std::array<char32_t, 5> min_for_len{0, 0, 0x80, 0x800, 0x10000};
    if (cp < min_for_len[len] || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        ++i;
        return b0; // overlong / out of range: not UTF-8 after all
    }
    i += len;
    return cp;
}

/// A stand-in for a codepoint a font has no glyph for: typographic punctuation becomes its ASCII
/// twin, Latin-1 letters their base letter (the built-in font has A-Z only). 0 = no stand-in.
char32_t FallbackCodepoint(char32_t c) {
    // U+00C0..U+00FF
    static constexpr std::string_view latin1 =
        "AAAAAAACEEEEIIIIDNOOOOO*OUUUUYTSaaaaaaaceeeeiiiidnooooo/ouuuuyty";
    if (c >= 0xC0 && c <= 0xFF) {
        return static_cast<char32_t>(latin1[c - 0xC0]);
    }
    switch (c) {
    case 0x2018:
    case 0x2019:
        return '\'';
    case 0x201C:
    case 0x201D:
        return '"';
    case 0x2013:
    case 0x2014:
        return '-';
    case 0x2026:
        return '.';
    case 0x00A0:
        return ' ';
    default:
        return 0;
    }
}

bool IsIconCodepoint(char32_t c) {
    return c >= TextIconBase && c <= TextIconLast;
}

/// A colour tag at text[i]: "{c:#AARRGGBB}" (open) or "{/c}" (close). len 0 = not a tag.
struct MarkupTag {
    size_t len{0};
    bool close{false};
    u32 color{0};
};
MarkupTag ReadMarkupTag(std::string_view text, size_t i) {
    const std::string_view rest = text.substr(i);
    if (rest.starts_with("{/c}")) {
        return {4, true, 0};
    }
    if (rest.size() < 13 || !rest.starts_with("{c:#") || rest[12] != '}') {
        return {};
    }
    u32 color = 0;
    for (size_t k = 4; k < 12; ++k) {
        const char c = rest[k];
        const u32 digit = c >= '0' && c <= '9'   ? static_cast<u32>(c - '0')
                          : c >= 'a' && c <= 'f' ? static_cast<u32>(c - 'a' + 10)
                          : c >= 'A' && c <= 'F' ? static_cast<u32>(c - 'A' + 10)
                                                 : 16u;
        if (digit == 16u) {
            return {};
        }
        color = (color << 4) | digit;
    }
    return {13, false, color};
}

/// The end of the whole tag when `markup` is on and one starts at text[i], else of one code point.
size_t NextUnitEnd(std::string_view text, size_t i, bool markup) {
    if (markup) {
        if (const MarkupTag tag = ReadMarkupTag(text, i); tag.len > 0) {
            return i + tag.len;
        }
    }
    NextCodepoint(text, i);
    return i;
}

/// Drops trailing spaces; with `markup`, also the spaces before trailing colour tags, which stay
/// ("red {/c}" -> "red{/c}"), so a centred line or an ellipsis is not pushed off by a blank.
void TrimTrailingSpaces(std::string& s, bool markup) {
    // r148 (05-4): insert(0) por etiqueta final desplazaba
    // las ya recogidas; una línea acabada en miles de
    // «{/c} {/c}…» era cuadrática. Se recogen los tramos
    // desde el final y se reconstruye una vez, mismo texto.
    size_t end = s.size();
    std::vector<std::pair<size_t, size_t>> tags; // (inicio, fin), de atrás adelante
    while (true) {
        while (end > 0 && s[end - 1] == ' ') {
            --end;
        }
        if (!markup || end == 0 || s[end - 1] != '}') {
            break;
        }
        const size_t brace = s.rfind('{', end - 1);
        if (brace == std::string::npos || brace + ReadMarkupTag(s, brace).len != end) {
            break;
        }
        tags.emplace_back(brace, end);
        end = brace;
    }
    if (tags.empty()) {
        s.resize(end);
        return;
    }
    std::string out;
    out.reserve(end + (s.size() - end));
    out.append(s, 0, end);
    for (auto it = tags.rbegin(); it != tags.rend(); ++it) {
        out.append(s, it->first, it->second - it->first);
    }
    s = std::move(out);
}

/// Whether `s` holds anything besides colour tags (with `markup`; else whether it is non-empty).
bool HasTextBesidesTags(std::string_view s, bool markup) {
    if (!markup) {
        return !s.empty();
    }
    // r191 (05-7): TextMarkupBytes escaneaba el texto
    // entero (de megas en un literal) para un si/no que
    // el primer byte que no es etiqueta ya decide; las
    // etiquetas solo empiezan en '{'. Mismo veredicto.
    for (size_t i = 0; i < s.size();) {
        const size_t brace = s.find('{', i);
        if (brace == std::string_view::npos || brace > i) {
            return true;
        }
        const size_t len = ReadMarkupTag(s, i).len;
        if (len == 0) {
            return true;
        }
        i += len;
    }
    return false;
}

/// Whether a colour span is still open at the end of `s`.
bool SpanOpenAtEnd(std::string_view s) {
    bool open = false;
    for (size_t i = 0; i < s.size();) {
        const MarkupTag tag = ReadMarkupTag(s, i);
        if (tag.len > 0) {
            open = !tag.close;
            i += tag.len;
        } else {
            ++i;
        }
    }
    return open;
}
} // namespace

size_t TextMarkupBytes(std::string_view text) {
    // r191 (05-7): byte a byte con ReadMarkupTag en cada
    // posicion, por widget de texto y tick en los bounds
    // (un literal de megas sin etiquetas lo pagaba
    // entero); las etiquetas solo empiezan en '{', asi
    // que se salta al siguiente. Mismos bytes.
    size_t bytes = 0;
    for (size_t i = 0; i < text.size();) {
        const size_t brace = text.find('{', i);
        if (brace == std::string_view::npos) {
            break;
        }
        const size_t len = ReadMarkupTag(text, brace).len;
        bytes += len;
        i = brace + (len > 0 ? len : 1);
    }
    return bytes;
}

std::string FormatGroupedNumber(s64 value, s32 pad, std::string_view sep) {
    char digits[48];
    std::snprintf(digits, sizeof(digits), "%0*lld", std::clamp(pad, 0, 40),
                  static_cast<long long>(value));
    std::string_view d = digits;
    std::string out;
    // r140 (05-3): dígitos más un separador cada tres y el signo.
    out.reserve(d.size() + (d.size() / 3) * sep.size() + 1);
    if (!d.empty() && d.front() == '-') {
        out += '-';
        d.remove_prefix(1);
    }
    for (size_t i = 0; i < d.size(); ++i) {
        if (i > 0 && (d.size() - i) % 3 == 0) {
            out += sep;
        }
        out += d[i];
    }
    return out;
}

char32_t TextFallbackCodepoint(char32_t c) {
    return FallbackCodepoint(c);
}

s32 Canvas::MeasureText(std::string_view text, s32 scale) const {
    if (scale <= 0) {
        scale = 1;
    }
    const f32 wanted = static_cast<f32>(scale) * 5.0f;
    if (HasFont() && font_metrics->line_height > 0) {
        const f32 ratio = wanted / static_cast<f32>(font_metrics->line_height);
        f32 pen = 0.0f;
        for (size_t i = 0; i < text.size();) {
            if (const size_t tag = color_markup ? ReadMarkupTag(text, i).len : 0; tag > 0) {
                i += tag;
                continue;
            }
            const char32_t cp = NextCodepoint(text, i);
            if (cp == '\n') {
                continue;
            }
            if (IsIconCodepoint(cp)) {
                pen += IconAdvance(cp - TextIconBase, wanted, scale);
            } else {
                const auto* g = FindGlyph(cp);
                pen += g == nullptr ? wanted * 0.5f : static_cast<f32>(g->advance) * ratio;
            }
            // r175 (05-7): se recorria el texto entero aunque pen ya
            // pasara la saturacion de SatPx (2^29); los incrementos
            // (advance/icono/fallback) no restan, asi que el
            // resultado ya no puede bajar del tope. Mismo SatPx.
            if (pen > 536870912.0f) {
                return SatPx(pen);
            }
        }
        // r55: pen puede pasar de s32 (scale/texto extremos) y el cast era UB; saturado a
        // 2^29 como la geometría repeat, de sobra para cualquier canvas (tope 8192).
        return SatPx(pen);
    }
    s32 glyphs = 0; // 3 px glyph + 1 px gap per codepoint, built-in font
    f32 icons = 0.0f;
    for (size_t i = 0; i < text.size();) {
        if (const size_t tag = color_markup ? ReadMarkupTag(text, i).len : 0; tag > 0) {
            i += tag;
            continue;
        }
        const char32_t cp = NextCodepoint(text, i);
        if (cp == '\n') {
            continue;
        }
        if (IsIconCodepoint(cp)) {
            icons += IconAdvance(cp - TextIconBase, wanted, scale);
            // r175 (05-7): como en la rama con fuente.
            if (icons >= 536870912.0f) {
                return s32{1} << 29;
            }
            continue;
        }
        ++glyphs;
        if (s64{glyphs} * 4 * scale > (s64{1} << 29)) {
            return s32{1} << 29;
        }
    }
    // r55: glyphs * 4 * scale desbordaba s32 con scale o texto extremos; en s64 saturado.
    const s64 width = s64{glyphs} * 4 * scale +
                      static_cast<s64>(std::clamp(icons, -536870912.0f, 536870912.0f));
    return static_cast<s32>(std::clamp<s64>(width, -(s64{1} << 29), s64{1} << 29));
}

f32 Canvas::TextAscentPx(f32 cap) const {
    if (HasFont() && font_metrics->ascent > 0 && font_metrics->line_height > 0) {
        return static_cast<f32>(font_metrics->ascent) * cap /
               static_cast<f32>(font_metrics->line_height);
    }
    return cap * 1.44f; // the game font's ascent over its cap height (49 / 34)
}

bool Canvas::IconDrawable(char32_t glyph) const {
    return icon_atlas != nullptr && icon_metrics != nullptr && icon_atlas->Valid() &&
           (icon_metrics->ascent > 0 || icon_metrics->line_height > 0) &&
           icon_metrics->Find(glyph) != nullptr;
}

f32 Canvas::IconAdvance(char32_t glyph, f32 cap, s32 scale) const {
    // r189 (05-6): IconDrawable ya hacia Find(glyph) y aqui
    // se repetia por icono medido/dibujado; una vez, mismo
    // avance y mismo orden de juicios.
    if (icon_atlas != nullptr && icon_metrics != nullptr && icon_atlas->Valid() &&
        (icon_metrics->ascent > 0 || icon_metrics->line_height > 0)) {
        if (const FontGlyph* const g = icon_metrics->Find(glyph); g != nullptr) {
            const f32 icon_ascent = static_cast<f32>(
                icon_metrics->ascent > 0 ? icon_metrics->ascent : icon_metrics->line_height);
            return static_cast<f32>(g->advance) * TextAscentPx(cap) / icon_ascent;
        }
    }
    if (icon_pending) {
        return TextAscentPx(cap); // the icon's space, left blank until its font lands
    }
    std::string alt = "(";
    Msbt::AppendUtf8(alt, glyph);
    alt += ')';
    return static_cast<f32>(MeasureText(alt, scale));
}

f32 Canvas::DrawIcon(f32 pen, f32 baseline, char32_t glyph, f32 cap, s32 scale, u32 argb) {
    // r189 (05-6): gemelo de IconAdvance, Find una vez.
    const FontGlyph* const g =
        icon_atlas != nullptr && icon_metrics != nullptr && icon_atlas->Valid() &&
                (icon_metrics->ascent > 0 || icon_metrics->line_height > 0)
            ? icon_metrics->Find(glyph)
            : nullptr;
    if (g != nullptr) {
        const f32 icon_ascent = static_cast<f32>(
            icon_metrics->ascent > 0 ? icon_metrics->ascent : icon_metrics->line_height);
        const f32 ratio = TextAscentPx(cap) / icon_ascent;
        if (g->w > 0 && g->h > 0) {
            const s32 gx = SatPx(pen + static_cast<f32>(g->bearing_x) * ratio);
            const s32 gy = SatPx(baseline - static_cast<f32>(g->bearing_y) * ratio);
            const s32 gw = std::max(1, SatPx(static_cast<f32>(g->w) * ratio));
            const s32 gh = std::max(1, SatPx(static_cast<f32>(g->h) * ratio));
            if (icon_silhouette) {
                DrawImageMask(gx, gy, gw, gh, *icon_atlas, g->x, g->y, g->w, g->h, argb);
            } else {
                // Full-colour icons: only the text's alpha applies.
                DrawImageRegion(gx, gy, gw, gh, *icon_atlas, g->x, g->y, g->w, g->h,
                                (argb & 0xFF000000u) | 0x00FFFFFFu);
            }
        }
        return static_cast<f32>(g->advance) * ratio;
    }
    if (icon_pending) {
        return TextAscentPx(cap);
    }
    std::string alt = "(";
    Msbt::AppendUtf8(alt, glyph);
    alt += ')';
    DrawText(SatPx(pen), SatPx(baseline - cap), alt, scale, argb);
    return static_cast<f32>(MeasureText(alt, scale));
}

namespace {
u64 MixLayoutHash(u64 h, u64 v) {
    h ^= v + 0x9E3779B97F4A7C15ull + (h << 6) + (h >> 2);
    return h;
}

/// Everything about a font that text layout reads: its glyph table, the out-of-run glyphs and the
/// metrics that scale them.
u64 FontContentHash(const FontMetrics& font) {
    u64 h = Common::CityHash64(reinterpret_cast<const char*>(font.glyphs.data()),
                               font.glyphs.size() * sizeof(FontGlyph));
    h = MixLayoutHash(h, font.line_height);
    h = MixLayoutHash(h, font.first_codepoint);
    h = MixLayoutHash(h, font.ascent);
    if (font.page_h != 0) {
        h = MixLayoutHash(h, font.page_h); // runtime 17 paged font
    }
    h = MixLayoutHash(h, font.extra.size());
    u64 extra = 0; // order-free: an unordered_map's iteration order is not part of its content
    for (const auto& [c, g] : font.extra) {
        u64 e = MixLayoutHash(c, (u64{g.x} << 48) | (u64{g.y} << 32) | (u64{g.w} << 16) | g.h);
        e = MixLayoutHash(e, (u64{static_cast<u16>(g.bearing_x)} << 32) |
                                 (u64{static_cast<u16>(g.bearing_y)} << 16) | g.advance);
        extra += e;
    }
    return MixLayoutHash(h, extra);
}
} // namespace

u64 Canvas::FontsFingerprint() const {
    u64 h = HasFont() ? MixLayoutHash(1, FontContentHash(*font_metrics)) : 2;
    // Inline icons take their advance from the icon font only while it can draw them; otherwise
    // from whether it is still loading.
    const bool icons = icon_atlas != nullptr && icon_metrics != nullptr && icon_atlas->Valid();
    h = MixLayoutHash(h, icons ? FontContentHash(*icon_metrics) : 3);
    return MixLayoutHash(h, icon_pending ? 5 : 7);
}

std::vector<std::string> Canvas::LayoutText(std::string_view text, s32 scale, s32 wrap_width,
                                            s32 max_lines) const {
    return LayoutLines(text, scale, wrap_width, max_lines);
}

const std::vector<std::string>& Canvas::LayoutLines(std::string_view text, s32 scale,
                                                    s32 wrap_width, s32 max_lines) const {
    if (scale <= 0) {
        scale = 1;
    }
    if (layout.fonts_changed) {
        layout.fonts_changed = false;
        if (const u64 fp = FontsFingerprint(); fp != layout.fonts) {
            layout.fonts = fp;
            layout.lru.clear();
            layout.index.clear();
        }
    }
    u64 hash = Common::CityHash64(text.data(), text.size());
    hash = MixLayoutHash(hash, static_cast<u32>(scale));
    hash = MixLayoutHash(hash, static_cast<u32>(wrap_width));
    hash = MixLayoutHash(hash, static_cast<u32>(max_lines));
    hash = MixLayoutHash(hash, color_markup ? 11 : 13);
    const auto same = [&](const LayoutEntry& e) {
        return e.scale == scale && e.wrap == wrap_width && e.lines == max_lines &&
               e.markup == color_markup && e.fonts == layout.fonts && e.text == text;
    };
    if (const auto found = layout.index.find(hash); found != layout.index.end()) {
        if (same(*found->second)) {
            layout.lru.splice(layout.lru.begin(), layout.lru, found->second);
            return found->second->out;
        }
        layout.lru.erase(found->second); // a hash collision: the newer text takes the slot
        layout.index.erase(found);
    }
    const auto width_of = [&](std::string_view part) { return MeasureText(part, scale); };
    // r148 (05-4): medir la línea candidata entera por palabra
    // (y la pieza por unidad, y la elipsis por carácter
    // retirado) era cuadrático con wrap_width grande. Pen
    // incremental que replica la acumulación de MeasureText
    // en el mismo orden (f32 con fuente; glyphs+icons sin
    // ella), así el veredicto en el borde no cambia: sumar
    // anchuras ya redondeadas sí lo cambiaría.
    struct Pen {
        f32 pen{0.0f};
        s64 glyphs{0};
        f32 icons{0.0f};
    };
    const bool font_mode = HasFont() && font_metrics->line_height > 0;
    const f32 wanted = static_cast<f32>(scale) * 5.0f;
    const f32 ratio =
        font_mode ? wanted / static_cast<f32>(font_metrics->line_height) : 0.0f;
    const auto feed = [&](Pen& state, std::string_view part) {
        for (size_t i = 0; i < part.size();) {
            if (const size_t tag = color_markup ? ReadMarkupTag(part, i).len : 0; tag > 0) {
                i += tag;
                continue;
            }
            const char32_t cp = NextCodepoint(part, i);
            if (cp == '\n') {
                continue;
            }
            if (IsIconCodepoint(cp)) {
                const f32 advance = IconAdvance(cp - TextIconBase, wanted, scale);
                if (font_mode) {
                    state.pen += advance;
                } else {
                    state.icons += advance;
                }
                continue;
            }
            if (font_mode) {
                const auto* g = FindGlyph(cp);
                state.pen += g == nullptr ? wanted * 0.5f
                                          : static_cast<f32>(g->advance) * ratio;
            } else {
                ++state.glyphs;
            }
        }
    };
    const auto width_pen = [&](const Pen& state) {
        if (font_mode) {
            return SatPx(state.pen);
        }
        const s64 width = state.glyphs * 4 * scale +
                          static_cast<s64>(
                              std::clamp(state.icons, -536870912.0f, 536870912.0f));
        return static_cast<s32>(std::clamp<s64>(width, -(s64{1} << 29), s64{1} << 29));
    };
    std::vector<std::string> lines;
    // r138 (05-10): at least one line per paragraph; with a cap, at most max_lines survive.
    // r181 (05-2): reserva acotada y parada al llegar a
    // max_lines sabiendo que queda otra linea (la final
    // del parrafo en curso o un parrafo mas): envolver
    // el texto entero para recortar al final costaba el
    // texto completo por una linea visible. Mismas
    // lineas conservadas y misma elipsis.
    lines.reserve(max_lines > 0
                      ? std::min<size_t>(static_cast<size_t>(max_lines), 1024)
                      : static_cast<size_t>(std::count(text.begin(), text.end(), '\n')) + 1);
    bool truncated = false;
    const auto full = [&] {
        return max_lines > 0 && lines.size() >= static_cast<size_t>(max_lines);
    };
    size_t start = 0;
    while (true) {
        const size_t nl = text.find('\n', start);
        const std::string_view para =
            text.substr(start, nl == std::string_view::npos ? std::string_view::npos : nl - start);
        if (wrap_width <= 0) {
            lines.emplace_back(para);
            if (full() && nl != std::string_view::npos) {
                truncated = true; // r181 (05-2): queda otro parrafo
                break;
            }
        } else {
            const size_t first_line = lines.size();
            std::string cur;
            Pen cur_pen;
            bool has_cur = false;
            size_t p = 0;
            while (true) {
                const size_t sp = para.find(' ', p);
                const std::string_view word =
                    para.substr(p, sp == std::string_view::npos ? std::string_view::npos : sp - p);
                if (has_cur) {
                    // Ninguna etiqueta cruza el espacio que une
                    // cur y word, así que alimentar por partes
                    // da el mismo pen que medir «cur word».
                    Pen cand_pen = cur_pen;
                    feed(cand_pen, " ");
                    feed(cand_pen, word);
                    if (width_pen(cand_pen) > wrap_width) {
                        lines.push_back(std::move(cur));
                        if (full()) {
                            truncated = true; // r181 (05-2): la final del parrafo sobra
                            break;
                        }
                        cur.clear();
                        has_cur = false;
                        continue; // the same word starts the next line
                    }
                    cur += ' ';
                    cur += word;
                    cur_pen = cand_pen;
                } else if (width_of(word) <= wrap_width) {
                    cur = std::string{word};
                    cur_pen = Pen{};
                    feed(cur_pen, word);
                    has_cur = true;
                } else {
                    // A word longer than a whole line (or text without spaces): by character.
                    std::string piece;
                    Pen piece_pen;
                    bool piece_has_text = false;
                    for (size_t i = 0; i < word.size();) {
                        // r189 (05-9): NextUnitEnd ya parseaba
                        // la etiqueta y piece_has_text la
                        // reparseaba por unidad; una vez.
                        const MarkupTag tag =
                            color_markup ? ReadMarkupTag(word, i) : MarkupTag{};
                        size_t j = i;
                        if (tag.len > 0) {
                            j = i + tag.len;
                        } else {
                            NextCodepoint(word, j);
                        }
                        const bool es_etiqueta = tag.len > 0 && tag.len == j - i;
                        const std::string_view unit = word.substr(i, j - i);
                        Pen next_pen = piece_pen;
                        feed(next_pen, unit);
                        // A piece of colour tags only (no width) never makes a line of its own.
                        if (piece_has_text && width_pen(next_pen) > wrap_width) {
                            lines.push_back(std::move(piece));
                            if (full()) {
                                truncated = true; // r181 (05-2)
                                break;
                            }
                            piece = std::string{unit};
                            piece_pen = Pen{};
                            feed(piece_pen, unit);
                            piece_has_text = !es_etiqueta; // r189 (05-9)
                        } else {
                            piece += unit;
                            piece_pen = next_pen;
                            if (!es_etiqueta) { // r189 (05-9)
                                piece_has_text = true;
                            }
                        }
                        i = j;
                    }
                    cur = std::move(piece);
                    cur_pen = piece_pen;
                    has_cur = true;
                }
                if (truncated) {
                    break; // r181 (05-2)
                }
                if (sp == std::string_view::npos) {
                    break;
                }
                p = sp + 1;
            }
            if (!truncated) {
                lines.push_back(std::move(cur));
            }
            for (size_t i = first_line; i < lines.size(); ++i) {
                // a trailing space would pull a centred line off-centre
                TrimTrailingSpaces(lines[i], color_markup);
            }
            if (!truncated && full() && nl != std::string_view::npos) {
                truncated = true; // r181 (05-2): queda otro parrafo
            }
        }
        if (truncated) {
            break;
        }
        if (nl == std::string_view::npos) {
            break;
        }
        start = nl + 1;
    }
    if (color_markup) {
        // A span left open at a line's end is re-opened at the next line's start: each line is
        // drawn on its own, from the draw colour.
        std::string open;
        for (auto& line : lines) {
            const std::string carried = open;
            for (size_t i = 0; i < line.size();) {
                const MarkupTag tag = ReadMarkupTag(line, i);
                if (tag.len > 0) {
                    open = tag.close ? std::string{} : line.substr(i, tag.len);
                }
                i += tag.len > 0 ? tag.len : 1;
            }
            line.insert(0, carried);
        }
    }
    if (truncated) { // r181 (05-2): lines ya es max_lines
        lines.resize(static_cast<size_t>(max_lines));
        const bool has_ellipsis = HasFont() && font_metrics->Find(0x2026) != nullptr &&
                                  font_metrics->Find(0x2026)->advance > 0;
        const std::string ellipsis = has_ellipsis ? "\xE2\x80\xA6" : "...";
        std::string& last = lines.back();
        TrimTrailingSpaces(last, color_markup);
        // r148 (05-4): medir «last+ellipsis» entero por carácter
        // retirado era cuadrático. La última línea recortada es
        // núcleo + etiquetas finales (anchura cero): el bucle
        // original solo cambia la anchura al cortar el núcleo,
        // así que se simula con el pen prefijo de cada unidad y
        // el mismo veredicto; las etiquetas se sueltan antes de
        // seguir cortando, como hacía el bucle.
        const std::string trimmed = last;
        size_t core_end = trimmed.size();
        // r173 (05-10): insert(begin) por lote de
        // strip_core desplazaba todas las etiquetas
        // finales en cada corte (cuadrático con una
        // línea artesanal de miles de etiquetas);
        // guardadas al revés (cada lote sale del final
        // hacia atrás) y soltadas por el frente con
        // un índice, mismo orden final.
        std::vector<std::string> tags; // finales, al revés
        size_t tags_begin = 0; // primera viva desde el frente
        const auto tags_empty = [&] {
            return tags_begin >= tags.size();
        };
        const auto strip_core = [&] {
            std::vector<std::string> found;
            while (core_end > 0) {
                if (trimmed[core_end - 1] == ' ') {
                    --core_end;
                    continue;
                }
                bool stripped = false;
                if (color_markup && trimmed[core_end - 1] == '}') {
                    for (const size_t len : {size_t{4}, size_t{13}}) {
                        if (core_end >= len &&
                            ReadMarkupTag(trimmed, core_end - len).len == len) {
                            found.push_back(trimmed.substr(core_end - len, len));
                            core_end -= len;
                            stripped = true;
                            break;
                        }
                    }
                }
                if (!stripped) {
                    break;
                }
            }
            tags.insert(tags.end(), found.begin(), found.end());
        };
        strip_core();
        if (wrap_width > 0 && (core_end > 0 || !tags_empty()) &&
            width_of(last + ellipsis) > wrap_width) {
            std::vector<Pen> prefix{Pen{}};
            std::vector<size_t> unit_ends;
            for (size_t i = 0; i < trimmed.size();) {
                const size_t j = NextUnitEnd(trimmed, i, color_markup);
                Pen state = prefix.back();
                feed(state, std::string_view{trimmed}.substr(i, j - i));
                prefix.push_back(state);
                unit_ends.push_back(j);
                i = j;
            }
            size_t units = unit_ends.size();
            const auto core_width = [&] {
                while (units > 0 && unit_ends[units - 1] > core_end) {
                    --units;
                }
                Pen state = prefix[units];
                feed(state, ellipsis);
                return width_pen(state);
            };
            while ((core_end > 0 || !tags_empty()) && core_width() > wrap_width) {
                if (!tags_empty()) {
                    tags.clear(); // anchura igual: el bucle las soltaba todas
                    tags_begin = 0;
                    continue;
                }
                size_t cut = core_end - 1;
                while (cut > 0 &&
                       (static_cast<unsigned char>(trimmed[cut]) & 0xC0) == 0x80) {
                    --cut;
                }
                core_end = cut;
                strip_core();
            }
        }
        if (color_markup) {
            // A span opened right at the cut colours nothing: drop its tag. One the cut ended
            // early is closed: the ellipsis is not part of it.
            while (!tags_empty() &&
                   !ReadMarkupTag(tags[tags_begin], 0).close) {
                ++tags_begin;
            }
        }
        last = trimmed.substr(0, core_end);
        for (size_t i = tags.size(); i-- > tags_begin;) {
            last += tags[i];
        }
        if (color_markup && SpanOpenAtEnd(last)) {
            last += "{/c}";
        }
        last += ellipsis;
    }
    if (layout.lru.size() >= LayoutCacheSize) {
        layout.index.erase(layout.lru.back().hash);
        layout.lru.pop_back();
    }
    // r181 (05-2): truncado, la cache no retiene copia
    // del texto entero (de megas) por las lineas que
    // quedan; sin texto no casa en la busqueda y se
    // reenvuelve solo hasta max_lines, como aqui.
    layout.lru.push_front(LayoutEntry{hash, truncated ? std::string{} : std::string{text},
                                      scale, wrap_width, max_lines, layout.fonts,
                                      color_markup, std::move(lines)});
    layout.index.emplace(hash, layout.lru.begin());
    return layout.lru.front().out;
}

void Canvas::BlitGlyph(s32 x, s32 y, s32 w, s32 h, const Image& atlas, s32 sx, s32 sy, s32 sw,
                       s32 sh, u32 argb, f32 baseline, bool mask) {
    if (text_slant_tan == 0.0f || h <= 0 || sh <= 0) {
        if (mask) {
            DrawImageMask(x, y, w, h, atlas, sx, sy, sw, sh, argb);
        } else {
            DrawImageRegion(x, y, w, h, atlas, sx, sy, sw, sh, argb);
        }
        return;
    }
    // Sheared: every destination scanline takes the atlas row the whole blit would have
    // sampled (nearest, row * sh / h) and moves right by its height above the baseline, so a
    // glyph keeps its shape and the line keeps its baseline.
    for (s32 row = 0; row < h; ++row) {
        const s32 src_row = sy + static_cast<s32>(static_cast<s64>(row) * sh / h);
        const f32 above = baseline - (static_cast<f32>(y) + static_cast<f32>(row)) - 1.0f;
        const f32 lean_f = above * text_slant_tan;   // rounded as lround was, NaN-safe
        const s32 lean = SatPx(lean_f >= 0 ? lean_f + 0.5f : lean_f - 0.5f);
        if (mask) {
            DrawImageMask(SatPx(static_cast<f32>(x) + static_cast<f32>(lean)), SatPx(static_cast<f32>(y) + static_cast<f32>(row)), w, 1, atlas, sx, src_row, sw, 1, argb);
        } else {
            DrawImageRegion(SatPx(static_cast<f32>(x) + static_cast<f32>(lean)), SatPx(static_cast<f32>(y) + static_cast<f32>(row)), w, 1, atlas, sx, src_row, sw, 1, argb);
        }
    }
}

void Canvas::DrawTextBlock(s32 x, s32 y, std::string_view text, s32 scale, u32 argb, s32 align,
                           s32 wrap_width, s32 max_lines, s32 line_gap) {
    if (scale <= 0) {
        scale = 1;
    }
    const s64 pitch = s64{scale} * 5 + (line_gap >= 0 ? line_gap : s64{scale} * 3);
    // By reference: nothing below lays text out again (DrawTextAligned only measures and draws).
    const auto& lines = LayoutLines(text, scale, wrap_width, max_lines);
    for (size_t i = 0; i < lines.size(); ++i) {
        // r55: i * pitch en s64 saturado; en s32 desbordaba con line_gap/líneas extremos.
        const s64 ly = std::clamp<s64>(y + static_cast<s64>(i) * pitch, -(s64{1} << 29),
                                       s64{1} << 29);
        DrawTextAligned(x, static_cast<s32>(ly), lines[i], scale, argb, align);
    }
}

const FontGlyph* Canvas::FindGlyph(char32_t c) const {
    if (font_metrics == nullptr) {
        return nullptr;
    }
    if (const auto* g = font_metrics->Find(c); g != nullptr) {
        return g;
    }
    const char32_t alt = FallbackCodepoint(c);
    return alt != 0 ? font_metrics->Find(alt) : nullptr;
}

void Canvas::DrawTextAligned(s32 x, s32 y, std::string_view text, s32 scale, u32 argb, s32 align) {
    if (align == 1 || align == 2) {   // r86: x - measure overflowed s32 at the extremes
        const s64 nx = s64{x} - MeasureText(text, scale) / (align == 1 ? 2 : 1);
        x = static_cast<s32>(std::clamp<s64>(nx, s64{-2147483647 - 1}, s64{2147483647}));
    }
    DrawText(x, y, text, scale, argb);
}

void Canvas::DrawText(s32 x, s32 y, std::string_view text, s32 scale, u32 argb) {
    if (scale <= 0) {
        scale = 1;
    }
    // Colour tags: always skipped, obeyed only off an outline copy. A package outlines a label
    // with offset copies of it in the outline colour ("outline_copy": everything in one colour);
    // those must not pick up the spans, only the main copy does.
    const u32 base = argb;
    const auto markup_tag = [&](size_t& i) {
        if (!color_markup) {
            return false;
        }
        const MarkupTag tag = ReadMarkupTag(text, i);
        if (tag.len == 0) {
            return false;
        }
        if (!outline_copy) {
            argb = tag.close ? base : tag.color;
        }
        i += tag.len;
        return true;
    };
    if (HasFont() && font_metrics->line_height > 0) {
        // The game's own font. Its atlas keeps coverage in alpha, so each glyph is a mask that
        // the caller's colour is painted through -- the same label code gets the game's
        // lettering without any of it being shipped.
        //
        // The built-in font is five pixels tall and drawn at `scale`, so match that: a scale of
        // three means fifteen pixels, and the real font is scaled to suit rather than to its
        // own design size.
        const f32 wanted = static_cast<f32>(scale) * 5.0f;
        const f32 ratio = wanted / static_cast<f32>(font_metrics->line_height);
        const f32 baseline = static_cast<f32>(y) + wanted;
        // Optional outline: the glyph mask stamped in the outline colour around a ring first
        // (16 directions), then the fill on top -- the game's HUD lettering. Optional rise: glyph
        // i sits i * text_rise pixels higher, as the game's HUD digits step up.
        const bool outline = text_outline_px > 0 && (text_outline >> 24) != 0;
        // Runtime 17: a paged font's glyph comes from its page (y within the page); the page in
        // hand is kept across glyphs, so a run of text locks the page cache once per page change.
        std::shared_ptr<const Image> page_hold;
        u32 page_now = ~0u;
        const auto glyph_atlas = [&](const FontGlyph& g, s32& sy) -> const Image* {
            const u32 page_h = font_metrics->page_h;
            if (page_h == 0 || font_pages == nullptr) {
                sy = g.y;
                return font_atlas;
            }
            const u32 page = g.y / page_h;
            sy = static_cast<s32>(g.y % page_h);
            if (page != page_now) {
                page_hold = font_pages->Get(page);
                page_now = page;
            }
            if (page_hold == nullptr) {
                glyphs_pending = true;
            }
            return page_hold.get();
        };
        // r169 (05-10): r*dir se multiplicaba por glifo con
        // contorno (16 productos por glifo); offsets una
        // vez por texto, mismos float.
        std::array<std::pair<f32, f32>, 16> outline_off{};
        if (outline) {
            static const std::array<std::pair<f32, f32>, 16> dirs = [] {
                std::array<std::pair<f32, f32>, 16> d{};
                for (int k = 0; k < 16; ++k) {
                    const f32 a = static_cast<f32>(k) * 0.39269908f; // 2*pi/16
                    d[static_cast<size_t>(k)] = {std::cos(a), std::sin(a)};
                }
                return d;
            }();
            const f32 r = static_cast<f32>(text_outline_px);
            for (int k = 0; k < 16; ++k) {
                outline_off[static_cast<size_t>(k)] = {
                    r * dirs[static_cast<size_t>(k)].first,
                    r * dirs[static_cast<size_t>(k)].second};
            }
        }
        for (int pass = outline ? 0 : 1; pass < 2; ++pass) {
            f32 pen = static_cast<f32>(x);
            s32 index = 0;
            argb = base; // colour spans restart with each pass
            for (size_t i = 0; i < text.size();) {
                // The outline pass skips colour tags too; it always paints the outline colour.
                if (markup_tag(i)) {
                    continue;
                }
                const char32_t cp = NextCodepoint(text, i);
                if (cp == '\n') {
                    continue;
                }
                if (IsIconCodepoint(cp)) {
                    if (pass == 1)
                        pen += DrawIcon(pen, baseline, cp - TextIconBase, wanted, scale, argb);
                    else
                        pen += wanted; // placeholder advance in the outline pass
                    continue;
                }
                const auto* g = FindGlyph(cp);
                if (g == nullptr) {
                    pen += wanted * 0.5f;
                    continue;
                }
                // Only digits rise ("35 WONDER SEEDS": the 3 and 5 step up, the words do not).
                const bool digit = cp >= '0' && cp <= '9';
                const f32 lift = digit ? text_rise * static_cast<f32>(index++) : 0.0f;
                if (g->w > 0 && g->h > 0) {
                    const s32 gx = SatPx(pen + static_cast<f32>(g->bearing_x) * ratio);
                    const s32 gy = SatPx(baseline - lift -
                                         static_cast<f32>(g->bearing_y) * ratio);
                    const s32 gw = std::max(1, SatPx(static_cast<f32>(g->w) * ratio));
                    const s32 gh = std::max(1, SatPx(static_cast<f32>(g->h) * ratio));
                    s32 sy = 0;
                    const Image* const atlas = glyph_atlas(*g, sy);
                    if (atlas == nullptr) {
                        // its page is still loading: blank until it lands
                    } else if (pass == 0) {
                        // r168 (05-9) + r169 (05-10): dirs y
                        // r*dir una vez por texto, arriba.
                        for (int k = 0; k < 16; ++k) {
                            BlitGlyph(SatPx(static_cast<f32>(gx) +
                                            outline_off[static_cast<size_t>(k)].first),
                                      SatPx(static_cast<f32>(gy) +
                                            outline_off[static_cast<size_t>(k)].second),
                                      gw, gh, *atlas, g->x, sy, g->w, g->h,
                                      text_outline, baseline - lift, true);
                        }
                    } else {
                        BlitGlyph(gx, gy, gw, gh, *atlas, g->x, sy, g->w, g->h, argb,
                                  baseline - lift, false);
                    }
                }
                pen += static_cast<f32>(g->advance) * ratio;
            }
        }
        return;
    }
    // r169 (05-10): lean por fila, y de fila y bit*scale
    // son del texto entero y se recalculaban por glifo
    // (SatPx y productos por celda). Mismos float y
    // mismo agrupado cx+lean+bit_dx.
    const f32 fscale = static_cast<f32>(scale);
    std::array<s32, 5> lean_row{};
    std::array<s32, 5> y_row{};
    for (s32 row = 0; row < 5; ++row) {
        lean_row[static_cast<size_t>(row)] =
            text_slant_tan != 0.0f
                ? SatPx(static_cast<f32>(5 - row) * fscale * text_slant_tan)
                : 0;
        y_row[static_cast<size_t>(row)] =
            SatPx(static_cast<f32>(y) + static_cast<f32>(row) * fscale);
    }
    const std::array<f32, 3> bit_dx = {0.0f, fscale, 2.0f * fscale};
    s32 cx = x;
    for (size_t i = 0; i < text.size();) {
        if (markup_tag(i)) {
            continue;
        }
        char32_t cp = NextCodepoint(text, i);
        if (cp == '\n') {
            continue;
        }
        if (IsIconCodepoint(cp)) {
            const f32 cap = static_cast<f32>(scale) * 5.0f;
            cx = SatPx(static_cast<f32>(cx) +
                       DrawIcon(static_cast<f32>(cx), static_cast<f32>(y) + cap,
                                cp - TextIconBase, cap, scale, argb));
            continue;
        }
        if (cp >= 0x80) {
            cp = FallbackCodepoint(cp); // é -> e; anything else draws as a blank cell
        }
        const auto& g = Glyph(cp < 0x80 ? static_cast<char>(cp) : ' ');
        const f32 cx_f = static_cast<f32>(cx); // r169 (05-10)
        for (s32 row = 0; row < 5; ++row) {
            // Leaning text: the built-in glyph's baseline is its bottom (row 5); each cell row
            // shifts right by its height above it.
            const f32 lean_f =
                static_cast<f32>(lean_row[static_cast<size_t>(row)]);
            for (s32 bit = 0; bit < 3; ++bit) {
                if ((g[static_cast<size_t>(row)] & (4 >> bit)) != 0) {
                    FillRect(SatPx(cx_f + lean_f +
                                   bit_dx[static_cast<size_t>(bit)]),
                             y_row[static_cast<size_t>(row)], scale, scale,
                             argb);
                }
            }
        }
        cx = static_cast<s32>(std::clamp<s64>(s64{cx} + s64{4} * scale, -(s64{1} << 29), s64{1} << 29));
    }
}

} // namespace Core::Mods
