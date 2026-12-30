// PNRT: stubs for the ModRuntime members whose defining file is NOT lifted. Since R7 that is
// only mod_guest_bridge.cpp (the BRK guest-call bridge): the engine files (engine_mercury.cpp,
// engine_ichigo.cpp, engine_il2cpp.cpp) are lifted byte-identically, so their stubs are gone.
// Each body here is the smallest one that keeps the lifted callers correct: "nothing happened"
// results (no-op, nullopt), except the two pattern scanners, which are Eden's (two fixes marked PNRT). RunAction's Call and Sequence kinds reach the two guest-bridge entry
// points below, which log "unsupported on this host" and otherwise do nothing (RunAction itself
// still reports ActionResult::Done for them, fire-and-forget, as in Eden). See PORT.md.

#include "peanuts_patches.h"
#include <algorithm>
#include <array> // r146 (05-4)
#include <cstring>
#include <limits>
#include <optional>
#include <string>
#include <string_view> // r177 (05-8): BoundedForLog
#include <vector>
#include <stddef.h> // r129 (05-8): direct, not via transitive headers
#include <cstddef> // r182 (05-7): std::ptrdiff_t below, not via transitive headers
#include <memory> // r131 (05-9): std::unique_ptr below, not via transitive headers
#include <utility> // r209 (05-5): std::pair below, not via transitive headers

#include "common/logging.h"
#include "core/core.h"
#include "core/memory.h"
#include "core/mods/mod_runtime.h"
#include "core/mods/mod_runtime_shared.h"

