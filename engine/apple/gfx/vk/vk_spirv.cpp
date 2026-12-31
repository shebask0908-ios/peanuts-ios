// Runtime SPIR-V -> MSL fallback translator for dm/gfx/vk/hle_vk.m, built on vendored SPIRV-Cross (CompilerMSL).
// Matches dm/gfx/tools/vk_shaders.py's binding contract: discrete slots first (buffers 0-30, textures 0-30,
// samplers 0-15), argument buffers only when a stage's bindings exceed Metal limits, push constants in the next
// free buffer slot, flip_vert_y on vertex stages, 1D-as-2D textures, native texture buffers, precise:: min/max/clamp/normalize
// (NaN semantics matching NVIDIA Maxwell/Switch), and optional dual-source fragment variants.
#include "vk_spirv.h"
#include "spirv_msl.hpp"
#include <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>   /* r211 (02-8): std::exception en los catch, sin depender de includes transitivos */
#include <map>
#include <set>
#include <string>
#include <tuple>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>
#include <unistd.h>
#include <fcntl.h>
#include <limits.h>   /* r112: realpath/PATH_MAX en path_key */
#include <sys/stat.h>

namespace {

constexpr uint32_t SPIRV_MAGIC = 0x07230203u;
constexpr uint32_t OP_NAME = 5;
constexpr uint32_t OP_TYPE_ARRAY = 28;
constexpr uint32_t OP_TYPE_RTARRAY = 29;
constexpr uint32_t OP_TYPE_STRUCT = 30;
constexpr uint32_t OP_FUNCTION = 54;
constexpr uint32_t OP_DECORATE = 71;
constexpr uint32_t OP_MEMBER_DECORATE = 72;
constexpr uint32_t DEC_ARRAY_STRIDE = 6;

constexpr uint32_t LIMIT_BUFFER = 31;
constexpr uint32_t LIMIT_TEXTURE = 31;
constexpr uint32_t LIMIT_SAMPLER = 16;

void set_error(vk_spirv_result *out, const char *msg) {
    if (!out->error[0]) std::snprintf(out->error, sizeof(out->error), "%s", msg);
}
/* r217 (02-2): los catch llamaban a la version std::string con
 * e.what(): construirla podia lanzar bad_alloc dentro del catch
 * y cruzar la ABI C. Literales y e.what() van por const char*,
 * sin asignar; solo last_err (ya construida) usa esta. */
void set_error(vk_spirv_result *out, const std::string &msg) {
    set_error(out, msg.c_str());
}

char *dup_string(const std::string &s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    if (p) std::memcpy(p, s.data(), s.size() + 1);
    return p;
}

std::string sha256_prefix16(const std::string &data) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    /* r124 (03-7): data.size() se truncaba a CC_LONG (32 bits): una
     * entrada de mas de 4 GiB hasheaba solo el resto. Por trozos. */
    CC_SHA256_CTX ctx; CC_SHA256_Init(&ctx);
    for (size_t at = 0; at < data.size();) {
        size_t chunk = data.size() - at > (size_t)1 << 30 ? (size_t)1 << 30 : data.size() - at;
        CC_SHA256_Update(&ctx, data.data() + at, static_cast<CC_LONG>(chunk));
        at += chunk;
    }
    CC_SHA256_Final(digest, &ctx);
    char hex[17];
    for (int i = 0; i < 8; i++) std::snprintf(hex + 2 * i, 3, "%02x", digest[i]);
    return std::string(hex, 16);
}

bool validate_spirv(const uint32_t *words, size_t nwords) {
    /* r129 (03-1): el bound de IDs (words[3]) no se acotaba: un bound
     * enorme hacia que SPIRV-Cross reservara sus tablas por ID en
     * proporcion (memoria del host) y bound 0/1 no nombra ningun ID.
     * Vulkan exige bound <= 0x3FFFFF; ademas ningun ID util puede
     * pasar de las palabras del modulo. */
    if (nwords < 6 || words[0] != SPIRV_MAGIC || words[4] != 0 || words[3] < 2 || words[3] > 0x3fffffu ||
        (uint64_t)words[3] > (uint64_t)nwords + 1) return false;
    size_t pos = 5;
    while (pos < nwords) {
        uint32_t count = words[pos] >> 16;
        if (count == 0 || count > nwords - pos) return false;
        pos += count;
    }
    return pos == nwords;
}

// Copy ArrayStride from OpMemberDecorate onto the member's array type when missing (same as vk_shaders.py fix_strides).
std::vector<uint32_t> fix_strides(const uint32_t *raw, size_t nwords) {
    std::unordered_map<uint32_t, uint32_t> have; std::unordered_set<uint32_t> arrays;
    std::unordered_map<uint32_t, std::vector<uint32_t>> members;
    std::vector<std::tuple<uint32_t, uint32_t, uint32_t>> member_strides;
    size_t insert_at = 0;

    for (size_t i = 5; i < nwords;) {
        uint32_t op = raw[i] & 0xffffu;
        uint32_t n = raw[i] >> 16;
        if (op == OP_DECORATE && n >= 4 && raw[i + 2] == DEC_ARRAY_STRIDE) {
            /* r111: dos OpDecorate ArrayStride del mismo tipo con
             * valores distintos se pisaban (ganaba el ultimo) y un
             * stride 0 se aceptaba y se copiaba como decoracion:
             * modulo contradictorio, vacio como en r110. */
            auto hv = have.find(raw[i + 1]);
            if (!raw[i + 3] || (hv != have.end() && hv->second != raw[i + 3])) return {};
            have[raw[i + 1]] = raw[i + 3];
        } else if (op == OP_MEMBER_DECORATE && n >= 5 && raw[i + 3] == DEC_ARRAY_STRIDE) {
            member_strides.emplace_back(raw[i + 1], raw[i + 2], raw[i + 4]);
            insert_at = i + n;
        } else if ((op == OP_TYPE_ARRAY || op == OP_TYPE_RTARRAY) && n >= 2) {
            arrays.insert(raw[i + 1]);
        } else if (op == OP_TYPE_STRUCT && n >= 2) {
            members[raw[i + 1]].assign(raw + i + 2, raw + i + n);
        }
        i += n;
    }

    std::vector<std::pair<uint32_t, uint32_t>> to_add;
    std::unordered_map<uint32_t, uint32_t> queued;
    for (const auto &entry : member_strides) {
        uint32_t st = std::get<0>(entry);
        uint32_t m = std::get<1>(entry);
        uint32_t stride = std::get<2>(entry);
        auto it = members.find(st);
        if (it == members.end() || m >= it->second.size()) continue;
        uint32_t ty = it->second[m];
        if (!arrays.count(ty)) continue;
        /* r110: el mismo tipo array con dos ArrayStride de miembro
         * distintos es contradictorio (la decoracion del tipo es
         * global): quedarse con el primero leia el segundo struct
         * con el stride ajeno. Modulo invalido: vacio, y el
         * llamante lo rechaza como malformado. */
        auto q = queued.find(ty);
        auto hv = have.find(ty);
        if (!stride || (q != queued.end() && q->second != stride) || (hv != have.end() && hv->second != stride)) return {};   /* r110, r111: stride 0 de miembro */
        if (q == queued.end()) {
            queued[ty] = stride;
            if (!have.count(ty)) to_add.emplace_back(ty, stride);
        }
    }

    std::vector<uint32_t> words;
    if (to_add.empty()) {
        words.assign(raw, raw + nwords);
        return words;
    }
    words.reserve(nwords + to_add.size() * 4);
    words.insert(words.end(), raw, raw + insert_at);
    for (const auto &p : to_add) {
        words.push_back((4u << 16) | OP_DECORATE);
        words.push_back(p.first);
        words.push_back(DEC_ARRAY_STRIDE);
        words.push_back(p.second);
    }
    words.insert(words.end(), raw + insert_at, raw + nwords);
    return words;
}

