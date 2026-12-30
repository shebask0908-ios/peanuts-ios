// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

#include "core/mods/mod_sysfont_source.h"

#include <algorithm>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <functional> // r128 (05-7): std::function below, not via transitive headers
#include <optional> // r128 (05-7): std::optional below, not via transitive headers
#include <span> // r128 (05-7): std::span below, not via transitive headers
#include <string_view> // r128 (05-7): std::string_view below, not via transitive headers
#include <utility> // r128 (05-7): std::move below, not via transitive headers
#include <vector> // r128 (05-7): std::vector below, not via transitive headers
#include <stddef.h> // r131 (05-7): size_t below, not via transitive headers

#include "common/swap.h"
#include "core/file_sys/vfs/vfs.h"
#include "core/hle/service/ns/platform_service_manager.h"
#include "core/mods/dsmod_module_abi.h"

namespace Core::Mods {
namespace {
constexpr std::string_view Extension = ".bfttf";
constexpr u32 EncryptedMagic = 0x36f81a1e; // first big-endian word of every stored shared font
} // namespace

std::optional<SysfontEntry> FindSysfont(std::string_view name) {
    if (name.ends_with(Extension)) {
        name.remove_suffix(Extension.size());
    }
    // r192 (05-6): un nombre vacio (o solo la extension)
    // recorria toda la tabla para no casar nunca.
    if (name.empty()) {
        return std::nullopt;
    }
    for (const auto& [archive, file] : Service::NS::SHARED_FONTS) {
        std::string_view stem{file};
        stem.remove_suffix(Extension.size());
        if (name == stem) { // r192 (05-6): vacio ya fuera
            return SysfontEntry{static_cast<u64>(archive), file};
        }
    }
    return std::nullopt;
}

std::vector<std::string_view> SysfontNames() {
    std::vector<std::string_view> names;
    names.reserve(Service::NS::SHARED_FONTS.size()); // r192 (05-6)
    for (const auto& entry : Service::NS::SHARED_FONTS) {
        std::string_view stem{entry.second};
        stem.remove_suffix(Extension.size());
        names.push_back(stem);
    }
    return names;
}

std::vector<u8> DecryptSysfont(std::span<const u8> stored) {
    // At least the 8-byte header and one word, whole words, and the shared-font magic: the
    // decryptor asserts on anything else.
    // r88: no size cap: a corrupt/oversized archive entry was copied twice more
    // (words + ttf) on top of ReadAllBytes, and the bad_alloc escaped the cache
    // lock into the asset worker. A shared font is ~20 MiB; 64 MiB is generous.
    if (stored.size() < 12 || stored.size() % sizeof(u32) != 0 ||
        stored.size() > 64u * 1024 * 1024) {
        return {};
    }
    // r190 (05-5): el magic se juzgaba tras copiar y
    // girar hasta 64 MiB, y el fallo no se cachea (r116):
    // cada lectura repetia la copia entera para rechazar.
    // La primera palabra basta para el mismo rechazo.
    u32 first_word{};
    std::memcpy(&first_word, stored.data(), sizeof(first_word));
    if (Common::swap32(first_word) != EncryptedMagic) {
        return {};
    }
    std::vector<u32> words(stored.size() / sizeof(u32));
    std::memcpy(words.data(), stored.data(), stored.size());
    for (auto& word : words) {
        word = Common::swap32(word);
    }
    std::vector<u8> ttf(stored.size() - 8);
    Service::NS::DecryptSharedFontToTTF(words, ttf);
    return ttf;
}

AssetSource MakeSysfontSource(std::function<FileSys::VirtualDir(u64)> open_real_archive) {
    using Bytes = std::shared_ptr<const std::vector<u8>>;
    struct Cache {
        std::function<FileSys::VirtualDir(u64)> open;
        std::mutex mutex;
        std::map<std::string, Bytes> fonts; // by file name; only fonts that loaded (r116, 05-7)
        Bytes Get(const std::string& src) {
            static const Bytes none = std::make_shared<const std::vector<u8>>();
            const auto entry = FindSysfont(AssetSources::PathOf(src));
            if (!entry || !open) {
                return none;
            }
            const std::string key{entry->file};
            {
                std::scoped_lock lock{mutex};
                if (const auto it = fonts.find(key); it != fonts.end()) {
                    return it->second;
                }
            }
            // r117 (05-9, sospecha): the cache mutex was held
            // across open + read + decrypt of up to 64 MiB, so
            // every other font read (module worker, asset
            // worker) queued behind one slow archive, and an
            // open callback that ever read a sysfont itself
            // would deadlock on the same mutex. Load outside
            // the lock and re-check on the way in; two racing
            // loads of one font keep the first cached copy.
            std::vector<u8> ttf;
            const auto root = open(entry->archive_id);
            if (root) {
                if (const auto file = root->GetFile(key);
                    file && file->GetSize() <= 64u * 1024 * 1024) { // r88: cap before the read
                    ttf = DecryptSysfont(file->ReadAllBytes());
                }
            }
            // r113 (05-4): an archive that is not there yet (first
            // read before it mounts) cached the empty answer for
            // good, so the font never loaded this session. Only a
            // read from an opened archive is cached.
            // r116 (05-7): the same one level down -- the archive
            // opened but the font file missing, over the cap or
            // undecryptable also cached the empty vector for the
            // session. Cache only a font that actually loaded;
            // an empty answer is retried on the next read.
            auto bytes = std::make_shared<const std::vector<u8>>(std::move(ttf));
            if (!root || bytes->empty()) {
                return bytes;
            }
            std::scoped_lock lock{mutex}; // r117 (05-9)
            return fonts.emplace(key, std::move(bytes)).first->second;
        }
    };
    auto cache = std::make_shared<Cache>();
    cache->open = std::move(open_real_archive);
    return {
        .prefix = "sysfont",
        .read_bytes = [cache](const std::string& src) { return *cache->Get(src); },
        .capability = EDEN_DSMOD_CAP_SOURCE_SYSFONT,
        .module_readable = true,
        // A module reads a 20 MiB font in chunks: copy only the requested slice of the cached
        // font, never the whole vector per call.
        .read_range = [cache](const std::string& src, u64 offset, void* out,
                              size_t size) -> size_t {
            const auto bytes = cache->Get(src);
            if (out == nullptr) {
                return bytes->size();
            }
            if (offset >= bytes->size()) {
                return 0;
            }
            const size_t count = std::min<size_t>(size, bytes->size() - offset);
            std::memcpy(out, bytes->data() + offset, count);
            return count;
        },
    };
}

} // namespace Core::Mods
