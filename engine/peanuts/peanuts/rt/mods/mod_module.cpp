// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

#include <algorithm>
#include <array>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cstdlib>  // mkdtemp: en Darwin no llega por transitividad con _XOPEN_SOURCE (CI #11)
#include <cstring>
#include <format>
#include <mutex>
#include <stdexcept>
#include <vector>
#include <exception> // r128 (05-1): std::exception below, not via transitive headers
#include <filesystem> // r128 (05-1): std::filesystem below, not via transitive headers
#include <memory> // r128 (05-1): std::unique_ptr below, not via transitive headers
#include <ranges> // r128 (05-1): std::ranges below, not via transitive headers
#include <string> // r128 (05-1): std::string below, not via transitive headers
#include <string_view> // r128 (05-1): std::string_view below, not via transitive headers
#include <system_error> // r128 (05-1): std::error_code below, not via transitive headers
#include <utility> // r128 (05-1): std::move below, not via transitive headers

#include <nlohmann/json.hpp>
#include <openssl/sha.h>

#ifndef _WIN32
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stddef.h> // r131 (05-4): size_t below, not via transitive headers
#include <stdlib.h> // r132 (05-1): mkdtemp below is POSIX stdlib.h, not <cstdlib>
#include <sys/types.h> // r132 (05-1): ssize_t below, not via transitive headers
#endif

#include "common/fs/path_util.h"
#include "common/logging.h"
#include "core/file_sys/vfs/vfs.h"
#include "core/mods/dsmod_module_abi.h"
#include "core/mods/dsmod_module_extensions.h"
#include "core/mods/mod_module.h"
#include "core/mods/mod_package_io.h"

