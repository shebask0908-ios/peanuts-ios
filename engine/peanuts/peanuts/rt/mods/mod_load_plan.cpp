// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

#include "core/mods/mod_load_plan.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <format>
#include <limits>
#include <array> // r127 (05-5): direct, not via transitive headers
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <unordered_set> // r148 (05-10)
#include <utility>
#include <vector>
#include <stddef.h> // r130 (05-6): size_t below, not via transitive headers

#include <nlohmann/json.hpp>

#include "common/hex_util.h"
#include "common/logging.h"
#include "common/settings.h"
#include "core/core.h"
#include "core/file_sys/vfs/vfs.h"
#include "core/hle/service/filesystem/filesystem.h"
#include "core/memory.h"
#include "core/mods/mod_launch_gate.h"
#include "core/mods/mod_package_io.h"
#include "core/mods/mod_runtime.h"

namespace Core::Mods {

// r103: defined in mod_manifest.cpp beside Discover (its declaration lives with the rest of
// the manifest API in the upstream header this partial tree does not carry, as
// IsUsableDualScreenManifest's does). Manifest + the per-build data file Discover parses.
bool IsUsableDualScreenPackage(const nlohmann::json& manifest_json,
                               const FileSys::VirtualDir& ds_dir,
                               const std::string& build_id_short) noexcept;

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

// r110 (05-2): as in mod_manifest.cpp -- absent, or the integer 1;
// json.value("format", 1u) cast 1.9 and 4294967297 to 1u.
bool ManifestFormatIsOne(const nlohmann::json& json) {
    const auto it = json.find("format");
    if (it == json.end()) {
        return true;
    }
    return (it->is_number_unsigned() && it->get<u64>() == 1) ||
           (it->is_number_integer() && it->get<s64>() == 1);
}

// r110 (05-3): the load plan's own format, the integer 1 or 2 and
// nothing else; json.value("format", 0u) cast 2.9 and 4294967298 to
// 2u and installed a plan whose format this runtime does not read.
u32 LoadPlanFormat(const nlohmann::json& json) {
    const auto it = json.find("format");
    if (it == json.end()) {
        return 0;
    }
    if (it->is_number_unsigned() && it->get<u64>() <= 2) {
        return static_cast<u32>(it->get<u64>());
    }
    if (it->is_number_integer() && it->get<s64>() >= 0 && it->get<s64>() <= 2) {
        return static_cast<u32>(it->get<s64>());
    }
    return 0;
}

constexpr u64 MaxMailboxSize = 16 * 1024 * 1024;
constexpr size_t MaxWrites = 4096;
constexpr size_t MaxWriteBytes = 4 * 1024 * 1024;
constexpr size_t MaxRelocations = 4096;
constexpr size_t MaxGuestCodeBytes = 64 * 1024;

// r119 (05-10): value<string> on a mistyped key threw, and
// the plan read Invalid where a wrong-typed target/kind/
// title is simply not this plan. String or fallback.
std::string StringOr(const nlohmann::json& j, const char* key, std::string fallback = {}) {
    if (const auto it = j.find(key); it != j.end() && it->is_string()) {
        return it->get<std::string>();
    }
    return fallback;
}

// r163 (05-3): target/kind se copiaban enteros (artesanales,
// de megas) por relocalización (hasta 4096) solo para
// juzgarlos contra literales; vista, mismo veredicto.
std::string_view StringViewOr(const nlohmann::json& j, const char* key) {
    if (const auto it = j.find(key); it != j.end() && it->is_string()) {
        return it->get_ref<const std::string&>();
    }
    return {};
}

bool AddOverflows(u64 a, u64 b) {
    return b > std::numeric_limits<u64>::max() - a;
}

bool IsHex(std::string_view text) {
    return std::ranges::all_of(text, [](unsigned char c) { return std::isxdigit(c) != 0; });
}

std::optional<std::vector<u8>> ParseHexBytes(const nlohmann::json& value) {
    if (!value.is_string()) {
        return std::nullopt;
    }
    // r155 (05-5): copia entera antes de la cota y el
    // escaneo hex entero antes que el tamaño (una cadena
    // artesanal de megas por escritura, hasta 4096). Por
    // referencia y la cota primero; mismo veredicto.
    const std::string& text = value.get_ref<const std::string&>();
    if ((text.size() & 1) != 0 || text.size() / 2 > MaxWriteBytes || !IsHex(text)) {
        return std::nullopt;
    }
    return Common::HexStringToVector(text, false);
}

FileSys::VirtualFile ResolveRelativeFile(FileSys::VirtualDir root, std::string_view path) {
    if (!root || path.empty() || path.front() == '/' || path.back() == '/') {
        return nullptr;
    }
    size_t begin = 0;
    while (true) {
        const size_t slash = path.find('/', begin);
        const auto part = path.substr(begin, slash == std::string_view::npos ? path.size() - begin
                                                                             : slash - begin);
        if (part.empty() || part == "." || part == "..") {
            return nullptr;
        }
        if (slash == std::string_view::npos) {
            return root->GetFile(std::string{part});
        }
        root = root->GetSubdirectory(std::string{part});
        if (!root) {
            return nullptr;
        }
        begin = slash + 1;
    }
}

bool ReadU32(const nlohmann::json& object, const char* key, u32& out) {
    // r142 (05-7): one lookup per key below, not contains + at + at;
    // ParseWrites runs this pattern for every write/relocation.
    const auto it = object.find(key);
    if (it == object.end() || !it->is_number_unsigned()) {
        return false;
    }
    const u64 value = it->get<u64>();
    if (value > std::numeric_limits<u32>::max()) {
        return false;
    }
    out = static_cast<u32>(value);
    return true;
}

bool ParseWrites(const nlohmann::json& list, bool payload, std::vector<ModLoadPlan::Write>& out,
                 bool extended = false) {
    if (!list.is_array() || list.size() > MaxWrites || out.size() + list.size() > MaxWrites) {
        return false;
    }
    size_t relocation_count{};
    for (const auto& write : out) {
        relocation_count += write.relocations.size();
    }
    for (const auto& item : list) {
        const auto offset_it = item.is_object() ? item.find("offset") : item.end();
        const auto expected_it = item.is_object() ? item.find("expected") : item.end();
        if (offset_it == item.end() || !offset_it->is_number_unsigned() ||
            expected_it == item.end()) {
            return false;
        }
        ModLoadPlan::Write write;
        write.offset = offset_it->get<u64>();
        auto expected = ParseHexBytes(*expected_it);
        const char* replacement_key = payload ? "bytes" : "replacement";
        const auto replacement_it = item.find(replacement_key);
        if (!expected || replacement_it == item.end()) {
            return false;
        }
        auto replacement = ParseHexBytes(*replacement_it);
        if (!replacement || expected->size() != replacement->size() || replacement->empty()) {
            return false;
        }
        write.expected = std::move(*expected);
        write.replacement = std::move(*replacement);

        if (const auto relocations_it = item.find("relocations");
            relocations_it != item.end()) {
            if ((!payload && !extended) || !relocations_it->is_array() ||
                relocations_it->size() > MaxRelocations - relocation_count) {
                return false;
            }
            relocation_count += relocations_it->size();
            for (const auto& reloc_json : *relocations_it) {
                const auto reloc_offset_it =
                    reloc_json.is_object() ? reloc_json.find("offset") : reloc_json.end();
                if (reloc_offset_it == reloc_json.end() ||
                    !reloc_offset_it->is_number_unsigned()) {
                    return false;
                }
                ModLoadPlan::Relocation reloc;
                const auto target = StringViewOr(reloc_json, "target"); // r163 (05-3)
                if (target == "mailbox") {
                    reloc.target = ModLoadPlan::RelocationTarget::Mailbox;
                } else if (extended && target == "main") {
                    reloc.target = ModLoadPlan::RelocationTarget::Main;
                } else if (extended && target == "code") {
                    reloc.target = ModLoadPlan::RelocationTarget::Code;
                } else {
                    return false;
                }
                const u64 offset = reloc_offset_it->get<u64>();
                if (offset > std::numeric_limits<u32>::max() || AddOverflows(offset, 4) ||
                    offset + 4 > write.replacement.size()) {
                    return false;
                }
                reloc.offset = static_cast<u32>(offset);
                const auto kind = StringViewOr(reloc_json, "kind"); // r163 (05-3)
                if (kind == "aarch64_adrp") {
                    reloc.kind = ModLoadPlan::RelocationKind::AArch64Adrp;
                } else if (kind == "aarch64_add_lo12") {
                    reloc.kind = ModLoadPlan::RelocationKind::AArch64AddLo12;
                } else if (extended && kind == "aarch64_branch26") {
                    reloc.kind = ModLoadPlan::RelocationKind::AArch64Branch26;
                } else if (extended && kind == "aarch64_ldr32_lo12") {
                    reloc.kind = ModLoadPlan::RelocationKind::AArch64Ldr32Lo12;
                } else if (extended && kind == "aarch64_ldr64_lo12") {
                    reloc.kind = ModLoadPlan::RelocationKind::AArch64Ldr64Lo12;
                } else {
                    return false;
                }
                if (const auto addend_it = reloc_json.find("addend");
                    addend_it != reloc_json.end()) {
                    const auto& addend = *addend_it;
                    // r119 (05-10): an unsigned past INT64_MAX
                    // wrapped negative in get<s64> and only
                    // failed later, in Apply.
                    if (!addend.is_number_integer() ||
                        (addend.is_number_unsigned() &&
                         addend.get<u64>() >
                             static_cast<u64>(std::numeric_limits<s64>::max()))) {
                        return false;
                    }
                    reloc.addend = addend.get<s64>();
                }
                write.relocations.push_back(reloc);
            }
        }
        out.push_back(std::move(write));
    }
    return true;
}

} // namespace

