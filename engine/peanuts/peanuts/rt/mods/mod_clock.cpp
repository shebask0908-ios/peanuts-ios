// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Runtime 16 clock and timer points (mod_clock.h). Called from ModRuntime::Tick on the tick thread.

#include "core/mods/mod_clock.h"

#include <algorithm>
#include <chrono>
#include <ctime>
#include <optional> // r126 (05-10): std::optional/nullopt below
#include <time.h> // r126 (05-10): gmtime_r/localtime_r are POSIX, not <ctime>
#include <string_view>
#include <vector>

#include <nlohmann/json.hpp>
#include <string> // r131 (05-7): std::string below, not via transitive headers
#include <stddef.h> // r215 (05-1): size_t sin calificar abajo, no de rebote por cabeceras locales

namespace Core::Mods {

namespace {
ClockReading FromTm(s64 epoch, const std::tm& tm) {
    ClockReading r;
    r.epoch = epoch;
    r.year = tm.tm_year + 1900;
    r.month = tm.tm_mon + 1;
    r.day = tm.tm_mday;
    r.hour = tm.tm_hour;
    r.minute = tm.tm_min;
    r.second = tm.tm_sec;
    r.wday = tm.tm_wday;
    return r;
}

s64 SystemEpoch() {
    // r235 (05-1): duration_cast trunca hacia cero; con el
    // reloj antes de 1970, -0,5 s daba epoch 0 y el desglose
    // decia 1970-01-01 00:00:00 en vez de 1969-12-31 23:59:59.
    // Suelo, como getEpochSecond del original.
    const auto ahora = std::chrono::system_clock::now().time_since_epoch();
    const auto segundos =
        std::chrono::duration_cast<std::chrono::seconds>(ahora);
    return segundos.count() - (ahora < segundos ? 1 : 0);
}
} // namespace

ClockReading UtcClockReading(s64 epoch) {
    const auto t = static_cast<std::time_t>(epoch);
    std::tm tm{};
#ifdef _WIN32
    if (gmtime_s(&tm, &t) != 0) {
        return ClockReading{.epoch = epoch};
    }
#else
    if (gmtime_r(&t, &tm) == nullptr) {
        return ClockReading{.epoch = epoch};
    }
#endif
    return FromTm(epoch, tm);
}

ClockReading LocalClockReading(s64 epoch) {
    const auto t = static_cast<std::time_t>(epoch);
    std::tm tm{};
#ifdef _WIN32
    if (localtime_s(&tm, &t) != 0) {
        return UtcClockReading(epoch);
    }
#else
    if (localtime_r(&t, &tm) == nullptr) {
        return UtcClockReading(epoch);
    }
#endif
    return FromTm(epoch, tm);
}

bool JsonReferencesClockKeys(const nlohmann::json& json) {
    /* r161 (05-9): dos find recorrían cada cadena y
     * clave del manifiesto entero; una pasada de
     * «@» en «@» juzga los dos prefijos, mismo
     * veredicto. */
    const auto names_clock = [](std::string_view text) {
        for (size_t at = text.find('@'); at != std::string_view::npos;
             at = text.find('@', at + 1)) {
            // r163 (05-6): los dos prefijos se probaban
            // enteros por «@»; la segunda letra (c/g)
            // deja un solo candidato, mismo veredicto.
            if (at + 1 < text.size() &&
                ((text[at + 1] == 'c' && text.substr(at, 7) == "@clock.") ||
                 (text[at + 1] == 'g' && text.substr(at, 6) == "@game."))) {
                return true;
            }
        }
        return false;
    };
    // r112 (05-10): recursion depth was the manifest's nesting;
    // a deeply nested data file overflowed the stack here even
    // where the parser had survived it. Walk with a heap stack.
    std::vector<const nlohmann::json*> stack{&json};
    while (!stack.empty()) {
        const nlohmann::json& at = *stack.back();
        stack.pop_back();
        if (at.is_string()) {
            if (names_clock(at.get_ref<const std::string&>())) {
                return true;
            }
        } else if (at.is_object()) {
            // r139 (05-1): un hijo por entrada, sin duplicar la pila.
            stack.reserve(stack.size() + at.size());
            for (const auto& [key, value] : at.items()) {
                if ((key.size() == 9 && key == "countdown") || names_clock(key)) { // r163 (05-6)
                    return true;
                }
                stack.push_back(&value);
            }
        } else if (at.is_array()) {
            stack.reserve(stack.size() + at.size()); // r139 (05-1)
            for (const auto& value : at) {
                stack.push_back(&value);
            }
        }
    }
    return false;
}

bool IsClockKey(const std::string& name) {
    // r163 (05-5): dos starts_with por nombre en vivo;
    // la segunda letra (c/g) deja un solo prefijo.
    if (name.size() < 2 || name[0] != '@') {
        return false;
    }
    return name[1] == 'c' ? name.starts_with("@clock.")
           : name[1] == 'g' ? name.starts_with("@game.")
                            : false;
}

std::optional<f64> EvaluateCountdown(const DerivedPoint& d, const ExprLookup& lookup) {
    const auto target = d.countdown_target.is_const
                            ? std::optional<f64>(d.countdown_target.const_value)
                            : (d.countdown_target.name.empty() || !lookup
                                   ? std::nullopt
                                   : lookup(d.countdown_target.name));
    const auto now = d.countdown_now.empty() || !lookup ? std::nullopt : lookup(d.countdown_now);
    if (!target || !now) {
        return std::nullopt;
    }
    // r84: NaN salia como 0 (std::max(0, NaN) = 0, "cuenta acabada") y un
    // objetivo inf daba inf, que el formato de texto luego imprimia tal cual
    const f64 left = *target - *now;
    if (left != left) {
        return std::nullopt;
    }
    return std::max(0.0, std::min(left, 9.0e18));
}

void ClockPublisher::Publish(StateSnapshot& snapshot) {
    const s64 epoch = source.epoch_now ? source.epoch_now() : SystemEpoch();
    if (!cached_epoch || *cached_epoch != epoch) {
        cached = source.breakdown ? source.breakdown(epoch) : LocalClockReading(epoch);
        cached.epoch = epoch;
        cached_epoch = epoch;
        ++breakdowns;
    }
    snapshot.ints[ClockKeys::Hour] = cached.hour;
    snapshot.ints[ClockKeys::Minute] = cached.minute;
    snapshot.ints[ClockKeys::Second] = cached.second;
    snapshot.ints[ClockKeys::Day] = cached.day;
    snapshot.ints[ClockKeys::Month] = cached.month;
    snapshot.ints[ClockKeys::Year] = cached.year;
    snapshot.ints[ClockKeys::Wday] = cached.wday;
    snapshot.ints[ClockKeys::Epoch] = cached.epoch;
    snapshot.ints[ClockKeys::GameSeconds] = source.game_seconds ? source.game_seconds() : 0;
}

} // namespace Core::Mods
