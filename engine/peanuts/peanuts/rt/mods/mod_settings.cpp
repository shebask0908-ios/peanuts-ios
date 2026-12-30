// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Companion settings page (runtime 17); behaviour in mod_settings.h.

#include "core/mods/mod_settings.h"

#include <algorithm>
#include <format>
#include <limits>
#include <string>
#include <string_view>
#include <unordered_set>
#include <optional> // r127 (06-2): direct, not via transitive headers
#include <ranges>
#include <utility>
#include <vector>
#include <stddef.h> // r130 (06-1): size_t below, not via transitive headers

#include <nlohmann/json.hpp>

#include "common/logging.h"
#include "core/mods/mod_types.h"

namespace Core::Mods {

namespace {
// r116 (05-8): a flag/type from the manifest can be megabytes
// (the manifest itself may be 4 MiB) and was logged whole when
// repeated or mistyped. Log a bounded spelling, as the app's
// textoSeguroAcotado does for package names.
std::string BoundedForLog(std::string_view text) {
    // r120 (05-8): bounded but controls kept -- a flag/type
    // with a newline spoofed log lines, as BoundedTextForLog
    // in mod_manifest (r119) already prevents there.
    constexpr size_t kMax = 80;
    std::string out;
    // r140 (05-2): cota exacta del recorte más el sufijo de bytes.
    out.reserve(std::min(kMax, text.size()) + (text.size() > kMax ? 32 : 0));
    for (const char c : text.substr(0, kMax)) {
        out += (static_cast<unsigned char>(c) < 0x20 || c == 0x7f) ? '?' : c;
    }
    if (text.size() > kMax) {
        out += std::format("... ({} bytes)", text.size());
    }
    return out;
}
// Built-in look, shared with the "update Eden" page (UpdateRequiredManifest).
constexpr u32 SettingsBackground = 0xFF101014u;
constexpr u32 SettingsText = 0xFFE6ECF2u;
constexpr u32 SettingsValue = 0xFFFFC040u;
constexpr u32 SettingsRow = 0xFF1C2230u;
constexpr u32 SettingsAccent = 0xFF3C8CE6u;
constexpr u32 SettingsDefaultW = 1240;
constexpr u32 SettingsDefaultH = 1080;

std::optional<s64> IntOf(const nlohmann::json& v) {
    if (v.is_boolean()) {
        return v.get<bool>() ? 1 : 0;
    }
    // r84: is_number_integer tambien es cierto para unsigned > INT64_MAX (get<s64>
    // envolvia a negativo) y un float enorme/NaN convertido a s64 es UB: se capa
    // en el tipo ancho antes del cast, como ParseBoundedValue de mod_manifest.
    if (v.is_number_unsigned()) {
        const u64 u = v.get<u64>();
        return u > static_cast<u64>(std::numeric_limits<s64>::max())
                   ? std::numeric_limits<s64>::max()
                   : static_cast<s64>(u);
    }
    if (v.is_number_integer()) {
        return v.get<s64>();
    }
    if (v.is_number_float()) {
        const double d = v.get<double>();
        if (d != d) {
            return std::nullopt;
        }
        return static_cast<s64>(std::clamp(d, -9.0e18, 9.0e18));
    }
    return std::nullopt;
}
} // namespace

std::vector<SettingDef> ParseSettings(const nlohmann::json& list) {
    std::vector<SettingDef> out;
    if (!list.is_array()) {
        LOG_WARNING(Core, "DSMod: \"settings\" must be an array of entries");
        return out;
    }
    // Seen flags in a set (r111, 05-6): the any_of over the
    // entries so far made a manifest with tens of thousands of
    // settings quadratic at load, for the same verdict.
    // r179 (05-8): vistas sobre el JSON (vive toda la
    // llamada); copiar cada flag aceptada al conjunto.
    std::unordered_set<std::string_view> seen_flags;
    size_t entry_index = 0;
    // r123 (05-5): choices/flag/label were capped but not how
    // many settings: a 4 MiB manifest of minimal entries made
    // tens of thousands of rows/widgets/actions. Same order of
    // bound as preload (1024); past it, entries are not read.
    constexpr size_t kMaxSettings = 1024;
    // r144 (05-4): the cap counts accepted settings, not
    // warnings -- a manifest of nothing but invalid entries
    // logged once per entry (hundreds of thousands of lines
    // from a 4 MiB manifest) at every load. Same scan, same
    // verdict; only the first warnings are spelled out.
    size_t warnings = 0;
    const auto warn = [&warnings](auto&& emit) {
        if (warnings < 20) {
            emit();
        }
        ++warnings;
    };
    for (const auto& e : list) {
        ++entry_index;
        if (out.size() >= kMaxSettings) {
            LOG_WARNING(Core,
                        "DSMod: \"settings\" passes {} entries, the rest ignored",
                        kMaxSettings);
            break;
        }
        // r156 (05-6): flag/label/type/choices/default se
        // buscaban de dos a cinco veces por entrada
        // (contains + at); un find por clave, mismo veredicto.
        const auto flag_it = e.find("flag");
        if (!e.is_object() || flag_it == e.end() || !flag_it->is_string() ||
            flag_it->get_ref<const std::string&>().empty()) {
            // r115 (05-7): e.dump() wrote the whole entry -- a
            // manifest entry of megabytes, megabytes to the log
            // on every load, and dump() throws on invalid UTF-8
            // (a lone surrogate) uncaught here. Index and type
            // say which entry without its contents.
            warn([&] {
                LOG_WARNING(Core, "DSMod: \"settings\" entry #{} ({}) has no flag", entry_index,
                            e.type_name());
            });
            continue;
        }
        // r124 (05-8): flag/label judged in place, as type
        // was in r123 (05-5) -- both were copied whole first
        // and only then measured against the r122 cap, so a
        // megabyte flag/label rode in only to be refused.
        const std::string& flag = flag_it->get_ref<const std::string&>();
        const auto label_it = e.find("label");
        const std::string* label =
            label_it != e.end() && label_it->is_string()
                ? &label_it->get_ref<const std::string&>()
                : nullptr;
        // r122 (05-2): choices were capped (r116) but flag
        // and label were not -- a megabyte flag rode into
        // the action name, widget ids, bind, persist list
        // and every log line, and a megabyte label into
        // the row text. Same bound as a choice.
        if (flag.size() > 256 || (label != nullptr && label->size() > 256)) {
            warn([&] {
                LOG_WARNING(Core,
                            "DSMod: setting '{}' has a flag or label over 256 bytes, ignored",
                            BoundedForLog(flag));
            });
            continue;
        }
        // Only accepted entries count as seen, as before: a first
        // entry refused for its type does not block a valid second.
        if (seen_flags.contains(flag)) {
            warn([&] {
                LOG_WARNING(Core, "DSMod: \"settings\" lists flag '{}' twice",
                            BoundedForLog(flag)); // r116 (05-8)
            });
            continue;
        }
        SettingDef def;
        def.flag = flag;
        def.label = label != nullptr ? *label : def.flag;
        // r123 (05-5): judged in place -- copying it whole
        // first let a megabyte type ride in only to be refused.
        const auto type_it = e.find("type");
        const std::string_view type =
            type_it != e.end() && type_it->is_string()
                ? std::string_view{type_it->get_ref<const std::string&>()}
                : std::string_view{"toggle"};
        std::vector<std::string> choices;
        // r116 (05-8): choices had no cap -- hundreds of thousands
        // of strings were copied into def.choices and from there
        // into the generated page's value.names. A setting cycles
        // by tapping; past these bounds it is not a setting a
        // player can use, and the entry is refused like one with
        // fewer than two choices.
        constexpr size_t kMaxChoices = 256;
        constexpr size_t kMaxChoiceBytes = 256;
        bool choices_over = false;
        if (const auto choices_it = e.find("choices");
            choices_it != e.end() && choices_it->is_array()) {
            // r194 (05-10): las choices se copiaban (y dump
            // de primitivos) tambien cuando no iban a usarse:
            // tipo desconocido, toggle sin exactamente dos o
            // choice con menos de dos, rechazados/descartados
            // abajo. El veredicto de exceso (que manda en el
            // aviso) sale de escanear sin copiar: solo una
            // cadena puede pasar de 256 bytes (dump de un
            // primitivo y "<choice>" son cortos). Copia solo
            // si la entrada las conserva, mismo rechazo.
            const size_t cuenta = choices_it->size();
            choices_over = cuenta > kMaxChoices;
            for (const auto& c : *choices_it) {
                if (choices_over) {
                    break;
                }
                if (c.is_string() &&
                    c.get_ref<const std::string&>().size() > kMaxChoiceBytes) {
                    choices_over = true;
                }
            }
            const bool seConservan = !choices_over &&
                ((type == "toggle" && cuenta == 2) ||
                 (type == "choice" && cuenta >= 2));
            if (seConservan) {
                choices.reserve(std::min(kMaxChoices, cuenta));
                for (const auto& c : *choices_it) {
                    // r115 (05-7): dump() of a container choice is
                    // unbounded package data (and can throw on
                    // invalid UTF-8, as above); scalars keep their
                    // short spelling, containers a bounded marker.
                    choices.push_back(c.is_string()
                                          ? c.get_ref<const std::string&>()
                                          : c.is_primitive() ? c.dump()
                                                             : std::string{"<choice>"});
                }
            } else if (!choices_over && type == "choice") {
                // El juicio de abajo lee choices.size() para
                // rechazar con menos de dos; sin copiar, el
                // tamano basta (cuenta < 2 aqui).
                choices.resize(cuenta);
            }
        }
        if (choices_over) {
            warn([&] {
                LOG_WARNING(Core,
                            "DSMod: setting '{}' has too many or too long choices (over {} of {} "
                            "bytes), ignored",
                            BoundedForLog(def.flag), kMaxChoices, kMaxChoiceBytes);
            });
            continue;
        }
        if (type == "toggle") {
            def.type = SettingDef::Type::Toggle;
            // Two "choices" rename OFF / ON.
            def.choices = choices.size() == 2 ? std::move(choices)
                                              : std::vector<std::string>{"NO", "SÍ"} // r132 (05-10): interfaz en español;
        } else if (type == "choice") {
            if (choices.size() < 2) {
                warn([&] {
                    LOG_WARNING(Core, "DSMod: setting '{}' needs at least two choices",
                                BoundedForLog(def.flag)); // r116 (05-8)
                });
                continue;
            }
            def.type = SettingDef::Type::Choice;
            def.choices = std::move(choices);
        } else {
            warn([&] {
                LOG_WARNING(Core, "DSMod: setting '{}' has unknown type '{}'",
                            BoundedForLog(def.flag), BoundedForLog(type)); // r116 (05-8)
            });
            continue;
        }
        if (const auto default_it = e.find("default");
            default_it != e.end()) {
            def.default_value = IntOf(*default_it).value_or(0);
        }
        def.default_value =
            std::clamp<s64>(def.default_value, 0, static_cast<s64>(def.choices.size()) - 1);
        seen_flags.insert(flag); // r179 (05-8): vista al JSON, def se mueve a out
        out.push_back(std::move(def));
    }
    if (warnings > 20) { // r144 (05-4)
        LOG_WARNING(Core, "DSMod: \"settings\" had {} more invalid entries, not spelled out",
                    warnings - 20);
    }
    return out;
}

void ApplySettings(const std::vector<SettingDef>& settings, Manifest& manifest) {
    if (settings.empty() || manifest.pages.empty()) {
        return;
    }
    if (std::ranges::any_of(manifest.pages,
                            [](const Page& p) { return p.id == SettingsPageId; })) {
        LOG_WARNING(Core, "DSMod: the package has its own \"@settings\" page; not generating one");
        return;
    }
    // r122 (05-3): the generated actions were written with
    // insert_or_assign over the package's own -- a package
    // action named like a row's (or the back action) was
    // silently replaced, so its widgets cycled a flag or
    // left the page instead of doing what the package said.
    // The back name is the page's own: if the package took
    // it, do not generate the page at all, as with a package
    // "@settings" page above.
    // r166 (05-7): el nombre back se formateaba otra vez para el
    // botón; una vez y se mueve a su on_tap, mismo nombre.
    std::string back_action = std::format("{}back", SettingsActionPrefix);
    if (manifest.actions.contains(back_action)) {
        LOG_WARNING(Core,
                    "DSMod: the package defines the settings back action; not generating "
                    "the settings page");
        return;
    }
    const s32 w = static_cast<s32>(manifest.canvas_w != 0 ? manifest.canvas_w : SettingsDefaultW);
    const s32 h = static_cast<s32>(manifest.canvas_h != 0 ? manifest.canvas_h : SettingsDefaultH);
    const s32 margin = std::max(16, w / 20);
    const s32 title_h = std::max(64, h / 9);
    const s32 title_scale = std::max(4, h / 90);
    const s32 band_h = std::max(4, h / 180);
    const s32 gap = std::max(8, h / 90);

    Page page;
    // r180 (05-6): la reserva contaba fila+valor por
    // setting aunque back/tomados no dibujan fila; va
    // tras contar las dibujadas, abajo.
    page.id = std::string{SettingsPageId};
    page.title = "AJUSTES"; // r132 (05-10)
    page.no_auto_leave = true; // a page bind never pulls the player out of their settings

    Widget back;
    back.type = WidgetType::Rect;
    back.id = "@settings.bg";
    back.rect = {0, 0, w, h};
    back.bg = SettingsBackground;
    back.color = 0;
    page.widgets.push_back(std::move(back));

    Widget back_button;
    back_button.type = WidgetType::Button;
    back_button.id = "@settings.back";
    back_button.rect = {margin, margin, std::max(160, w / 5), title_h};
    back_button.pill = true;
    back_button.bg = SettingsRow;
    back_button.color = SettingsText;
    back_button.align = 1;
    back_button.text = "< VOLVER"; // r132 (05-10)
    back_button.text_scale = std::max(3, title_h / 20);
    back_button.on_tap = std::move(back_action); // r166 (05-7)
    page.widgets.push_back(std::move(back_button));

    Widget title;
    title.type = WidgetType::Label;
    title.id = "@settings.title";
    title.rect = {w / 2, margin + (title_h - title_scale * 5) / 2, 0, 0};
    title.align = 1;
    title.text = "AJUSTES"; // r132 (05-10)
    title.text_scale = title_scale;
    title.color = SettingsText;
    page.widgets.push_back(std::move(title));

    const s32 band_y = margin + title_h + margin / 2;
    Widget band;
    band.type = WidgetType::Rect;
    band.id = "@settings.band";
    band.rect = {0, band_y, w, band_h};
    band.bg = SettingsAccent;
    band.color = 0;
    page.widgets.push_back(std::move(band));

    // Big rows: up to an eighth of the canvas each, shrunk to fit every entry.
    const s32 rows_y = band_y + band_h + margin / 2;
    // r151 (05-10): each row's action name was formatted three
    // times (count, package-action check, the row itself),
    // 1024 settings with 256-byte flags at load. Format once.
    std::vector<std::string> action_names;
    action_names.reserve(std::min<size_t>(settings.size(), 256)); // r181 (05-7)
    for (const SettingDef& d : settings) {
        // r181 (05-7): «back» no dibuja fila y su nombre
        // no se usa; hueco vacio sin formatear.
        action_names.push_back(d.flag == "back"
                                   ? std::string{}
                                   : std::format("{}{}", SettingsActionPrefix, d.flag));
    }
    // Rows actually drawn (r111, 05-2): a "back" setting gets none.
    // r166 (05-6): contains(action_name) se sondaba otra vez en
    // el bucle de filas por setting; veredicto una vez.
    std::vector<char> action_taken;
    action_taken.reserve(std::min<size_t>(settings.size(), 256)); // r181 (05-7)
    s32 drawn = 0;
    for (size_t i = 0; i < settings.size(); ++i) {
        // r181 (05-7): el hueco de «back» no se sonda.
        const bool taken = settings[i].flag != "back" &&
                           manifest.actions.contains(action_names[i]);
        action_taken.push_back(taken ? 1 : 0);
        if (settings[i].flag != "back" && !taken) {
            ++drawn;
        }
    }
    page.widgets.reserve(4 + static_cast<size_t>(drawn) * 2); // r180 (05-6)
    const s32 count = std::max<s32>(1, drawn);
    // r226 (05-3): con un canvas de menos de 8 de alto
    // h/8 era 0 y todas las filas caian en la misma y.
    const s32 pitch =
        std::max(1, std::min(h / 8, std::max(1, (h - margin - rows_y) / count)));
    const s32 row_h = std::max(1, pitch - gap);
    const s32 row_scale = std::clamp(h / 150, 1, std::max(1, (row_h - 8) / 5));
    const s32 inset = std::max(0, (row_h - row_scale * 5) / 2);
    // Persisted names already there, in a set (r111, 05-6): the
    // find over persist_flags per setting was quadratic too.
    // r152 (05-7): the reserve ran after the set was already
    // built from persist_flags, so building it rehashed as it
    // grew; reserve first, then insert the same names.
    // r179 (05-8): vistas, sin copiar las persist_flags
    // (hasta 4.096) al conjunto; la reserva de capacidad
    // impide que push_back invalide las vistas y las de
    // settings viven toda la llamada.
    manifest.persist_flags.reserve(manifest.persist_flags.size() + settings.size());
    std::unordered_set<std::string_view> persisted;
    // r141 (05-2): a lo sumo un nombre nuevo por setting.
    persisted.reserve(manifest.persist_flags.size() + settings.size());
    persisted.insert(manifest.persist_flags.begin(), manifest.persist_flags.end());
    s32 row_index = 0;
    size_t setting_index = 0;
    for (const SettingDef& def : settings) {
        const std::string& action_name = action_names[setting_index++];
        // Seed the flag and persist it, "back" included.
        manifest.flag_defaults.try_emplace(def.flag, def.default_value);
        if (persisted.insert(def.flag).second) {
            manifest.persist_flags.push_back(def.flag);
        }
        // A setting named "back" (r111, 05-2): its row action is
        // the leave action's name, and the leave action written
        // after the rows replaced it, so tapping that row left
        // the page instead of cycling the flag. No row for it.
        if (def.flag == "back") {
            LOG_WARNING(Core, "DSMod: setting 'back' has no row: its action is the settings page's own back action");
            continue;
        }
        // r122 (05-3): a row whose action name the package
        // already defines gets no row (its flag still seeds
        // and persists above, as "back" does).
        if (action_taken[setting_index - 1] != 0) { // r166 (05-6)
            LOG_WARNING(Core,
                        "DSMod: setting '{}' has no row: the package defines its action",
                        BoundedForLog(def.flag));
            continue;
        }
        const s32 y = rows_y + row_index++ * pitch;
        const std::string& action = action_name;

        Widget row;
        row.type = WidgetType::Button;
        row.id = std::format("@settings.row.{}", def.flag);
        row.rect = {margin, y, w - 2 * margin, row_h};
        row.bg = SettingsRow;
        row.color = SettingsText;
        row.text = def.label;
        row.text_scale = row_scale;
        row.text_inset = inset;
        row.on_tap = action;
        page.widgets.push_back(std::move(row));

        Widget value;
        value.type = WidgetType::Value;
        value.id = std::format("@settings.value.{}", def.flag);
        value.rect = {w - margin - std::max(inset, 12), y + inset, 0, 0};
        value.align = 2;
        value.bind = "@flag:" + def.flag;
        value.names = def.choices;
        value.text_scale = row_scale;
        value.color = SettingsValue;
        page.widgets.push_back(std::move(value));

        Action next;
        next.kind = ActionKind::Flag;
        next.name = action;
        next.flag = def.flag;
        next.cycle = static_cast<s64>(def.choices.size());
        manifest.actions.insert_or_assign(action, std::move(next));
    }

    Action leave;
    leave.kind = ActionKind::Page;
    leave.name = std::format("{}back", SettingsActionPrefix);
    leave.page = std::string{SettingsBackPageId};
    manifest.actions.insert_or_assign(leave.name, std::move(leave));

    manifest.pages.push_back(std::move(page));
}

std::optional<size_t> ResolvePageTarget(const std::vector<Page>& pages, std::string_view target,
                                        size_t current, size_t& settings_return) {
    if (target == SettingsBackPageId) {
        if (pages.empty()) {
            return std::nullopt;
        }
        return settings_return < pages.size() ? settings_return : 0;
    }
    for (size_t i = 0; i < pages.size(); ++i) {
        if (pages[i].id == target) {
            if (pages[i].id == SettingsPageId && i != current) {
                settings_return = current;
            }
            return i;
        }
    }
    return std::nullopt;
}

} // namespace Core::Mods
