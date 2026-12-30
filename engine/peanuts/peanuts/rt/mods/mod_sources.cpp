// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// AssetSources (mod_sources.h): the prefix -> source table behind every asset read. The
// runtime's own sources (romfs, file, module) are registered in ModRuntime's constructor
// (RegisterAssetSources, mod_assets.cpp).

#include "core/mods/mod_sources.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cstring>
#include <memory> // r127 (06-3): direct, not via transitive headers
#include <mutex>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <atomic> // r130 (06-2): std::memory_order below, not via transitive headers
#include <stddef.h> // r130 (06-2): size_t below, not via transitive headers

#include "core/file_sys/vfs/vfs.h"

namespace Core::Mods {

void AssetSources::Register(AssetSource source) {
    // r88: a prefix PrefixOf can never produce (empty, upper-case, punctuation) was
    // stored unreachable yet still counted in Capabilities(); refuse it outright.
    // r149 (05-6): prefixes are capped at 64 bytes so
    // PrefixOf only ever scans that far (below); every
    // registered prefix in the tree is a short word
    // (file/romfs/module/base/aoc/user/sysfont). A longer
    // one would be unreachable through PrefixOf anyway.
    if (source.prefix.empty() || source.prefix.size() > 64 ||
        !std::ranges::all_of(source.prefix, [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
        })) {
        return;
    }
    if (Slot* const existing = Find(source.prefix)) {
        // r88: replacing the definition kept the old definition's opened root (and
        // its ready/tried state), so the new source silently served the old
        // directory under the new accept_path/max_file_size. Reset the slot so
        // the new open_dir runs; Register is a setup-time call, not concurrent
        // with reads, but the slot mutex keeps RootOf's state coherent.
        std::scoped_lock lock{existing->mutex};
        existing->ready.store(false, std::memory_order_release);
        existing->root = nullptr;
        existing->tried = false;
        existing->tried_ms = 0;
        existing->def = std::move(source);
        return;
    }
    auto slot = std::make_unique<Slot>();
    slot->def = std::move(source);
    slots.push_back(std::move(slot));
}

std::string_view AssetSources::PrefixOf(std::string_view src) {
    // r149 (05-6): the ':' search scanned the whole src --
    // a crafted megabyte src with no ':' (or one at the
    // end) was scanned entire on every locate/open/read,
    // and Known/Available scanned it again before calling
    // here. Registered prefixes are at most 64 bytes
    // (Register refuses longer), so a ':' past that cannot
    // name a source.
    const size_t colon = src.substr(0, 65).find(':');
    if (colon == std::string_view::npos || colon == 0) {
        return {};
    }
    const std::string_view prefix = src.substr(0, colon);
    const bool valid = std::ranges::all_of(prefix, [](char c) {
        return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
    });
    return valid ? prefix : std::string_view{};
}

std::string_view AssetSources::PathOf(std::string_view src) {
    const std::string_view prefix = PrefixOf(src);
    std::string_view path = prefix.empty() ? src : src.substr(prefix.size() + 1);
    while (!path.empty() && path.front() == '/') {
        path.remove_prefix(1);
    }
    return path;
}

AssetSources::Slot* AssetSources::Find(std::string_view prefix) const {
    if (prefix.empty()) {
        return nullptr;
    }
    for (const auto& slot : slots) {
        if (slot->def.prefix == prefix) {
            return slot.get();
        }
    }
    return nullptr;
}

FileSys::VirtualDir AssetSources::RootOf(Slot& slot) {
    if (!slot.def.open_dir || slot.def.read_bytes) {
        return nullptr;
    }
    if (slot.ready.load(std::memory_order_acquire)) {
        return slot.root; // opened: never changes again
    }
    std::scoped_lock lock{slot.mutex};
    const s64 now = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now().time_since_epoch())
                        .count();
    if (slot.tried &&
        (slot.root || slot.def.retry_ms < 0 || now - slot.tried_ms < slot.def.retry_ms)) {
        return slot.root;
    }
    slot.tried = true;
    slot.tried_ms = now;
    slot.root = slot.def.open_dir();
    if (slot.root) {
        slot.ready.store(true, std::memory_order_release);
    }
    return slot.root;
}