// Drop OpName debug names on OpFunction IDs so SPIRV-Cross helper functions cannot collide with Metal stdlib names
// (e.g. metal::length_squared under using namespace metal; matches vk_shaders.py strip_fn_names).
void strip_fn_names(std::vector<uint32_t> &words) {
    std::unordered_set<uint32_t> fns;
    for (size_t i = 5; i < words.size();) {
        uint32_t op = words[i] & 0xffffu;
        uint32_t n = words[i] >> 16;
        if (op == OP_FUNCTION && n >= 3) fns.insert(words[i + 2]);
        i += n;
    }
    if (fns.empty()) return;
    std::vector<uint32_t> out;
    out.reserve(words.size());
    out.insert(out.end(), words.begin(), words.begin() + 5);
    bool changed = false;
    for (size_t i = 5; i < words.size();) {
        uint32_t op = words[i] & 0xffffu;
        uint32_t n = words[i] >> 16;
        if (op == OP_NAME && n >= 2 && fns.count(words[i + 1])) {
            changed = true;
        } else {
            out.insert(out.end(), words.begin() + i, words.begin() + i + n);
        }
        i += n;
    }
    if (changed) words.swap(out);
}

bool is_ident_char(char c) {
    unsigned char u = static_cast<unsigned char>(c);
    return std::isalnum(u) || u == '_';
}

// Replace fast::min/max/clamp/normalize( with precise:: equivalents (NaN and subnormal/underflow semantics, matching vk_shaders.py PRECISE).
std::string apply_precise(const std::string &src) {
    static const char *const kNames[] = {"fast::min(", "fast::max(", "fast::clamp(", "fast::normalize("};
    static const char *const kRepls[] = {"precise::min(", "precise::max(", "precise::clamp(", "precise::normalize("};
    std::string out;
    out.reserve(src.size() + 64);
    size_t i = 0;
    while (i < src.size()) {
        /* r109: no reescribir dentro de comentarios ni literales, ni
         * un miembro x.fast::min( (el '.' no es ident y pasaba). */
        if (src.compare(i, 2, "//") == 0 || src.compare(i, 2, "/*") == 0) {
            size_t e = src[i + 1] == '/' ? src.find('\n', i) : src.find("*/", i + 2);
            size_t stop = e == std::string::npos ? src.size() : e + (src[i + 1] == '/' ? 0 : 2);
            out.append(src, i, stop - i); i = stop; continue;
        }
        if (src[i] == '"' || src[i] == '\'') {
            size_t j = i + 1;
            while (j < src.size() && src[j] != src[i]) { if (src[j] == '\\') j++; j++; }
            if (j < src.size()) j++;
            out.append(src, i, j - i); i = j; continue;
        }
        bool matched = false;
        /* r111: el '>' solo bloquea si forma '->' (miembro); una
         * comparacion sin espacios a>fast::min(b,c) quedaba fast:: */
        if (src[i] == 'f' && (i == 0 || (!is_ident_char(src[i - 1]) && src[i - 1] != '.' &&
                                        !(src[i - 1] == '>' && i >= 2 && src[i - 2] == '-')))) {
            for (int k = 0; k < 4; k++) {
                size_t len = std::strlen(kNames[k]);
                if (src.compare(i, len, kNames[k]) == 0) {
                    out.append(kRepls[k]);
                    i += len;
                    matched = true;
                    break;
                }
            }
        }
        if (!matched) out.push_back(src[i++]);
    }
    return out;
}

// Dual-source fragment variant: exactly color(0) and color(1) of the same
// type among the fragment function's OUTPUTS. r102: the scan used to run
// over the whole MSL text, so a framebuffer-fetch input [[color(1)]] (or a
// comment) counted as an output and the textual replace rewrote the input
// too, and fn_name was renamed at every textual occurrence. Now only the
// return struct of the entry-point definition is examined (comments and
// string literals inside it are skipped), only its color(1) is rewritten
// and only the definition's name gains the _d suffix. Anything ambiguous
// yields no variant (the plain shader still compiles) instead of bad MSL.
size_t skip_ws_comments(const std::string &src, size_t i, size_t limit) {
    while (i < limit) {
        if (std::isspace(static_cast<unsigned char>(src[i]))) { i++; continue; }
        if (src.compare(i, 2, "//") == 0) {
            size_t e = src.find('\n', i);
            i = e == std::string::npos || e > limit ? limit : e + 1;
            continue;
        }
        if (src.compare(i, 2, "/*") == 0) {
            size_t e = src.find("*/", i + 2);
            i = e == std::string::npos || e + 2 > limit ? limit : e + 2;
            continue;
        }
        break;
    }
    return i;
}

std::string make_dual_source_variant(const std::string &src, const std::string &fn_name) {
    // Locate the definition: fn_name as an identifier followed by '(' and
    // preceded by the return type identifier (the output struct's name).
    size_t fn_pos = std::string::npos, ret_begin = 0, ret_end = 0;
    for (size_t pos = 0; (pos = src.find(fn_name, pos)) != std::string::npos; pos++) {
        if (pos > 0 && is_ident_char(src[pos - 1])) continue;
        size_t after = pos + fn_name.size();
        if (after < src.size() && is_ident_char(src[after])) continue;
        size_t open = skip_ws_comments(src, after, src.size());
        if (open >= src.size() || src[open] != '(') continue;
        size_t p = pos;
        while (p > 0 && std::isspace(static_cast<unsigned char>(src[p - 1]))) p--;
        size_t te = p;
        while (p > 0 && is_ident_char(src[p - 1])) p--;
        if (p == te) continue;
        // A declaration "struct <ret> <fn>(" is the definition; a call has
        // some other token before the type, and "fragment" precedes it in
        // SPIRV-Cross output. Accept either, but never a lone call site
        // whose preceding identifier is a member access or assignment.
        size_t q = p;
        while (q > 0 && std::isspace(static_cast<unsigned char>(src[q - 1]))) q--;
        if (q > 0 && (src[q - 1] == '.' || src[q - 1] == '=')) continue;
        fn_pos = pos; ret_begin = p; ret_end = te;
        break;
    }
    if (fn_pos == std::string::npos) return {};
    std::string ret = src.substr(ret_begin, ret_end - ret_begin);
    if (ret == "void") return {};

    // The output struct definition: "struct <ret> { ... };"
    size_t body_begin = std::string::npos, body_end = std::string::npos;
    for (size_t pos = 0; (pos = src.find("struct", pos)) != std::string::npos; pos++) {
        if (pos > 0 && is_ident_char(src[pos - 1])) continue;
        size_t i = skip_ws_comments(src, pos + 6, src.size());
        if (src.compare(i, ret.size(), ret) != 0) continue;
        if (i + ret.size() < src.size() && is_ident_char(src[i + ret.size()])) continue;
        i = skip_ws_comments(src, i + ret.size(), src.size());
        if (i >= src.size() || src[i] != '{') continue;
        int depth = 0;
        size_t j = i;
        for (; j < src.size(); j++) {
            j = skip_ws_comments(src, j, src.size());
            if (j >= src.size()) break;
            if (src[j] == '"') {   // string literal: skip it whole
                j++;
                while (j < src.size() && src[j] != '"') { if (src[j] == '\\') j++; j++; }
                continue;
            }
            if (src[j] == '{') depth++;
            else if (src[j] == '}' && --depth == 0) break;
        }
        if (j >= src.size()) return {};
        body_begin = i + 1; body_end = j;
        break;
    }
    if (body_begin == std::string::npos) return {};

    // [[color(n)]] declarations inside the output struct only.
    std::map<int, std::string> outs;
    size_t color1_pos = std::string::npos;
    for (size_t pos = body_begin; pos < body_end;) {
        pos = skip_ws_comments(src, pos, body_end);
        if (pos >= body_end) break;
        if (src[pos] == '"') {
            pos++;
            while (pos < body_end && src[pos] != '"') { if (src[pos] == '\\') pos++; pos++; }
            pos++;
            continue;
        }
        if (src.compare(pos, 8, "[[color(") != 0) { pos++; continue; }
        size_t num_start = pos + 8, num_end = num_start;
        while (num_end < body_end && std::isdigit(static_cast<unsigned char>(src[num_end]))) num_end++;
        if (num_end == num_start || src.compare(num_end, 3, ")]]") != 0) { pos = num_end; continue; }
        int idx = 0;
        /* r110: el tope idx<1000 truncaba color(10000) a 1000 y un
         * color(01) se reescribia con el largo de color(1). Indice
         * exacto y acotado a los 8 targets; si no, sin variante. */
        for (size_t q = num_start; q < num_end; q++) { idx = idx * 10 + (src[q] - '0'); if (idx > 7) return {}; }
        if (num_end - num_start > 1 && src[num_start] == '0') return {};
        // "<type> <name> [[color(n)]]"
        size_t p = pos;
        while (p > body_begin && std::isspace(static_cast<unsigned char>(src[p - 1]))) p--;
        size_t name_end = p;
        while (p > body_begin && is_ident_char(src[p - 1])) p--;
        if (p == name_end) return {};
        while (p > body_begin && std::isspace(static_cast<unsigned char>(src[p - 1]))) p--;
        size_t type_end = p;
        while (p > body_begin && is_ident_char(src[p - 1])) p--;
        if (p == type_end) return {};
        /* r123 (03-6): solo el ultimo identificador hacia
         * "unsigned int" == "int" y la variante dual no compilaba.
         * La frase completa con cualificadores, normalizada. */
        for (;;) {
            size_t q = p;
            while (q > body_begin && std::isspace(static_cast<unsigned char>(src[q - 1]))) q--;
            if (q == p) break;
            size_t w = q;
            while (w > body_begin && is_ident_char(src[w - 1])) w--;
            if (w == q) break;
            std::string word = src.substr(w, q - w);
            if (word != "unsigned" && word != "signed" && word != "const" &&
                word != "thread" && word != "device" && word != "constant" && word != "threadgroup") break;
            p = w;
        }
        if (outs.count(idx)) return {};   // duplicate output index: ambiguous
        {
            std::string type;
            for (size_t i = p; i < type_end; i++) {
                if (std::isspace(static_cast<unsigned char>(src[i]))) {
                    if (!type.empty() && type.back() != ' ') type += ' ';
                } else type += src[i];
            }
            while (!type.empty() && type.back() == ' ') type.pop_back();
            outs[idx] = type;
        }
        if (idx == 1) color1_pos = pos;
        pos = num_end + 3;
    }
    if (outs.size() != 2 || !outs.count(0) || !outs.count(1) || outs[0] != outs[1]) return {};

    std::string dual = src;
    // Rewrite the output's color(1) first (it precedes the definition, so
    // fn_pos stays valid), then rename only the definition.
    dual.replace(color1_pos, std::string("[[color(1)]]").size(), "[[color(0), index(1)]]");
    size_t fn_pos2 = fn_pos + (std::string("[[color(0), index(1)]]").size() - std::string("[[color(1)]]").size());
    if (dual.compare(fn_pos2, fn_name.size(), fn_name) != 0) return {};
    dual.replace(fn_pos2, fn_name.size(), fn_name + "_d");
    return dual;
}