u64 ModLoadPlan::GuestCodeSize() const {
    if (!guest_code || guest_code->bytes.empty() || guest_code->bytes.size() % 4 != 0 ||
        guest_code->bytes.size() > MaxGuestCodeBytes) {
        return 0;
    }
    // This allocation is never fed to NCE's SVC/TLS rewriter. Refuse system instructions
    // rather than allowing a payload whose meaning differs between Dynarmic and NCE.
    for (size_t at = 0; at < guest_code->bytes.size(); at += 4) {
        u32 word{};
        std::memcpy(&word, guest_code->bytes.data() + at, 4);
        // r99: exception returns live in the branch range, outside both masks:
        // ERET/ERETAA/ERETAB/DRPS slipped through and faulted at EL0 instead of
        // being refused here like every other system instruction.
        if ((word & 0xFF000000) == 0xD4000000 ||
            ((word & 0xFF000000) == 0xD5000000 && word != 0xD503201F) ||
            word == 0xD69F03E0 || word == 0xD69F0BFF || word == 0xD69F0FFF ||
            word == 0xD6BF03E0) {
            return 0;
        }
    }
    return (guest_code->bytes.size() + 4095) & ~4095ULL;
}

bool ModLoadPlan::Apply(std::span<u8> module_image, VAddr load_base, VAddr mailbox_address,
                        VAddr code_address) const {
    if (epoch_offset &&
        (*epoch_offset % 4 != 0 || mailbox_size < 4 || *epoch_offset > mailbox_size - 4)) {
        return false;
    }
    size_t relocation_count = guest_code ? guest_code->relocations.size() : 0;
    if (relocation_count > MaxRelocations) {
        return false;
    }
    for (const auto& write : this->writes) {
        if (write.relocations.size() > MaxRelocations - relocation_count ||
            (guest_code && main_size &&
             (write.offset > main_size || write.expected.size() > main_size - write.offset))) {
            return false;
        }
        relocation_count += write.relocations.size();
    }
    // r182 (05-1, 05-5): views over this->writes plus the synthetic guest-code
    // write as a separate element, instead of deep-copying every write (and
    // re-copying each replacement into staged below) before validation; the
    // guest-code size is scanned once and reused. Same verdicts and bytes.
    const u64 guest_size = guest_code ? GuestCodeSize() : 0;
    using Write = decltype(this->writes)::value_type;
    std::optional<Write> synthetic;
    std::vector<const Write*> combined;
    combined.reserve(this->writes.size() + (guest_code ? 1 : 0));
    for (const auto& write : this->writes) {
        combined.push_back(&write);
    }
    if (guest_code) {
        if (!guest_size || code_address < load_base || code_address % 4096 != 0 ||
            (main_size && code_address - load_base < main_size) ||
            code_address - load_base > module_image.size() ||
            guest_size > module_image.size() - (code_address - load_base) ||
            AddOverflows(mailbox_address, mailbox_size) ||
            AddOverflows(code_address, guest_size) ||
            (code_address < mailbox_address + mailbox_size &&
             mailbox_address < code_address + guest_size)) {
            return false;
        }
        auto padded = guest_code->bytes;
        padded.resize(guest_size);
        synthetic = Write{
            code_address - load_base, std::vector<u8>(guest_size), std::move(padded),
            guest_code->relocations};
        combined.push_back(&*synthetic);
    } else if (code_address) {
        return false;
    }
    // Dereferencing view: the loops below read writes[i] as before.
    struct WritesView {
        const std::vector<const Write*>& items;
        size_t size() const { return items.size(); }
        const Write& operator[](size_t i) const { return *items[i]; }
    };
    const WritesView writes{combined};
    for (size_t wi = 0; wi < writes.size(); ++wi) {
        const auto& write = writes[wi];
        if (write.expected.empty() || write.expected.size() != write.replacement.size() ||
            AddOverflows(write.offset, write.expected.size()) ||
            write.offset + write.expected.size() > module_image.size() ||
            !std::ranges::equal(write.expected, std::span<const u8>{module_image}.subspan(
                                                    write.offset, write.expected.size()))) {
            return false;
        }
    }
    // r183 (05-2): el juicio de solapes era cuadrático
    // (hasta 4.096 writes, ~8M pares por Apply); ordenados
    // por offset basta mirar cada inicio contra el mayor
    // fin anterior (todas no vacías, ya validadas arriba),
    // mismo veredicto.
    {
        std::vector<size_t> order(writes.size());
        for (size_t i = 0; i < order.size(); ++i) {
            order[i] = i;
        }
        std::sort(order.begin(), order.end(), [&writes](size_t a, size_t b) {
            return writes[a].offset < writes[b].offset;
        });
        u64 max_end = 0;
        for (const size_t i : order) {
            if (writes[i].offset < max_end) {
                return false;
            }
            max_end = std::max(max_end, writes[i].offset + writes[i].replacement.size());
        }
    }

    // r182 (05-1): staged copies only writes a relocation patches; the rest
    // copy straight from the view when applying below.
    std::vector<std::optional<std::vector<u8>>> staged;
    staged.reserve(writes.size());
    for (size_t wi = 0; wi < writes.size(); ++wi) {
        const auto& write = writes[wi];
        if (write.relocations.empty()) {
            staged.emplace_back(std::nullopt);
            continue;
        }
        auto replacement = write.replacement;
        for (const auto& reloc : write.relocations) {
            if (reloc.offset % 4 != 0 || reloc.offset > replacement.size() ||
                replacement.size() - reloc.offset < sizeof(u32)) {
                return false;
            }
            u32 instruction{};
            std::memcpy(&instruction, replacement.data() + reloc.offset, sizeof(instruction));
            if (AddOverflows(load_base, write.offset) ||
                AddOverflows(load_base + write.offset, reloc.offset)) {
                return false;
            }
            const u64 instruction_address = load_base + write.offset + reloc.offset;
            u64 target{};
            if (reloc.addend < 0) {
                return false;
            } else {
                const u64 addend = static_cast<u64>(reloc.addend);
                u64 base{}, limit{};
                switch (reloc.target) {
                case RelocationTarget::Mailbox:
                    base = mailbox_address;
                    limit = mailbox_size;
                    break;
                case RelocationTarget::Main:
                    if (!guest_code)
                        return false;
                    base = load_base;
                    limit = main_size ? main_size : module_image.size();
                    break;
                case RelocationTarget::Code:
                    if (!guest_code)
                        return false;
                    base = code_address;
                    limit = guest_code->bytes.size();
                    break;
                default:
                    return false;
                }
                if (addend >= limit || AddOverflows(base, addend)) {
                    return false;
                }
                target = base + addend;
            }
            if (reloc.kind == RelocationKind::AArch64Adrp) {
                if ((instruction & 0x9F000000) != 0x90000000) {
                    return false;
                }
                const s64 pages =
                    static_cast<s64>(target >> 12) - static_cast<s64>(instruction_address >> 12);
                if (pages < -(1LL << 20) || pages >= (1LL << 20)) {
                    return false;
                }
                const u64 immediate = static_cast<u64>(pages) & 0x1FFFFF;
                instruction = (instruction & 0x9F00001F) | static_cast<u32>((immediate & 3) << 29) |
                              static_cast<u32>((immediate >> 2) << 5);
            } else if (reloc.kind == RelocationKind::AArch64Ldr32Lo12 ||
                       reloc.kind == RelocationKind::AArch64Ldr64Lo12) {
                const bool wide = reloc.kind == RelocationKind::AArch64Ldr64Lo12;
                const u32 scale = wide ? 3 : 2;
                if ((instruction & 0xFFC00000) != (wide ? 0xF9400000 : 0xB9400000) ||
                    (target & ((1u << scale) - 1)) != 0)
                    return false;
                instruction = (instruction & ~(0xFFFu << 10)) |
                              (static_cast<u32>((target & 0xFFF) >> scale) << 10);
            } else if (reloc.kind == RelocationKind::AArch64Branch26) {
                if ((instruction & 0x7C000000) != 0x14000000 || target % 4 != 0 ||
                    instruction_address % 4 != 0)
                    return false;
                const bool forward = target >= instruction_address;
                const u64 distance =
                    forward ? target - instruction_address : instruction_address - target;
                if (distance > (1ULL << 27) || (forward && distance == (1ULL << 27)))
                    return false;
                const s64 delta =
                    forward ? static_cast<s64>(distance) : -static_cast<s64>(distance);
                instruction =
                    (instruction & 0xFC000000) | (static_cast<u32>(delta / 4) & 0x03FFFFFF);
            } else {
                if (reloc.kind != RelocationKind::AArch64AddLo12 ||
                    (instruction & 0xFFC00000) != 0x91000000) {
                    return false;
                }
                instruction =
                    (instruction & ~(0xFFFu << 10)) | (static_cast<u32>(target & 0xFFF) << 10);
            }
            std::memcpy(replacement.data() + reloc.offset, &instruction, sizeof(instruction));
        }
        staged.push_back(std::move(replacement));
    }
    for (size_t i = 0; i < writes.size(); ++i) {
        const auto& bytes = staged[i] ? *staged[i] : writes[i].replacement;
        std::copy(bytes.begin(), bytes.end(), module_image.begin() + writes[i].offset);
    }
    return true;
}