namespace {
// r192 (05-9): Known/Available buscaban el ':' en todo
// el src corto y PrefixOf lo rebuscaba en los primeros
// 65 por consulta. Un solo escaneo acotado: desnudo
// solo si el src entero (<=64) no trae ':', y si lo
// trae, el prefijo validado de PrefixOf. Mismo juicio.
std::string_view BareOrPrefix(std::string_view src) {
    const size_t colon = src.substr(0, 65).find(':');
    if (colon == std::string_view::npos) {
        return src.size() <= 64 ? src : std::string_view{};
    }
    if (colon == 0) {
        return {};
    }
    const std::string_view prefix = src.substr(0, colon);
    const bool valid = std::ranges::all_of(prefix, [](char c) {
        return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
    });
    return valid ? prefix : std::string_view{};
}
} // namespace

bool AssetSources::Known(std::string_view src) const {
    // Bare source name (no ':') still counts, but only a
    // short one can be a registered prefix (r149, 05-6).
    return Find(BareOrPrefix(src)) != nullptr; // r192 (05-9)
}

bool AssetSources::IsDirectorySource(std::string_view src) const {
    const Slot* const slot = Find(PrefixOf(src));
    return slot != nullptr && !slot->def.read_bytes && slot->def.open_dir;
}

bool AssetSources::IsModuleReadableByteSource(std::string_view src) const {
    const Slot* const slot = Find(PrefixOf(src));
    return slot != nullptr && slot->def.read_bytes && slot->def.module_readable;
}

bool AssetSources::Available(std::string_view src) {
    Slot* const slot = Find(BareOrPrefix(src)); // r192 (05-9)
    if (slot == nullptr) {
        return false;
    }
    return slot->def.read_bytes ? true : RootOf(*slot) != nullptr;
}

FileSys::VirtualDir AssetSources::Root(std::string_view prefix) {
    Slot* const slot = Find(prefix);
    return slot != nullptr ? RootOf(*slot) : nullptr;
}

FileSys::VirtualFile AssetSources::Open(std::string_view src) {
    // r163 (05-10): PathOf recomputaba PrefixOf (escaneo
    // del «:» y validación) tras Find; con el prefijo ya
    // sabido, la ruta es el resto sin barras, como PathOf.
    const std::string_view prefix = PrefixOf(src);
    Slot* const slot = Find(prefix);
    if (slot == nullptr) {
        return nullptr;
    }
    const auto root = RootOf(*slot);
    std::string_view path = src.substr(prefix.size() + 1);
    while (!path.empty() && path.front() == '/') {
        path.remove_prefix(1);
    }
    if (!root || path.empty()) {
        return nullptr;
    }
    if (slot->def.accept_path && !slot->def.accept_path(path)) {
        return nullptr;
    }
    auto file = root->GetFileRelative(path);
    if (file && slot->def.max_file_size != 0 && file->GetSize() > slot->def.max_file_size) {
        return nullptr;
    }
    return file;
}

std::vector<u8> AssetSources::ReadAll(const std::string& src) {
    // r171 (05-9): PrefixOf+Find se repetían en PathOf y en
    // Open tras haberlos hecho aquí, por lectura de asset.
    const std::string_view prefix = PrefixOf(src);
    Slot* const slot = Find(prefix);
    if (slot == nullptr) {
        return {};
    }
    // r143 (05-1): a source registered without max_file_size
    // (file/romfs/base/aoc) read whole whatever the manifest
    // pointed at -- a multi-GiB romfs video named as a widget
    // image allocated entire before any decoder judged it.
    // The whole-read bound the rest of the runtime already
    // uses (MaxWholeRead, module data, gzip/Yaz0): 64 MiB.
    // Open/ReadRange stay unbounded, so ranged reads of big
    // romfs files from the module keep working.
    constexpr size_t kMaxWholeRead = 64 * 1024 * 1024;
    const size_t cap =
        slot->def.max_file_size != 0 ? slot->def.max_file_size : kMaxWholeRead;
    if (slot->def.read_bytes) {
        // r112 (05-4): a byte source skipped accept_path and
        // max_file_size, which Open enforces for directory
        // sources; registering both was no bound at all.
        std::string_view path = src.substr(prefix.size() + 1); // r171 (05-9)
        while (!path.empty() && path.front() == '/') {
            path.remove_prefix(1);
        }
        if (slot->def.accept_path && !slot->def.accept_path(path)) {
            return {};
        }
        std::vector<u8> bytes = slot->def.read_bytes(src);
        if (bytes.size() > cap) {
            return {};
        }
        return bytes;
    }
    // r171 (05-9): el Open de aquí, con slot y prefijo ya
    // sabidos (mismo juicio que Open: raíz, ruta, accept_path
    // y tope de tamaño).
    const auto root = RootOf(*slot);
    std::string_view path = src.substr(prefix.size() + 1);
    while (!path.empty() && path.front() == '/') {
        path.remove_prefix(1);
    }
    if (!root || path.empty()) {
        return {};
    }
    if (slot->def.accept_path && !slot->def.accept_path(path)) {
        return {};
    }
    const auto file = root->GetFileRelative(path);
    // r192 (05-8): GetSize se pedia otra vez para la
    // reserva de abajo; una vez, mismo tope y reserva.
    const size_t file_size = file ? file->GetSize() : 0;
    if (!file || (slot->def.max_file_size != 0 &&
                  file_size > slot->def.max_file_size)) {
        return {};
    }
    // r122 (05-5): Open judged GetSize against the cap, but
    // ReadAllBytes then allocated whatever the file had
    // grown to (or claimed) since -- the cap never bounded
    // the allocation. Read in chunks and stop past the cap,
    // as ReadRange's caller-side judgement does.
    std::vector<u8> bytes;
    // r139 (05-3): el tamaño declarado ya pasó el tope en Open;
    // reservarlo evita duplicar el buffer por trozos de 64 KiB.
    bytes.reserve(std::min<size_t>(cap + 1, file_size + 1)); // r192 (05-8)
    std::array<u8, 64 * 1024> chunk;
    while (bytes.size() <= cap) {
        const size_t room = cap - bytes.size();
        const size_t want = room >= chunk.size() ? chunk.size() : room + 1;
        // r123 (05-2): a VFS reporting more than asked walked
        // the insert past the chunk (UB), as r112 already
        // bounded in mod_assets/mod_romfs_sources.
        const size_t got =
            std::min(file->Read(chunk.data(), want, bytes.size()), want);
        if (got == 0) {
            break;
        }
        bytes.insert(bytes.end(), chunk.begin(), chunk.begin() + got);
    }
    if (bytes.size() > cap) {
        return {};
    }
    return bytes;
}