struct ResSpec {
    char kind;       // 'u', 'b', 'c', 't', 's'
    uint32_t count;  // array length (>= 1)
};

bool collect_resources(const spirv_cross::CompilerMSL &comp,
                       const spirv_cross::SmallVector<spirv_cross::Resource> &list,
                       char kind,
                       std::map<std::pair<uint32_t, uint32_t>, ResSpec> &by_pair,
                       std::string &err) {
    for (const auto &r : list) {
        /* r111: sin decoracion Binding, get_decoration devuelve 0 y
         * el recurso se enlazaba en silencio al slot 0 del set que
         * dijera DescriptorSet (o al 0/0), aliasando el recurso real
         * de ese slot. DescriptorSet si tiene defecto 0 en Vulkan;
         * Binding es obligatoria: sin ella, shader rechazado. */
        if (!comp.has_decoration(r.id, spv::DecorationBinding)) {
            err = "descriptor resource without a Binding decoration";
            return false;
        }
        uint32_t set = comp.get_decoration(r.id, spv::DecorationDescriptorSet);
        uint32_t binding = comp.get_decoration(r.id, spv::DecorationBinding);
        if (set >= 8 || binding >= 128) {
            err = "descriptor binding out of host table bounds";
            return false;
        }
        const auto &type = comp.get_type(r.type_id);
        uint32_t count = 1;
        if (type.array.size() > 1) {
            err = "multidimensional resource arrays are not supported";
            return false;
        }
        if (type.array.size() == 1) {
            if (!type.array_size_literal[0] || type.array[0] == 0 || type.array[0] > 4096) {
                err = "unsupported resource array length";
                return false;
            }
            count = type.array[0];
        }
        if (!by_pair.emplace(std::make_pair(set, binding), ResSpec{kind, count}).second) {   // r74: dos recursos en el mismo binding se pisaban en silencio
            err = "duplicate descriptor binding";
            return false;
        }
    }
    return true;
}

