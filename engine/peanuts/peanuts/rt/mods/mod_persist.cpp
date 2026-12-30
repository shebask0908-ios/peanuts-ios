// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later
// Persisted runtime flags ("persist_flags"); format and location in mod_persist.h.

#include <cerrno>
#include <charconv> // r197 (06-10): std::to_chars below
#include <cstdlib>
#include <fcntl.h>
#include <unistd.h>

#include <exception> // r126 (05-5): std::exception below
#include <filesystem> // r126 (05-5): std::filesystem below
#include <format>
#include <string> // r126 (05-5): std::to_string below
#include <string_view> // r126 (05-5): std::string_view below
#include <unordered_map> // r126 (05-5): std::unordered_map below
#include <unordered_set> // r152 (05-10): direct, not via transitive headers
#include <vector> // r126 (05-5): std::vector below
#include <fstream>
#include <limits>
#include <sstream>
#include <system_error>
#include <sys/stat.h>
#include <utility>
#include <sys/types.h> // r127 (06-1): direct, not via transitive headers
#include <cstddef> // r128 (06-7): std::size_t below, not via transitive headers
#include <stddef.h> // r215 (06-2): size_t sin calificar en std::min<size_t> abajo; <cstddef> solo garantiza std::size_t
#include <stdlib.h> // r215 (06-1): ::mkstemp abajo es POSIX de <stdlib.h>, no de <cstdlib>

#include <nlohmann/json.hpp>
#include <algorithm> // r131 (06-8): std::min below, not via transitive headers
#include <memory> // r131 (06-8): std::unique_ptr below, not via transitive headers
#include <mutex> // r219 (06-2): blocked set-aside set below

#include "common/fs/fs_util.h"
#include "common/fs/path_util.h"
#include "common/logging.h"
#include "core/mods/mod_package_io.h" // r56: ParsePackageJsonBytes + cap
#include "core/mods/mod_persist.h"

