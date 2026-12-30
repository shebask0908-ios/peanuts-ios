// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// The "user:" asset source (runtime 17); behaviour in mod_user_source.h.

#include "core/mods/mod_user_source.h"

#include <format>
#include <memory>
#include <system_error>
#include <filesystem> // r127 (06-5): direct, not via transitive headers
#include <string_view>
#include <algorithm> // r177 (05-10): std::min en BoundedForLog
#include <string> // r177 (05-10): std::string/std::to_string en BoundedForLog
#include <stddef.h> // r130 (06-4): size_t below, not via transitive headers

#include "common/fs/fs_util.h"
#include "common/fs/path_util.h"
#include "common/logging.h"
#include "core/file_sys/vfs/vfs.h"
#include "core/file_sys/vfs/vfs_real.h"
#include "core/mods/dsmod_module_abi.h"

namespace Core::Mods {

std::filesystem::path UserSourceRoot() {
    return Common::FS::GetEdenPath(Common::FS::EdenPath::EdenDir) / "dualscreen" / "user";
}

std::filesystem::path UserSourceDir(const std::filesystem::path& root, u64 title_id) {
    return root / std::format("{:016X}", title_id);
}

bool IsSafeUserSourcePath(std::string_view path) {
    // r149 (05-7): no length/component cap -- a crafted
    // user:a/a/a/... of megabytes or thousands of
    // components ran canonical() plus stats over the whole
    // path on every open. Same order of bound as the other
    // path judges (1024 bytes, 64 components); defensive,
    // not verified against the largest legitimate user
    // file, whose path should be short.
    if (path.empty() || path.size() > 1024 || path.front() == '/') {
        return false;
    }
    for (const char c : path) {
        if (c == '\\' || c == ':' || c == '\0') {
            return false;
        }
    }
    size_t start = 0;
    size_t components = 0;
    while (start <= path.size()) {
        if (++components > 64) {
            return false;
        }
        const size_t slash = path.find('/', start);
        const std::string_view part =
            path.substr(start, slash == std::string_view::npos ? std::string_view::npos
                                                                : slash - start);
        if (part.empty() || part == "." || part == "..") {
            return false;
        }
        if (slash == std::string_view::npos) {
            break;
        }
        start = slash + 1;
    }
    return true;
}

namespace {
// r177 (05-10): texto del paquete/modulo sin cota iba entero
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
/// Whether `inner` (canonical) is `outer` (canonical) or below it.
bool IsWithin(const std::filesystem::path& outer, const std::filesystem::path& inner) {
    auto o = outer.begin();
    auto i = inner.begin();
    for (; o != outer.end(); ++o, ++i) {
        if (i == inner.end() || *o != *i) {
            return false;
        }
    }
    return true;
}
} // namespace

AssetSource MakeUserSource(std::filesystem::path dir) {
    // The canonical folder, filled by open_dir (which runs once, before any Open).
    auto canonical = std::make_shared<std::filesystem::path>();
    AssetSource source;
    source.prefix = "user";
    source.capability = EDEN_DSMOD_CAP_SOURCE_USER;
    source.max_file_size = UserSourceMaxFileSize;
    source.open_dir = [dir, canonical]() -> FileSys::VirtualDir {
        std::error_code ec;
        // r113 (05-3): create_directories + canonical took a planted
        // link at dualscreen/, user/ or the title folder as the root
        // itself, so accept_path then judged "inside" against the
        // link target outside the user folder. A link in the chain
        // is not the folder.
        for (auto at = dir; !at.empty(); at = at.parent_path()) {
            if (std::filesystem::is_symlink(at, ec)) {
                LOG_INFO(Core, "DSMod: user: folder {} is a link, refused",
                         BoundedForLog(Common::FS::PathToUTF8String(dir)));
                return nullptr;
            }
            if (at == at.parent_path() || at.filename() == "dualscreen") {
                break;
            }
        }
        std::filesystem::create_directories(dir, ec);
        if (!std::filesystem::is_directory(dir, ec)) {
            LOG_INFO(Core, "DSMod: user: folder {} unavailable",
                     BoundedForLog(Common::FS::PathToUTF8String(dir)));
            return nullptr;
        }
        *canonical = std::filesystem::canonical(dir, ec);
        if (ec) {
            return nullptr;
        }
        static const auto real_fs = std::make_shared<FileSys::RealVfsFilesystem>();
        auto root =
            real_fs->OpenDirectory(Common::FS::PathToUTF8String(*canonical), FileSys::OpenMode::Read);
        LOG_INFO(Core, "DSMod: user: folder {} {}",
                 BoundedForLog(Common::FS::PathToUTF8String(*canonical)),
                 root ? "opened" : "unavailable");
        return root;
    };
    source.accept_path = [canonical](std::string_view path) {
        if (!IsSafeUserSourcePath(path) || canonical->empty()) {
            return false;
        }
        // A link inside the folder must not lead out of it. r88: weakly_canonical
        // only normalises lexically and does NOT resolve symlinks, so a link
        // inside pointing outside passed IsWithin and Open followed it out of
        // the user folder. canonical() resolves every link; a path that does
        // not exist (or dangles) is refused here instead of at Open.
        std::error_code ec;
        const auto target =
            std::filesystem::canonical(*canonical / std::filesystem::path{path}, ec);
        if (ec || !IsWithin(*canonical, target)) {
            return false;
        }
        // r115 (05-6): the type was never judged -- a FIFO (or
        // other special) planted in the visible user folder
        // canonicalises inside, reports size 0 past the cap, and
        // the VFS read can block on it, hanging the asset
        // worker (RealVfsFilesystem is not in this tree, so no
        // O_NONBLOCK is assumed). Regular file only; this
        // accept_path only ever gates file opens.
        const auto status = std::filesystem::symlink_status(target, ec);
        if (ec || status.type() != std::filesystem::file_type::regular) {
            return false;
        }
        // r144 (05-1): a hard link planted in the visible folder
        // canonicalises inside and is regular, yet its inode lives
        // outside: Open read straight out of the user folder, the
        // escape the symlink check above exists to stop. A hard
        // link to an inside file is indistinguishable by path, so
        // any second name refuses the file.
        std::error_code link_ec;
        return std::filesystem::hard_link_count(target, link_ec) == 1 && !link_ec;
    };
    return source;
}

} // namespace Core::Mods