bool translate_entry(const std::vector<uint32_t> &words,
                     const spirv_cross::EntryPoint &ep,
                     bool multi_entry,
                     const char *key,
                     vk_spirv_entry &out_entry,
                     std::string &err) {
    using namespace spirv_cross;

    int stage = -1;
    if (ep.execution_model == spv::ExecutionModelVertex) stage = 0;
    else if (ep.execution_model == spv::ExecutionModelFragment) stage = 1;
    else if (ep.execution_model == spv::ExecutionModelGLCompute) stage = 2;
    else {
        err = "unsupported shader stage";
        return false;
    }

    CompilerMSL comp(words);
    comp.set_entry_point(ep.name, ep.execution_model);

    auto active = comp.get_active_interface_variables();
    if (multi_entry) {
        std::string ekey = sha256_prefix16(ep.name);
        std::snprintf(out_entry.entry_key, sizeof(out_entry.entry_key), "%s", ekey.c_str());
        std::snprintf(out_entry.metal_key, sizeof(out_entry.metal_key), "%s_%u_%s",
                      key, static_cast<unsigned>(ep.execution_model), ekey.c_str());
        comp.set_enabled_interface_variables(active);
    } else {
        out_entry.entry_key[0] = '\0';
        std::snprintf(out_entry.metal_key, sizeof(out_entry.metal_key), "%s", key);
    }

    out_entry.stage = stage;
    std::string fn_name = std::string("vk_") + out_entry.metal_key;
    comp.rename_entry_point(ep.name, fn_name, ep.execution_model);

    if (stage == 2) {
        SpecializationConstant wg_x, wg_y, wg_z;
        comp.get_work_group_size_specialization_constants(wg_x, wg_y, wg_z);
        if (wg_x.id || wg_y.id || wg_z.id) {
            err = "compute local size uses specialization constants";
            return false;
        }
        uint32_t x = comp.get_execution_mode_argument(spv::ExecutionModeLocalSize, 0);
        uint32_t y = comp.get_execution_mode_argument(spv::ExecutionModeLocalSize, 1);
        uint32_t z = comp.get_execution_mode_argument(spv::ExecutionModeLocalSize, 2);
        if (!x || !y || !z || x > 1024 || y > 1024 || z > 64 || (uint64_t)x * y * z > 1024) {   // r74: lo anunciado (hle_vk), no 65535 por eje
            err = "invalid compute workgroup size";
            return false;
        }
        out_entry.wg[0] = static_cast<uint16_t>(x);
        out_entry.wg[1] = static_cast<uint16_t>(y);
        out_entry.wg[2] = static_cast<uint16_t>(z);
    }

    // Gather active resources for this entry point; unused ones are also filtered after compile() via is_msl_resource_binding_used().
    ShaderResources sr = comp.get_shader_resources(active);
    if (sr.push_constant_buffers.size() > 1) {
        err = "multiple push constant blocks are not supported";
        return false;
    }
    bool has_pc = !sr.push_constant_buffers.empty();

    std::map<std::pair<uint32_t, uint32_t>, ResSpec> by_pair;
    if (!sr.atomic_counters.empty() || !sr.acceleration_structures.empty()) {   // r103: compilar sin enlazarlos leía slots ajenos en silencio
        err = "atomic counters / acceleration structures are not supported"; return false;
    }
    if (!collect_resources(comp, sr.uniform_buffers, 'u', by_pair, err) ||
        !collect_resources(comp, sr.subpass_inputs, 't', by_pair, err) ||
        !collect_resources(comp, sr.storage_buffers, 'b', by_pair, err) ||
        !collect_resources(comp, sr.separate_images, 't', by_pair, err) ||
        !collect_resources(comp, sr.storage_images, 't', by_pair, err) ||
        !collect_resources(comp, sr.separate_samplers, 's', by_pair, err) ||
        !collect_resources(comp, sr.sampled_images, 'c', by_pair, err)) {
        return false;
    }

    // Decide whether any descriptor sets must move to Metal argument buffers (same greedy heuristic as vk_shaders.py).
    struct Counts { uint32_t buffer = 0, texture = 0, sampler = 0; };
    std::map<uint32_t, Counts> set_counts;
    std::set<uint32_t> dynamic_sets;
    for (const auto &kv : by_pair) {
        uint32_t s = kv.first.first;
        char k = kv.second.kind;
        uint32_t n = kv.second.count;
        if (k == 'u' || k == 'b') { set_counts[s].buffer += n; dynamic_sets.insert(s); }
        if (k == 't' || k == 'c') set_counts[s].texture += n;
        if (k == 's' || k == 'c') set_counts[s].sampler += n;
    }

    std::set<uint32_t> argsets;
    /* r98: los totales sumaban texturas y samplers por separado, pero la
     * asignación discreta alinea cada combinado a max(texture, sampler) y
     * avanza ambos: 20 texturas + 11 combinados sumaban 31/11 (dentro) y
     * asignaban sampler hasta 31 (>16), rechazando el shader sin probar
     * argument buffers. Simular la asignación real, en el mismo orden. */
    auto binding_totals = [&]() {
        Counts t;
        t.buffer = has_pc ? 1u : 0u;
        bool any_dyn = false;
        for (const auto &kv : by_pair) {
            if (argsets.count(kv.first.first)) continue;
            char k = kv.second.kind;
            uint32_t n = kv.second.count;
            if (k == 'u' || k == 'b') t.buffer += n;
            else if (k == 't') t.texture += n;
            else if (k == 's') t.sampler += n;
            else if (k == 'c') {
                uint32_t slot = std::max(t.texture, t.sampler);
                t.texture = slot + n;
                t.sampler = slot + n;
            }
        }
        for (uint32_t s : argsets) {
            if (dynamic_sets.count(s)) any_dyn = true;
        }
        t.buffer += static_cast<uint32_t>(argsets.size()) + (any_dyn ? 1u : 0u);
        return t;
    };

    while (true) {
        Counts totals = binding_totals();
        bool over_b = totals.buffer > LIMIT_BUFFER;
        bool over_t = totals.texture > LIMIT_TEXTURE;
        bool over_s = totals.sampler > LIMIT_SAMPLER;
        if (!over_b && !over_t && !over_s) break;

        bool any_dyn = false;
        for (uint32_t s : argsets) if (dynamic_sets.count(s)) any_dyn = true;

        int best_score = 0;
        uint32_t best_set = UINT32_MAX;
        for (const auto &kv : set_counts) {
            uint32_t s = kv.first;
            if (argsets.count(s)) continue;
            /* r98: un set con combinados no puede ir a argument buffer
             * (abajo se rechaza); moverlo gastaba la única salida y el
             * shader moría pudiendo mover otro set. */
            bool has_combined = false;
            for (const auto &rp : by_pair)
                if (rp.first.first == s && rp.second.kind == 'c') has_combined = true;
            if (has_combined) continue;
            int score = 0;
            if (over_b) {
                int gain = static_cast<int>(kv.second.buffer) - 1;
                if (dynamic_sets.count(s) && !any_dyn) gain -= 1;
                if (gain > 0) score += gain;
            }
            if (over_t && kv.second.texture > 0) score += static_cast<int>(kv.second.texture);
            if (over_s && kv.second.sampler > 0) score += static_cast<int>(kv.second.sampler);
            if (score > best_score || (score == best_score && score > 0 && s < best_set)) {
                best_score = score;
                best_set = s;
            }
        }
        if (best_score <= 0 || best_set == UINT32_MAX) {
            err = "resource slots exceeded Metal limits";
            return false;
        }
        argsets.insert(best_set);
    }

    // Assign argument-buffer member IDs and discrete Metal slots.
    std::map<std::pair<uint32_t, uint32_t>, uint32_t> arg_ids;
    std::map<uint32_t, uint32_t> next_arg_id;
    for (uint32_t s : argsets) next_arg_id[s] = 0;
    for (const auto &kv : by_pair) {
        uint32_t s = kv.first.first;
        if (!argsets.count(s)) continue;
        if (kv.second.kind == 'c') {
            err = "combined image sampler in argument buffer not supported";
            return false;
        }
        if (next_arg_id[s] + kv.second.count - 1 > 65535) {   // r74: arg_id es uint16 y truncaba a otro binding
            err = "argument buffer ids exceed host table";
            return false;
        }
        arg_ids[kv.first] = next_arg_id[s];
        next_arg_id[s] += kv.second.count;
    }

    Counts nxt;
    std::map<std::pair<uint32_t, uint32_t>, uint32_t> discrete_slot;
    for (const auto &kv : by_pair) {
        if (arg_ids.count(kv.first)) continue;
        char k = kv.second.kind;
        uint32_t n = kv.second.count;
        uint32_t slot = 0;
        if (k == 'u' || k == 'b') {
            slot = nxt.buffer;
            nxt.buffer += n;
        } else if (k == 't') {
            slot = nxt.texture;
            nxt.texture += n;
        } else if (k == 's') {
            slot = nxt.sampler;
            nxt.sampler += n;
        } else if (k == 'c') {
            slot = std::max(nxt.texture, nxt.sampler);
            nxt.texture = slot + n;
            nxt.sampler = slot + n;
        }
        discrete_slot[kv.first] = slot;
    }

    uint32_t pc_slot = 0;
    if (has_pc) { pc_slot = nxt.buffer++; }

    std::map<uint32_t, uint32_t> ab_slot;
    for (uint32_t s : argsets) ab_slot[s] = nxt.buffer++;

    // r104: un array u/b en argument buffer también lleva offsets
    // dinámicos, uno por elemento: antes count > 1 no se registraba
    // y el MSL leía siempre desde la base. dyn_bufs guarda
    // (set, binding, count, índice base en spvDynamicOffsets).
    struct DynBuf { uint32_t set, binding, count, base; };
    std::vector<DynBuf> dyn_bufs;
    uint32_t dyn_total = 0;
    for (const auto &kv : by_pair) {
        if (argsets.count(kv.first.first) && (kv.second.kind == 'u' || kv.second.kind == 'b')) {
            dyn_bufs.push_back({kv.first.first, kv.first.second, kv.second.count, dyn_total});
            dyn_total += kv.second.count;
        }
    }
    if (dyn_total > 32) {
        err = "too many dynamic argument-buffer entries";
        return false;
    }
    uint32_t dyn_slot = 0;
    bool has_dyn = !dyn_bufs.empty();
    if (has_dyn) dyn_slot = nxt.buffer++;

    if (nxt.buffer > LIMIT_BUFFER || nxt.texture > LIMIT_TEXTURE || nxt.sampler > LIMIT_SAMPLER) {
        err = "resource slots exceeded Metal limits";
        return false;
    }

    // Configure CompilerGLSL and CompilerMSL options (matching vk_shaders.py).
    CompilerGLSL::Options gopts = comp.get_common_options();
    gopts.vertex.flip_vert_y = (ep.execution_model == spv::ExecutionModelVertex);
    comp.set_common_options(gopts);

    CompilerMSL::Options mopts = comp.get_msl_options();
    mopts.platform = CompilerMSL::Options::macOS;   // matches offline vk_shaders.py for both macOS and iOS
    mopts.msl_version = CompilerMSL::Options::make_msl_version(2, 3);
    mopts.enable_decoration_binding = true;
    mopts.texture_1D_as_2D = true;
    mopts.texture_buffer_native = true;
    if (!argsets.empty()) {
        mopts.argument_buffers = true;
        mopts.argument_buffers_tier = CompilerMSL::Options::ArgumentBuffersTier::Tier1;
        if (has_dyn) mopts.dynamic_offsets_buffer_index = dyn_slot;
    }
    comp.set_msl_options(mopts);

    if (!argsets.empty()) {
        for (uint32_t s = 0; s < 8; s++) {
            if (!argsets.count(s)) comp.add_discrete_descriptor_set(s);
        }
        for (uint32_t s : argsets) {
            MSLResourceBinding rb = {};
            rb.stage = ep.execution_model;
            rb.desc_set = s;
            rb.binding = kArgumentBufferBinding;
            rb.msl_buffer = ab_slot[s];
            comp.add_msl_resource_binding(rb);
        }
        for (const auto &d : dyn_bufs) {
            comp.add_dynamic_buffer(d.set, d.binding, d.base);
        }
    }

    for (const auto &kv : by_pair) {
        MSLResourceBinding rb = {};
        rb.stage = ep.execution_model;
        rb.desc_set = kv.first.first;
        rb.binding = kv.first.second;
        rb.count = kv.second.count;
        auto ait = arg_ids.find(kv.first);   // r178 (02-7): count + operator[] buscaba la clave dos veces en el map
        uint32_t slot = ait != arg_ids.end() ? ait->second : discrete_slot[kv.first];
        rb.msl_buffer = slot;
        rb.msl_texture = slot;
        rb.msl_sampler = slot;
        comp.add_msl_resource_binding(rb);
    }

    if (has_pc) {
        MSLResourceBinding rb = {};
        rb.stage = ep.execution_model;
        rb.desc_set = kPushConstDescSet;
        rb.binding = kPushConstBinding;
        rb.msl_buffer = pc_slot;
        comp.add_msl_resource_binding(rb);
    }

    std::string msl = apply_precise(comp.compile());

    // Record only resources actually referenced by the compiled entry point.
    std::vector<vk_spirv_res> used_res;
    for (const auto &kv : by_pair) {
        if (arg_ids.count(kv.first)) continue;
        if (!comp.is_msl_resource_binding_used(ep.execution_model, kv.first.first, kv.first.second)) continue;
        vk_spirv_res r = {};
        r.kind = kv.second.kind;
        r.set = static_cast<uint8_t>(kv.first.first);
        r.binding = static_cast<uint16_t>(kv.first.second);
        auto dit = discrete_slot.find(kv.first);   // r178 (02-7): operator[] rebuscaba (y creaba la entrada si faltaba)
        r.slot = static_cast<uint8_t>(dit != discrete_slot.end() ? dit->second : 0);
        r.count = static_cast<uint16_t>(kv.second.count);
        r.arg_id = r.binding;
        used_res.push_back(r);
    }

    if (has_pc && comp.is_msl_resource_binding_used(ep.execution_model, kPushConstDescSet, kPushConstBinding)) {
        vk_spirv_res r = {};
        r.kind = 'p';
        r.set = 0;
        r.binding = 0;
        r.slot = static_cast<uint8_t>(pc_slot);
        r.count = 1;
        r.arg_id = 0;
        used_res.push_back(r);
    }

    if (!argsets.empty()) {
        for (uint32_t s : argsets) {
            if (!comp.is_msl_resource_binding_used(ep.execution_model, s, kArgumentBufferBinding)) continue;
            for (const auto &kv : by_pair) {
                if (kv.first.first != s) continue;
                if (!comp.is_msl_resource_binding_used(ep.execution_model, s, kv.first.second)) continue;
                vk_spirv_res r = {};
                r.kind = static_cast<char>(std::toupper(static_cast<unsigned char>(kv.second.kind)));
                r.set = static_cast<uint8_t>(s);
                r.binding = static_cast<uint16_t>(kv.first.second);
                r.slot = static_cast<uint8_t>(ab_slot[s]);
                r.count = static_cast<uint16_t>(kv.second.count);
                auto ait = arg_ids.find(kv.first);   // r178 (02-7): idem
                r.arg_id = static_cast<uint16_t>(ait != arg_ids.end() ? ait->second : 0);
                used_res.push_back(r);
            }
        }
        if (has_dyn && msl.find("spvDynamicOffsets") != std::string::npos) {
            vk_spirv_res q = {};
            q.kind = 'q';
            q.slot = static_cast<uint8_t>(dyn_slot);
            q.count = 1;
            used_res.push_back(q);
            for (const auto &d : dyn_bufs) {
                uint32_t s = d.set, b = d.binding;
                if (!comp.is_msl_resource_binding_used(ep.execution_model, s, b)) continue;
                vk_spirv_res o = {};
                o.kind = 'o';
                o.set = static_cast<uint8_t>(s);
                o.binding = static_cast<uint16_t>(b);
                o.slot = static_cast<uint8_t>(d.base);
                o.count = static_cast<uint16_t>(d.count);   // r104: un offset por elemento
                o.arg_id = o.binding;
                used_res.push_back(o);
            }
        }
    }

    out_entry.nres = static_cast<int>(used_res.size());
    if (out_entry.nres > 0) {
        out_entry.res = static_cast<vk_spirv_res *>(std::calloc(used_res.size(), sizeof(vk_spirv_res)));
        if (!out_entry.res) { err = "out of memory"; return false; }
        std::memcpy(out_entry.res, used_res.data(), used_res.size() * sizeof(vk_spirv_res));
    }

    out_entry.msl = dup_string(msl);
    if (!out_entry.msl) { err = "out of memory"; return false; }

    if (stage == 1) {
        std::string dual = make_dual_source_variant(msl, fn_name);
        if (!dual.empty()) {
            out_entry.msl_dual = dup_string(dual);
            if (!out_entry.msl_dual) { err = "out of memory"; return false; }
        }
    }
    return true;
}

} // namespace