namespace Core::Mods {

namespace {
std::string SafeName(std::string_view package) {
    // r84: sustituir lo inseguro por '_' hacia colisionar paquetes distintos
    // ("a/b" y "a_b" compartian archivo de flags) y un nombre largo pasaba de
    // 255 bytes y nunca se podia guardar. Lo inseguro (y '%') va como %XX, que
    // es inyectivo; los nombres ya seguros conservan su archivo de siempre.
    // r111 (05-3): tres colisiones quedaban. En APFS "Foo" y "foo" son el
    // mismo archivo, y el nombre sale del manifiesto, no de la carpeta, asi
    // que dos paquetes del mismo juego que solo difieren en caja compartian
    // flags: las mayusculas tambien van como %XX. El '_' ante un punto
    // inicial hacia ".foo" y "_.foo" el mismo archivo, y "" y "_" tambien:
    // el punto inicial va como %2E y el vacio como "%" a secas, que ninguna
    // codificacion produce ('%' siempre va seguido de dos hex). Y el nombre
    // truncado con hash podia ser el nombre literal de otro paquete: el
    // marcador "-%~" no aparece en ninguna codificacion ('~' va como %7E).
    // El archivo de antes se sigue leyendo (LegacyFlagsPath) y se retira
    // cuando el nuevo se guarda.
    if (package.empty()) {
        return "%";
    }
    std::string out;
    // r171 (05-5): se construía la codificación entera (3x un
    // nombre de megas) para truncarla a 100 si pasaba de 120;
    // pasado 120 ya solo hacen falta los 100 primeros y el hash.
    // r199 (06-10): package.size() en la reserva
    // (dos veces) y en cada vuelta del bucle.
    const std::size_t package_size = package.size();
    out.reserve(package_size >= 43 ? 128 : package_size * 3);
    for (std::size_t i = 0; i < package_size && out.size() <= 120; ++i) {
        const unsigned char c = static_cast<unsigned char>(package[i]);
        const bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' ||
                        c == '-' || (c == '.' && i != 0);
        if (ok) {
            out.push_back(static_cast<char>(c));
        } else {
            // r162 (05-8): std::format por byte inseguro;
            // tabla de dígitos, mismos %XX en mayúsculas.
            static constexpr char kHex[] = "0123456789ABCDEF";
            out.push_back('%');
            out.push_back(kHex[c >> 4]);
            out.push_back(kHex[c & 15]);
        }
    }
    if (out.size() > 120) {
        u64 hash = 14695981039346656037ull;
        for (const unsigned char c : package) {
            hash = (hash ^ c) * 1099511628211ull;
        }
        out.resize(100); // r171 (05-5): sin la copia de substr
        out += std::format("-%~{:016X}", hash);
    }
    return out;
}

// The file SafeName gave this package before r111 (05-3), recovered
// from the new name: uppercase was literal and a leading dot took a
// '_' in front. The truncated form cannot be recovered (its prefix
// was cut), so a long name's old file is simply left behind.
std::filesystem::path LegacyFlagsPath(const std::filesystem::path& file) {
    const std::string name = file.filename().string();
    // r198 (06-9): el sufijo construia un string
    // por llamada; vista constante, mismo juicio.
    constexpr std::string_view suffix = ".json";
    if (!name.ends_with(suffix)) {
        return file;
    }
    // r184 (05-7): substr copiaba el stem entero solo
    // para juzgarlo y decodificarlo; vista, mismo juicio.
    const std::string_view stem{name.data(), name.size() - suffix.size()};
    if (stem.find("-%~") != std::string_view::npos) {
        return file;
    }
    // r114 (05-1): only a legacy name no current SafeName can
    // produce is safe to claim. SafeName encodes every uppercase
    // letter, so a legacy stem with a literal uppercase cannot be
    // another package's current file; without one it can: the
    // legacy of package "%46oo" is "%46oo.json", which is the
    // current file of package "Foo", and claiming it read (and on
    // save deleted) Foo's flags. The dot/empty legacies ("_.foo",
    // "_") are likewise producible today, so they are left alone.
    bool legacy_only = false;
    for (const char c : stem) {
        // r195 (06-9): se recorria el stem entero aunque la
        // mayuscula ya hubiera aparecido al principio.
        if (c >= 'A' && c <= 'Z') {
            legacy_only = true;
            break;
        }
    }
    if (!legacy_only) {
        return file;
    }
    std::string legacy;
    legacy.reserve(stem.size()); // r140 (05-4): decodificar nunca alarga
    for (std::size_t i = 0; i < stem.size();) {
        if (stem[i] == '%' && i + 2 < stem.size()) {
            const auto hex = [](char c) {
                return c >= '0' && c <= '9'   ? c - '0'
                       : c >= 'A' && c <= 'F' ? c - 'A' + 10
                                              : -1;
            };
            const int hi = hex(stem[i + 1]), lo = hex(stem[i + 2]);
            if (hi >= 0 && lo >= 0) {
                const char decoded = static_cast<char>(hi * 16 + lo);
                if (decoded >= 'A' && decoded <= 'Z') {
                    legacy.push_back(decoded);
                    i += 3;
                    continue;
                }
                if (decoded == '.' && i == 0) {
                    legacy += "_.";
                    i += 3;
                    continue;
                }
            }
        }
        legacy.push_back(stem[i++]);
    }
    legacy += suffix; // r184 (05-7): sin temporal
    return file.parent_path() / legacy;
}

// The flags folder and the title folder inside it are real folders,
// not links (r111, 05-4): dualscreen/ is visible in Files, and a
// planted link there sent the flags write (and read) outside it.
// r143 (05-3): dualscreen/ itself was not judged -- with it a
// planted link to a folder holding real persist/<TITLEID>
// folders, lstat of the two inner components saw real folders
// through the link and the write landed outside. The only
// caller roots the file at EdenDir/dualscreen/persist, so the
// third ancestor is dualscreen/ by construction.
bool RealFlagsFolders(const std::filesystem::path& file) {
    // r171 (05-6): parent_path() se reconstruía seis veces
    // (con sus copias) por guardado/restauración.
    const auto parent = file.parent_path();
    const auto grandparent = parent.parent_path();
    const auto great_grandparent = grandparent.parent_path();
    for (const auto* const dir : {&parent, &grandparent, &great_grandparent}) {
        struct stat st {};
        // Missing is fine (nothing stored yet); present and not a
        // real folder is the planted link.
        if (::lstat(dir->c_str(), &st) != 0 ? errno != ENOENT : !S_ISDIR(st.st_mode)) {
            return false;
        }
    }
    return true;
}

// The flags file itself, not only its folders (r115, 05-5):
// is_regular_file follows a planted link in the visible
// persist/ folder and read whatever it pointed at as this
// package's flags (and set_aside renamed the link, leaving the
// target for next time). lstat: regular and not a link.
bool RealRegularFile(const std::filesystem::path& p) {
    struct stat st {};
    return ::lstat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

std::string BoundedForLog(std::string_view text); // r177 (05-4): definida abajo
std::string Utf8(const std::filesystem::path& p) {
    // r177 (05-4): Utf8 solo alimenta logs y la ruta (paquete
    // en el nombre) iba entera, con controles, en 18 rutas.
    return BoundedForLog(Common::FS::PathToUTF8String(p));
}

// r123 (05-7): flag keys are package data and were logged
// whole in Restore (megabytes, newlines spoofing lines), as
// BoundedForLog/BoundedTextForLog already prevent elsewhere.
std::string BoundedForLog(std::string_view text) {
    constexpr std::size_t kMax = 80;
    std::string out;
    // r141 (05-7): sexta copia de BoundedForLog, como las de r140.
    out.reserve(std::min(kMax, text.size()) + (text.size() > kMax ? 32 : 0));
    for (const char c : text.substr(0, kMax)) {
        // r198 (06-10): += por caracter y std::format
        // para el sufijo, por log acotado.
        out.push_back((static_cast<unsigned char>(c) < 0x20 || c == 0x7f) ? '?' : c);
    }
    if (text.size() > kMax) {
        out += "... (";
        char digits[24];
        const auto conv =
            std::to_chars(digits, digits + sizeof(digits), text.size());
        out.append(digits, conv.ptr);
        out += " bytes)";
    }
    return out;
}

// r123 (05-7): the dumped size, counted before building the
// JSON: past the cap SaveIfChanged built and dumped the whole
// text on every flag change and retried for ever. Escaped key
// length as dump(replace) writes it: short escapes 2, other
// controls 6, valid UTF-8 as itself, an invalid byte as the
// 3-byte replacement character.
// r193 (06-7): sin cota, una clave de megas se escaneaba
// entera aunque el estimado ya pasara el tope con los
// primeros bytes; pasado el limite se devuelve > limite.
std::size_t EscapedKeyBytes(std::string_view key, std::size_t limit) {
    std::size_t total = 0;
    for (std::size_t i = 0; i < key.size();) {
        const auto c = static_cast<unsigned char>(key[i]);
        if (c == '"' || c == '\\' || c == '\b' || c == '\f' || c == '\n' ||
            c == '\r' || c == '\t') {
            total += 2;
            ++i;
        } else if (c < 0x20) {
            total += 6;
            ++i;
        } else if (c < 0x80) {
            total += 1;
            ++i;
        } else {
            const std::size_t len = (c & 0xE0) == 0xC0   ? 2
                               : (c & 0xF0) == 0xE0 ? 3
                               : (c & 0xF8) == 0xF0 ? 4
                                                    : 0;
            bool valid = len != 0 && i + len <= key.size();
            // r143 (05-4): continuation bytes alone counted
            // overlong forms, UTF-8-encoded surrogates and
            // codepoints past U+10FFFF as valid text of len
            // bytes; dump(replace) writes a 3-byte replacement
            // per invalid byte, so the estimate undercounted
            // and the pre-dump cap check let through keys the
            // post-dump check then refused -- after building
            // and dumping the whole text on every flag change,
            // the retry-forever this estimate exists to stop.
            unsigned cp = len == 0 ? 0 : c & (0x7F >> len);
            for (std::size_t k = 1; valid && k < len; ++k) {
                const auto cont = static_cast<unsigned char>(key[i + k]);
                valid = (cont & 0xC0) == 0x80;
                cp = (cp << 6) | (cont & 0x3F);
            }
            if (valid) {
                const unsigned floor_cp = len == 2 ? 0x80 : len == 3 ? 0x800 : 0x10000;
                valid = cp >= floor_cp && cp <= 0x10FFFF && !(cp >= 0xD800 && cp <= 0xDFFF);
            }
            if (valid) {
                total += len;
                i += len;
            } else {
                total += 3;
                ++i;
            }
        }
        if (total > limit) { // r193 (06-7)
            return total;
        }
    }
    return total;
}

// r103: durability of one path (file or directory): fsync it, best effort with the failure
// said. The flags write flushed the stream and renamed, so a power cut or a kill at the
// wrong moment could leave the old file, an empty one, or a rename that never landed.
bool FsyncPath(const std::filesystem::path& p, bool directory) {
    // r125 (05-8): no-follow, as the folders/files judged
    // around it -- a link swapped in was fsynced through, and
    // a failing close after a good fsync was dropped, so the
    // write read as durable when it was not judged so.
    // r219 (06-1): the verdict is returned now -- the caller
    // marked the flags saved over a rename whose durability
    // had just failed, and no retry ever rewrote them.
    const int fd = ::open(p.c_str(), (directory ? O_RDONLY : O_RDWR) | O_NOFOLLOW);
    if (fd < 0) {
        LOG_WARNING(Core, "DSMod: cannot open {} to fsync it", Utf8(p));
        return false;
    }
    bool ok = true;
    if (::fsync(fd) != 0) {
        LOG_WARNING(Core, "DSMod: fsync of {} failed; the flags write may not survive a power cut",
                    Utf8(p));
        ok = false;
    }
    if (::close(fd) != 0) {
        LOG_WARNING(Core, "DSMod: close of {} after fsync failed; the flags write may not "
                          "survive a power cut",
                    Utf8(p));
        ok = false;
    }
    return ok;
}

// r219 (06-2): a malformed/unreadable flags file Restore could
// not set aside (no free .malformado name, rename refused) was
// left in place, but saved/have_saved still recorded the
// defaults, so the first flag change renamed the new text over
// it -- destroying exactly what setting it aside exists to
// keep. Remember the blocked source for the process; saving
// refuses (and says so) until a restart's Restore can set it
// aside. Restore clears the entry first, so a file fixed or
// removed between runs is judged fresh.
std::mutex g_blocked_mutex;
std::unordered_set<std::string> g_blocked_aside;
void RememberBlockedAside(const std::filesystem::path& source) {
    std::scoped_lock lock{g_blocked_mutex};
    g_blocked_aside.insert(source.string());
}
void ForgetBlockedAside(const std::filesystem::path& source) {
    std::scoped_lock lock{g_blocked_mutex};
    g_blocked_aside.erase(source.string());
}
bool BlockedAside(const std::filesystem::path& source) {
    std::scoped_lock lock{g_blocked_mutex};
    return g_blocked_aside.contains(source.string());
}

// Set a malformed flags file aside as .malformado[-n], never
// overwriting an earlier one. False when it stays in place.
bool SetAsideMalformed(const std::filesystem::path& source) {
    std::error_code aside_ec;
    auto aside = source;
    aside += ".malformado";
    // r193 (06-10): exists se sondaba otra vez al
    // salir del bucle sobre el mismo candidato;
    // un sondeo por candidato, mismos nombres.
    bool occupied = std::filesystem::exists(aside, aside_ec);
    for (int n = 1; occupied && n < 100; n++) {
        aside = source;
        // r197 (06-10): ".malformado-" +
        // to_string(n) creaba el temporal por
        // candidato; anexado por partes.
        aside += ".malformado-";
        char digits[4];
        const auto conv =
            std::to_chars(digits, digits + sizeof(digits), n);
        aside.append(digits, conv.ptr);
        occupied = std::filesystem::exists(aside, aside_ec);
    }
    if (occupied) {
        LOG_WARNING(Core, "DSMod: persisted flags file {} left in place: no free .malformado name",
                    Utf8(source));
        return false;
    }
    std::filesystem::rename(source, aside, aside_ec);
    if (aside_ec) {
        LOG_WARNING(Core, "DSMod: cannot set aside malformed persisted flags {}: {}",
                    Utf8(source), BoundedForLog(aside_ec.message()));
        return false;
    }
    LOG_WARNING(Core, "DSMod: malformed persisted flags set aside as {}",
                Utf8(aside));
    return true;
}

// r246 (05-4): a kill mid-save left the mkstemp sibling
// (<file>.tmp.XXXXXX, up to the 4 MiB cap) beside the flags
// for ever: Restore read only the flags file and nothing
// swept the pattern. Sweep it on Restore, before any save
// of this run can be writing one: exact pattern, regular
// file, no link.
void SweepStaleFlagsTmp(const std::filesystem::path& file) {
    const auto parent = file.parent_path();
    const std::string prefix = file.filename().string() + ".tmp.";
    std::error_code ec;
    std::vector<std::filesystem::path> stale;
    for (const auto& entry :
         std::filesystem::directory_iterator(parent, ec)) {
        const std::string name = entry.path().filename().string();
        if (name.size() != prefix.size() + 6 ||
            name.compare(0, prefix.size(), prefix) != 0) {
            continue;
        }
        bool pattern = true;
        for (std::size_t i = prefix.size(); i < name.size(); i++) {
            const unsigned char c = static_cast<unsigned char>(name[i]);
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9'))) {
                pattern = false;
                break;
            }
        }
        std::error_code status_ec;
        if (pattern && entry.is_regular_file(status_ec) &&
            !entry.is_symlink(status_ec)) {
            stale.push_back(entry.path());
        }
    }
    for (const auto& path : stale) {
        std::error_code remove_ec;
        if (!std::filesystem::remove(path, remove_ec) && remove_ec) {
            LOG_WARNING(Core,
                        "DSMod: cannot remove stale persisted flags temp {}: {}",
                        Utf8(path), BoundedForLog(remove_ec.message()));
        }
    }
}

// r219 (06-3): retire the pre-r111 legacy file once the new
// one holds the flags. The removal result was dropped and the
// same-flags early return never retried it, so a failed
// removal left the legacy file to resurrect the flags if the
// new file was later deleted. Only with the new file really
// there: before the first save the legacy file is the only
// copy and must stay.
void RetireLegacyFlags(const std::filesystem::path& file) {
    const auto legacy = LegacyFlagsPath(file);
    // r125 (05-8): only a real regular file goes -- a planted
    // link/empty folder at the legacy name was removed too.
    if (legacy == file || !RealRegularFile(file) ||
        !RealRegularFile(legacy)) {
        return;
    }
    std::error_code ec;
    if (!std::filesystem::remove(legacy, ec) && ec) {
        LOG_WARNING(Core, "DSMod: cannot retire legacy persisted flags {}: {}",
                    Utf8(legacy), BoundedForLog(ec.message()));
    }
}
} // namespace

std::filesystem::path PersistFlagsPath(const std::filesystem::path& root, u64 title_id,
                                       std::string_view package) {
    // r197 (06-8): SafeName + ".json" creaba el
    // temporal entero solo para copiarlo a la ruta.
    std::string name = SafeName(package);
    name += ".json";
    return root / std::format("{:016X}", title_id) / name;
}

std::filesystem::path PersistFlagsRoot() {
    return Common::FS::GetEdenPath(Common::FS::EdenPath::EdenDir) / "dualscreen" / "persist";
}

FlagPersistence::FlagPersistence(std::filesystem::path file_, std::vector<std::string> keys_)
    : file{std::move(file_)}, keys{std::move(keys_)} {
    // r152 (05-10): a package repeating one persist flag (4096
    // copies of a 256-byte name) made every Pick hash and
    // emplace the same key per copy, and the JSON loop assign
    // it per copy. First occurrence wins, as emplace/assign
    // already decided; the picked map and file are unchanged.
    std::unordered_set<std::string> seen;
    seen.reserve(std::min<size_t>(keys.size(), 1024)); // r180 (05-7): solo distintas
    std::erase_if(keys, [&seen](const std::string& key) { return !seen.insert(key).second; });
}

std::unordered_map<std::string, s64> FlagPersistence::Pick(
    const std::unordered_map<std::string, s64>& flags) const {
    std::unordered_map<std::string, s64> out;
    out.reserve(std::min<size_t>(keys.size(), 1024)); // r180 (05-7): solo presentes en flags
    for (const auto& key : keys) {
        if (const auto it = flags.find(key); it != flags.end()) {
            out.emplace(key, it->second);
        }
    }
    return out;
}

std::size_t FlagPersistence::Restore(std::unordered_map<std::string, s64>& flags) {
    std::size_t restored = 0;
    if (Enabled()) {
        ForgetBlockedAside(file); // r219 (06-2): judged fresh below
        ForgetBlockedAside(LegacyFlagsPath(file));
        if (RealFlagsFolders(file)) {
            SweepStaleFlagsTmp(file); // r246 (05-4)
        }
        // The pre-r111 file when the new one is not there yet
        // (05-3): its flags are this package's, and the first save
        // writes the new name and retires it.
        std::filesystem::path source = file;
        // Absent (lstat says so), not merely unresolvable: a
        // link at the new name is not "not there yet" and does
        // not fall back to the legacy file either.
        struct stat file_st {};
        if (::lstat(file.c_str(), &file_st) != 0 && errno == ENOENT) {
            const auto legacy = LegacyFlagsPath(file);
            if (legacy != file && RealRegularFile(legacy)) {
                source = legacy;
            }
        }
        if (!RealFlagsFolders(file)) {
            LOG_WARNING(Core, "DSMod: persisted flags folder {} is a link or not a folder, ignoring it",
                        Utf8(file.parent_path()));
        } else if (RealRegularFile(source)) {
            // r125 (05-7): judged regular, then opened by path
            // with ifstream -- a FIFO/link swapped in between
            // hung the open or read another file as the flags.
            // One fd, no-follow and non-blocking, fstat for the
            // size, read capped, as ss_read/read_base do.
            const int fd = ::open(source.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
            struct stat source_st {};
            const bool fd_ok = fd >= 0 && ::fstat(fd, &source_st) == 0 &&
                               S_ISREG(source_st.st_mode);
            const s64 size = fd_ok ? static_cast<s64>(source_st.st_size) : -1;
            std::vector<u8> bytes;
            if (size >= 0 && static_cast<std::size_t>(size) <= MaxPackageMetadataBytes) {
                // r131 (06-8): reserved capacity + chunked read --
                // resize zero-filled up to the 4 MiB cap before
                // the read overwrote it. Short/failed still
                // leaves bytes empty, as before.
                bytes.reserve(static_cast<std::size_t>(size));
                // r195 (06-9): 64 KiB de chunk tambien para un
                // archivo de flags de unos pocos bytes.
                // r197 (06-9): un archivo vacio reservaba
                // igual su chunk (new u8[0]) sin leer nada.
                const auto chunk = std::unique_ptr<u8[]>(
                    size > 0 ? new u8[std::min<std::size_t>(
                                   64 * 1024,
                                   static_cast<std::size_t>(size))]
                             : nullptr);
                while (bytes.size() < static_cast<std::size_t>(size)) {
                    const std::size_t want = std::min<std::size_t>(
                        64 * 1024, static_cast<std::size_t>(size) - bytes.size());
                    const ssize_t k = ::read(fd, chunk.get(), want);
                    if (k < 0 && errno == EINTR) {
                        continue;
                    }
                    if (k <= 0) {
                        bytes.clear();
                        break;
                    }
                    bytes.insert(bytes.end(), chunk.get(), chunk.get() + k);
                }
            }
            if (fd >= 0) {
                ::close(fd);
            }
            // r117 (05-8): a file past the read cap, or one
            // that could not be read whole, left `bytes` empty
            // and was set aside as malformed below -- yet
            // SaveIfChanged itself writes past that cap when a
            // package persists enough flags, so its own file
            // was retired on the next load and the flags fell
            // back to defaults. Unreadable/oversize is not
            // malformed: leave it in place and say so (the
            // save side now refuses to write past the cap).
            const bool unreadable =
                size < 0 || static_cast<std::size_t>(size) > MaxPackageMetadataBytes ||
                (size > 0 && bytes.empty());
            const auto json = unreadable ? nlohmann::json{} : ParsePackageJsonBytes(bytes);
            // r103: a file that cannot be read back is set aside, not left for the first
            // flag change to overwrite: whatever flags it still holds stay recoverable by
            // hand. An existing ".malformado" is never overwritten either (the first one
            // kept is the one closest to the player's real flags).
            const auto set_aside = [&source] { // r219 (06-2)
                if (!SetAsideMalformed(source)) {
                    RememberBlockedAside(source);
                }
            };
            if (unreadable) {
                // r122 (05-1): leaving it in place was not
                // enough -- saved/have_saved below record the
                // defaults as what is on disk, so the first
                // real flag change renamed the new text over
                // this file (and SaveIfChanged then removed a
                // legacy source outright), destroying flags
                // nobody could read. Set it aside like a
                // malformed one; the save side already refuses
                // to write past the cap (r117), so an oversize
                // file here is not one this code wrote.
                LOG_WARNING(Core,
                            "DSMod: persisted flags file {} cannot be read whole or passes "
                            "the size cap, ignoring it and setting it aside",
                            Utf8(source));
                set_aside();
            } else {
                // r160 (05-8): flags/version contains+at
                // repetidos (version hasta seis veces) y
                // stored contains+at por clave (4.096), con
                // flags[key] hasheado otra vez al loguear;
                // un find por clave y valor local, mismo
                // veredicto y mismo log.
                const bool object =
                    !json.is_discarded() && json.is_object();
                const auto flags_it =
                    object ? json.find("flags") : json.end();
                const auto version_it =
                    object ? json.find("version") : json.end();
                if (!object || flags_it == json.end() ||
                    !flags_it->is_object() ||
                    version_it == json.end() ||
                    !version_it->is_number_integer() ||
                    (version_it->is_number_unsigned() &&
                     version_it->get<u64>() >
                         static_cast<u64>(
                             std::numeric_limits<s64>::max()))) {
                    LOG_WARNING(Core, "DSMod: persisted flags file {} is malformed, ignoring it",
                                Utf8(source));
                    set_aside();
                } else if (const s64 version = version_it->get<s64>();
                           version != PersistFlagsFileVersion) {
                    LOG_INFO(Core, "DSMod: persisted flags file {} has version {}, ignoring it",
                             Utf8(source), version);
                    set_aside();
                } else {
                    const auto& stored = *flags_it;
                    for (const auto& key : keys) {
                        const auto v_it = stored.find(key);
                        if (v_it == stored.end()) {
                            continue;
                        }
                        const auto& v = *v_it;
                        s64 restored_value = 0;
                        if (v.is_boolean()) {
                            restored_value = v.get<bool>() ? 1 : 0;
                        } else if (v.is_number_unsigned() &&
                                   v.get<u64>() > static_cast<u64>(
                                                      std::numeric_limits<s64>::max())) {
                            // r84: get<s64> de un unsigned enorme envolvia a negativo
                            LOG_WARNING(Core, "DSMod: persisted flag '{}' out of range, ignoring",
                                        BoundedForLog(key)); // r123 (05-7)
                            continue;
                        } else if (v.is_number_integer()) {
                            restored_value = v.get<s64>();
                        } else if (v.is_number_float()) {
                            const double d = v.get<double>();
                            if (!(d >= -9.0e18 && d <= 9.0e18)) {
                                LOG_WARNING(Core, "DSMod: persisted flag '{}' out of range, ignoring",
                                            BoundedForLog(key)); // r123 (05-7)
                                continue;
                            }
                            restored_value = static_cast<s64>(d);
                        } else {
                            LOG_WARNING(Core, "DSMod: persisted flag '{}' is not a number, ignoring",
                                        BoundedForLog(key)); // r123 (05-7)
                            continue;
                        }
                        flags[key] = restored_value;
                        ++restored;
                        LOG_INFO(Core, "DSMod: flag '{}' = {} (restored)",
                                 BoundedForLog(key), restored_value); // r123 (05-7)
                    }
                }
            }
        }
    }
    // What is on disk now matches the flags (restored, or defaults with nothing stored): the next
    // write happens on the first real change.
    saved = Pick(flags);
    have_saved = true;
    return restored;
}

bool FlagPersistence::SaveIfChanged(const std::unordered_map<std::string, s64>& flags) {
    if (!Enabled()) {
        return false;
    }
    // r219 (06-2): never rename over (or retire) a malformed
    // file Restore could not set aside; it stays recoverable
    // and the flags stay unsaved, said on each real change.
    if (BlockedAside(file) || BlockedAside(LegacyFlagsPath(file))) {
        LOG_WARNING(Core,
                    "DSMod: persisted flags {} not written: the malformed file could not be set aside",
                    Utf8(file));
        return false;
    }
    // r194 (06-3): Pick construia el mapa entero (copia
    // de hasta 4.096 claves) tambien cuando nada habia
    // cambiado; comparar contra saved sin construirlo y
    // solo recoger si difiere. Mismo veredicto: now es
    // las keys presentes en flags, como Pick.
    if (have_saved) {
        std::size_t present = 0;
        bool same = true;
        for (const auto& key : keys) {
            const auto it = flags.find(key);
            if (it == flags.end()) {
                continue;
            }
            ++present;
            const auto saved_it = saved.find(key);
            if (saved_it == saved.end() ||
                saved_it->second != it->second) {
                same = false;
                break;
            }
        }
        if (same && present == saved.size()) {
            RetireLegacyFlags(file); // r219 (06-3): retry a failed retirement
            return false;
        }
    }
    auto now = Pick(flags);
    // r123 (05-7): refuse past the cap before building/dumping
    // (see EscapedKeyBytes); 32 bytes cover quotes, colon,
    // indent, comma, newline and a 20-digit value per entry,
    // 64 the outer object. The post-dump check stays.
    std::size_t estimated = 64;
    for (const auto& [key, value] : now) {
        (void)value;
        estimated += EscapedKeyBytes(
                         key, MaxPackageMetadataBytes - estimated) +
                     32; // r193 (06-7)
        if (estimated > MaxPackageMetadataBytes) {
            LOG_WARNING(Core,
                        "DSMod: persisted flags for {} pass the size cap, not writing",
                        Utf8(file));
            return false;
        }
    }
    nlohmann::json values = nlohmann::json::object();
    // r184 (05-6): recorrer keys re-hasheaba cada nombre
    // (hasta 4.096) contra now; el objeto JSON ordena sus
    // claves, asi que iterar now da el mismo archivo.
    for (const auto& [key, value] : now) {
        values[key] = value;
    }
    // r196 (06-10): el initializer_list copiaba el
    // objeto values entero (hasta 4.096 claves) al
    // construir json; movido, mismo archivo (el
    // objeto ordena sus claves al volcar).
    nlohmann::json json = nlohmann::json::object();
    json["version"] = PersistFlagsFileVersion;
    json["flags"] = std::move(values);
    // r116 (05-5): flag names are package data; one with invalid
    // UTF-8 (a lone surrogate from the manifest JSON) made
    // dump() throw type_error uncaught in the tick on the first
    // flag change (the write-side twin of r115 05-7). Replace
    // what cannot be encoded, and fail the save with a warning
    // like every other write failure here if it still throws.
    std::string text;
    try {
        // r184 (05-5): dump + salto copiaba el texto
        // entero (hasta el tope de 4 MiB) en cada guardado.
        text = json.dump(1, ' ', false, nlohmann::json::error_handler_t::replace);
        text.push_back('\n');
    } catch (const std::exception& error) {
        LOG_WARNING(Core, "DSMod: cannot write persisted flags {}: {}", Utf8(file), BoundedForLog(error.what()));
        return false;
    }

    // r117 (05-8): never write a file Restore would refuse
    // for size (see there): past the cap the flags stay
    // unsaved and said, instead of landing and being retired
    // as malformed on the next load.
    if (text.size() > MaxPackageMetadataBytes) {
        LOG_WARNING(Core,
                    "DSMod: persisted flags for {} pass the size cap ({} bytes), not writing",
                    Utf8(file), text.size());
        return false;
    }
    std::error_code ec;
    // r193 (06-8): file.parent_path() se reconstruia en
    // cada log/creacion/fsync de abajo; una vez.
    const auto parent = file.parent_path();
    // r114 (05-2): judge the folders before creating through
    // them: create_directories followed a planted link and made
    // the title folder outside dualscreen/ before the check
    // below refused the write itself.
    if (!RealFlagsFolders(file)) {
        LOG_WARNING(Core, "DSMod: persisted flags folder {} is a link or not a folder, not writing",
                    Utf8(parent)); // r193 (06-8)
        return false;
    }
    std::filesystem::create_directories(parent, ec);
    if (ec) {
        LOG_WARNING(Core, "DSMod: cannot create {}: {}", Utf8(parent), BoundedForLog(ec.message()));
        return false;
    }
    if (!RealFlagsFolders(file)) { // r111 (05-4): a planted link is not followed out
        LOG_WARNING(Core, "DSMod: persisted flags folder {} is a link or not a folder, not writing",
                    Utf8(parent)); // r193 (06-8)
        return false;
    }
    auto tmp = file;
    tmp += ".tmp.XXXXXX";
    {
        // r114 (05-3): the predictable .tmp name truncated (and
        // on failure deleted) a player's own file of that name
        // beside the flags. A mkstemp sibling, as write_base.
        std::string tmp_name = tmp.string();
        const int fd = ::mkstemp(tmp_name.data());
        tmp = tmp_name;
        bool ok = fd >= 0 && ::fchmod(fd, 0644) == 0;
        const bool opened = fd >= 0;
        if (opened && !ok) {
            ::close(fd);
        }
        if (ok) {
            std::size_t done = 0;
            while (done < text.size()) {
                const ssize_t k = ::write(fd, text.data() + done, text.size() - done);
                if (k < 0 && errno == EINTR) {
                    continue;
                }
                if (k <= 0) {
                    ok = false;
                    break;
                }
                done += static_cast<std::size_t>(k);
            }
            if (ok && ::fsync(fd) != 0) { // r103: the bytes land before the name does
                LOG_WARNING(Core, "DSMod: fsync of {} failed; the flags write may not survive a power cut",
                            Utf8(tmp));
                ok = false; // r219 (06-1): not renamed over the old file, not marked saved
            }
            if (::close(fd) != 0) {
                ok = false;
            }
        }
        if (!ok) {
            LOG_WARNING(Core, "DSMod: cannot write {}", Utf8(tmp));
            if (opened) { // only the file this call opened, not a planted link
                std::filesystem::remove(tmp, ec);
            }
            return false;
        }
    }
    std::filesystem::rename(tmp, file, ec);
    if (ec) {
        LOG_WARNING(Core, "DSMod: cannot replace {}: {}", Utf8(file), BoundedForLog(ec.message()));
        std::filesystem::remove(tmp, ec);
        return false;
    }
    if (!FsyncPath(parent, true)) { // r103; r193 (06-8); r219 (06-1)
        // r226 (06-2): renamed, but not durable. Con
        // saved intacto, volver al valor guardado
        // leia «sin cambio» y el rename nunca se
        // reintentaba; sin have_saved, el siguiente
        // SaveIfChanged reescribe lo que haya.
        have_saved = false;
        return false;
    }
    RetireLegacyFlags(file); // r219 (06-3)
    saved = std::move(now);
    have_saved = true;
    LOG_DEBUG(Core, "DSMod: persisted flags written to {}", Utf8(file));
    return true;
}

} // namespace Core::Mods
