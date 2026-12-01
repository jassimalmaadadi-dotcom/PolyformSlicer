#pragma once

// Bambu Studio's rules for dependent print settings, evaluated on a full
// configuration: which settings are hidden (the desktop's toggle_line), which
// are shown but not editable (toggle_field), and which setting controls which.
// The rules themselves are the desktop's own code, transcribed for the pinned
// source by scripts/generate-setting-rules.py into generated/SettingRules.inc.

#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include <nlohmann/json.hpp>

#include "libslic3r/PrintConfig.hpp"

namespace Studio {
namespace setting_rules_detail {
using namespace Slic3r;

// The desktop calls toggle_line/toggle_field many times; the last call for a
// setting wins, exactly as the last call leaves the desktop's row.
struct StudioSettingRuleRecorder {
    std::string printer_model;
    bool wrapping_detection_supported = false;
    // The app's catalog holds Bambu Lab printers only (resources/profiles/BBL).
    bool is_bbl_printer = true;
    std::map<std::string, bool> lines, fields;
    void line(const std::string &key, bool shown, int = -1) { lines[key] = shown; }
    void field(const std::string &key, bool enabled, int = -1) { fields[key] = enabled; }
};

#include "generated/SettingRules.inc"

struct State {
    std::map<std::string, bool> lines, fields;
};

inline State evaluate(DynamicPrintConfig &config, int variant, bool global, bool wrapping_supported) {
    StudioSettingRuleRecorder recorder;
    if (const auto *model = config.option<ConfigOptionString>("printer_model")) recorder.printer_model = model->value;
    recorder.wrapping_detection_supported = wrapping_supported;
    studio_toggle_print_fff_options(&config, variant, global, recorder);
    return {std::move(recorder.lines), std::move(recorder.fields)};
}

// The values worth trying for one setting to learn what it controls.
inline std::vector<std::unique_ptr<ConfigOption>> alternatives(const DynamicPrintConfig &config, const std::string &key, std::size_t variant) {
    std::vector<std::unique_ptr<ConfigOption>> values;
    const ConfigOption *current = config.option(key);
    const ConfigOptionDef *definition = config.def()->get(key);
    if (!current || !definition) return values;
    auto with = [&](auto &&change) {
        std::unique_ptr<ConfigOption> copy(current->clone());
        change(*copy);
        values.push_back(std::move(copy));
    };
    switch (current->type()) {
    case coBool:
        with([](ConfigOption &o) { static_cast<ConfigOptionBool &>(o).value = !static_cast<ConfigOptionBool &>(o).value; });
        break;
    case coEnum:
        if (definition->enum_keys_map)
            for (const auto &entry : *definition->enum_keys_map)
                if (entry.second != current->getInt()) with([&](ConfigOption &o) { o.setInt(entry.second); });
        break;
    case coInt:
        for (int value : {0, 1})
            if (value != current->getInt()) with([&](ConfigOption &o) { o.setInt(value); });
        break;
    case coFloat:
    case coPercent:
        for (double value : {0., 1.})
            if (value != current->getFloat()) with([&](ConfigOption &o) { static_cast<ConfigOptionFloat &>(o).value = value; });
        break;
    case coFloatOrPercent:
        for (double value : {0., 1.})
            if (value != current->getFloat()) with([&](ConfigOption &o) { static_cast<ConfigOptionFloatOrPercent &>(o).value = value; });
        break;
    case coBools:
        if (const auto *list = dynamic_cast<const ConfigOptionBools *>(current); list && variant < list->values.size())
            with([&](ConfigOption &o) { auto &v = static_cast<ConfigOptionBools &>(o).values[variant]; v = v ? 0 : 1; });
        break;
    case coFloats:
        if (const auto *list = dynamic_cast<const ConfigOptionFloats *>(current); list && variant < list->values.size())
            for (double value : {0., 1.})
                if (value != list->values[variant]) with([&](ConfigOption &o) { static_cast<ConfigOptionFloats &>(o).values[variant] = value; });
        break;
    default:
        break;
    }
    return values;
}
} // namespace setting_rules_detail

// {"available": true, "hidden": [...], "disabled": [...], "controls": {"parent": ["child", ...]}}
// `controls` is filled only when `relations` is set: it tries each setting's
// other values and records which rows the rules then show, hide, enable or disable.
inline nlohmann::json setting_rules(const Slic3r::DynamicPrintConfig &effective, int variant, bool global,
                                    bool wrapping_supported, bool relations) {
    using namespace setting_rules_detail;
    using nlohmann::json;
    json result = {{"available", false}, {"hidden", json::array()}, {"disabled", json::array()}, {"controls", json::object()}};
    json missing = json::array();
    for (const char *key : studio_setting_rule_inputs)
        if (!effective.has(key) && std::string(key) != "periodic_modifier") missing.push_back(key);
    if (!missing.empty() || variant < 0) {
        result["missing_inputs"] = std::move(missing);
        return result;
    }
    Slic3r::DynamicPrintConfig scratch = effective;
    const State baseline = evaluate(scratch, variant, global, wrapping_supported);
    for (const auto &[key, shown] : baseline.lines)
        if (!shown) result["hidden"].push_back(key);
    for (const auto &[key, enabled] : baseline.fields) {
        const auto line = baseline.lines.find(key);
        if (!enabled && (line == baseline.lines.end() || line->second)) result["disabled"].push_back(key);
    }
    result["available"] = true;
    if (!relations) return result;
    for (const std::string &key : scratch.keys()) {
        auto values = alternatives(scratch, key, std::size_t(variant));
        if (values.empty()) continue;
        std::unique_ptr<Slic3r::ConfigOption> original(scratch.option(key)->clone());
        std::set<std::string> dependents;
        for (auto &value : values) {
            scratch.set_key_value(key, value.release());
            const State changed = evaluate(scratch, variant, global, wrapping_supported);
            for (const auto &[name, shown] : changed.lines) {
                const auto before = baseline.lines.find(name);
                if (name != key && (before == baseline.lines.end() || before->second != shown)) dependents.insert(name);
            }
            for (const auto &[name, enabled] : changed.fields) {
                const auto before = baseline.fields.find(name);
                if (name != key && (before == baseline.fields.end() || before->second != enabled)) dependents.insert(name);
            }
        }
        scratch.set_key_value(key, original.release());
        if (!dependents.empty()) result["controls"][key] = dependents;
    }
    return result;
}

} // namespace Studio