extern "C" int vk_spirv_translate(const void *code, size_t code_size, const char *key, vk_spirv_result *out) {
    if (!out) return 0;
    std::memset(out, 0, sizeof(*out));
    /* r109: el contrato es 16 hex (vk_spirv.h); una clave con otro
     * caracter entraba en el nombre MSL vk_<key> y en metal_key. */
    /* r124 (03-7): strlen sin cota sobre la clave y code_size sin
     * tope (el camino job ya capa a 64 MiB): fix_strides/SPIRV-Cross
     * copiaban el modulo entero. Clave leida acotada, mismo tope. */
    bool key_hex = key != nullptr;
    if (key_hex) for (int i = 0; i < 16; i++) { if (!std::isxdigit(static_cast<unsigned char>(key[i]))) { key_hex = false; break; } }   /* parar en el NUL: no leer pasado el fin */
    if (key_hex && key[16] != '\0') key_hex = false;
    if (!code || !key_hex || (code_size & 3u) != 0 || code_size > (64u << 20)) {
        set_error(out, "invalid SPIR-V buffer or key");
        return 0;
    }

    size_t nwords = code_size / 4;
    vk_spirv_entry cur = {};   // r83: fuera del try para liberar lo parcial si translate_entry lanza
    /* r217 (02-2): la copia alineada (aligned.resize) y la
     * validacion iban antes del try: un bad_alloc ahi cruzaba
     * la ABI C al llamante ObjC, contra el contrato de los
     * catch de abajo. Todo lo que asigna va dentro. */
    try {
    /* r129 (03-2): el contrato C es const void* (vk_spirv.h) y el
     * cast a uint32_t* desreferenciaba sin mirar alineacion: un code
     * desalineado es UB (y fault en arm64 con accesos estrictos).
     * Copia alineada una vez; el resto ya copiaba el modulo. */
    std::vector<uint32_t> aligned;
    const uint32_t *raw = static_cast<const uint32_t *>(code);
    if (reinterpret_cast<uintptr_t>(code) & 3u) {
        aligned.resize(nwords);
        std::memcpy(aligned.data(), code, code_size);
        raw = aligned.data();
    }
    if (!validate_spirv(raw, nwords)) {
        set_error(out, "malformed SPIR-V module");
        return 0;
    }

        std::vector<uint32_t> words = fix_strides(raw, nwords);
        strip_fn_names(words);
        spirv_cross::CompilerMSL probe(words);
        auto eps = probe.get_entry_points_and_stages();
        /* r129 (03-1): cada entry point reconstruye un CompilerMSL
         * sobre el modulo entero (translate_entry): un modulo con
         * miles de entry points era trabajo cuadratico del host con
         * el tope de 64 MiB ya puesto. Un shader real trae unos
         * pocos; pasado el tope se rechaza como no soportado. */
        if (eps.size() > 64) {
            set_error(out, "SPIR-V module has too many entry points");
            return 0;
        }
        if (eps.empty()) {
            set_error(out, "SPIR-V module has no entry points");
            return 0;
        }

        bool multi = eps.size() > 1;
        out->entries = static_cast<vk_spirv_entry *>(std::calloc(eps.size(), sizeof(vk_spirv_entry)));
        if (!out->entries) {
            set_error(out, "out of memory");
            return 0;
        }

        std::string last_err;
        for (const auto &ep : eps) {
            cur = {};
            std::string err;
            if (translate_entry(words, ep, multi, key, cur, err)) {
                /* r109: dos entry points con mismo nombre+modelo dan la
                 * misma entry_key/metal_key: el segundo pisaba la
                 * identidad del primero en shader_entry. Se queda el
                 * primero y el duplicado cuenta como fallo parcial. */
                bool dup = false;
                for (int q = 0; q < out->count; q++)
                    if (out->entries[q].stage == cur.stage && !std::strcmp(out->entries[q].entry_key, cur.entry_key)) dup = true;
                if (dup) {
                    std::free(cur.res); std::free(cur.msl); std::free(cur.msl_dual); cur = {};
                    last_err = "duplicate shader entry point";
                    continue;
                }
                out->entries[out->count++] = cur; cur = {};
            } else {
                std::free(cur.res);
                std::free(cur.msl);
                std::free(cur.msl_dual);
                /* r217 (02-1): sin cur = {} aqui, si last_err = err
                 * lanzaba (bad_alloc) el catch volvia a liberar
                 * los mismos punteros: doble liberacion. Las
                 * ramas dup/exito ya lo limpiaban. */
                cur = {};
                last_err = err;
            }
        }

        if (out->count == 0) {
            vk_spirv_free(out);
            set_error(out, last_err.empty() ? "no supported shader entry points" : last_err);
            return 0;
        }
        /* r244 (03-3): exito parcial (r102: una entrada mala no
         * tumba el modulo) pero last_err se perdia y el llamante
         * cacheaba el parcial como completo para siempre, al
         * contrario que el parcial Metal de r242. Error no vacio
         * con retorno 1 = parcial, ver vk_spirv.h. */
        if (!last_err.empty()) set_error(out, last_err);
        return 1;
    } catch (const spirv_cross::CompilerError &e) {
        std::free(cur.res); std::free(cur.msl); std::free(cur.msl_dual);   /* r83 */
        vk_spirv_free(out);
        set_error(out, e.what());
        return 0;
    } catch (const std::exception &e) {
        std::free(cur.res); std::free(cur.msl); std::free(cur.msl_dual);   /* r83 */
        vk_spirv_free(out);
        set_error(out, e.what());
        return 0;
    } catch (...) {   /* r123 (03-6): nada cruza la ABI C al llamante ObjC */
        std::free(cur.res); std::free(cur.msl); std::free(cur.msl_dual);
        vk_spirv_free(out);
        set_error(out, "spirv-cross: unknown exception");
        return 0;
    }
}