size_t AssetSources::ReadRange(std::string_view src, u64 offset, void* out, size_t size) {
    const std::string_view prefix = PrefixOf(src);
    if (Slot* const slot = Find(prefix); slot != nullptr && slot->def.read_bytes) {
        // r112 (05-4): as ReadAll, for the range path too. A
        // read_range source is trusted to bound itself only
        // when no max is registered; with one, go through
        // ReadAll's judgement instead of the raw slice.
        // r183 (05-9): PathOf recomputaba PrefixOf tras el
        // Find; con el prefijo sabido la ruta es el resto
        // sin barras, como en ReadAll.
        if (slot->def.accept_path) {
            std::string_view path = src.substr(prefix.size() + 1);
            while (!path.empty() && path.front() == '/') {
                path.remove_prefix(1);
            }
            if (!slot->def.accept_path(path)) {
                return 0;
            }
        }
        if (slot->def.max_file_size != 0) {
            const std::vector<u8> bytes = ReadAll(std::string{src});
            if (out == nullptr) {
                return bytes.size();
            }
            if (offset >= bytes.size()) {
                return 0;
            }
            const size_t count =
                std::min<size_t>(size, bytes.size() - offset);
            std::memcpy(out, bytes.data() + offset, count);
            return count;
        }
        const std::string whole{src};
        if (slot->def.read_range) {
            // r123 (05-3): never report more than the caller's
            // buffer holds, whoever the source is.
            return std::min(slot->def.read_range(whole, offset, out, size),
                            size);
        }
        const auto bytes = slot->def.read_bytes(whole);
        if (out == nullptr) {
            return bytes.size();
        }
        if (offset >= bytes.size()) {
            return 0;
        }
        const size_t count = std::min<size_t>(size, bytes.size() - offset);
        std::memcpy(out, bytes.data() + offset, count);
        return count;
    }
    const auto file = Open(src);
    if (!file) {
        return 0;
    }
    const size_t file_size = file->GetSize();
    if (out == nullptr) {
        return file_size;
    }
    if (offset >= file_size) {
        return 0;
    }
    const size_t want = std::min<size_t>(size, file_size - offset);
    return std::min(file->Read(static_cast<u8*>(out), want,
                               static_cast<size_t>(offset)),
                    want); // r123 (05-3)
}

u64 AssetSources::Capabilities() const {
    u64 caps = 0;
    for (const auto& slot : slots) {
        caps |= slot->def.capability;
    }
    return caps;
}

std::vector<std::string> AssetSources::Prefixes() const {
    std::vector<std::string> out;
    out.reserve(slots.size());
    for (const auto& slot : slots) {
        out.push_back(slot->def.prefix);
    }
    return out;
}

} // namespace Core::Mods
