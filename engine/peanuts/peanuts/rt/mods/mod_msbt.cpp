// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

#include <algorithm>
#include <cstring>
#include <span> // r126 (05-4): std::span below
#include <string> // r126 (05-4): std::to_string below
#include <string_view> // r126 (05-4): std::string_view below
#include <unordered_map> // r126 (05-4): std::unordered_map below
#include <unordered_set> // PNRT: Parse's label names
#include <utility> // r126 (05-4): std::move/pair below
#include <vector> // r126 (05-4): std::vector below
#include <stddef.h> // r130 (05-8): size_t below, not via transitive headers

#include "core/mods/mod_msbt.h"
#include "core/mods/mod_types.h"

namespace Core::Mods::Msbt {
namespace {

struct Reader {
    std::span<const u8> d;
    bool big{false};

    [[nodiscard]] bool Has(u64 at, u64 n) const {
        return at <= d.size() && n <= d.size() - at;
    }
    [[nodiscard]] u16 U16(u64 at) const {
        const u16 v = static_cast<u16>(d[at] | (d[at + 1] << 8));
        return big ? static_cast<u16>((v >> 8) | (v << 8)) : v;
    }
    [[nodiscard]] u32 U32(u64 at) const {
        u32 v = 0;
        std::memcpy(&v, d.data() + at, 4);
        return big ? ((v >> 24) | ((v >> 8) & 0xFF00) | ((v << 8) & 0xFF0000) | (v << 24)) : v;
    }
};

// r125 (05-3): a linear find per tag made parsing quadratic
// in distinct stripped tags (a crafted MSBT with tens of
// thousands of them). The set judges, the list keeps the
// first-seen order it always published.
void Remember(std::vector<u32>& list, std::unordered_set<u32>& seen, u32 value) {
    if (seen.insert(value).second) {
        list.push_back(value);
    }
}

/// Decodes one TXT2 entry [begin, end) into `out`.
void DecodeMessage(const Reader& r, u64 begin, u64 end, u8 encoding, const Options& options,
                   File& file, std::unordered_set<u32>& stripped_seen,
                   std::unordered_set<u32>& unmapped_seen, std::string& out) {
    const u64 unit = encoding == 0 ? 1 : encoding == 1 ? 2 : 4;
    const auto read_unit = [&](u64 at) -> u32 {
        return unit == 1 ? r.d[at] : unit == 2 ? r.U16(at) : r.U32(at);
    };
    u64 at = begin;
    while (at + unit <= end) {
        u32 c = read_unit(at);
        if (c == 0) {
            break;
        }
        if (c == 0x0E || c == 0x0F) {
            // Tag: group, type (u16 each), then for an opening tag a u16 parameter size and the
            // parameters themselves.
            const u64 head = at + unit;
            if (head + 4 > end) {
                break;
            }
            const u16 group = r.U16(head);
            const u16 type = r.U16(head + 2);
            if (c == 0x0F) {
                at = head + 4;
                Remember(file.stripped, stripped_seen, 0x80000000u | (u32{group} << 16) | type);
                continue;
            }
            if (head + 6 > end) {
                break;
            }
            const u16 size = r.U16(head + 4);
            const u64 params = head + 6;
            if (params + size > end) {
                break;
            }
            at = params + size;
            if (group == options.icon_group && type == options.icon_type) {
                const u32 index = size > 0 ? r.d[params] : 0;
                const auto glyph = options.icon_glyphs != nullptr
                                       ? options.icon_glyphs->find(index)
                                       : std::unordered_map<u32, char32_t>::const_iterator{};
                if (options.icon_glyphs != nullptr && glyph != options.icon_glyphs->end() &&
                    glyph->second <= TextIconLast - TextIconBase) {
                    AppendUtf8(out, TextIconBase + glyph->second);
                } else {
                    Remember(file.unmapped_icons, unmapped_seen, index);
                }
                continue;
            }
            if (group == 0 && type == 0) {
                continue; // ruby: the reading is dropped, the base text follows as plain text
            }
            Remember(file.stripped, stripped_seen, (u32{group} << 16) | type);
            continue;
        }
        if (unit == 1) {
            // UTF-8 copied through; a lone control character other than a line break is dropped.
            if (c < 0x20 && c != '\n') {
                ++at;
                continue;
            }
            if (c == '\n') {
                out.push_back('\n');
                ++at;
                continue;
            }
            // r171 (05-8): la tirada imprimible entera de una vez,
            // no push_back por byte (0x0E/0x0F y NUL son < 0x20).
            u64 run_end = at + 1;
            while (run_end < end && r.d[run_end] >= 0x20) {
                ++run_end;
            }
            out.append(reinterpret_cast<const char*>(r.d.data() + at),
                       static_cast<size_t>(run_end - at));
            at = run_end;
            continue;
        }
        at += unit;
        if (unit == 2 && c >= 0xD800 && c <= 0xDBFF && at + 2 <= end) {
            const u32 low = r.U16(at);
            if (low >= 0xDC00 && low <= 0xDFFF) {
                c = 0x10000 + ((c - 0xD800) << 10) + (low - 0xDC00);
                at += 2;
            }
        }
        if ((c < 0x20 && c != '\n') || (c >= 0xD800 && c <= 0xDFFF) || c > 0x10FFFF) {
            continue;
        }
        AppendUtf8(out, static_cast<char32_t>(c));
    }
}

} // namespace

void AppendUtf8(std::string& out, char32_t cp) {
    if (cp < 0x80) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

char32_t NextUtf8(std::string_view text, size_t& i) {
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
    // r84: overlong (C0 80 = NUL), surrogates y > U+10FFFF pasaban como codepoints
    // validos y acababan en el render de texto / AppendUtf8 de vuelta
    const char32_t floor_cp = len == 2 ? 0x80 : len == 3 ? 0x800 : 0x10000;
    if (cp < floor_cp || (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF) {
        ++i;
        return b0;
    }
    i += len;
    return cp;
}

bool Parse(std::span<const u8> bytes, const Options& options, File& out, std::string& error) {
    out = {};
    if (bytes.size() < 0x20 || std::memcmp(bytes.data(), "MsgStdBn", 8) != 0) {
        error = "not an MSBT";
        return false;
    }
    Reader r{bytes};
    if (bytes[8] == 0xFE && bytes[9] == 0xFF) {
        r.big = true;
    } else if (!(bytes[8] == 0xFF && bytes[9] == 0xFE)) {
        error = "bad byte-order mark";
        return false;
    }
    out.encoding = bytes[12];
    if (out.encoding > 2) {
        error = "unknown text encoding " + std::to_string(out.encoding);
        return false;
    }
    const u16 sections = r.U16(14);
    std::vector<std::pair<u32, std::string>> labels;
    // r171 (05-7): vistas sobre los bytes (viven todo el Parse);
    // el conjunto copiaba cada etiqueta además de la lista.
    std::unordered_set<std::string_view> label_names; // PNRT: see LBL1 below
    u64 txt_at = 0, txt_size = 0;
    bool seen_lbl1 = false, seen_txt2 = false;
    u64 at = 0x20;
    // r143 (05-9): the loop also stopped when the declared
    // sections ran past the end of the file, so a truncated
    // MSBT whose LBL1/TXT2 happened to come first parsed as
    // whole. Declared sections that are not there are a
    // damaged file, not a shorter one.
    for (u16 s = 0; s < sections; ++s) {
        if (!r.Has(at, 16)) {
            error = "section runs past the end";
            return false;
        }
        const u32 size = r.U32(at + 4);
        const u64 body = at + 16;
        if (!r.Has(body, size)) {
            error = "section runs past the end";
            return false;
        }
        // r143 (05-10): a second LBL1 accumulated its labels
        // into the first one's and a second TXT2 silently
        // replaced the first, so a crafted file's texts came
        // from whichever section the author planted last; a
        // short LBL1/TXT2 was skipped as if absent. One of
        // each, at least a count long, as the format lays out.
        const bool is_lbl1 = std::memcmp(bytes.data() + at, "LBL1", 4) == 0;
        const bool is_txt2 = std::memcmp(bytes.data() + at, "TXT2", 4) == 0;
        if ((is_lbl1 && seen_lbl1) || (is_txt2 && seen_txt2)) {
            error = "duplicate LBL1/TXT2 section";
            return false;
        }
        seen_lbl1 = seen_lbl1 || is_lbl1;
        seen_txt2 = seen_txt2 || is_txt2;
        if ((is_lbl1 || is_txt2) && size < 4) {
            error = "short LBL1/TXT2 section";
            return false;
        }
        if (is_lbl1) {
            const u32 buckets = r.U32(body);
            // r112 (05-8): bucket table and label entries were
            // bounded by the whole file, so a crafted LBL1 read
            // its labels out of the TXT2 (or another section).
            const u64 section_end = body + size;
            // r149 (05-1): buckets pointing at the same entry
            // block re-examined (and re-hashed) every entry per
            // bucket -- buckets x entries of work from a section
            // that stores each entry once. Total examined entries
            // bounded by what the section can store (each stored
            // entry takes at least 5 bytes); past that it is a
            // damaged/crafted LBL1, not a bigger one. Defensive
            // bound, not verified against the largest legitimate
            // MSBT: a file storing the same label in many buckets
            // on purpose would be refused here.
            // r229 (05-1): la tabla de buckets declarada podia
            // no caber en la seccion y el bucle paraba en el
            // borde aceptando un LBL1 truncado como entero
            // (etiquetas de los buckets que si cupieron).
            if (4 + u64{buckets} * 8 > size) {
                error = "LBL1 bucket table runs past the section";
                return false;
            }
            const u64 examined_budget = size / 5 + 1;
            u64 examined = 0;
            // One bounded reserve up front (r149, 05-1): the
            // per-bucket reserve below grew capacity by the
            // bucket's room each time, reallocating and moving
            // every label per bucket on a many-bucket file.
            {
                // r182 (05-8): reserva inicial acotada a 8192,
                // no 65536 antes de validar un bucket.
                const size_t room = static_cast<size_t>(
                    std::min<u64>(examined_budget, 8192));
                labels.reserve(labels.size() + room);
                label_names.reserve(label_names.size() + room);
            }
            for (u32 b = 0; b < buckets && body + 4 + u64{b} * 8 + 8 <= section_end; ++b) {
                const u32 count = r.U32(body + 4 + u64{b} * 8);
                // r138 (05-2) reserved per bucket here; r149
                // (05-1) moved it above the loop (see there).
                u64 p = body + r.U32(body + 8 + u64{b} * 8);
                for (u32 k = 0; k < count && p < section_end; ++k) {
                    if (++examined > examined_budget) {
                        error = "too many LBL1 label entries";
                        return false;
                    }
                    const u8 len = bytes[p];
                    if (p + 1 + u64{len} + 4 > section_end) {
                        break;
                    }
                    // PNRT: a label name seen before is dropped here (the first one won anyway): buckets pointing at the same
                    // entries made a list, and a decode per entry, as long as the file allowed
                    const std::string_view name(
                        reinterpret_cast<const char*>(bytes.data() + p + 1), len);
                    if (label_names.insert(name).second) { // r171 (05-7)
                        labels.emplace_back(r.U32(p + 1 + len), std::string{name});
                    }
                    p += 1 + u64{len} + 4;
                }
            }
        } else if (is_txt2) {
            txt_at = body;
            txt_size = size;
        }
        at = body + ((u64{size} + 15) & ~u64{15});
    }
    if (txt_size == 0 || labels.empty()) {
        error = "no LBL1/TXT2";
        return false;
    }
    const u32 count = r.U32(txt_at);
    if (u64{count} * 4 + 4 > txt_size) {
        error = "bad TXT2 table";
        return false;
    }
    out.texts.reserve(std::min<size_t>(labels.size(), 8192)); // r182 (05-8)
    // PNRT: each TXT2 entry is decoded once (a label sharing it takes a copy), and the texts together stay within a few times
    // the TXT2 section: many labels on one long message made output of the file's size squared
    std::unordered_map<u32, const std::string*> decoded;
    decoded.reserve(std::min<size_t>(labels.size(), 8192)); // r137 (05-5), r182 (05-8)
    std::unordered_set<u32> stripped_seen, unmapped_seen; // r125 (05-3)
    const u64 budget = 4 * txt_size + 4096;
    u64 total = 0;
    // r149 (05-2): the budget above charges decoded output,
    // but DecodeMessage ran before the charge: distinct
    // indices with overlapping ranges over a long run of
    // dropped controls (close tags and friends) decoded the
    // same zone per label producing little or no output, so
    // the work was labels x TXT2 with the budget never
    // tripping. Charge the input span too, same order of
    // bound. Defensive, not verified against the largest
    // legitimate MSBT: normal ranges are disjoint, so a real
    // file stays near 1x; heavy deliberate overlap past 4x
    // would be refused here.
    u64 work = 0;
    for (const auto& [index, name] : labels) {
        if (index >= count) {
            continue;
        }
        if (const auto seen = decoded.find(index); seen != decoded.end()) { // PNRT: decoded before
            if ((total += seen->second->size()) <= budget) {
                out.texts.emplace(name, *seen->second);
                continue;
            }
            error = "decoded text over " + std::to_string(budget) + " bytes";
            out = {};
            return false;
        }
        const u64 begin = txt_at + r.U32(txt_at + 4 + u64{index} * 4);
        const u64 end =
            index + 1 < count ? txt_at + r.U32(txt_at + 8 + u64{index} * 4) : txt_at + txt_size;
        // r84: begin dentro de la propia tabla de offsets decodificaba la tabla
        if (begin < txt_at + 4 + u64{count} * 4 || begin > end || end > txt_at + txt_size) {
            continue;
        }
        if ((work += end - begin) > budget) {
            error = "decoded text work over " + std::to_string(budget) + " bytes";
            out = {};
            return false;
        }
        std::string text;
        // r171 (05-8): sin reserva, un mensaje largo reasignaba
        // y copiaba la salida en cada duplicación.
        text.reserve(static_cast<size_t>(std::min<u64>(end - begin, 8192)));
        DecodeMessage(r, begin, end, out.encoding, options, out, stripped_seen, unmapped_seen, text);
        // r84: el presupuesto solo se miraba en el acierto de cache; indices distintos
        // con rangos solapados (offsets no monotonos) decodificaban el mismo texto
        // largo una vez por etiqueta y la salida era cuadratica en el tamano del TXT2
        if ((total += text.size()) > budget) {
            error = "decoded text over " + std::to_string(budget) + " bytes";
            out = {};
            return false;
        }
        decoded.emplace(index, &out.texts.emplace(name, std::move(text)).first->second);
    }
    // r233 (05-2): TXT2 con count 0 (o toda etiqueta
    // fuera de rango/con offset imposible) salia
    // como exito sin textos, no como danado; una
    // etiqueta con mensaje vacio si deja su texto.
    if (out.texts.empty()) {
        error = "no LBL1/TXT2";
        out = {};
        return false;
    }
    return true;
}

} // namespace Core::Mods::Msbt