extern "C" void vk_spirv_free(vk_spirv_result *out) {
    if (!out) return;
    if (out->entries) {
        for (int i = 0; i < out->count; i++) {
            std::free(out->entries[i].res);
            std::free(out->entries[i].msl);
            std::free(out->entries[i].msl_dual);
        }
        std::free(out->entries);
    }
    out->entries = nullptr;
    out->count = 0;
}

// ---------- pn_spv_msl_main: the packer's raw SPIRV-Cross step (r23) ----------
// See vk_spirv.h for the contract. Everything is local to the call: the packer
// runs inside CPython on a thread that may differ per stage and may cancel by
// async exception only when control returns to bytecode, never inside here, so
// this entry keeps no TLS or static state and never calls back into Python.
namespace {

struct SpvJob {
    std::string key, spv, output, mode;
    std::vector<std::string> options;
};

void spv_log(const char *log_path, const std::string &key, const std::string &why) {
    std::string clean, clean_key;
    clean.reserve(why.size());
    /* r143 (03-4): solo se saneaban \n/\r/\t; un ESC u otro control
     * en la clave/modo/opcion del job llegaba crudo al log/terminal. */
    for (char c : why) clean += (unsigned char)c < 0x20 || c == 0x7f ? ' ' : c;
    for (char c : key) clean_key += (unsigned char)c < 0x20 || c == 0x7f ? ' ' : c;
    if (log_path && *log_path) {
        /* r199 (03-7): fopen("a") sobre un FIFO plantado como log
         * colgaba el packer sin lector y seguia un symlink a otro
         * archivo. Solo regular sin bloquear; si no, stderr. */
        int lfd = ::open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0644);
        struct stat lst;
        if (lfd >= 0 && (::fstat(lfd, &lst) || !S_ISREG(lst.st_mode))) { ::close(lfd); lfd = -1; }
        FILE *lf = lfd >= 0 ? ::fdopen(lfd, "a") : nullptr;
        if (!lf && lfd >= 0) ::close(lfd);
        if (FILE *f = lf) {
            /* r200 (03-2): fprintf/fclose sin comprobar: con el disco
             * lleno el aviso se perdia sin caer a stderr, como cuando
             * el log no abria. */
            int wrote = std::fprintf(f, "%s: %s\n", clean_key.empty() ? "?" : clean_key.c_str(), clean.c_str());
            if (wrote >= 0 && std::fclose(f) == 0) return;
            if (wrote >= 0) { /* fclose ya cerro el stream */ }
            else std::fclose(f);
        }
    }
    std::fprintf(stderr, "[pn-spv] %s: %s\n", clean_key.empty() ? "?" : clean_key.c_str(), clean.c_str());
}