namespace Core::Mods {
namespace {
// r177 (05-8): texto del paquete/modulo sin cota iba entero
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
} // namespace

// --- mod_guest_bridge.cpp (guest-call sequences / RunAction's Call & Sequence kinds) -----------
void ModRuntime::StartSequence(const std::string& name, const CallSequence&,
                               const StateSnapshot&) {
    LOG_WARNING(Core, "DSMod: sequence '{}' unsupported on this host (no guest-call bridge)",
                BoundedForLog(name));
}
void ModRuntime::RequestCall(const Action& action, const StateSnapshot&) {
    LOG_WARNING(Core, "DSMod: call action '{}' unsupported on this host (no guest-call bridge)",
                BoundedForLog(action.name));
}
void ModRuntime::ArmSpies() {}
void ModRuntime::ApplyPatches() { PeanutsPatches::Apply(system, manifest.patches, patch_done, patches_applied); }
void ModRuntime::DrainGuestBridgeResults() {}
void ModRuntime::RunPolledSequences(const StateSnapshot&) {}

// --- mod_guest_bridge.cpp: the two pattern scanners, VERBATIM (lines 63-228 of Eden v1.3.5.1's
// mod_guest_bridge.cpp, except two marked PNRT fixes: ScanPattern's cache key and the chunk seam
// counted twice). They only read guest memory (OwnerMemory, HeapLow/HeapHigh, InGameplay)
// and need no bridge; engine_il2cpp.cpp's FindClassSlotByName calls ScanRange and ResolvePoint's
// "pattern" points call ScanPattern, so they are real here rather than nullopt stubs. Upstream
// sync: re-copy the two functions when mod_guest_bridge.cpp changes.

// r146 (05-4): los tres escaneos de patrón comparaban la
// aguja byte a byte en cada posición: datos guest todo
// 'A' y patrón 'A'*4095+'B' (aguja hasta 4096) costaban
// región x aguja en el primer escaneo, sin que la caché
// lo evitara. Buscador común: anclas literales elegidas
// por frecuencia en el propio buffer (la más rara manda;
// en el caso artesanal el byte distinto ni aparece),
// verificación solo de posiciones literales, y respaldo
// bitap (Shift-OR) si el trabajo de verificación supera
// su coste estimado, que acota el peor caso a
// región x aguja/64 operaciones de palabra. Mismo
// veredicto y mismo conteo seen/index que el bucle
// anterior, incluidos inicios limitados por max_starts
// (costuras de chunk) y patrón todo comodines.
std::optional<u64> FindPatternInBuffer(const u8* data, u64 size, u64 max_starts,
                                       const PatternFind& find, u32& seen) {
    const size_t needle = find.bytes.size();
    if (needle == 0 || size < needle || max_starts == 0) {
        return std::nullopt;
    }
    const u64 starts = std::min(max_starts, size - needle + 1);
    std::vector<std::pair<size_t, u8>> literals;
    literals.reserve(needle);
    for (size_t j = 0; j < needle; ++j) {
        if (find.mask[j]) {
            literals.emplace_back(j, find.bytes[j]);
        }
    }
    if (literals.empty()) {
        // Todo comodines: coincide cada inicio.
        if (static_cast<u64>(seen) + starts > find.index) {
            const u64 at = seen >= find.index
                               ? 0
                               : static_cast<u64>(find.index - seen);
            seen = seen == std::numeric_limits<u32>::max() ||
                           find.index == std::numeric_limits<u32>::max()
                       ? std::numeric_limits<u32>::max()
                       : std::max(seen + 1, find.index + 1);
            return at;
        }
        seen += static_cast<u32>(starts);
        return std::nullopt;
    }
    const u32 seen_before = seen;
    const size_t words = (needle + 63) / 64;
    // Frecuencias del buffer para elegir anclas raras.
    std::array<u64, 256> freq{};
    for (u64 i = 0; i < size; ++i) {
        ++freq[data[i]];
    }
    // r182 (05-7): seleccion acotada de las 4 anclas de menor
    // frecuencia (estable en empates: el sort anterior era
    // inestable), sin copiar ni ordenar todos los literales.
    std::vector<std::pair<size_t, u8>> anchors;
    anchors.reserve(std::min<size_t>(literals.size(), 4));
    for (const auto& lit : literals) {
        if (anchors.size() == 4 && freq[lit.second] >= freq[anchors.back().second]) {
            continue;
        }
        size_t at = 0;
        while (at < anchors.size() && freq[anchors[at].second] <= freq[lit.second]) {
            ++at;
        }
        anchors.insert(anchors.begin() + static_cast<std::ptrdiff_t>(at), lit);
        if (anchors.size() > 4) {
            anchors.pop_back();
        }
    }
    const auto [anchor_pos, anchor_byte] = anchors[0];
    u64 verify_work = 0;
    const u64 verify_budget = size * words + size;
    bool over_budget = false;
    // Ocurrencias del byte ancla con memchr.
    const u64 first_at = anchor_pos;
    const u64 last_at = starts - 1 + anchor_pos;
    u64 cursor = first_at;
    while (cursor <= last_at) {
        const void* hit =
            std::memchr(data + cursor, anchor_byte, static_cast<size_t>(last_at - cursor + 1));
        if (hit == nullptr) {
            break;
        }
        const u64 at = static_cast<const u8*>(hit) - data;
        cursor = at + 1;
        const u64 start = at - anchor_pos;
        bool ok = true;
        for (size_t a = 1; a < anchors.size(); ++a) {
            if (data[start + anchors[a].first] != anchors[a].second) {
                ok = false;
                break;
            }
        }
        if (!ok) {
            continue;
        }
        verify_work += literals.size();
        if (verify_work > verify_budget) {
            over_budget = true;
            break;
        }
        for (const auto [pos, byte] : literals) {
            if (data[start + pos] != byte) {
                ok = false;
                break;
            }
        }
        if (ok && seen++ >= find.index) {
            return start;
        }
    }
    if (!over_budget) {
        return std::nullopt;
    }
    // Respaldo bitap: recontar desde el principio del
    // buffer con el seen de entrada.
    seen = seen_before;
    std::vector<u64> masks(256 * words, ~u64{0});
    for (size_t j = 0; j < needle; ++j) {
        if (!find.mask[j]) {
            for (size_t c = 0; c < 256; ++c) {
                masks[c * words + j / 64] &= ~(u64{1} << (j % 64));
            }
        } else {
            masks[find.bytes[j] * words + j / 64] &= ~(u64{1} << (j % 64));
        }
    }
    std::vector<u64> state(words, ~u64{0});
    const size_t match_word = (needle - 1) / 64;
    const u64 match_bit = u64{1} << ((needle - 1) % 64);
    for (u64 i = 0; i < size; ++i) {
        u64 carry = 0;
        const u64* mask = &masks[static_cast<size_t>(data[i]) * words];
        for (size_t w = 0; w < words; ++w) {
            const u64 next_carry = state[w] >> 63;
            state[w] = ((state[w] << 1) | carry) | mask[w];
            carry = next_carry;
        }
        if ((state[match_word] & match_bit) == 0) {
            const u64 start = i + 1 - needle;
            if (start < starts && seen++ >= find.index) {
                return start;
            }
            if (start + 1 >= starts) {
                break;
            }
        }
    }
    return std::nullopt;
}

/// Searches an arbitrary guest range for a pattern. Returns the offset from `base`.
std::optional<u64> ModRuntime::ScanRange(VAddr base, u64 size, const PatternFind& find) const {
    // r89: base + offset below wrapped for a base near 2^64 and scanned a low region as if it
    // were the asked range; an unbounded needle also sized the chunk allocation
    if (!find.Valid() || size == 0 || find.bytes.size() > 4096 ||
        base > std::numeric_limits<u64>::max() - size) {
        return std::nullopt;
    }
    auto& memory = OwnerMemory();
    constexpr u64 ChunkSize = 1024 * 1024;
    const size_t needle = find.bytes.size();
    // r131 (05-9): uninitialized, and no larger than the range --
    // the vector zero-filled 1 MiB on every call, even for a
    // range smaller than one chunk; ReadBlock fills what is read.
    const auto chunk = std::unique_ptr<u8[]>(
        new u8[static_cast<size_t>(std::min<u64>(ChunkSize + needle, size))]);
    u32 seen = 0;
    for (u64 offset = 0; offset + needle <= size; offset += ChunkSize) {
        const u64 span = std::min<u64>(ChunkSize + needle, size - offset);
        if (!AddressIsSane(base + offset, span)) {
            continue;
        }
        memory.ReadBlock(base + offset, chunk.get(), span);
        // Start positions of this chunk only: position ChunkSize is the next chunk's 0 and would
        // be counted twice (PNRT: diverges from Eden, which counts it twice and so can return a
        // boundary match again for index > 0). The overlap bytes still let a seam match be found.
        if (const auto at =
                FindPatternInBuffer(chunk.get(), span, ChunkSize, find, seen)) {
            return offset + *at;
        }
    }
    return std::nullopt;
}

/// Searches the main module for a pattern. Results are cached: a scan reads the whole module.
std::optional<s64> ModRuntime::ScanPattern(const PatternFind& find) const {
    if (!find.Valid() || find.bytes.size() > 4096 || main_region_begin == 0 ||
        main_region_size == 0) { // r89: needle cap, as ScanRange
        return std::nullopt;
    }
    // PNRT: the key holds everything that decides the answer: the cached value has `offset` added
    // and the match picked depends on `mask` and `index`. Eden keys on region + bytes only, so two
    // points sharing bytes got the first one's answer (or its remembered miss).
    std::string key = find.heap ? "H:" : "M:";
    // r141 (05-6): bytes + separador + mask + '#idx#offset'.
    key.reserve(2 + find.bytes.size() + 1 + find.mask.size() + 42);
    key.append(reinterpret_cast<const char*>(find.bytes.data()), find.bytes.size());
    key += '\x01';
    key.append(reinterpret_cast<const char*>(find.mask.data()), find.mask.size());
    key += '#' + std::to_string(find.index) + '#' + std::to_string(find.offset);
    // r129 (05-8): the cache grew without bound for the life of the
    // runtime (a key holds up to 8 KiB of pattern+mask); a reload
    // cleared it, a long session with many distinct patterns did
    // not. Cap it like the map-label cache: past the cap the whole
    // cache goes, correctness is a rescan.
    const auto recordar = [this, &key](s64 valor) {
        if (pattern_cache.size() >= 4096) {
            pattern_cache.clear();
        }
        pattern_cache[key] = valor;
    };
    if (const auto cached = pattern_cache.find(key); cached != pattern_cache.end()) {
        if (cached->second == 0) {
            return std::nullopt; // a remembered miss
        }
        return cached->second;
    }

    auto& memory = OwnerMemory();
    constexpr u64 ChunkSize = 1024 * 1024;
    const size_t needle = find.bytes.size();
    // r130 (05-9): the 1 MiB chunk was allocated (and zero-filled)
    // here, before the heap branch that never reads it -- every
    // heap scan paid it. It is made in the module branch below.
    u32 seen = 0;

    // A signature drawn from live data lives in the heap, not the executable. The heap is also
    // sparse, so it has to be walked a page at a time: asking whether a whole megabyte is mapped
    // fails almost everywhere and silently skips the very memory being searched.
    const VAddr HeapBegin = HeapLow();
    const VAddr HeapEnd = HeapHigh();
    if (find.heap) {
        // Not before there is a game to search. A signature made of live data does not exist
        // during boot, and a miss recorded then would be cached and never retried -- the same
        // mistake as scanning a menu, made permanent.
        if (!InGameplay()) {
            return std::nullopt;
        }
        std::vector<u8> run;
        // r139 (05-4): el run crece página a página hasta el tope
        // de 16 MiB; reservar lo que el heap real puede dar evita
        // copiarlo en cada duplicación.
        run.reserve(static_cast<size_t>(std::min<u64>(HeapEnd - HeapBegin, (16u << 20) + 0x1000)));
        VAddr run_begin = 0;
        const auto search_run = [&]() -> std::optional<s64> {
            if (const auto at = FindPatternInBuffer(
                    run.data(), run.size(), run.size(), find, seen)) {
                return static_cast<s64>(run_begin + *at) + find.offset;
            }
            return std::nullopt;
        };
        for (VAddr page = HeapBegin; page < HeapEnd; page += 0x1000) {
            const u8* const host = memory.GetPointerSilent(page);
            if (host == nullptr) {
                // A gap breaks the run: bytes either side of it are not neighbours.
                if (const auto found = search_run()) {
                    if (*found != 0) recordar(*found); // r89: 0 is the remembered-miss sentinel; caching a real hit at 0 made every later lookup a miss
                    LOG_INFO(Core,
                             "DSMod: pattern ({} bytes, index {}) found in the heap at "
                             "{:016X}",
                             needle, find.index, *found);
                    return *found;
                }
                run.clear();
                continue;
            }
            if (run.empty()) {
                run_begin = page;
            }
            run.insert(run.end(), host, host + 0x1000);
            // Keep runs bounded; carry the tail so a match across the seam is still seen.
            if (run.size() >= (16u << 20)) {
                if (const auto found = search_run()) {
                    if (*found != 0) recordar(*found); // r89: 0 is the remembered-miss sentinel; caching a real hit at 0 made every later lookup a miss
                    LOG_INFO(Core,
                             "DSMod: pattern ({} bytes, index {}) found in the heap at "
                             "{:016X}",
                             needle, find.index, *found);
                    return *found;
                }
                const size_t keep = needle - 1;
                run.erase(run.begin(), run.end() - static_cast<long>(keep));
                run_begin = page + 0x1000 - keep;
            }
        }
        if (const auto found = search_run()) {
            if (*found != 0) recordar(*found); // r89: 0 is the remembered-miss sentinel; caching a real hit at 0 made every later lookup a miss
            LOG_INFO(Core, "DSMod: pattern ({} bytes, index {}) found in the heap at {:016X}",
                     needle, find.index, *found);
            return *found;
        }
        // Remember the miss. Rescanning a gigabyte every frame for something that is not there
        // costs more than the search it is meant to serve.
        recordar(0);
        LOG_WARNING(Core, "DSMod: pattern ({} bytes) not found in the heap", needle);
        return std::nullopt;
    }
    const VAddr scan_begin = main_region_begin;
    const u64 scan_size = main_region_size;
    const auto chunk = std::unique_ptr<u8[]>(
        new u8[static_cast<size_t>(std::min<u64>(ChunkSize + needle, scan_size))]); // r131 (05-9): uninitialized, as ScanRange

    for (u64 base = 0; base + needle <= scan_size; base += ChunkSize) {
        const u64 span = std::min<u64>(ChunkSize + needle, scan_size - base);
        if (!AddressIsSane(scan_begin + base, span)) {
            continue;
        }
        memory.ReadBlock(scan_begin + base, chunk.get(), span);
        { // PNRT: as in ScanRange
            const auto found_at =
                FindPatternInBuffer(chunk.get(), span, ChunkSize, find, seen);
            if (!found_at) {
                continue;
            }
            const u64 i = *found_at;
            // A module match is reported relative to the module, because that is what stays
            // true between runs. A heap match cannot be: it is wherever the allocator put it
            // this time, so it is reported absolute and the caller must not add a base to it.
            const s64 result = find.heap ? static_cast<s64>(scan_begin + base + i) + find.offset
                                         : static_cast<s64>(base + i) + find.offset;
            if (result != 0) recordar(result); // r89: 0 is the miss sentinel, as above
            LOG_INFO(Core, "DSMod: pattern ({} bytes, index {}) found at {}{:X}", needle,
                     find.index, find.heap ? "" : "main+", result);
            return result;
        }
    }
    recordar(0);
    LOG_WARNING(Core, "DSMod: pattern ({} bytes) not found in the main module", needle);
    return std::nullopt;
}

} // namespace Core::Mods