namespace {

struct SelectedLoadPlanPackage {
    std::string package;
    FileSys::VirtualDir assets;
    nlohmann::json manifest;
    u32 required_runtime{};
};

// The package ModRuntime::Discover will select, when it carries a load plan. nullopt when there is
// no package, it needs a newer runtime or it deliberately has no load_plan. JSON type errors
// propagate to the caller.
std::optional<SelectedLoadPlanPackage> SelectLoadPlanPackage(
    System& system, u64 title_id, const std::array<u8, 0x20>& build_id) {
    // Dual screen mode Off for this launch (SetCompanionsDisabledForLaunch, read once at boot):
    // no companion package is selected, so no guest load plan reaches the game either.
    if (CompanionsDisabledForLaunch()) {
        return std::nullopt;
    }
    auto root = system.GetFileSystemController().GetModificationLoadRoot(title_id);
    if (!root) {
        return std::nullopt;
    }
    auto subdirs = root->GetSubdirectories();
    std::ranges::sort(subdirs,
                      [](const auto& a, const auto& b) { return a->GetName() < b->GetName(); });
    const auto& disabled = Settings::values.disabled_addons[title_id];
    // r148 (05-10): gemelo de mod_manifest, find lineal por
    // subcarpeta contra deshabilitados artesanales.
    const std::unordered_set<std::string_view> disabled_set{disabled.begin(), disabled.end()};

    for (const auto& subdir : subdirs) {
        if (disabled_set.contains(subdir->GetName())) {
            continue;
        }
        auto assets = subdir->GetSubdirectory("dualscreen");
        if (!assets) {
            continue;
        }
        auto manifest = ReadPackageJson(assets->GetFile("manifest.json"));
        if (!manifest || !manifest->is_object()) {
            continue;
        }
        // r155 (05-6): un find y por referencia; antes
        // contains+at+at y copia entera del title_id
        // (artesanal, de megas) para compararlo, por
        // subcarpeta candidata.
        if (const auto tid = manifest->find("title_id"); tid != manifest->end()) {
            if (!tid->is_string()) {
                continue;
            }
            if (!TitleIdMatches(tid->get_ref<const std::string&>(), title_id)) {
                continue;
            }
        }
        // Match ModRuntime::Discover: a package that needs a newer runtime is selected (it shows
        // the built-in "update Eden" page) and contributes nothing -- no load plan.
        u32 required_runtime{};
        {
            const auto package_file = subdir->GetFile("package.json");
            const auto package_json = ReadPackageJson(package_file);
            if (package_file && (!package_json || !package_json->is_object())) {
                continue;
            }
            required_runtime = PackageMinRuntime(&*manifest, package_json ? &*package_json : nullptr);
            if (required_runtime > DualScreenRuntimeVersion) {
                return std::nullopt;
            }
        }
        if (!ManifestFormatIsOne(*manifest)) { // r110 (05-2)
            continue;
        }
        // Match ModRuntime::Discover: malformed manifests and packages without a renderable page
        // do not become the selected package, so they must not mask a later package's load plan.
        // r103: the manifest alone was not the whole match -- Discover also parses the
        // per-build data file and discards the package when that throws, so a package with a
        // good manifest and bad data installed its guest helper/mailbox here while Discover
        // ran the next package's page (or none). Validate both, with Discover's own parse
        // and candidate order, and skip to the next package exactly as Discover does.
        {
            auto build_id_full = Common::HexToString(build_id, true);
            while (build_id_full.size() > 16 && build_id_full.back() == '0') {
                build_id_full.pop_back();
            }
            const auto build_id_short =
                build_id_full.substr(0, std::min<size_t>(16, build_id_full.size()));
            if (!IsUsableDualScreenPackage(*manifest, assets, build_id_short)) {
                continue;
            }
        }
        // This is the package ModRuntime::Discover will select. Do not take a load plan from a
        // later package when the selected package deliberately has none.
        if (manifest->find("load_plan") == manifest->end()) { // r156 (05-9)
            return std::nullopt;
        }
        return SelectedLoadPlanPackage{subdir->GetName(), std::move(assets), std::move(*manifest),
                                       required_runtime};
    }
    return std::nullopt;
}

} // Anonymous namespace

