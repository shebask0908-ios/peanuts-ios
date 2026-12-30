// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once

#include <algorithm> // r132 (06-8): std::min below, not via transitive headers
#include <array> // r132 (06-8): std::array below, not via transitive headers
#include <cstddef> // r126 (05-9): size_t below
#include <cstdint> // r126 (05-9): fixed-width types via u8 below
#include <optional>
#include <vector>
#include <stddef.h> // r129 (06-9): direct, not via transitive headers

#include <nlohmann/json.hpp>

#include "common/logging.h"
#include "core/file_sys/vfs/vfs.h"

namespace Core::Mods {

inline constexpr size_t MaxPackageMetadataBytes = 4 * 1024 * 1024;
inline constexpr size_t MaxLoadPlanBytes = 1024 * 1024;
inline constexpr size_t MaxNativeModuleBytes = 64 * 1024 * 1024;

inline std::optional<std::vector<u8>> ReadPackageBytes(const FileSys::VirtualFile& file,
                                                       size_t limit) {
    if (!file) {
        return std::nullopt;
    }
    const auto size = file->GetSize();
    if (size == 0) {
        return std::nullopt;
    }
    if (size > limit) {
        // A package whose metadata is over the cap was dropped without a word: the game simply
        // showed "no dual-screen package". Say which file and by how much.
        LOG_WARNING(Core, "DSMod: {} is {} bytes, over the {} byte limit; the package is not loaded",
                    file->GetName(), size, limit);
        return std::nullopt;
    }
    // r132 (06-8): por trozos sobre capacidad reservada; el vector
    // de tamaño ponía a cero hasta 64 MiB (módulo nativo) antes de
    // que Read lo sobrescribiera. Trozo corto = mismo nullopt.
    std::vector<u8> bytes;
    bytes.reserve(size);
    std::array<u8, 64 * 1024> chunk;
    for (size_t offset = 0; offset < size;) {
        const size_t want = std::min(chunk.size(), size - offset);
        if (file->Read(chunk.data(), want, offset) != want) {
            return std::nullopt;
        }
        bytes.insert(bytes.end(), chunk.begin(), chunk.begin() + want);
        offset += want;
    }
    return bytes;
}

// PNRT: package JSON nested deeper than this is refused. The parser's own depth count (its callback) is used, so brackets
// inside strings count for nothing; the runtime walks, copies and prints values recursively, and a few hundred thousand
// brackets in a 4 MiB file overflowed the stack there. A discarded value means invalid or too deep.
inline constexpr int MaxPackageJsonDepth = 512;
// r145 (05-1): el callback de nlohmann descarta lo ya parseado; no
// impide construir el anidamiento (devolver false no hace fallar el
// parseo), así que cientos de miles de corchetes se construían antes
// de descartarse. Pre-escaneo por bytes: profundidad de {/[ fuera de
// cadenas (con escapes) y, si se ignoran, de comentarios // y /* */.
inline bool PackageJsonTooDeep(const std::vector<u8>& bytes, bool ignore_comments) {
    int depth = 0;
    bool in_string = false;
    bool escaped = false;
    for (size_t i = 0; i < bytes.size(); ++i) {
        const u8 c = bytes[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (ignore_comments && c == '/' && i + 1 < bytes.size() &&
            (bytes[i + 1] == '/' || bytes[i + 1] == '*')) {
            if (bytes[i + 1] == '/') {
                while (i < bytes.size() && bytes[i] != '\n') {
                    ++i;
                }
            } else {
                i += 2;
                while (i + 1 < bytes.size() && !(bytes[i] == '*' && bytes[i + 1] == '/')) {
                    ++i;
                }
                ++i; // el '/' de cierre lo consume el ++i del bucle
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '{' || c == '[') {
            if (++depth > MaxPackageJsonDepth) {
                return true;
            }
        } else if ((c == '}' || c == ']') && depth > 0) {
            --depth;
        }
    }
    return false;
}
inline nlohmann::json ParsePackageJsonBytes(const std::vector<u8>& bytes, bool ignore_comments = false) { // r56: gemelos sin guarda de profundidad
    if (PackageJsonTooDeep(bytes, ignore_comments)) {
        return nlohmann::json(nlohmann::json::value_t::discarded);
    }
    bool too_deep = false;
    auto json = nlohmann::json::parse(
        bytes.begin(), bytes.end(),
        [&too_deep](int depth, nlohmann::json::parse_event_t, nlohmann::json&) {
            if (depth >= MaxPackageJsonDepth) { // depth counts from 0: refused past 512 levels
                too_deep = true;
                return false; // not kept: the deep part is never built
            }
            return true;
        },
        false, ignore_comments);
    return too_deep ? nlohmann::json(nlohmann::json::value_t::discarded) : json;
}

inline std::optional<nlohmann::json> ReadPackageJson(const FileSys::VirtualFile& file,
                                                     size_t limit = MaxPackageMetadataBytes) {
    const auto bytes = ReadPackageBytes(file, limit);
    if (!bytes) {
        return std::nullopt;
    }
    auto json = ParsePackageJsonBytes(*bytes); // PNRT: depth-limited
    if (json.is_discarded()) {
        LOG_WARNING(Core, "DSMod: {} is not valid JSON; the package is not loaded", file->GetName());
        return std::nullopt;
    }
    return json;
}

} // namespace Core::Mods