bool read_file(const std::string &path, std::string &out, size_t cap) {
    /* r143 (03-4): fopen de un FIFO plantado como job/SPIR-V colgaba
     * el packer para siempre. Solo archivos regulares, sin bloquear. */
    int fd = ::open(path.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st;
    if (::fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { ::close(fd); return false; }
    FILE *f = ::fdopen(fd, "rb");
    if (!f) { ::close(fd); return false; }
    char buf[65536];
    size_t n;
    bool ok = true;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) {
        if (out.size() + n > cap) { ok = false; break; }
        out.append(buf, n);
    }
    if (std::ferror(f)) ok = false;
    std::fclose(f);
    return ok;
}

// Minimal JSON reader for the job list: an array of flat objects whose values
// are strings, except "options" which is an array of strings. Anything else
// (nested objects, numbers) is rejected rather than guessed at. The packer
// writes this file with json.dumps (ensure_ascii=True by default), so every
// JSON string escape is decoded, \uXXXX included (r24: a non-ASCII path or
// key used to fail every job).
struct JobParser {
    const char *p, *end;
    void ws() { while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++; }
    bool eat(char c) { ws(); if (p < end && *p == c) { p++; return true; } return false; }
    bool hex4(uint32_t &v) {
        if (end - p < 4) return false;
        v = 0;
        for (int i = 0; i < 4; i++) {
            char c = *p++;
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
            else return false;
        }
        return true;
    }
    static void utf8(std::string &out, uint32_t cp) {
        if (cp < 0x80) out += static_cast<char>(cp);
        else if (cp < 0x800) {
            out += static_cast<char>(0xc0 | (cp >> 6));
            out += static_cast<char>(0x80 | (cp & 0x3f));
        } else if (cp < 0x10000) {
            out += static_cast<char>(0xe0 | (cp >> 12));
            out += static_cast<char>(0x80 | ((cp >> 6) & 0x3f));
            out += static_cast<char>(0x80 | (cp & 0x3f));
        } else {
            out += static_cast<char>(0xf0 | (cp >> 18));
            out += static_cast<char>(0x80 | ((cp >> 12) & 0x3f));
            out += static_cast<char>(0x80 | ((cp >> 6) & 0x3f));
            out += static_cast<char>(0x80 | (cp & 0x3f));
        }
    }
    bool string(std::string &out) {
        ws();
        if (p >= end || *p != '"') return false;
        p++;
        out.clear();
        while (p < end && *p != '"') {
            unsigned char c = static_cast<unsigned char>(*p++);
            if (c < 0x20) return false;
            /* r270 (03-4): reaplicada r267 (03-4), ausente en el arbol
             * vivo: un byte alto suelto o una secuencia UTF-8 truncada,
             * overlong, surrogate o pasada de U+10FFFF entraba cruda. */
            if (c >= 0x80) {
                int cont = c >= 0xc2 && c <= 0xdf ? 1 : c >= 0xe0 && c <= 0xef ? 2 : c >= 0xf0 && c <= 0xf4 ? 3 : -1;
                if (cont < 0 || end - p < cont) return false;
                unsigned char c1 = static_cast<unsigned char>(p[0]);
                if ((c == 0xe0 && c1 < 0xa0) || (c == 0xed && c1 > 0x9f) ||
                    (c == 0xf0 && c1 < 0x90) || (c == 0xf4 && c1 > 0x8f)) return false;
                out += static_cast<char>(c);
                for (int i = 0; i < cont; i++) {
                    unsigned char cc = static_cast<unsigned char>(*p++);
                    if (cc < 0x80 || cc > 0xbf) return false;
                    out += static_cast<char>(cc);
                }
                continue;
            }
            if (c != '\\') { out += static_cast<char>(c); continue; }
            if (p >= end) return false;
            char e = *p++;
            switch (e) {
                case '"': out += '"'; break;
                case '\\': out += '\\'; break;
                case '/': out += '/'; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'u': {
                    uint32_t cp;
                    if (!hex4(cp)) return false;
                    if (cp >= 0xd800 && cp <= 0xdbff) {
                        uint32_t lo;
                        if (end - p < 6 || p[0] != '\\' || p[1] != 'u') return false;
                        p += 2;
                        if (!hex4(lo) || lo < 0xdc00 || lo > 0xdfff) return false;
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                    } else if (cp >= 0xdc00 && cp <= 0xdfff) return false;   // lone low surrogate
                    // r25: \u0000 decoded to an embedded NUL, and every
                    // consumer below is a C string: a spv/output path
                    // was silently truncated at the NUL and a different
                    // file was read/published than the job named.
                    if (cp == 0) return false;
                    utf8(out, cp);
                    break;
                }
                default: return false;
            }
        }
        if (p >= end) return false;
        p++;   // closing quote
        return true;
    }
};

bool parse_jobs(const std::string &text, std::vector<SpvJob> &jobs, std::string &why) {
    JobParser j{text.data(), text.data() + text.size()};
    if (!j.eat('[')) { why = "job file is not a JSON list"; return false; }
    if (j.eat(']')) { j.ws(); if (j.p != j.end) { why = "trailing data after job list"; return false; } return true; }
    for (;;) {
        if (jobs.size() >= 100000) { why = "too many jobs"; return false; }
        SpvJob job;
        bool seen_key = false, seen_spv = false, seen_output = false,
             seen_mode = false, seen_options = false;
        if (!j.eat('{')) { why = "job is not a JSON object"; return false; }
        if (!j.eat('}')) {
            for (;;) {
                std::string name;
                if (!j.string(name) || !j.eat(':')) { why = "malformed job field"; return false; }
                if (name == "options") {
                    if (seen_options) { why = "duplicate job field options"; return false; }
                    seen_options = true;
                    if (!j.eat('[')) { why = "options is not a list"; return false; }
                    if (!j.eat(']')) {
                        for (;;) {
                            std::string opt;
                            if (!j.string(opt)) { why = "option is not a string"; return false; }
                            if (job.options.size() >= 64) { why = "too many options"; return false; }
                            job.options.push_back(opt);
                            if (j.eat(']')) break;
                            if (!j.eat(',')) { why = "malformed options list"; return false; }
                        }
                    }
                } else {
                    std::string value;
                    if (!j.string(value)) { why = "job field " + name + " is not a string"; return false; }
                    bool *seen = name == "key" ? &seen_key
                               : name == "spv" ? &seen_spv
                               : name == "output" ? &seen_output
                               : name == "mode" ? &seen_mode : nullptr;
                    if (seen && *seen) { why = "duplicate job field " + name; return false; }
                    if (seen) *seen = true;
                    if (name == "key") job.key = value;
                    else if (name == "spv") job.spv = value;
                    else if (name == "output") job.output = value;
                    else if (name == "mode") job.mode = value;
                    else { why = "unknown job field " + name; return false; }
                }
                if (j.eat('}')) break;
                if (!j.eat(',')) { why = "malformed job object"; return false; }
            }
        }
        jobs.push_back(job);
        if (j.eat(']')) break;
        if (!j.eat(',')) { why = "malformed job list"; return false; }
    }
    j.ws();
    if (j.p != j.end) { why = "trailing data after job list"; return false; }
    return true;
}

std::string resolve_path(const char *out_dir, const std::string &path) {
    if (path.empty() || path[0] == '/' || !out_dir || !*out_dir) return path;
    std::string dir = out_dir;
    if (dir.back() != '/') dir += '/';
    return dir + path;
}

// r26: duplicate/self detection compared resolved paths as text, so
// "./a.metal" vs "a.metal", "sub/../a.metal" and (on the iPhone's
// case-insensitive APFS) "A.metal" vs "a.metal" all published over
// the same file while counting as distinct outputs. Lexically
// normalize and ASCII-fold for the comparison only.
std::string path_key(const std::string &path) {
    /* r112: la clave lexica no veia alias por symlink/hardlink: un
     * output enlazado al input (o a otro output) publicaba sobre el
     * contando como distinto. Si el archivo existe, su identidad es
     * (dev,ino); si no, el padre real + el nombre. */
    {
        struct stat st;
        if (!path.empty() && ::stat(path.c_str(), &st) == 0)
            return "ino:" + std::to_string((long long)st.st_dev) + ":" +
                   std::to_string((long long)st.st_ino);
        size_t slash = path.rfind('/');
        std::string parent = slash == std::string::npos ? "."
                             : slash == 0 ? "/" : path.substr(0, slash);
        std::string base = slash == std::string::npos ? path : path.substr(slash + 1);
        char rp[PATH_MAX];
        if (!base.empty() && base != "." && base != ".." &&
            ::realpath(parent.c_str(), rp)) {
            std::string key = std::string("dir:") + rp + "/";
            for (char c : base)
                key += (char)(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c);
            return key;
        }
    }
    std::vector<std::string> parts;
    bool absolute = !path.empty() && path[0] == '/';
    size_t i = 0;
    while (i < path.size()) {
        size_t j = path.find('/', i);
        if (j == std::string::npos) j = path.size();
        std::string part = path.substr(i, j - i);
        if (part == "..") {
            if (!parts.empty() && parts.back() != "..") parts.pop_back();
            else if (!absolute) parts.push_back(part);
        } else if (!part.empty() && part != ".") parts.push_back(part);
        i = j + 1;
    }
    std::string key = absolute ? "/" : "";
    for (size_t k = 0; k < parts.size(); k++) {
        if (k) key += '/';
        for (char c : parts[k])
            key += (char)(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c);
    }
    return key;
}

bool write_atomic(const std::string &path, const std::string &data, std::string &why) {
    // Unique per call (r24): two threads publishing the same output used
    // to share one .pn-tmp and rename each other's half-written file.
    static std::atomic<unsigned long long> seq;
    std::string tmp = path + ".pn-tmp." +
        std::to_string(static_cast<long long>(::getpid())) + "." +
        std::to_string(seq.fetch_add(1));
    // r25: fopen("wb") followed a symlink planted at the (pid+seq,
    // guessable) temp name and truncated its target; the ArranqueHost
    // publisher already opens O_EXCL|O_NOFOLLOW for the same reason.
    int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) { why = "cannot write output"; return false; }
    FILE *f = ::fdopen(fd, "wb");
    if (!f) { ::close(fd); std::remove(tmp.c_str()); why = "cannot write output"; return false; }
    bool ok = data.empty() || std::fwrite(data.data(), 1, data.size(), f) == data.size();
    /* r246 (03-4): sin fsync antes del rename, un corte dejaba el
     * .metal publicado vacio/truncado con retorno de exito y el
     * packer lo cargaba luego como shader bueno, como ya evitan
     * los demas publicadores del arbol. */
    if (ok && (std::fflush(f) != 0 || ::fsync(::fileno(f)) != 0)) ok = false;
    if (std::fclose(f) != 0) ok = false;
    if (!ok || std::rename(tmp.c_str(), path.c_str()) != 0) {
        std::remove(tmp.c_str());
        why = "cannot publish output";
        return false;
    }
    /* r261 (03-5): r246 fsynco el archivo antes del rename pero
     * no la carpeta despues: un corte podia perder el rename
     * entero con retorno de exito, como ya evitan los demas
     * publicadores del arbol (cheats/mii/save_sync). El archivo
     * ya esta publicado; si la carpeta no se puede fsyncar se
     * dice que no, no se borra lo publicado. */
    {
        std::string dir = ".";
        std::string::size_type slash = path.find_last_of('/');
        if (slash == 0) dir = "/";
        else if (slash != std::string::npos) dir = path.substr(0, slash);
        int dfd = ::open(dir.c_str(), O_RDONLY | O_CLOEXEC);
        bool durable = dfd >= 0 && ::fsync(dfd) == 0;
        if (dfd >= 0) ::close(dfd);
        if (!durable) { why = "cannot fsync the output folder"; return false; }
    }
    return true;
}

