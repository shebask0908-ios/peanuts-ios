// SPDX-FileCopyrightText: Copyright 2026 igawa6
// SPDX-License-Identifier: GPL-3.0-or-later

// Runtime 21 device and emulator values (mod_host_values.h). Called from ModRuntime::Tick and the
// module host's get_i64 / get_f64 on the tick thread.

#include "core/mods/mod_host_values.h"

#include <algorithm>
#include <charconv>
#include <chrono>
#include <cmath>
#include <string>
#include <vector>
#include <optional> // r127 (06-6): direct, not via transitive headers
#include <string_view>
#include <system_error>
#include <utility>
#include <stddef.h> // r215 (05-1): size_t sin calificar abajo, no de rebote por cabeceras locales

#include <nlohmann/json.hpp>

#include "common/device_power_state.h"
#include "common/dsmod_dev_tools.h"

namespace Core::Mods {

namespace {
s64 SteadyNowNs() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

s64 Rounded(f64 value) {
    if (value != value) { // r39: std::clamp passes NaN through and llround(NaN) is UB
        return 0;
    }
    return static_cast<s64>(std::llround(std::clamp(value, -9.2e18, 9.2e18)));
}

std::string_view Trim(std::string_view text) {
    while (!text.empty() && (text.front() == ' ' || text.front() == '\t')) {
        text.remove_prefix(1);
    }
    while (!text.empty() && (text.back() == ' ' || text.back() == '\t')) {
        text.remove_suffix(1);
    }
    return text;
}

std::optional<s64> ParseInt(std::string_view text) {
    text = Trim(text);
    s64 value{};
    const auto [end, ec] = std::from_chars(text.data(), text.data() + text.size(), value);
    if (ec != std::errc{} || end != text.data() + text.size()) {
        return std::nullopt;
    }
    return value;
}
} // namespace

std::optional<PowerReading> ParseFakeBattery(std::string_view text) {
    text = Trim(text);
    if (text == "none") {
        return PowerReading{};
    }
    const auto comma = text.find(',');
    const auto pct = ParseInt(text.substr(0, comma));
    if (!pct) {
        return std::nullopt;
    }
    bool charging = false;
    if (comma != std::string_view::npos) {
        const auto flag = ParseInt(text.substr(comma + 1));
        if (!flag || (*flag != 0 && *flag != 1)) {
            return std::nullopt;
        }
        charging = *flag == 1;
    }
    if (*pct < 0) {
        return PowerReading{};
    }
    return PowerReading{
        .present = true, .pct = static_cast<s32>(std::min<s64>(*pct, 100)), .charging = charging};
}

PowerReading ReadDevicePower() {
    if (const char* const fake = Common::DSMod::DevEnvironment("EDEN_DSMOD_FAKE_BATTERY")) {
        if (const auto reading = ParseFakeBattery(fake)) {
            return *reading;
        }
    }
    const Common::PowerStatus status = Common::GetPowerStatus();
    if (!status.has_battery || status.percentage < 0) {
        return PowerReading{};
    }
    return PowerReading{
        .present = true, .pct = std::clamp(status.percentage, 0, 100), .charging = status.charging};
}

void HostValues::SetSource(HostValueSource source_) {
    source = std::move(source_);
    last_update_ns.reset();
    last_power_ns.reset();
    baseline.reset();
    // r112 (05-7): values from the previous source stayed
    // published when the new one has no perf/screen/power yet.
    have_power = have_perf = have_frametime = have_screen = false;
    power = PowerReading{};
    fps = speed_pct = frametime_ms = 0;
    screen_w = screen_h = 0;
    orientation_text.clear();
    mode_text.clear();
}

void HostValues::Rebaseline(s64 now) {
    baseline.reset();
    if (source.perf) {
        if (const auto sample = source.perf()) {
            baseline = Baseline{now, *sample};
        }
    }
}

void HostValues::Update() {
    const s64 now = source.now_ns ? source.now_ns() : SteadyNowNs();
    if (!last_power_ns || now - *last_power_ns >= PowerIntervalNs || now < *last_power_ns) {
        power = source.power ? source.power() : ReadDevicePower();
        if (!power.present) {
            power = PowerReading{};
        }
        have_power = true;
        last_power_ns = now;
        ++power_reads;
    }
    if (source.screen) {
        // Runtime 25: plain atomic reads already done elsewhere every tick (panel_w/panel_h in
        // PublishUi) -- no interval to throttle, unlike the battery/perf reads above.
        const ScreenPane pane = source.screen();
        // r117 (05-7): before the pane is laid out its size is
        // 0x0, and 0 >= 0 published "landscape" with pane_w/h 0
        // as if measured. No size yet is no screen values, as
        // a lost perf sample unpublishes its own (r115, 05-4).
        if (pane.width == 0 || pane.height == 0) {
            have_screen = false;
            screen_w = screen_h = 0;
            // r192 (05-7): clear/asignacion de los textos
            // en cada tick aunque no cambiaran; solo al
            // cambiar, mismos valores publicados.
            if (!orientation_text.empty()) {
                orientation_text.clear();
            }
            if (!mode_text.empty()) {
                mode_text.clear();
            }
        } else {
            screen_w = pane.width;
            screen_h = pane.height;
            const std::string_view orientation =
                pane.width >= pane.height ? "landscape" : "portrait";
            if (orientation_text != orientation) {
                orientation_text = orientation;
            }
            const std::string_view mode =
                pane.simulated ? "simulated" : "physical";
            if (mode_text != mode) {
                mode_text = mode;
            }
            have_screen = true;
        }
    }
    if (!source.perf) {
        last_update_ns = now;
        return;
    }
    // The tick stopped (emulation paused, second screen hidden): the interval since the baseline
    // is not representative, start a new one.
    const bool gap = last_update_ns && (now - *last_update_ns > PerfGapNs || now < *last_update_ns);
    last_update_ns = now;
    if (!baseline || gap) {
        // r115 (05-4): a gap (pause/hidden) or a lost baseline
        // left the last fps/speed/frametime published with no
        // expiry, as r112 (05-7) fixed for a new source.
        have_perf = have_frametime = false;
        Rebaseline(now);
        return;
    }
    const s64 wall_ns = now - baseline->wall_ns;
    if (wall_ns < PerfIntervalNs) {
        return;
    }
    const auto sample = source.perf();
    if (!sample) {
        baseline.reset();
        have_perf = have_frametime = false; // r115 (05-4): the sample is gone, so are its values
        return;
    }
    const PerfSample& base = baseline->sample;
    if (wall_ns > PerfGapNs || sample->game_frames < base.game_frames ||
        sample->system_frames < base.system_frames || sample->frametime_ns < base.frametime_ns ||
        sample->emulated_us < base.emulated_us) {
        baseline = Baseline{now, *sample}; // a new PerfStats, or a stall
        have_perf = have_frametime = false; // r115 (05-4): not the last values past the jump
        return;
    }
    const f64 wall_s = static_cast<f64>(wall_ns) / 1e9;
    fps = static_cast<f64>(sample->game_frames - base.game_frames) / wall_s;
    speed_pct = static_cast<f64>(sample->emulated_us - base.emulated_us) / 1e6 / wall_s * 100.0;
    if (const u64 frames = sample->system_frames - base.system_frames; frames != 0) {
        frametime_ms = static_cast<f64>(sample->frametime_ns - base.frametime_ns) /
                       static_cast<f64>(frames) / 1e6;
        have_frametime = true;
    } else {
        // r115 (05-4): this interval measured no system frame;
        // the old frametime must not ride beside the new fps.
        have_frametime = false;
    }
    have_perf = true;
    baseline = Baseline{now, *sample};
}

void HostValues::Publish(StateSnapshot& snapshot) const {
    if (have_power) {
        snapshot.ints[HostKeys::BatteryPresent] = power.present ? 1 : 0;
        snapshot.ints[HostKeys::BatteryPct] = power.pct;
        snapshot.ints[HostKeys::Charging] = power.charging ? 1 : 0;
    }
    if (have_perf) {
        snapshot.floats[HostKeys::Fps] = fps;
        snapshot.ints[HostKeys::Fps] = Rounded(fps);
        snapshot.floats[HostKeys::SpeedPct] = speed_pct;
        snapshot.ints[HostKeys::SpeedPct] = Rounded(speed_pct);
    }
    if (have_frametime) {
        snapshot.floats[HostKeys::FrametimeMs] = frametime_ms;
        snapshot.ints[HostKeys::FrametimeMs] = Rounded(frametime_ms);
        snapshot.ints[HostKeys::FrametimeX10] = Rounded(frametime_ms * 10.0);
    }
    if (have_screen) {
        snapshot.ints[HostKeys::PaneW] = static_cast<s64>(screen_w);
        snapshot.ints[HostKeys::PaneH] = static_cast<s64>(screen_h);
        snapshot.texts[HostKeys::Orientation] = orientation_text;
        snapshot.texts[HostKeys::Mode] = mode_text;
    }
}

std::optional<s64> HostValues::GetI64(std::string_view name) const {
    if (have_power) {
        if (name == HostKeys::BatteryPresent) {
            return power.present ? 1 : 0;
        }
        if (name == HostKeys::BatteryPct) {
            return power.pct;
        }
        if (name == HostKeys::Charging) {
            return power.charging ? 1 : 0;
        }
    }
    if (have_perf) {
        if (name == HostKeys::Fps) {
            return Rounded(fps);
        }
        if (name == HostKeys::SpeedPct) {
            return Rounded(speed_pct);
        }
    }
    if (have_frametime) {
        if (name == HostKeys::FrametimeMs) {
            return Rounded(frametime_ms);
        }
        if (name == HostKeys::FrametimeX10) {
            return Rounded(frametime_ms * 10.0);
        }
    }
    if (have_screen) {
        if (name == HostKeys::PaneW) {
            return static_cast<s64>(screen_w);
        }
        if (name == HostKeys::PaneH) {
            return static_cast<s64>(screen_h);
        }
    }
    return std::nullopt;
}

std::optional<std::string_view> HostValues::GetText(std::string_view name) const {
    if (!have_screen) {
        return std::nullopt;
    }
    if (name == HostKeys::Orientation) {
        return std::string_view{orientation_text};
    }
    if (name == HostKeys::Mode) {
        return std::string_view{mode_text};
    }
    return std::nullopt;
}

std::optional<f64> HostValues::GetF64(std::string_view name) const {
    if (have_perf) {
        if (name == HostKeys::Fps) {
            return fps;
        }
        if (name == HostKeys::SpeedPct) {
            return speed_pct;
        }
    }
    if (have_frametime && name == HostKeys::FrametimeMs) {
        return frametime_ms;
    }
    // The integer keys read as numbers too (the snapshot's derived lookup does the same).
    if (const auto value = GetI64(name)) {
        return static_cast<f64>(*value);
    }
    return std::nullopt;
}

bool IsHostValueKey(std::string_view name) {
    // r162 (05-2): los tres prefijos se probaban en orden
    // por nombre; la segunda letra decide cuál puede casar
    // (d/p/s), mismo veredicto.
    if (name.size() < 2 || name[0] != '@') {
        return false;
    }
    switch (name[1]) {
    case 'd':
        return name.starts_with("@device.");
    case 'p':
        return name.starts_with("@perf.");
    case 's':
        return name.starts_with("@screen.");
    default:
        return false;
    }
}

bool JsonReferencesHostKeys(const nlohmann::json& json) {
    const auto names_host = [](std::string_view text) {
        // r162 (05-1): tres find recorrían cada cadena del
        // manifiesto entera; una pasada de @ en @ juzga el
        // único prefijo que la segunda letra permite.
        for (size_t at = text.find('@'); at != std::string_view::npos;
             at = text.find('@', at + 1)) {
            if (at + 1 >= text.size()) {
                break;
            }
            const std::string_view rest = text.substr(at);
            switch (text[at + 1]) {
            case 'd':
                if (rest.starts_with("@device.")) {
                    return true;
                }
                break;
            case 'p':
                if (rest.starts_with("@perf.")) {
                    return true;
                }
                break;
            case 's':
                if (rest.starts_with("@screen.")) {
                    return true;
                }
                break;
            default:
                break;
            }
        }
        return false;
    };
    // r112 (05-10): as JsonReferencesClockKeys, heap stack.
    std::vector<const nlohmann::json*> stack{&json};
    while (!stack.empty()) {
        const nlohmann::json& at = *stack.back();
        stack.pop_back();
        if (at.is_string()) {
            if (names_host(at.get_ref<const std::string&>())) {
                return true;
            }
        } else if (at.is_object()) {
            // r139 (05-1): un hijo por entrada, sin duplicar la pila.
            stack.reserve(stack.size() + at.size());
            for (const auto& [key, value] : at.items()) {
                if (names_host(key)) {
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

} // namespace Core::Mods