std::optional<std::string> LoadPlanTargetModule(System& system, u64 title_id) {
    try {
        // LoadPlanTargetModule's upstream signature carries no build id, so the data-file
        // check there can only name data.json (an all-zero build): it may point at a
        // package DiscoverModLoadPlan then rejects for this build, which loses the plan
        // but never installs a wrong one. DiscoverModLoadPlan below checks exactly.
        const auto selected = SelectLoadPlanPackage(system, title_id, {});
        if (!selected) {
            return std::nullopt;
        }
        return StringOr(selected->manifest, "load_plan_module", "main"); // r119 (05-10)
    } catch (const nlohmann::json::exception&) {
        // Point at the default target: its DiscoverModLoadPlan call then reports the malformed
        // manifest (the game starts without a plan) instead of the plan being dropped silently.
        return std::string{"main"};
    }
}

LoadPlanDiscovery DiscoverModLoadPlan(System& system, u64 title_id,
                                      const std::array<u8, 0x20>& build_id,
                                      std::string_view module_name,
                                      const LoadPlanLayout& layout) {
    std::optional<SelectedLoadPlanPackage> selected;
    try {
        selected = SelectLoadPlanPackage(system, title_id, build_id);
    } catch (const nlohmann::json::exception& error) {
        // Only the default target reports it, once (see LoadPlanTargetModule).
        if (module_name != "main") {
            return {};
        }
        return {LoadPlanDiscovery::Status::Invalid, {},
                std::string{"invalid load plan metadata: "} + error.what(), {},
                Common::HexToString(build_id, true)};
    }
    if (!selected) {
        return {};
    }
    auto discovery = ReadModLoadPlan(selected->assets, selected->manifest,
                                     selected->required_runtime, title_id, build_id, module_name,
                                     layout);
    discovery.package = selected->package;
    return discovery;
}