namespace Core::Mods {
namespace {
// r177 (05-1): texto del paquete/modulo sin cota iba entero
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
std::string BoundedCStringForLog(const char* text) {
    size_t n = 0;
    while (n < 81 && text[n] != '\0') {
        ++n;
    }
    if (n <= 80) {
        return BoundedForLog(std::string_view{text, n});
    }
    return BoundedForLog(std::string_view{text, 80}) + "... (>80 bytes)";
}
std::mutex cache_mutex;
std::filesystem::path module_cache;

std::string_view Platform() {
#if defined(__ANDROID__) && defined(__aarch64__)
    return "android-arm64-v8a";
#elif defined(__ANDROID__) && defined(__x86_64__)
    return "android-x86_64";
#elif defined(__linux__) && defined(__x86_64__)
    return "linux-x86_64";
#elif defined(__linux__) && defined(__aarch64__)
    return "linux-aarch64";
#else
    return {};
#endif
}

bool IsHex(std::string_view value, size_t length) {
    return value.size() == length &&
           std::ranges::all_of(value, [](unsigned char c) { return std::isxdigit(c) != 0; });
}

std::string Upper(std::string value) {
    std::ranges::transform(value, value.begin(),
                           [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
    return value;
}

/// One optional extension handshake (dsmod_module_extensions.h): a module that does not export
/// `symbol` offers no such extension (nullptr). Otherwise the getter is called with the host's
/// version and hash, and the returned table must echo both, have the host's sizeof() as
/// struct_size and a non-null `required` callback; anything else throws `error`. A null table is
/// "not offered" unless `null_is_error`.
template <typename Ext, typename GetFn, typename Member>
const Ext* NegotiateExtension(const Common::DynamicLibrary& library, const char* symbol,
                              u32 version, u64 hash, Member Ext::* required, bool null_is_error,
                              const char* error) {
    GetFn get{};
    if (!library.GetSymbol(symbol, &get)) {
        return nullptr;
    }
    const Ext* ext = get(version, hash);
    if (!ext) {
        if (null_is_error) {
            throw std::runtime_error(error);
        }
        return nullptr;
    }
    if (ext->version != version || ext->struct_size != sizeof(Ext) || ext->abi_hash != hash ||
        !(ext->*required)) {
        throw std::runtime_error(error);
    }
    return ext;
}

std::filesystem::path CacheDirectory() {
    std::scoped_lock lock{cache_mutex};
#ifdef __ANDROID__
    // External app storage is not an executable-code location. Do not silently fall back to it.
    if (module_cache.empty()) {
        throw std::runtime_error("private dual-screen code directory is not initialized");
    }
#endif
    return module_cache.empty()
               ? Common::FS::GetEdenPath(Common::FS::EdenPath::CacheDir) / "dualscreen"
               : module_cache;
}

std::vector<u8> ReadBounded(const FileSys::VirtualFile& file, size_t limit) {
    auto bytes = ReadPackageBytes(file, limit);
    if (!bytes) {
        throw std::runtime_error("missing, oversized or incomplete package file");
    }
    return std::move(*bytes);
}

std::string Digest(const std::vector<u8>& bytes) {
    std::array<unsigned char, SHA256_DIGEST_LENGTH> hash{};
    SHA256(bytes.data(), bytes.size(), hash.data());
    std::string result;
    result.reserve(hash.size() * 2);
    // r184 (05-3): std::format por byte del digest;
    // tabla hex directa, mismo texto en minusculas.
    constexpr char kHex[] = "0123456789abcdef";
    for (const auto byte : hash) {
        result.push_back(kHex[byte >> 4]);
        result.push_back(kHex[byte & 15]);
    }
    return result;
}

void StageModule(const std::vector<u8>& bytes, const std::string& title,
                 std::filesystem::path& directory) {
#ifndef _WIN32
    const auto root = CacheDirectory();
    std::filesystem::create_directories(root);
    std::string temporary = (root / "module-XXXXXX").string();
    if (mkdtemp(temporary.data()) == nullptr) {
        throw std::runtime_error("cannot create private module staging directory");
    }
    directory = temporary;
    const auto filename = directory / (title + ".so");
    // The directory is private (0700), and the module is read-only from creation. The open
    // descriptor can finish writing it; no writable path is ever passed to the dynamic loader.
    const int fd =
        open(filename.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR);
    if (fd < 0) {
        throw std::runtime_error("cannot stage dual-screen module");
    }
    size_t offset = 0;
    while (offset < bytes.size()) {
        const ssize_t written = write(fd, bytes.data() + offset, bytes.size() - offset);
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            close(fd);
            throw std::runtime_error("incomplete dual-screen module staging write");
        }
        offset += static_cast<size_t>(written);
    }
    if (close(fd) != 0) {
        throw std::runtime_error("cannot finish dual-screen module staging");
    }
#else
    throw std::runtime_error("native dual-screen modules are unsupported on this platform");
#endif
}
} // namespace

void SetModuleCacheDirectory(const std::filesystem::path& directory) {
    std::scoped_lock lock{cache_mutex};
    module_cache = directory;
    // A staging directory is removed when its module is unloaded, so any left here belong to a
    // process that crashed or was killed. Sweep those; a recent one may still be between staging
    // and dlopen in another process, so only directories older than a few minutes go.
    std::error_code error;
    if (directory.empty() || !std::filesystem::is_directory(directory, error)) {
        return;
    }
    const auto cutoff = std::filesystem::file_time_type::clock::now() - std::chrono::minutes{10};
    // r113 (05-5): collect before removing -- removing inside the
    // enumeration can skip entries, and the iterator's increment
    // throws on a vanished entry, out of a setter with no handler.
    std::vector<std::filesystem::path> stale;
    for (std::filesystem::directory_iterator it{directory, error}, end; !error && it != end;
         it.increment(error)) {
        const auto& entry = *it;
        const auto name = entry.path().filename().string();
        std::error_code entry_error;
        // r89: is_directory follows symlinks: a planted link named module-* passed as a
        // staging dir. remove_all on the link itself is stdlib-defined to spare the target,
        // but the sweep should only ever remove real staging directories.
        if (!name.starts_with("module-") || entry.is_symlink(entry_error) ||
            !entry.is_directory(entry_error) ||
            entry.last_write_time(entry_error) > cutoff || entry_error) {
            continue;
        }
        stale.push_back(entry.path());
    }
    for (const auto& path : stale) {
        std::error_code entry_error;
        // Still a real directory, not a link swapped in meanwhile.
        if (!std::filesystem::is_symlink(path, entry_error) &&
            std::filesystem::is_directory(path, entry_error) && !entry_error) {
            std::filesystem::remove_all(path, entry_error);
        }
    }
}

GameModule::~GameModule() {
    // The runtime destroys the module instance before releasing this library handle.
    library.Close();
    if (!staging_directory.empty()) {
        std::error_code ignored;
        std::filesystem::remove_all(staging_directory, ignored);
    }
}

std::unique_ptr<GameModule> GameModule::Load(FileSys::VirtualDir assets, u64 title_id,
                                             std::string_view build_id, std::string& error) {
    error.clear();
    if (!assets) {
        return nullptr;
    }
    try {
        const auto raw = ReadBounded(assets->GetFile("manifest.json"), MaxPackageMetadataBytes);
        const auto manifest = ParsePackageJsonBytes(raw); // PNRT: depth-limited (mod_package_io.h)
        if (manifest.is_discarded()) {
            throw std::runtime_error("manifest.json is not valid JSON or is nested too deeply");
        }
        // r156 (05-7): module/requires_module/title_id/abi/
        // build_ids/libraries/path/sha256 se buscaban dos o
        // tres veces, y title_id/path/sha256 se copiaban
        // enteros (artesanales, de megas) antes de juzgar su
        // largo o compararlos; un find y referencia. El
        // title que sigue es la copia ya juzgada de 16.
        const auto module_it = manifest.find("module");
        if (module_it == manifest.end()) {
            // r120 (05-9): value<bool> on a mistyped key threw
            // nlohmann's generic message as the module error;
            // judge it, as texture_readback below already does.
            const auto requires_it = manifest.find("requires_module");
            if (requires_it != manifest.end() &&
                !requires_it->is_boolean()) {
                throw std::runtime_error("requires_module must be true or false");
            }
            if (requires_it != manifest.end() &&
                requires_it->get<bool>()) {
                throw std::runtime_error(
                    "this dual-screen package is missing its required reader module");
            }
            return nullptr;
        }
        const auto title = std::format("{:016X}", title_id);
        const auto title_it = manifest.find("title_id");
        if (title_it == manifest.end() || !title_it->is_string()) {
            throw std::runtime_error("module title ID is missing or not a string");
        }
        const auto& declared_title =
            title_it->get_ref<const std::string&>();
        if (!IsHex(declared_title, 16) || Upper(declared_title) != title) {
            throw std::runtime_error("module title ID does not match the running game");
        }
        const auto& module = *module_it;
        if (!module.is_object()) {
            throw std::runtime_error("module entry is not an object");
        }
        // r89: get<u32> truncated an abi of 2^32+version to the version and passed the gate
        const auto abi_it = module.find("abi");
        if (abi_it == module.end() || !abi_it->is_number_unsigned() ||
            abi_it->get<u64>() != EDEN_DSMOD_MODULE_ABI_VERSION) {
            throw std::runtime_error("unsupported dual-screen module ABI; update the package");
        }
        const std::string build = Upper(std::string{build_id});
        if (!IsHex(build, build.size()) || build.size() < 16 || build.size() > 64) {
            throw std::runtime_error("invalid running game build ID");
        }
        const auto build_ids_it = module.find("build_ids");
        if (build_ids_it == module.end() || !build_ids_it->is_array() ||
            !std::ranges::all_of(*build_ids_it,
                                 [](const auto& b) { return b.is_string(); })) {
            throw std::runtime_error("module build_ids must be a list of strings");
        }
        // r122 (05-4): the whole list was copied out of the
        // JSON before its size and each entry's length were
        // judged -- thousands of megabyte strings were
        // duplicated to then be refused. Judge in place;
        // only a list that passes is copied.
        const auto& build_ids = *build_ids_it;
        if (build_ids.empty() || build_ids.size() > 256 ||
            !std::ranges::all_of(build_ids,
                                 [](const auto& b) {
                                     const std::string& s = b.get_ref<const std::string&>();
                                     return (s.size() == 16 || s.size() == 64) &&
                                            IsHex(s, s.size());
                                 })) {
            throw std::runtime_error("dual-screen module does not support this game build");
        }
        const auto builds = build_ids.get<std::vector<std::string>>();
        if (!std::ranges::any_of(builds, [&](const auto& b) {
                // PNRT: the host knows a build by its first 8 bytes (16 hex digits, padded to 64 with zeros), a manifest may list the whole 20-byte id: either
                // is accepted as a prefix of the other, never below 16 digits
                const std::string B = Upper(b);
                std::string host = build;
                while (host.size() > 16 && host.back() == '0') host.pop_back();
                return build.starts_with(B) || B.starts_with(host);
            })) {
            throw std::runtime_error("dual-screen module does not support this game build");
        }
        const auto platform = Platform();
        if (platform.empty()) {
            throw std::runtime_error("native dual-screen modules are unsupported on this platform");
        }
        const auto libraries_it = module.find("libraries");
        if (libraries_it == module.end() || !libraries_it->is_object()) {
            throw std::runtime_error("module libraries entry is missing or not an object");
        }
        const auto& libraries = *libraries_it;
        const auto entry_it = libraries.find(platform);
        if (entry_it == libraries.end()) {
            throw std::runtime_error(std::format("package has no {} module", platform));
        }
        const auto& entry = *entry_it;
        const auto expected_path = std::format("modules/{}/{}.so", platform, title);
        const auto path_it = entry.find("path");
        if (!entry.is_object() || path_it == entry.end() ||
            !path_it->is_string() ||
            path_it->get_ref<const std::string&>() != expected_path) {
            throw std::runtime_error("invalid title-ID module filename");
        }
        const auto hash_it = entry.find("sha256");
        if (hash_it == entry.end() || !hash_it->is_string()) {
            throw std::runtime_error("dual-screen module checksum is missing or not a string");
        }
        const auto& expected_hash =
            hash_it->get_ref<const std::string&>();
        // r122 (05-4): a hash that is not 64 hex was judged
        // only after the module (up to 64 MiB) was read and
        // digested. Judge the spelling first.
        if (!IsHex(expected_hash, 64)) {
            throw std::runtime_error("dual-screen module checksum mismatch; reinstall the package");
        }
        const auto bytes = ReadBounded(assets->GetFileRelative(expected_path), MaxNativeModuleBytes);
        if (Upper(Digest(bytes)) != Upper(expected_hash)) {
            throw std::runtime_error("dual-screen module checksum mismatch; reinstall the package");
        }
        auto loaded = std::unique_ptr<GameModule>{new GameModule};
        StageModule(bytes, title, loaded->staging_directory);
        const auto filename = loaded->staging_directory / (title + ".so");
        if (!loaded->library.Open(filename.string().c_str())) {
#ifndef _WIN32
            const char* detail = dlerror();
            LOG_ERROR(Core, "DSMod module loader: {}",
                      detail ? BoundedCStringForLog(detail) : "unknown loader error");
#endif
            throw std::runtime_error("cannot load dual-screen module for this device");
        }
        EdenDsmodGetModuleFn entrypoint{};
        if (!loaded->library.GetSymbol("eden_dsmod_get_module", &entrypoint)) {
            throw std::runtime_error("missing dual-screen module entry point");
        }
        loaded->api = entrypoint(EDEN_DSMOD_MODULE_ABI_VERSION, EDEN_DSMOD_MODULE_ABI_HASH);
        const auto* api = loaded->api;
        if (!api || api->abi_version != EDEN_DSMOD_MODULE_ABI_VERSION ||
            api->struct_size != sizeof(EdenDsmodModuleApi) ||
            api->abi_hash != EDEN_DSMOD_MODULE_ABI_HASH || api->title_id != title_id ||
            !api->supports_build || !api->create || !api->destroy || !api->sample || !api->tick) {
            throw std::runtime_error("incompatible dual-screen module interface");
        }
        if (!api->supports_build(build.c_str())) {
            throw std::runtime_error("native module rejected this game build");
        }
        // Each optional extension is looked up and checked the same way. Only the base
        // extensions treat a null return as an error; font, save and write are independently
        // optional, so a module that offers none of them (MK8D's shipped module predates the
        // font symbol entirely) keeps loading unmodified.
        loaded->extensions =
            NegotiateExtension<EdenDsmodModuleExtensions, EdenDsmodGetExtensionsFn>(
                loaded->library, "eden_dsmod_get_extensions", EDEN_DSMOD_EXT_VERSION,
                EDEN_DSMOD_EXT_HASH, &EdenDsmodModuleExtensions::configure, true,
                "incompatible dual-screen module extensions");
        if ((api->capabilities & EDEN_DSMOD_CAP_EXTENSIONS) != 0 && !loaded->extensions) {
            throw std::runtime_error("module requires missing dual-screen extensions");
        }
        loaded->font_extensions =
            NegotiateExtension<EdenDsmodFontExtensions, EdenDsmodGetFontExtensionsFn>(
                loaded->library, "eden_dsmod_get_font_extensions", EDEN_DSMOD_FONT_EXT_VERSION,
                EDEN_DSMOD_FONT_EXT_HASH, &EdenDsmodFontExtensions::decode_font, false,
                "incompatible dual-screen font extensions");
        // A module that reads no save data simply doesn't export this symbol.
        loaded->save_extensions =
            NegotiateExtension<EdenDsmodModuleSaveExtensions, EdenDsmodGetSaveExtensionsFn>(
                loaded->library, "eden_dsmod_get_save_extensions", EDEN_DSMOD_SAVE_EXT_VERSION,
                EDEN_DSMOD_SAVE_EXT_HASH, &EdenDsmodModuleSaveExtensions::configure, false,
                "incompatible dual-screen save extensions");
        // Only a module that writes guest state as one unit (e.g. a list rotation the game must
        // never see half-done) exports this symbol.
        loaded->write_extensions =
            NegotiateExtension<EdenDsmodModuleWriteExtensions, EdenDsmodGetWriteExtensionsFn>(
                loaded->library, "eden_dsmod_get_write_extensions", EDEN_DSMOD_WRITE_EXT_VERSION,
                EDEN_DSMOD_WRITE_EXT_HASH, &EdenDsmodModuleWriteExtensions::configure, false,
                "incompatible dual-screen write extensions");
        // Only a module that generates package data ("module:" byte sources) exports this.
        loaded->data_extensions =
            NegotiateExtension<EdenDsmodModuleDataExtensions, EdenDsmodGetDataExtensionsFn>(
                loaded->library, "eden_dsmod_get_data_extensions", EDEN_DSMOD_DATA_EXT_VERSION,
                EDEN_DSMOD_DATA_EXT_HASH, &EdenDsmodModuleDataExtensions::load_data, false,
                "incompatible dual-screen data extensions");
        // Runtime 24: only a module that reads guest GPU textures back exports this; the host
        // offers it only when the manifest declares it too (ModRuntime decides at configure).
        loaded->texture_extensions =
            NegotiateExtension<EdenDsmodModuleTextureExtensions, EdenDsmodGetTextureExtensionsFn>(
                loaded->library, "eden_dsmod_get_texture_extensions",
                EDEN_DSMOD_TEXTURE_EXT_VERSION, EDEN_DSMOD_TEXTURE_EXT_HASH,
                &EdenDsmodModuleTextureExtensions::configure, false,
                "incompatible dual-screen texture extensions");
        if (const auto declared = module.find("texture_readback"); declared != module.end()) {
            if (!declared->is_boolean()) {
                throw std::runtime_error("module texture_readback must be true or false");
            }
            loaded->texture_readback_declared = declared->get<bool>();
        }
        LOG_INFO(Core, "DSMod module: loaded {} for title {} build {} ({})",
                 api->name ? BoundedCStringForLog(api->name) : "unnamed", BoundedForLog(title),
                 BoundedForLog(build), platform);
        return loaded;
    } catch (const std::exception& exception) {
        error = exception.what();
        LOG_ERROR(Core, "DSMod module: {}", BoundedForLog(error));
        return nullptr;
    } catch (...) {
        error = "dual-screen module threw while loading";
        LOG_ERROR(Core, "DSMod module: {}", BoundedForLog(error));
        return nullptr;
    }
}

ModuleActionOutcome CallModuleAction(const EdenDsmodModuleExtensions* extensions, void* instance,
                                     const std::string& name, s64 argument) {
    if (!extensions || !extensions->on_action || !instance || name.empty() ||
        name.size() > MaxModuleActionName) {
        return ModuleActionOutcome::NotRun;
    }
    try {
        if (extensions->on_action(instance, name.c_str(), argument)) {
            return ModuleActionOutcome::Accepted;
        }
        LOG_INFO(Core, "DSMod: module declined action '{}'", BoundedForLog(name));
    } catch (...) {
        LOG_ERROR(Core, "DSMod: module action '{}' threw", BoundedForLog(name));
    }
    return ModuleActionOutcome::Declined;
}

} // namespace Core::Mods