bool strict_uint(const std::string &text, long lo, long hi, long &out) {
    if (text.empty() || text.size() > 10) return false;
    long v = 0;
    for (char c : text) {
        if (c < '0' || c > '9') return false;
        v = v * 10 + (c - '0');
        if (v > hi) return false;
    }
    if (v < lo) return false;
    out = v;
    return true;
}

bool run_job(const SpvJob &job, const char *out_dir, std::string &why) {
    if (job.spv.empty() || job.output.empty()) { why = "job lacks spv or output"; return false; }
    if (job.mode != "msl" && job.mode != "glsl") { why = "unknown mode " + job.mode; return false; }
    std::string raw;
    if (!read_file(resolve_path(out_dir, job.spv), raw, 64u << 20)) { why = "cannot read SPIR-V input"; return false; }
    if (raw.size() % 4 != 0) { why = "SPIR-V size is not a multiple of 4"; return false; }
    std::vector<uint32_t> words(raw.size() / 4);
    std::memcpy(words.data(), raw.data(), raw.size());
    if (!validate_spirv(words.data(), words.size())) { why = "malformed SPIR-V module"; return false; }
    std::string out;
    try {
        if (job.mode == "msl") {
            spirv_cross::CompilerMSL comp(words);
            spirv_cross::CompilerMSL::Options o;
            // The dmsh chain defaults, overridden only by the options named:
            // a job that names none still gets the chain's MSL, never the
            // Vulkan guest contract of vk_spirv_translate above.
            o.msl_version = spirv_cross::CompilerMSL::Options::make_msl_version(3, 2);
            o.argument_buffers = true;
            o.texture_buffer_native = true;
            o.pad_fragment_output_components = true;
            for (size_t i = 0; i < job.options.size(); i++) {
                const std::string &opt = job.options[i];
                if (opt == "--msl") continue;
                if (opt == "--msl-argument-buffers") o.argument_buffers = true;
                else if (opt == "--msl-texture-buffer-native") o.texture_buffer_native = true;
                else if (opt == "--msl-pad-fragment-output") o.pad_fragment_output_components = true;
                else if (opt == "--msl-version" && i + 1 < job.options.size()) {
                    long v;
                    if (!strict_uint(job.options[++i], 10000, 99999, v)) { why = "bad --msl-version"; return false; }
                    o.msl_version = static_cast<uint32_t>(v);
                } else { why = "unsupported spirv-cross option " + opt; return false; }
            }
            comp.set_msl_options(o);
            out = comp.compile();
        } else {
            spirv_cross::CompilerGLSL comp(words);
            spirv_cross::CompilerGLSL::Options o;
            o.version = 450;
            o.es = false;
            for (size_t i = 0; i < job.options.size(); i++) {
                const std::string &opt = job.options[i];
                if (opt == "--version" && i + 1 < job.options.size()) {
                    long v;
                    if (!strict_uint(job.options[++i], 450, 450, v)) { why = "unsupported GLSL version"; return false; }
                    o.version = 450;
                } else { why = "unsupported spirv-cross option " + opt; return false; }
            }
            comp.set_common_options(o);
            out = comp.compile();
        }
    } catch (const spirv_cross::CompilerError &e) {
        why = e.what();
        return false;
    } catch (const std::exception &e) {
        why = e.what();
        return false;
    } catch (...) {   /* r123 (03-6) */
        why = "spirv-cross: unknown exception";
        return false;
    }
    if (out.empty()) { why = "SPIRV-Cross wrote nothing"; return false; }
    return write_atomic(resolve_path(out_dir, job.output), out, why);
}

} // namespace

extern "C" __attribute__((used, visibility("default")))
int pn_spv_msl_main(const char *job_json, const char *out_dir, const char *log_path) {
    // r24: nothing may throw across this C ABI into ctypes/Python -- a
    // bad_alloc in parsing/logging used to terminate the host app.
    try {
        if (!job_json || !*job_json) { spv_log(log_path, "", "no job file named"); return 1; }
        std::string text;
        if (!read_file(job_json, text, 64u << 20)) { spv_log(log_path, "", "cannot read job file"); return 1; }
        std::vector<SpvJob> jobs;
        std::string why;
        if (!parse_jobs(text, jobs, why)) { spv_log(log_path, "", why); return 1; }
        int failed = 0;
        std::set<std::string> outputs, inputs;
        inputs.insert(path_key(job_json));   // r74: un output sobre el job file o el log los destruía
        if (log_path && *log_path) inputs.insert(path_key(log_path));
        for (const SpvJob &job : jobs)
            if (!job.spv.empty())
                inputs.insert(path_key(resolve_path(out_dir, job.spv)));
        for (const SpvJob &job : jobs) {
            // r25: two jobs publishing the same output both counted as
            // success and the first shader was silently overwritten; a
            // job whose output is its own SPIR-V input destroyed the
            // input. Both fail by name now. r26: compared by
            // normalized path_key, and an output that is *another*
            // job's input is the same destruction one job later.
            std::string out_path = resolve_path(out_dir, job.output);
            if (!job.output.empty() && !outputs.insert(path_key(out_path)).second) {
                failed++;
                spv_log(log_path, job.key, "duplicate output " + job.output);
                continue;
            }
            if (!job.output.empty() && inputs.count(path_key(out_path))) {
                failed++;
                spv_log(log_path, job.key, "output overwrites an input");
                continue;
            }
            std::string job_why;
            bool ok = false;
            try { ok = run_job(job, out_dir, job_why); }
            catch (const std::exception &e) { job_why = e.what(); }
            catch (...) { job_why = "unknown C++ exception"; }
            if (!ok) {
                failed++;
                outputs.erase(path_key(out_path));   /* r110: la reserva era definitiva aunque el job fallara y no publicara nada; el siguiente con esa salida fallaba como duplicado */
                spv_log(log_path, job.key, job_why);
            }
        }
        return failed;
    } catch (const std::exception &e) {
        try { spv_log(log_path, "", e.what()); } catch (...) {}
        return 1;
    } catch (...) {
        try { spv_log(log_path, "", "unknown C++ exception"); } catch (...) {}
        return 1;
    }
}