LoadPlanDiscovery ReadModLoadPlan(const FileSys::VirtualDir& assets,
                                  const nlohmann::json& manifest_json, u32 required_runtime,
                                  u64 title_id, const std::array<u8, 0x20>& build_id,
                                  std::string_view module_name,
                                  const LoadPlanLayout& layout) try {
    const auto* const manifest = &manifest_json;
    const std::string build = Common::HexToString(build_id, true);
    const auto fail = [&](LoadPlanDiscovery::Status status, std::string error) {
        return LoadPlanDiscovery{status, {}, std::move(error), {}, build};
    };
    constexpr auto Unsupported = LoadPlanDiscovery::Status::Unsupported;
    constexpr auto Invalid = LoadPlanDiscovery::Status::Invalid;
    {
        // Each NSO has its own build ID. Select the target before expanding <build>, otherwise
        // rtld/sdk would look for a main-module plan using their unrelated build IDs.
        // r163 (05-4): StringOr copiaba el módulo entero
        // (artesanal) solo para compararlo; vista con la
        // misma reserva «main» si ausente/no cadena.
        const auto module_it = manifest->find("load_plan_module");
        const std::string_view plan_module =
            module_it != manifest->end() && module_it->is_string()
                ? std::string_view{module_it->get_ref<const std::string&>()}
                : std::string_view{"main"};
        if (plan_module != module_name) {
            return {};
        }
        // r155 (05-6): un find, no contains+at+at.
        const auto load_plan = manifest->find("load_plan");
        if (load_plan == manifest->end()) { // r119 (05-10): at() threw Invalid for no plan
            return {};
        }
        if (!load_plan->is_string()) {
            return fail(Invalid, "load_plan is not a path");
        }
        std::string path = load_plan->get<std::string>();
        constexpr std::string_view token = "<build>";
        // r227 (05-1): todos los <build>, no solo el primero:
        // con dos, el segundo quedaba literal y el plan se
        // leia como de otro build (gemelo en peanuts_helper).
        for (size_t pos = 0; (pos = path.find(token, pos)) != std::string::npos;) {
            path.replace(pos, token.size(), build);
            pos += build.size();
        }
        const auto plan_file = ResolveRelativeFile(assets, path);
        if (!plan_file) {
            // The package supports other builds of the game (another game version).
            return fail(Unsupported, "the package has no load plan for this build");
        }
        const auto json = ReadPackageJson(plan_file, MaxLoadPlanBytes);
        if (!json || !json->is_object()) {
            return fail(Invalid, "load plan is not valid JSON");
        }
        // r155 (05-6): un find por clave y comparación por
        // referencia; StringOr copiaba title/build enteros
        // (artesanales) solo para compararlos. Ausente o
        // no cadena es vacío, como StringOr.
        const auto module_it = json->find("module");
        if (module_it == json->end() || !module_it->is_string()) {
            return fail(Invalid, "load plan module is invalid");
        }
        if (module_it->get_ref<const std::string&>() != module_name) {
            return fail(Unsupported, "load plan targets another module");
        }
        const auto vista_o_vacio = [&json](const char* key) -> std::string_view {
            const auto it = json->find(key);
            return it != json->end() && it->is_string()
                       ? std::string_view{it->get_ref<const std::string&>()}
                       : std::string_view{};
        };
        const u32 format = LoadPlanFormat(*json); // r110 (05-3)
        if ((format != 1u && format != 2u) ||
            !TitleIdMatches(vista_o_vacio("title_id"), title_id) ||
            vista_o_vacio("build_id") != build) {
            return fail(Unsupported, "load plan is for another title or build");
        }
        // r110 (05-1): a package that needs a newer runtime contributes
        // nothing (SelectLoadPlanPackage above, Discover's update page).
        // The host helper reaches this reader directly, without that
        // selection, and installed the plan anyway.
        if (required_runtime > DualScreenRuntimeVersion) {
            return fail(Unsupported, "package needs a newer dual-screen runtime");
        }
        if (!IsLoadPlanRuntimeCompatible(format, required_runtime, DualScreenRuntimeVersion)) {
            return fail(Invalid, "format-2 guest helpers require package min_runtime 19 or newer");
        }
        // r156 (05-9): layout/segments/mailbox/patches/
        // payloads/epoch/guest_code/bytes/relocations se
        // buscaban dos o tres veces (segments otra por
        // segmento y bytes se copiaba al item); un find por
        // clave, mismo veredicto y mismos bytes.
        const auto layout_it = json->find("layout");
        if (layout_it == json->end() || !layout_it->is_object()) {
            return fail(Invalid, "load plan layout missing");
        }
        const auto& expected_layout = *layout_it;
        const auto segments_it = expected_layout.find("segments");
        if (segments_it == expected_layout.end() || !segments_it->is_array() ||
            segments_it->size() != layout.segments.size()) {
            return fail(Invalid, "invalid segment layout");
        }
        for (size_t i = 0; i < layout.segments.size(); ++i) {
            u32 location{}, size{};
            const auto& segment = segments_it->at(i);
            if (!segment.is_object() || !ReadU32(segment, "location", location) ||
                !ReadU32(segment, "size", size) || location != layout.segments[i].location ||
                size != layout.segments[i].size) {
                return fail(Unsupported, "load plan expects another executable layout");
            }
        }
        u32 bss_size{};
        if (!ReadU32(expected_layout, "bss_size", bss_size)) {
            return fail(Invalid, "load plan BSS size missing");
        }
        if (bss_size != layout.bss_size) {
            return fail(Unsupported, "load plan expects another executable layout");
        }
        const auto mailbox_it = json->find("mailbox_size");
        if (mailbox_it == json->end() || !mailbox_it->is_number_unsigned()) {
            return fail(Invalid, "load plan mailbox size missing");
        }
        const u64 mailbox_size = mailbox_it->get<u64>();
        if (mailbox_size == 0 || mailbox_size > MaxMailboxSize ||
            (mailbox_size & Core::Memory::YUZU_PAGEMASK) != 0) {
            return fail(Invalid, "mailbox size is not page aligned");
        }
        std::vector<ModLoadPlan::Write> writes;
        const auto patches_it = json->find("patches");
        const auto payloads_it = json->find("payloads");
        if ((patches_it != json->end() &&
             !ParseWrites(*patches_it, false, writes, format == 2)) ||
            (payloads_it != json->end() &&
             !ParseWrites(*payloads_it, true, writes, format == 2)) ||
            writes.empty()) {
            return fail(Invalid, "invalid or empty write list");
        }
        std::optional<u32> epoch_offset;
        if (json->find("mailbox_epoch_offset") != json->end()) {
            u32 offset{};
            if (!ReadU32(*json, "mailbox_epoch_offset", offset) || offset % 4 != 0 ||
                mailbox_size < 4 || offset > mailbox_size - 4) {
                return fail(Invalid, "invalid mailbox epoch offset");
            }
            epoch_offset = offset;
        }
        std::optional<ModLoadPlan::GuestCode> guest_code;
        const auto guest_it = json->find("guest_code");
        if ((format == 2) != (guest_it != json->end())) {
            return fail(Invalid, "guest code requires format 2");
        }
        if (format == 2) {
            const auto& code_json = *guest_it;
            const auto bytes_it = code_json.find("bytes");
            if (!code_json.is_object() || bytes_it == code_json.end()) {
                return fail(Invalid, "guest code missing bytes");
            }
            auto bytes = ParseHexBytes(*bytes_it);
            if (!bytes || bytes->empty() || bytes->size() > MaxGuestCodeBytes ||
                bytes->size() % 4 != 0) {
                return fail(Invalid, "invalid guest code size");
            }
            nlohmann::json item{{"offset", 0u},
                                {"expected", std::string(bytes->size() * 2, '0')},
                                {"bytes", *bytes_it}};
            if (const auto rel_it = code_json.find("relocations");
                rel_it != code_json.end())
                item["relocations"] = *rel_it;
            std::vector<ModLoadPlan::Write> code_writes;
            if (!ParseWrites(nlohmann::json::array({item}), true, code_writes, true)) {
                return fail(Invalid, "invalid guest code relocations");
            }
            size_t relocation_count = code_writes[0].relocations.size();
            for (const auto& write : writes) {
                if (write.relocations.size() > MaxRelocations - relocation_count) {
                    return fail(Invalid, "too many relocations");
                }
                relocation_count += write.relocations.size();
            }
            guest_code =
                ModLoadPlan::GuestCode{std::move(*bytes), std::move(code_writes[0].relocations)};
        }
        const u64 main_size =
            u64{layout.segments[2].location} + layout.segments[2].size + layout.bss_size;
        ModLoadPlan plan{mailbox_size, std::move(writes), epoch_offset, std::move(guest_code),
                         main_size};
        if (format == 2 && !plan.GuestCodeSize()) {
            return fail(Invalid, "unsupported guest code instructions");
        }
        return {LoadPlanDiscovery::Status::Found, std::move(plan), {}, {}, build};
    }
    return {};
} catch (const nlohmann::json::exception& error) {
    return {LoadPlanDiscovery::Status::Invalid, {},
            std::string{"invalid load plan metadata: "} + error.what(), {},
            Common::HexToString(build_id, true)};
}

} // namespace Core::Mods
