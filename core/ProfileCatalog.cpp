#include "ProfileCatalog.hpp"
#include "FilamentDeviceRows.hpp"
#include "PresetDiff.hpp"

#include <libslic3r/PresetBundle.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/libslic3r.h>
#include <libslic3r/Utils.hpp>
#include <libslic3r/LocalesUtils.hpp>
#include <libslic3r/ColorDecomposeRecipe.hpp>
#include <cctype>
#include <libslic3r/miniz_extension.hpp>
#include <algorithm>
#include <cmath>
#include <filesystem>
#include <ctime>
#include <fstream>
#include <limits>
#include <map>
#include <mutex>
#include <numeric>
#include <sstream>
#include <set>
#include <stdexcept>

namespace Studio {
namespace {
using namespace Slic3r;
using json = nlohmann::json;
constexpr const char* kSourceRevision = "56a57d00a591360cf41bf21383915ee5bf357be5";

[[noreturn]] void invalid(const std::string& message) { throw std::invalid_argument("ProfileCatalog: " + message); }

const Preset& require_preset(const PresetCollection& collection, const std::string& name) {
    const auto* preset = collection.find_preset(name, false);
    if (!preset || preset->is_default) invalid("missing bundled preset: " + name);
    return *preset;
}

std::size_t extent(const DynamicPrintConfig& config, const std::string& key) {
    const auto* option = config.option(key);
    if (!option || !option->is_vector()) invalid("missing vector: " + key);
    return static_cast<const ConfigOptionVectorBase*>(option)->size();
}

void require_extent(const DynamicPrintConfig& config, const std::string& key, std::size_t size,
                    const std::string& domain) {
    const auto actual = extent(config, key);
    if (actual != size)
        invalid(domain + " cardinality for " + key + ": expected " + std::to_string(size) +
                ", got " + std::to_string(actual));
}

void expand_default_purge_planes(DynamicPrintConfig& project, std::size_t nozzles) {
    auto* matrix = project.option<ConfigOptionFloats>("flush_volumes_matrix");
    auto* multiplier = project.option<ConfigOptionFloats>("flush_multiplier");
    auto* fast_multiplier = project.option<ConfigOptionFloats>("flush_multiplier_fast");
    // A fresh upstream project supplies one complete default purge plane. Its
    // dimensions and both multiplier values remain upstream-owned defaults.
    if (!matrix || matrix->values.empty() || !multiplier || multiplier->size() != 1 ||
        !fast_multiplier || fast_multiplier->size() != 1 || !nozzles)
        invalid("upstream default purge configuration must contain one nozzle plane");
    const auto plane = matrix->values;
    const auto materials = static_cast<std::size_t>(std::sqrt(plane.size()));
    if (!materials || materials * materials != plane.size())
        invalid("upstream default purge matrix is not square");
    // on_extruders_count_changed() updates the material matrix immediately. If
    // the multiplier still describes one nozzle, its copy loop nevertheless
    // reads every selected nozzle's old plane, past the one-plane allocation.
    // Establish consistent planes BEFORE entering that upstream resize path.
    matrix->values.clear();
    matrix->values.reserve(plane.size() * nozzles);
    for (std::size_t nozzle = 0; nozzle < nozzles; ++nozzle)
        matrix->values.insert(matrix->values.end(), plane.begin(), plane.end());
    multiplier->resize(nozzles);
    fast_multiplier->resize(nozzles);
}

bool preset_contains(const std::vector<std::string>& keys, const std::string& key) {
    return std::find(keys.begin(), keys.end(), key) != keys.end();
}

json preset_scopes(const std::string& key) {
    json result = json::array();
    if (preset_contains(Preset::print_options(), key)) result.push_back("process");
    if (preset_contains(Preset::filament_options(), key)) result.push_back("filament");
    if (preset_contains(Preset::printer_options(), key)) result.push_back("printer");
    return result;
}

// This contract applies to the resolved full_config(true), not raw presets:
// filament variants have already been selected for each ordered material.
// Compatibility lists and device drying vectors retain their own extents.
bool resolved_per_material_option(const std::string& key, ConfigOptionType type) {
    return (int(type) & int(coVectorType)) != 0 &&
        preset_contains(Preset::filament_options(), key) &&
        key != "compatible_prints" && key != "compatible_printers" &&
        !filament_dev_options.count(key);
}

json preset_metadata(const Preset& preset) {
    json result{{"name", preset.name}, {"alias", preset.alias}, {"system", preset.is_system},
                {"inherits", preset.inherits()}, {"setting_id", preset.setting_id},
                {"filament_id", preset.filament_id}};
    if (preset.vendor) result["vendor"] = preset.vendor->id;
    for (const auto* key : {"printer_model", "printer_variant", "default_print_profile"})
        if (const auto* option = preset.config.option(key)) result[key] = option->serialize();
    if (preset.config.has("nozzle_diameter")) result["nozzle_diameters"] =
        preset.config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->values;
    if (const auto* defaults = preset.config.option<ConfigOptionStrings>("default_filament_profile"))
        result["default_filaments"] = defaults->values;
    // Logical extruder index -> physical extruder id (H2C: [1, 0]); the
    // device side uses it to read filament_printable per physical nozzle.
    if (const auto* map = preset.config.option<ConfigOptionInts>("physical_extruder_map"))
        result["physical_extruder_map"] = map->values;
    // The vendor profile above identifies the preset provider (e.g. BBL),
    // not the filament manufacturer. Export resolved material metadata as
    // decoded strings so the browser does not infer brands from preset names.
    for (const auto* key : {"filament_vendor", "filament_type"})
        if (const auto* option = preset.config.option<ConfigOptionStrings>(key); option && !option->values.empty())
            result[key] = option->values.front();
    if (const auto* variants = preset.config.option<ConfigOptionStrings>("filament_extruder_variant"))
        result["filament_extruder_variants"] = variants->values;
    if (const auto* diameters = preset.config.option<ConfigOptionFloatsNullable>("nozzle_diameter")) {
        result["nozzle_capabilities"] = json::array();
        result["filament_mapping_modes"] = {"Auto For Flush", "Auto For Match", "Manual"};
        const auto* limits = preset.config.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count");
        const auto* defaults = preset.config.option<ConfigOptionEnumsGeneric>("default_nozzle_volume_type");
        const auto* extruders = preset.config.option<ConfigOptionEnumsGeneric>("extruder_type");
        if (extruders && std::set<int>(extruders->values.begin(), extruders->values.end()).size() > 1)
            result["filament_mapping_modes"].push_back("Auto For Quality");
        for (std::size_t i = 0; i < diameters->size(); ++i) {
            json flows = json::array();
            for (const auto flow : get_extruder_supported_nozzle_volume_types(preset.config, static_cast<int>(i)))
                flows.push_back({{"value", static_cast<int>(flow)}, {"label", get_nozzle_volume_type_string(flow)},
                    {"variant", extruders && i < extruders->size() ?
                        get_extruder_variant_string(static_cast<ExtruderType>(extruders->values[i]), flow) : ""}});
            const int maximum = limits && i < limits->size() ? limits->values[i] : 0;
            // 2.9.1: a preset may give one default per hotend slot (H3C: nine), not one per
            // extruder. The slot defaults are the nozzles a fresh setup starts with; the single
            // default stays the first slot's, a concrete type.
            json fresh = json::array();
            if (defaults && maximum > 0)
                for (const auto& [flow, count] : count_default_nozzle_volume_types(preset.config, static_cast<int>(i), maximum))
                    fresh.push_back({{"volume_type", static_cast<int>(flow)}, {"count", count}});
            result["nozzle_capabilities"].push_back({{"logical_extruder", i + 1},
                {"maximum_count", maximum},
                {"default_volume_type", defaults && !defaults->values.empty() ?
                    static_cast<int>(get_default_nozzle_volume_type(preset.config, static_cast<int>(i), 0)) : -1},
                {"default_configuration", fresh},
                {"flow_types", flows}});
        }
    }
    return result;
}

// Where a preset comes from, as the browser groups them.
const char* preset_origin(const Preset& preset) {
    return preset.is_system ? "system" : preset.is_project_embedded ? "project" : preset.is_default ? "default" : "user";
}

// Name -> number of user presets that inherit from it (desktop refuses to
// delete a root preset others still use).
std::map<std::string, int> inheritance_counts(const PresetCollection& collection) {
    std::map<std::string, int> counts;
    for (const auto& preset : collection)
        if (preset.is_user() && !preset.inherits().empty()) ++counts[preset.inherits()];
    return counts;
}

void add_origin(json& row, const PresetCollection& collection, const Preset& preset,
                const std::map<std::string, int>& used_by, const std::filesystem::path& user_root) {
    row["origin"] = preset_origin(preset);
    row["root"] = collection.get_preset_base(preset) == &preset;
    if (const auto found = used_by.find(preset.name); found != used_by.end()) row["used_by"] = found->second;
    if (preset.is_user() && !preset.file.empty() && !user_root.empty()) {
        const auto relative = std::filesystem::path(preset.file).lexically_relative(user_root);
        if (!relative.empty()) row["file"] = relative.generic_string();
    }
}

// Desktop keeps sync data in "<name>.info" (ini text). Read it without
// Preset::load_info, which may rewrite the file.
std::map<std::string, std::string> read_preset_info(const std::filesystem::path& json_file) {
    std::map<std::string, std::string> values;
    auto path = json_file; path.replace_extension(".info");
    std::ifstream input(path);
    for (std::string line; std::getline(input, line);) {
        const auto equals = line.find('=');
        if (equals == std::string::npos) continue;
        auto trim = [](std::string text) {
            const auto first = text.find_first_not_of(" \t\r"), last = text.find_last_not_of(" \t\r");
            return first == std::string::npos ? std::string() : text.substr(first, last - first + 1);
        };
        values[trim(line.substr(0, equals))] = trim(line.substr(equals + 1));
    }
    return values;
}

// Removes every user preset from one collection without touching its files
// (delete_preset would remove them; a project-embedded mark makes
// Preset::remove_files return early).
void drop_user_presets(PresetCollection& collection) {
    std::vector<std::string> names;
    for (const auto& preset : collection) if (preset.is_user()) names.push_back(preset.name);
    for (const auto& name : names) {
        auto* preset = collection.find_preset(name, false, true);
        if (!preset || preset->name != name) continue;
        preset->is_project_embedded = true;
        preset->file.clear();
        collection.delete_preset(name);
    }
}

// PresetCollection::load_presets for one type folder, reading only. Roots
// (base/) load first so their children find them; a missing parent gets one
// more pass after everything else (a hand-placed root outside base/).
int load_user_collection(PresetCollection& collection, Preset::Type type, const std::filesystem::path& root,
                         const std::filesystem::path& folder, json& problems) {
    namespace fs = std::filesystem;
    const auto type_name = type == Preset::TYPE_PRINT ? "process" : type == Preset::TYPE_FILAMENT ? "filament" : "printer";
    std::string id_name, variant_name;
    std::set<std::string>* key_set1 = nullptr;
    std::set<std::string>* key_set2 = nullptr;
    Preset::get_extruder_names_and_keysets(type, id_name, variant_name, &key_set1, &key_set2);
    const auto app = SEMVER;
    std::vector<fs::path> files;
    for (const auto& directory : {folder / "base", folder}) {
        std::error_code error;
        if (!fs::is_directory(directory, error)) continue;
        std::vector<fs::path> entries;
        for (const auto& entry : fs::directory_iterator(directory, error))
            if (entry.is_regular_file(error) && entry.path().extension() == ".json") entries.push_back(entry.path());
        std::sort(entries.begin(), entries.end());
        files.insert(files.end(), entries.begin(), entries.end());
    }
    auto relative = [&](const fs::path& path) { return path.lexically_relative(root).generic_string(); };
    auto problem = [&](const fs::path& path, const std::string& reason) {
        problems.push_back({{"file", relative(path)}, {"type", type_name}, {"reason", reason}});
    };
    int loaded = 0;
    std::vector<fs::path> waiting;
    auto load = [&](const fs::path& path, bool last_chance) {
        const auto name = path.stem().string();
        if (const auto* existing = collection.find_preset(name, false); existing && existing->name == name) {
            problem(path, existing->is_system ? "A Bambu preset already has this name" : "Another preset already has this name");
            return;
        }
        DynamicPrintConfig config;
        std::map<std::string, std::string> keys;
        std::string reason;
        try {
            config.load_from_json(path.string(), ForwardCompatibilitySubstitutionRule::EnableSilent, keys, reason);
        } catch (const std::exception& error) {
            reason = error.what();
        }
        if (!reason.empty()) { problem(path, "Can't read this file (" + reason + ")"); return; }
        const auto version = Semver::parse(keys[BBL_JSON_KEY_VERSION]);
        if (!version) { problem(path, "The file has no Bambu Studio version"); return; }
        if (version->maj() > app.maj()) { problem(path, "Made by a newer Bambu Studio"); return; }
        std::string inherits;
        if (const auto* option = config.option<ConfigOptionString>(BBL_JSON_KEY_INHERITS)) inherits = option->value;
        if (inherits == name) { problem(path, "The preset inherits from itself"); return; }
        std::string filament_id = keys.count(BBL_JSON_KEY_FILAMENT_ID) ? keys[BBL_JSON_KEY_FILAMENT_ID] : "";
        DynamicPrintConfig full;
        if (!inherits.empty()) {
            const Preset* parent = collection.find_preset(inherits, false);
            if ((!parent || parent->name != inherits))
                if (const auto* renamed = collection.get_preset_name_renamed(inherits)) parent = collection.find_preset(*renamed, false);
            if (!parent || parent->is_default) {
                if (last_chance) problem(path, "Its base preset \"" + inherits + "\" isn't on this iPad");
                else waiting.push_back(path);
                return;
            }
            full = parent->config;
            filament_id = parent->filament_id;
            extend_default_config_length(config, parent->config, false, {});
            full.update_diff_values_to_child_config(config, id_name, variant_name, *key_set1, *key_set2);
        } else {
            const auto& defaults = collection.default_preset_for(config);
            full = defaults.config;
            full.apply(std::move(config));
            extend_default_config_length(full, {}, true, defaults.config);
        }
        Preset::normalize(full);
        Preset::remove_invalid_keys(full, collection.default_preset_for(full).config);
        // Desktop gives a root user filament without printers the one after
        // "@" in its name (and saves that back; here it stays in memory).
        if (type == Preset::TYPE_FILAMENT && inherits.empty())
            if (auto* printers = full.option<ConfigOptionStrings>("compatible_printers", true); printers && printers->values.empty())
                if (const auto at = name.find('@'); at != std::string::npos && at + 1 < name.size())
                    printers->values.push_back(name.substr(at + 1));
        auto& preset = collection.load_preset(path.string(), name, std::move(full), false, *version);
        preset.filament_id = filament_id;
        if (keys.count(BBL_JSON_KEY_DESCRIPTION)) preset.description = keys[BBL_JSON_KEY_DESCRIPTION];
        if (keys.count(BBL_JSON_KEY_INSTANTIATION)) preset.is_visible = keys[BBL_JSON_KEY_INSTANTIATION] != "false";
        const auto info = read_preset_info(path);
        if (const auto found = info.find("base_id"); found != info.end()) preset.base_id = found->second;
        if (const auto found = info.find("setting_id"); found != info.end()) preset.setting_id = found->second;
        if (!preset.setting_id.empty() && preset.setting_id == preset.base_id) preset.setting_id.clear();
        ++loaded;
    };
    for (const auto& path : files) load(path, false);
    auto retry = std::move(waiting);
    waiting.clear();
    for (const auto& path : retry) load(path, true);
    return loaded;
}

std::string fold_ascii(std::string text) {
    for (auto& c : text) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return text;
}

// Desktop's SavePresetDialog::Item::update rules, in its order, plus iPad
// file-name limits. Names are compared case-insensitively, because a Mac
// export may land on a case-insensitive disk.
json user_preset_name_check(const PresetCollection& collection, const std::string& name) {
    auto refuse = [](const std::string& message) { return json{{"ok", false}, {"replace", false}, {"message", message}}; };
    if (name.empty()) return refuse("Enter a name");
    if (name.find_first_of("<>[]:/\\|?*\"") != std::string::npos) return refuse("A name can't contain < > [ ] : / \\ | ? * \"");
    if (std::any_of(name.begin(), name.end(), [](char c) { return static_cast<unsigned char>(c) < 0x20; }))
        return refuse("A name can't contain line breaks or tabs");
    if (name.front() == ' ' || name.back() == ' ') return refuse("A name can't start or end with a space");
    if (name.front() == '.') return refuse("A name can't start with a dot");
    if (name.size() > 200) return refuse("That name is too long");
    if (name == "Default Setting" || name == "Default Filament" || name == "Default Printer") return refuse("That name is reserved");
    bool replace = false;
    const auto folded = fold_ascii(name);
    for (const auto& preset : collection) {
        if (preset.name == name) {
            if (preset.is_system) return refuse("A Bambu preset already has this name");
            if (preset.is_project_embedded) return refuse("A preset in this project already has this name");
            replace = true;
        } else if (fold_ascii(preset.name) == folded) {
            return refuse("\"" + preset.name + "\" already exists; names can't differ only in capitals");
        } else if (!preset.alias.empty() && preset.alias == name) {
            return refuse("A Bambu preset already uses this as its short name");
        }
    }
    return {{"ok", true}, {"replace", replace}, {"message", replace ? "\"" + name + "\" already exists. Saving replaces it." : ""}};
}

using NozzleConfiguration = std::vector<std::map<NozzleVolumeType, int>>;

json nozzle_configuration_json(const NozzleConfiguration& configuration) {
    json output = json::array();
    for (const auto& extruder : configuration) {
        json entries = json::array();
        for (const auto& [flow, count] : extruder)
            entries.push_back({{"volume_type", static_cast<int>(flow)}, {"count", count}});
        output.push_back(std::move(entries));
    }
    return output;
}

// One hotend of a rack in several-sizes mode: its size ("0.2") and flow, in slot order.
using SizedSlots = std::vector<std::vector<std::pair<std::string, NozzleVolumeType>>>;

// `sizes` (several nozzle sizes on one plate, H3C) are the printer model's sizes; then each entry
// may name its "diameter" and `slots` receives every hotend in order. Without it an entry is a
// flow and a count at the printer's own size, as before.
NozzleConfiguration nozzle_configuration(const json& selection, const Preset& printer, std::size_t extruders,
                                         const std::set<std::string>* sizes = nullptr, SizedSlots* slots = nullptr) {
    const auto* maximum = printer.config.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count");
    const auto* defaults = printer.config.option<ConfigOptionEnumsGeneric>("default_nozzle_volume_type");
    // The defaults may be one per extruder or one per hotend slot (2.9.1, H3C); the engine's own
    // reader (count_default_nozzle_volume_types) understands both.
    if (!maximum || maximum->size() != extruders || !defaults || defaults->values.empty())
        invalid("printer nozzle configuration metadata is incomplete");
    const auto provided = selection.find("nozzle_configuration");
    if (provided != selection.end() && (!provided->is_array() || provided->size() != extruders))
        invalid("nozzle_configuration must have one entry per logical extruder");
    NozzleConfiguration result(extruders);
    if (slots) slots->assign(extruders, {});
    const auto own_size = format_diameter_to_str(string_to_double_decimal_point(printer.config.opt_string("printer_variant")));
    const auto concrete = get_valid_nozzle_volume_type();
    for (std::size_t i = 0; i < extruders; ++i) {
        const auto supported = get_extruder_supported_nozzle_volume_types(printer.config, static_cast<int>(i));
        std::set<std::pair<std::string, NozzleVolumeType>> seen;
        json entries = provided != selection.end() ? provided->at(i) : json::array();
        if (provided == selection.end())
            for (const auto& [flow, count] : count_default_nozzle_volume_types(printer.config, static_cast<int>(i), maximum->values[i]))
                entries.push_back({{"volume_type", static_cast<int>(flow)}, {"count", count}});
        if (!entries.is_array() || entries.empty()) invalid("each logical extruder requires a configured nozzle");
        long long total = 0;
        for (const auto& entry : entries) {
            const bool sized = entry.is_object() && entry.contains("diameter");
            if (!entry.is_object() || entry.size() != (sized ? 3u : 2u) || !entry.contains("volume_type") || !entry.contains("count") ||
                !entry.at("volume_type").is_number_integer() || !entry.at("count").is_number_integer())
                invalid("nozzle configuration requires integer volume_type and count");
            std::string size = own_size;
            if (sized) {
                if (!sizes || !entry.at("diameter").is_string()) invalid("a nozzle size per hotend needs several-sizes mode");
                size = format_diameter_to_str(string_to_double_decimal_point(entry.at("diameter").get<std::string>()));
                if (!sizes->count(size)) invalid("this printer has no " + size + " mm hotend");
            }
            const auto raw_flow = entry.at("volume_type").get<long long>();
            const auto count = entry.at("count").get<long long>();
            if (raw_flow < 0 || raw_flow >= nvtCount || !concrete.count(static_cast<NozzleVolumeType>(raw_flow)))
                invalid("nozzle configuration must name a concrete supported volume type");
            const auto flow = static_cast<NozzleVolumeType>(raw_flow);
            // Desktop Hybrid stats retain zero placeholders, including types
            // unavailable on this extruder. Only positive counts claim support.
            if (count > 0 && !supported.count(flow)) invalid("nozzle flow is not supported by logical extruder " + std::to_string(i + 1));
            if (count > 0 && sized && !nozzle_variant_exists(size, flow))
                invalid("no " + size + " mm " + get_nozzle_volume_type_string(flow) + " hotend is made");
            if (count < 0 || count > maximum->values[i]) invalid("configured nozzle count exceeds printer bounds");
            // In slot order (several sizes) a size and flow may come back later in the rack.
            if (!seen.emplace(size, flow).second && !sized) invalid("duplicate nozzle flow configuration");
            result[i][flow] += static_cast<int>(count);
            if (slots) for (long long n = 0; n < count; ++n) (*slots)[i].emplace_back(size, flow);
            total += count;
        }
        if (total > maximum->values[i]) invalid("total configured nozzle count exceeds logical extruder capacity");
    }
    return result;
}

void require_variant(const DynamicPrintConfig& config, int extruder_id, ExtruderType extruder_type,
                     NozzleVolumeType flow, const std::string& id_key, const std::string& variant_key,
                     const std::string& domain) {
    if (config.get_index_for_extruder(extruder_id, id_key, extruder_type, flow, variant_key) < 0)
        invalid(domain + " has no exact " + get_nozzle_volume_type_string(flow) + " variant for logical extruder " + std::to_string(extruder_id));
}

NozzleConfiguration validate_nozzle_stats(const DynamicPrintConfig& config, std::size_t extruders) {
    const auto* stats = config.option<ConfigOptionStrings>("extruder_nozzle_stats");
    const auto* modes = config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");
    const auto* limits = config.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count");
    if (!modes || modes->size() != extruders || !limits || limits->size() != extruders)
        invalid("nozzle flow/count configuration does not match logical extruder count");
    const auto concrete = get_valid_nozzle_volume_type();
    NozzleConfiguration available(extruders);
    for (const auto mode : modes->values)
        if (mode != nvtHybrid && !concrete.count(static_cast<NozzleVolumeType>(mode)))
            invalid("unknown nozzle volume type");
    // Older projects do not carry inventory counts. Their existing concrete
    // flow modes remain authoritative; Hybrid cannot resolve without stats.
    if (!stats || stats->values.empty()) {
        if (std::find(modes->values.begin(), modes->values.end(), nvtHybrid) != modes->values.end())
            invalid("Hybrid nozzle flow requires explicit nozzle stats");
        for (std::size_t i = 0; i < extruders; ++i) {
            const auto mode = static_cast<NozzleVolumeType>(modes->values[i]);
            // Older single-nozzle projects omit this dynamic-only option;
            // FullPrintConfig still restores their exact Standard identity rows.
            // Present-empty/future declarations are not legacy absence.
            const bool legacy_standard = extruders == 1 && mode == nvtStandard && !config.has("extruder_variant_list");
            if (!legacy_standard && !get_extruder_supported_nozzle_volume_types(config, static_cast<int>(i)).count(mode))
                invalid("legacy nozzle mode is unsupported by logical extruder");
            if (limits->values[i] < 1) invalid("legacy implicit nozzle exceeds logical extruder capacity");
            available[i][mode] = 1;
        }
        return available;
    }
    if (stats->size() != extruders) invalid("nozzle stats must have one entry per logical extruder");
    long long all_counts = 0;
    std::vector<std::size_t> active_flows(extruders, 0);
    for (std::size_t i = 0; i < extruders; ++i) {
        if (stats->values[i].empty()) invalid("partially empty nozzle stats require review");
        const auto supported = get_extruder_supported_nozzle_volume_types(config, static_cast<int>(i));
        std::set<NozzleVolumeType> seen;
        std::istringstream entries(stats->values[i]);
        std::string entry;
        long long total = 0;
        while (std::getline(entries, entry, '|')) {
            const auto delimiter = entry.find('#');
            if (delimiter == std::string::npos || entry.find('#', delimiter + 1) != std::string::npos)
                invalid("malformed nozzle stats entry");
            const auto name = entry.substr(0, delimiter);
            const auto flow = std::find_if(concrete.begin(), concrete.end(), [&](auto value) { return get_nozzle_volume_type_string(value) == name; });
            if (flow == concrete.end()) invalid("unknown concrete nozzle flow in stats: " + name);
            const auto count_text = entry.substr(delimiter + 1);
            if (count_text.empty() || !std::all_of(count_text.begin(), count_text.end(), [](unsigned char c) { return c >= '0' && c <= '9'; }))
                invalid("nozzle stats count must be a nonnegative integer");
            long long count;
            try { count = std::stoll(count_text); }
            catch (...) { invalid("nozzle stats count exceeds integer bounds"); }
            if (count > limits->values[i] || !seen.insert(*flow).second) invalid("invalid or duplicate nozzle stats count");
            available[i][*flow] = static_cast<int>(count);
            total += count;
            if (total > limits->values[i]) invalid("total nozzle stats count exceeds logical extruder capacity");
            if (count > 0) {
                ++active_flows[i];
                if (!supported.count(*flow)) invalid("configured nozzle stats flow is unsupported by logical extruder");
                if (modes->values[i] != nvtHybrid && modes->values[i] != *flow)
                    invalid("nozzle stats disagree with configured nozzle flow mode");
            }
        }
        if (stats->values[i].back() == '|') invalid("empty trailing nozzle stats entry");
        if (modes->values[i] == nvtHybrid && total == 0) invalid("Hybrid nozzle flow requires a positive configured count");
        all_counts += total;
    }
    if (!all_counts) invalid("no configured nozzles are available");
    const auto flow_count = std::accumulate(active_flows.begin(), active_flows.end(), std::size_t(0));
    if (flow_count <= extruders && std::find(modes->values.begin(), modes->values.end(), nvtHybrid) != modes->values.end()) {
        std::size_t emitted_variants = 0;
        for (std::size_t i = 0; i < extruders; ++i)
            emitted_variants += modes->values[i] == nvtHybrid ? active_flows[i] : 1;
        // Pinned PrintConfig.cpp's variant resolver allocates flow_count when
        // any extruder is Hybrid, but still emits a row for an inactive concrete
        // extruder. Reject that mismatch before upstream can write past its vector.
        if (emitted_variants != flow_count)
            invalid("inactive extruder with Hybrid flow cannot be resolved safely by this core; review nozzle configuration");
    }
    return available;
}

void validate_variant_identities(const DynamicPrintConfig& config, const NozzleConfiguration& available) {
    const auto extruders = available.size();
    const auto* types = config.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto* modes = config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");
    if (!types || types->size() != extruders) invalid("extruder type count does not match logical extruders");
    for (const auto type : types->values)
        if (type != etDirectDrive && type != etBowden) invalid("unknown logical extruder type");
    std::size_t positive_flows = 0;
    for (const auto& entries : available)
        for (const auto& [flow, count] : entries) if (count > 0) ++positive_flows;
    for (const auto& scope : {std::string("printer"), std::string("print")}) {
        const auto id_key = scope + "_extruder_id", variant_key = scope + "_extruder_variant";
        const auto* ids = config.option<ConfigOptionInts>(id_key);
        const auto* variants = config.option<ConfigOptionStrings>(variant_key);
        if (!ids || !variants || ids->size() != variants->size()) invalid(scope + " variant identity extent mismatch");
        std::set<std::pair<int, std::string>> identities;
        for (std::size_t i = 0; i < ids->size(); ++i) {
            if (ids->values[i] < 1 || ids->values[i] > static_cast<int>(extruders) ||
                !identities.emplace(ids->values[i], variants->values[i]).second)
                invalid(scope + " variant has an invalid or duplicate logical extruder identity");
        }
        for (std::size_t i = 0; i < extruders; ++i) {
            const auto type = static_cast<ExtruderType>(types->values[i]);
            if (positive_flows > extruders || modes->values[i] == nvtHybrid) {
                for (const auto& [flow, count] : available[i]) if (count > 0)
                    require_variant(config, static_cast<int>(i + 1), type, flow, id_key, variant_key, scope);
            } else {
                require_variant(config, static_cast<int>(i + 1), type, static_cast<NozzleVolumeType>(modes->values[i]), id_key, variant_key, scope);
            }
        }
    }
}

std::string required_string(const json& object, const char* key) {
    if (!object.contains(key) || !object.at(key).is_string() || object.at(key).get<std::string>().empty())
        invalid(std::string("selection requires a nonempty ") + key);
    return object.at(key).get<std::string>();
}

std::vector<int> mapping(const json& selection, const char* key, std::size_t materials,
                         int fallback, int minimum, int maximum) {
    if (!selection.contains(key)) return std::vector<int>(materials, fallback);
    const auto& input = selection.at(key);
    if (!input.is_array() || input.size() != materials) invalid(std::string(key) + " must have one entry per material");
    std::vector<int> result;
    for (const auto& value : input) {
        if (!value.is_number_integer()) invalid(std::string(key) + " requires integer entries");
        const auto number = value.get<long long>();
        if (number < minimum || number > maximum) invalid(std::string(key) + " index outside supported bounds");
        result.push_back(static_cast<int>(number));
    }
    return result;
}

// The same model's system printers at these sizes (several sizes on one plate): a filament made
// for one of them may print on that size's hotends, as desktop's get_extra_compatible_printers_by_full_stat.
std::vector<const Preset*> sibling_printers(const PresetBundle& bundle, const Preset& printer, const std::set<std::string>& sizes) {
    std::vector<const Preset*> result;
    const auto model = printer.config.opt_string("printer_model");
    for (const auto& preset : bundle.printers)
        if (preset.is_system && preset.config.opt_string("printer_model") == model &&
            sizes.count(format_diameter_to_str(string_to_double_decimal_point(preset.config.opt_string("printer_variant")))))
            result.push_back(&preset);
    return result;
}

void compatible_selection(const PresetBundle& bundle, const Preset& printer, const Preset& process,
                           const std::vector<std::string>& materials, const std::vector<const Preset*>& siblings = {}) {
    const auto printer_with_vendor = bundle.printers.get_preset_with_vendor_profile(printer);
    const auto process_with_vendor = bundle.prints.get_preset_with_vendor_profile(process);
    if (!is_compatible_with_printer(process_with_vendor, printer_with_vendor))
        invalid("process is incompatible with selected printer: " + process.name);
    for (const auto& name : materials) {
        const auto& filament = require_preset(bundle.filaments, name);
        const auto with_vendor = bundle.filaments.get_preset_with_vendor_profile(filament);
        bool compatible = is_compatible_with_printer(with_vendor, printer_with_vendor) &&
            is_compatible_with_print(with_vendor, process_with_vendor, printer_with_vendor);
        for (const Preset* sibling : siblings)
            if (!compatible && is_compatible_with_printer(with_vendor, bundle.printers.get_preset_with_vendor_profile(*sibling)))
                compatible = true;
        if (!compatible) invalid("filament is incompatible with selected printer/process: " + name);
    }
}

void validate_numeric_input(const std::string& key, const ConfigOptionDef& definition, const std::string& input) {
    const auto type = definition.type;
    const bool scalar = type == coFloat || type == coInt || type == coPercent || type == coFloatOrPercent || type == coBool;
    const bool vector = type == coFloats || type == coInts || type == coPercents || type == coFloatsOrPercents || type == coBools;
    if (!scalar && !vector) return;
    if (input.empty()) invalid("empty numeric override: " + key);
    std::istringstream tokens(input);
    std::string token;
    while (std::getline(tokens, token, ',')) {
        const auto begin = token.find_first_not_of(" \t\r\n");
        const auto end = token.find_last_not_of(" \t\r\n");
        if (begin == std::string::npos) invalid("empty numeric entry: " + key);
        token = token.substr(begin, end - begin + 1);
        if (token == "nil" && definition.nullable) continue;
        const bool permits_percent = type == coPercent || type == coPercents || type == coFloatOrPercent || type == coFloatsOrPercents;
        if (permits_percent && !token.empty() && token.back() == '%') token.pop_back();
        std::size_t consumed = 0;
        double value;
        try { value = std::stod(token, &consumed); }
        catch (...) { invalid("invalid numeric override: " + key); }
        if (consumed != token.size() || !std::isfinite(value)) invalid("non-finite or malformed numeric override: " + key);
        const bool integer = type == coInt || type == coInts || type == coBool || type == coBools;
        if (integer && std::floor(value) != value) invalid("integer override requires an integer: " + key);
        if ((type == coBool || type == coBools) && value != 0 && value != 1) invalid("boolean override requires 0 or 1: " + key);
        if (value < definition.min || value > definition.max) invalid("numeric override outside schema bounds: " + key);
    }
    if ((!vector && input.find(',') != std::string::npos) || input.back() == ',') invalid("invalid numeric cardinality: " + key);
}

const char* schema_type(ConfigOptionType type) {
    switch (type) {
    case coFloat: return "float";
    case coFloats: return "floats";
    case coInt: return "int";
    case coInts: return "ints";
    case coString: return "string";
    case coStrings: return "strings";
    case coPercent: return "percent";
    case coPercents: return "percents";
    case coFloatOrPercent: return "float_or_percent";
    case coFloatsOrPercents: return "floats_or_percents";
    case coPoint: return "point";
    case coPoints: return "points";
    case coPoint3: return "point3";
    case coBool: return "bool";
    case coBools: return "bools";
    case coEnum: return "enum";
    case coEnums: return "enums";
    case coPointsGroups: return "points_groups";
    case coIntsGroups: return "ints_groups";
    default: throw std::logic_error("Unsupported runtime settings schema type");
    }
}

const char* schema_mode(ConfigOptionMode mode) {
    switch (mode) {
    case comSimple: return "simple";
    case comAdvanced: return "advanced";
    // The pinned Bambu definition calls its highest detail mode Develop.
    case comDevelop: return "expert";
    default: throw std::logic_error("Unsupported runtime settings schema mode");
    }
}

json schema_choices(const std::string& key, const ConfigOptionDef& definition, json& warnings) {
    json choices = json::array();
    for (std::size_t i = 0; i < definition.enum_values.size(); ++i) {
        const auto& value = definition.enum_values[i];
        // The pinned filament_map_mode GUI list contains "Default", which its
        // serializer cannot accept. Never offer an invalid serialized enum value
        // or silently reinterpret it as another map entry.
        if ((definition.type == coEnum || definition.type == coEnums) &&
            (!definition.enum_keys_map || !definition.enum_keys_map->count(value))) {
            warnings.push_back({{"key", key}, {"code", "unserializable_enum_choice"}, {"value", value}});
            continue;
        }
        const auto& label = i < definition.enum_labels.size() && !definition.enum_labels[i].empty()
            ? definition.enum_labels[i] : value;
        choices.push_back({{"value", value}, {"label", label}});
    }
    // An enum definition may have a serialization map but no GUI list.
    // Do not append a map to an explicit list: the latter intentionally limits
    // choices for some settings that share an underlying enum type.
    if (definition.enum_values.empty() && definition.enum_keys_map)
        for (const auto& entry : *definition.enum_keys_map)
            choices.push_back({{"value", entry.first}, {"label", entry.first}});
    return choices;
}

} // namespace

struct ProfileCatalog::Impl {
    Slic3r::PresetBundle bundle;
    // Files under the user-preset folder that didn't load, with the reason.
    json user_problems = json::array();
    std::string user_directory;
    std::mutex worker_mutex;
    std::size_t loaded = 0;
    // Device tray type per filament preset name. Bundled presets don't change
    // after load, so get_filament_type (which needs a config copy) runs once.
    std::map<std::string, std::string> tray_types;
    std::pair<std::string, std::string> printer_identity(const DynamicPrintConfig& effective) const {
        const auto* name = effective.option<ConfigOptionString>("printer_model");
        if (!name || name->value.empty())
            invalid("Printer model identity is missing. Select a supported printer profile before slicing; the project was preserved");
        std::vector<std::pair<std::string, std::string>> matches;
        // Same exact model-name/vendor registry relation as upstream
        // Preset::is_bbl_vendor_preset, with explicit ambiguity rejection.
        for (const auto& entry : bundle.vendors) for (const auto& model : entry.second.models)
            if (model.name == name->value) matches.emplace_back(entry.first, model.model_id);
        if (matches.empty()) {
            // The preset picker bundles BBL. These exact project-only machine
            // identities are from the pinned upstream Elegoo model definitions.
            static const std::map<std::string, std::string> offline_models{
                {"Elegoo Neptune 3 Plus", "Elegoo-Neptune-3-Plus"},
                {"Elegoo Neptune 3 Pro", "Elegoo-Neptune-3-Pro"}};
            const auto model = offline_models.find(name->value);
            const auto* diameter = effective.option<ConfigOptionFloatsNullable>("nozzle_diameter");
            if (model != offline_models.end() && effective.opt_string("printer_settings_id") == name->value + " 0.4 nozzle" &&
                effective.opt_string("printer_variant") == "0.4" && diameter && diameter->values == std::vector<double>{0.4})
                return {"Elegoo", model->second};
        }
        if (matches.size() != 1 || matches.front().first.empty() || matches.front().second.empty())
            invalid("Printer model identity is unresolved or ambiguous. Select a supported printer profile before slicing; the project was preserved");
        return matches.front();
    }
    std::unique_lock<std::mutex> enter_worker() {
        std::unique_lock<std::mutex> lock(worker_mutex, std::try_to_lock);
        if (!lock.owns_lock()) throw std::logic_error("ProfileCatalog requires serialized core worker use");
        return lock;
    }
};

ProfileCatalog::ProfileCatalog(const std::string& profiles_directory) : impl_(std::make_unique<Impl>()) {
    if (!std::filesystem::is_regular_file(std::filesystem::path(profiles_directory) / "BBL.json"))
        invalid("bundled BBL.json is missing: " + profiles_directory);
    if (Slic3r::data_dir().empty() || !std::filesystem::is_directory(Slic3r::data_dir()))
        invalid("caller must initialize a writable local Slic3r data directory");
    impl_->bundle.setup_directories();
    const auto result = impl_->bundle.load_vendor_configs_from_json(
        profiles_directory, "BBL", Slic3r::PresetBundle::LoadConfigBundleAttribute::LoadSystem,
        Slic3r::ForwardCompatibilitySubstitutionRule::Disable);
    if (!result.first.empty()) invalid("bundled profiles required unexpected substitutions");
    impl_->loaded = result.second;
    if (!impl_->loaded || !impl_->bundle.printers.find_preset("Bambu Lab H2C 0.4 nozzle", false))
        invalid("bundled profile catalog is incomplete (H2C is required)");
}

ProfileCatalog::~ProfileCatalog() = default;

nlohmann::json ProfileCatalog::load_user_presets(const std::string& directory) {
    auto worker = impl_->enter_worker();
    namespace fs = std::filesystem;
    if (directory.empty() || !fs::path(directory).is_absolute()) invalid("the user preset folder must be an absolute path");
    std::error_code error;
    fs::create_directories(directory, error);
    if (error) invalid("the user preset folder can't be created: " + error.message());
    auto& bundle = impl_->bundle;
    for (PresetCollection* collection : std::initializer_list<PresetCollection*>{&bundle.prints, &bundle.filaments, &bundle.printers})
        drop_user_presets(*collection);
    json problems = json::array();
    const fs::path root(directory);
    int loaded = 0;
    // Printers first: process and filament compatibility refers to them.
    loaded += load_user_collection(bundle.printers, Preset::TYPE_PRINTER, root, root / PRESET_PRINTER_NAME, problems);
    loaded += load_user_collection(bundle.prints, Preset::TYPE_PRINT, root, root / PRESET_PRINT_NAME, problems);
    loaded += load_user_collection(bundle.filaments, Preset::TYPE_FILAMENT, root, root / PRESET_FILAMENT_NAME, problems);
    impl_->user_directory = directory;
    impl_->user_problems = problems;
    impl_->tray_types.clear();
    return {{"loaded", loaded}, {"problems", problems}};
}

nlohmann::json ProfileCatalog::check_user_preset_name(const std::string& scope, const std::string& name) {
    auto worker = impl_->enter_worker();
    if (scope != "process" && scope != "filament") invalid("presets can be saved for the process or a filament");
    return user_preset_name_check(scope == "process" ? static_cast<const PresetCollection&>(impl_->bundle.prints)
                                                     : static_cast<const PresetCollection&>(impl_->bundle.filaments), name);
}

nlohmann::json ProfileCatalog::save_user_preset(const std::string& scope, const DynamicPrintConfig& document,
                                                std::optional<std::size_t> filament, const std::string& name, bool replace) {
    auto worker = impl_->enter_worker();
    namespace fs = std::filesystem;
    if (impl_->user_directory.empty()) invalid("the user preset folder isn't loaded");
    const bool process = scope == "process";
    if (!process && scope != "filament") invalid("presets can be saved for the process or a filament");
    auto& bundle = impl_->bundle;
    PresetCollection& collection = process ? static_cast<PresetCollection&>(bundle.prints) : static_cast<PresetCollection&>(bundle.filaments);
    const auto type = process ? Preset::TYPE_PRINT : Preset::TYPE_FILAMENT;
    std::string source_name;
    if (process) {
        if (const auto* id = document.option<ConfigOptionString>("print_settings_id")) source_name = id->value;
    } else {
        const auto* ids = document.option<ConfigOptionStrings>("filament_settings_id");
        if (!filament || !ids || *filament >= ids->values.size()) invalid("choose one of the project's filaments");
        source_name = ids->values[*filament];
    }
    const Preset* source = collection.find_preset(source_name, false);
    if (!source || source->name != source_name || source->is_default)
        throw std::invalid_argument("The project's preset \"" + source_name + "\" isn't on this iPad");
    const auto check = user_preset_name_check(collection, name);
    if (!check.at("ok").get<bool>()) throw std::invalid_argument(check.at("message").get<std::string>());
    if (check.at("replace").get<bool>() && !replace)
        throw std::invalid_argument("\"" + name + "\" already exists. Choose Replace to overwrite it.");
    // Desktop save_current_preset: the new preset inherits from the project's
    // preset when that is a base, else from that preset's own parent.
    const Preset* parent = nullptr;
    if (source->name == name) parent = source->inherits().empty() ? nullptr : collection.get_preset_parent(*source);
    else parent = collection.is_base_preset(*source) ? source : collection.get_preset_parent(*source);
    if (!parent && !(source->name == name && source->inherits().empty()) && !collection.is_base_preset(*source))
        throw std::invalid_argument("The base preset of \"" + source_name + "\" isn't on this iPad");
    // load_preset inserts into a deque: copy what is needed from the source
    // and the parent before it, since their addresses may change.
    DynamicPrintConfig candidate = source->config;
    DynamicPrintConfig parent_config = parent ? parent->config : DynamicPrintConfig();
    const std::string parent_name = parent ? parent->name : std::string();
    const std::string parent_setting_id = parent ? parent->setting_id : std::string();
    const std::string filament_id = parent ? parent->filament_id : source->filament_id;
    Semver version = parent ? parent->version : source->version;
    if (!version.valid()) version = SEMVER;
    std::string old_file;
    if (const auto* existing = collection.find_preset(name, false); existing && existing->name == name && existing->is_user())
        old_file = existing->file;

    std::string id_name, variant_name;
    std::set<std::string>* variant_keys = nullptr;
    std::set<std::string>* unused_keys = nullptr;
    Preset::get_extruder_names_and_keysets(type, id_name, variant_name, &variant_keys, &unused_keys);
    // The project holds one value per nozzle in use (process) or per project
    // filament; the preset one per (nozzle, variant) row. Find each row.
    std::vector<int> process_rows;
    int filament_row = -1;
    if (process) {
        const auto* used_ids = document.option<ConfigOptionInts>("print_extruder_id");
        const auto* used_variants = document.option<ConfigOptionStrings>("print_extruder_variant");
        const auto* ids = candidate.option<ConfigOptionInts>("print_extruder_id");
        const auto* variants = candidate.option<ConfigOptionStrings>("print_extruder_variant");
        if (used_ids && used_variants && ids && variants)
            for (std::size_t r = 0; r < used_ids->size() && r < used_variants->size(); ++r) {
                int match = -1;
                for (std::size_t j = 0; j < ids->size() && j < variants->size(); ++j)
                    if (ids->values[j] == used_ids->values[r] && variants->values[j] == used_variants->values[r]) { match = static_cast<int>(j); break; }
                process_rows.push_back(match);
            }
    } else {
        const auto* used = document.option<ConfigOptionStrings>("filament_extruder_variant");
        const auto* variants = candidate.option<ConfigOptionStrings>("filament_extruder_variant");
        if (used && variants && *filament < used->size())
            for (std::size_t j = 0; j < variants->size(); ++j)
                if (variants->values[j] == used->values[*filament]) { filament_row = static_cast<int>(j); break; }
    }
    const auto& identity = preset_identity_keys();
    for (const auto& key : process ? Preset::print_options() : Preset::filament_options()) {
        if (identity.count(key)) continue;
        const auto* value = document.option(key);
        auto* target = candidate.option(key);
        if (!value || !target || value->type() != target->type()) continue;
        const bool per_variant = variant_keys && variant_keys->count(key) && target->is_vector();
        auto* to = dynamic_cast<ConfigOptionVectorBase*>(target);
        const auto* from = dynamic_cast<const ConfigOptionVectorBase*>(value);
        if (process) {
            if (!per_variant || !to || !from) { target->set(value); continue; }
            for (std::size_t r = 0; r < process_rows.size() && r < from->size(); ++r)
                if (process_rows[r] >= 0 && static_cast<std::size_t>(process_rows[r]) < to->size()) to->set_at(from, process_rows[r], r);
        } else {
            if (!to || !from) { target->set(value); continue; }
            if (*filament >= from->size() || to->size() == 0) continue;
            if (!per_variant) to->set_at(from, 0, *filament);
            else if (filament_row >= 0 && static_cast<std::size_t>(filament_row) < to->size()) to->set_at(from, filament_row, *filament);
        }
    }
    if (process) candidate.set_key_value("print_settings_id", new ConfigOptionString(name));
    else candidate.option<ConfigOptionStrings>("filament_settings_id", true)->values = {name};
    candidate.set_key_value(BBL_JSON_KEY_INHERITS, new ConfigOptionString(parent_name));

    const fs::path root(impl_->user_directory);
    fs::path folder = root / (process ? PRESET_PRINT_NAME : PRESET_FILAMENT_NAME);
    if (parent_name.empty()) folder /= "base";
    const auto target = folder / (name + ".json");
    const auto staging = root / ".studio-saving";
    std::error_code error;
    fs::remove_all(staging, error);
    fs::create_directories(staging, error);
    fs::create_directories(folder, error);
    if (error) throw std::invalid_argument("The presets folder can't be written: " + error.message());
    auto reload = [&] {
        for (PresetCollection* each : std::initializer_list<PresetCollection*>{&bundle.prints, &bundle.filaments, &bundle.printers})
            drop_user_presets(*each);
        json problems = json::array();
        load_user_collection(bundle.printers, Preset::TYPE_PRINTER, root, root / PRESET_PRINTER_NAME, problems);
        load_user_collection(bundle.prints, Preset::TYPE_PRINT, root, root / PRESET_PRINT_NAME, problems);
        load_user_collection(bundle.filaments, Preset::TYPE_FILAMENT, root, root / PRESET_FILAMENT_NAME, problems);
        impl_->user_problems = problems;
        impl_->tray_types.clear();
    };
    try {
        auto& saved = collection.load_preset((staging / (name + ".json")).string(), name, std::move(candidate), false, version);
        saved.is_project_embedded = false;
        saved.base_id = parent_setting_id;
        saved.setting_id.clear();
        saved.filament_id = process ? std::string() : filament_id;
        saved.updated_time = static_cast<long long>(std::time(nullptr));
        if (!saved.save(parent_name.empty() ? nullptr : &parent_config)) throw std::runtime_error("the preset file couldn't be written");
        auto info = staging / (name + ".json"); info.replace_extension(".info");
        auto final_info = target; final_info.replace_extension(".info");
        fs::rename(staging / (name + ".json"), target);
        if (fs::exists(info)) fs::rename(info, final_info);
        // A replaced preset that lived in the other folder (root vs child).
        if (!old_file.empty() && fs::path(old_file) != target) {
            fs::remove(old_file, error);
            auto old_info = fs::path(old_file); old_info.replace_extension(".info");
            if (fs::path(old_info) != final_info) fs::remove(old_info, error);
        }
        saved.file = target.string();
        fs::remove_all(staging, error);
    } catch (const std::exception& failure) {
        fs::remove_all(staging, error);
        reload();
        throw std::invalid_argument(std::string("The preset couldn't be saved: ") + failure.what());
    }
    impl_->tray_types.clear();
    const auto* saved = collection.find_preset(name, false);
    json row = preset_metadata(*saved);
    add_origin(row, collection, *saved, inheritance_counts(collection), root);
    return row;
}

nlohmann::json ProfileCatalog::import_user_presets(const std::vector<std::string>& paths, bool replace) {
    auto worker = impl_->enter_worker();
    namespace fs = std::filesystem;
    if (impl_->user_directory.empty()) invalid("the user preset folder isn't loaded");
    auto& bundle = impl_->bundle;
    const fs::path root(impl_->user_directory);
    const auto staging = root / ".studio-import";
    std::error_code error;
    fs::remove_all(staging, error);
    fs::create_directories(staging, error);
    json imported = json::array(), skipped = json::array();
    auto skip = [&](const std::string& file, const std::string& reason) { skipped.push_back({{"file", file}, {"reason", reason}}); };
    // Each candidate: the JSON file to copy and the name shown for it.
    struct Candidate { fs::path path; std::string shown; };
    std::vector<Candidate> candidates;
    int bundle_index = 0;
    for (const auto& source : paths) {
        const fs::path path(source);
        const auto shown = path.filename().string();
        auto extension = fold_ascii(path.extension().string());
        if (extension == ".json") { candidates.push_back({path, shown}); continue; }
        if (extension != ".zip" && extension != ".bbscfg" && extension != ".bbsflmt") {
            skip(shown, "Not a Bambu Studio preset file (.json, .bbscfg, .bbsflmt or .zip)");
            continue;
        }
        // Desktop unzips ignoring folders and skips bundle_structure.json.
        mz_zip_archive zip{};
        if (!open_zip_reader(&zip, path.string())) { skip(shown, "Can't open this bundle"); continue; }
        const auto folder = staging / std::to_string(bundle_index++);
        fs::create_directories(folder, error);
        int found = 0;
        for (mz_uint i = 0; i < mz_zip_reader_get_num_files(&zip); ++i) {
            mz_zip_archive_file_stat stat{};
            if (!mz_zip_reader_file_stat(&zip, i, &stat) || mz_zip_reader_is_file_a_directory(&zip, i)) continue;
            const auto entry = fs::path(stat.m_filename).filename().string();
            if (fold_ascii(fs::path(entry).extension().string()) != ".json" || entry == "bundle_structure.json") continue;
            if (stat.m_uncomp_size > 16u * 1024u * 1024u) { skip(shown + " › " + entry, "Too large for a preset"); continue; }
            const auto target = folder / entry;
            if (mz_zip_reader_extract_to_file(&zip, i, target.string().c_str(), 0)) { candidates.push_back({target, shown + " › " + entry}); ++found; }
            else skip(shown + " › " + entry, "Can't read this file in the bundle");
        }
        close_zip_reader(&zip);
        if (!found) skip(shown, "No presets in this bundle");
    }
    // Read every candidate first, so a child can find a root imported with it.
    struct Entry { Candidate candidate; std::string bytes; json value; std::string name, inherits, type; };
    std::vector<Entry> entries;
    std::map<std::string, std::set<std::string>> incoming;
    for (const auto& candidate : candidates) {
        std::ifstream input(candidate.path, std::ios::binary);
        std::string bytes((std::istreambuf_iterator<char>(input)), {});
        json value = json::parse(bytes, nullptr, false);
        if (!input.good() && !input.eof()) { skip(candidate.shown, "Can't read this file"); continue; }
        if (value.is_discarded() || !value.is_object()) { skip(candidate.shown, "Not a valid preset file"); continue; }
        std::string type;
        if (value.contains("print_settings_id")) type = "process";
        else if (value.contains("filament_settings_id")) type = "filament";
        else if (value.contains("printer_settings_id")) type = "printer";
        else { skip(candidate.shown, "Not a Bambu Studio preset"); continue; }
        const auto text = [&](const char* key) { return value.contains(key) && value.at(key).is_string() ? value.at(key).get<std::string>() : std::string(); };
        auto name = text("name");
        if (name.empty()) name = candidate.path.stem().string();
        const auto version = Semver::parse(text("version"));
        if (!version) { skip(candidate.shown, "The file has no Bambu Studio version"); continue; }
        if (version->maj() > SEMVER.maj()) { skip(candidate.shown, "Made by a newer Bambu Studio"); continue; }
        incoming[type].insert(name);
        auto inherits = text("inherits");
        entries.push_back({candidate, std::move(bytes), std::move(value), name, std::move(inherits), type});
    }
    for (const auto& entry : entries) {
        auto& collection = entry.type == "process" ? static_cast<PresetCollection&>(bundle.prints)
                         : entry.type == "filament" ? static_cast<PresetCollection&>(bundle.filaments)
                                                    : static_cast<PresetCollection&>(bundle.printers);
        const auto check = user_preset_name_check(collection, entry.name);
        if (!check.at("ok").get<bool>()) { skip(entry.candidate.shown, check.at("message").get<std::string>()); continue; }
        if (check.at("replace").get<bool>() && !replace) { skip(entry.candidate.shown, "Already in your presets"); continue; }
        std::string base_id;
        if (!entry.inherits.empty()) {
            const auto* parent = collection.find_preset(entry.inherits, false);
            if ((!parent || parent->name != entry.inherits) && !incoming[entry.type].count(entry.inherits)) {
                skip(entry.candidate.shown, "Needs the preset \"" + entry.inherits + "\", which isn't on this iPad");
                continue;
            }
            if (parent && parent->name == entry.inherits) base_id = parent->setting_id;
        }
        const auto directory = entry.type == "process" ? PRESET_PRINT_NAME : entry.type == "filament" ? PRESET_FILAMENT_NAME : PRESET_PRINTER_NAME;
        fs::path folder = root / directory;
        if (entry.inherits.empty()) folder /= "base";
        fs::create_directories(folder, error);
        const auto target = folder / (entry.name + ".json");
        auto info = target; info.replace_extension(".info");
        auto source_info = entry.candidate.path; source_info.replace_extension(".info");
        const auto temporary = folder / (".import-" + entry.name + ".json");
        {
            std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
            output << entry.bytes;
            if (!output) { fs::remove(temporary, error); skip(entry.candidate.shown, "Can't write to the presets folder"); continue; }
        }
        fs::rename(temporary, target, error);
        if (error) { fs::remove(temporary, error); skip(entry.candidate.shown, "Can't write to the presets folder"); continue; }
        if (fs::exists(source_info) && source_info.parent_path() != staging) fs::copy_file(source_info, info, fs::copy_options::overwrite_existing, error);
        else std::ofstream(info) << "sync_info = \nuser_id = \nsetting_id = \nbase_id = " << base_id
                                 << "\nupdated_time = " << static_cast<long long>(std::time(nullptr)) << "\n";
        imported.push_back({{"type", entry.type}, {"name", entry.name}});
    }
    fs::remove_all(staging, error);
    for (PresetCollection* each : std::initializer_list<PresetCollection*>{&bundle.prints, &bundle.filaments, &bundle.printers})
        drop_user_presets(*each);
    json problems = json::array();
    load_user_collection(bundle.printers, Preset::TYPE_PRINTER, root, root / PRESET_PRINTER_NAME, problems);
    load_user_collection(bundle.prints, Preset::TYPE_PRINT, root, root / PRESET_PRINT_NAME, problems);
    load_user_collection(bundle.filaments, Preset::TYPE_FILAMENT, root, root / PRESET_FILAMENT_NAME, problems);
    impl_->user_problems = problems;
    impl_->tray_types.clear();
    return {{"imported", imported}, {"skipped", skipped}, {"problems", problems}};
}

namespace {
PresetCollection& user_collection(PresetBundle& bundle, const std::string& type) {
    if (type == "process") return bundle.prints;
    if (type == "filament") return bundle.filaments;
    if (type == "printer") return bundle.printers;
    throw std::invalid_argument("ProfileCatalog: preset type must be process, filament or printer");
}

const Preset& require_user_preset(const PresetCollection& collection, const std::string& name) {
    const auto* preset = collection.find_preset(name, false);
    if (!preset || preset->name != name) throw std::invalid_argument("\"" + name + "\" isn't one of your presets");
    if (!preset->is_user() || preset->file.empty()) throw std::invalid_argument("Only your own presets can be changed; \"" + name + "\" is a Bambu or project preset");
    return *preset;
}

std::vector<std::string> user_children(const PresetCollection& collection, const std::string& name) {
    std::vector<std::string> children;
    for (const auto& preset : collection) if (preset.is_user() && preset.inherits() == name) children.push_back(preset.name);
    return children;
}

void reload_user_folder(PresetBundle& bundle, const std::filesystem::path& root, json& problems) {
    for (PresetCollection* each : std::initializer_list<PresetCollection*>{&bundle.prints, &bundle.filaments, &bundle.printers})
        drop_user_presets(*each);
    problems = json::array();
    load_user_collection(bundle.printers, Preset::TYPE_PRINTER, root, root / PRESET_PRINTER_NAME, problems);
    load_user_collection(bundle.prints, Preset::TYPE_PRINT, root, root / PRESET_PRINT_NAME, problems);
    load_user_collection(bundle.filaments, Preset::TYPE_FILAMENT, root, root / PRESET_FILAMENT_NAME, problems);
}
} // namespace

nlohmann::json ProfileCatalog::delete_user_preset(const std::string& type, const std::string& name) {
    auto worker = impl_->enter_worker();
    namespace fs = std::filesystem;
    if (impl_->user_directory.empty()) invalid("the user preset folder isn't loaded");
    auto& collection = user_collection(impl_->bundle, type);
    const auto& preset = require_user_preset(collection, name);
    const auto children = user_children(collection, name);
    if (!children.empty())
        throw std::invalid_argument("Used by " + std::to_string(children.size()) + (children.size() == 1 ? " other preset: " : " other presets: ") +
                                    children.front() + (children.size() > 1 ? ", …" : ""));
    const fs::path file(preset.file);
    auto info = file; info.replace_extension(".info");
    std::error_code error;
    fs::remove(file, error);
    if (error) throw std::invalid_argument("The preset file couldn't be removed: " + error.message());
    fs::remove(info, error);
    reload_user_folder(impl_->bundle, impl_->user_directory, impl_->user_problems);
    impl_->tray_types.clear();
    return {{"problems", impl_->user_problems}};
}

nlohmann::json ProfileCatalog::rename_user_preset(const std::string& type, const std::string& from, const std::string& to) {
    auto worker = impl_->enter_worker();
    namespace fs = std::filesystem;
    if (impl_->user_directory.empty()) invalid("the user preset folder isn't loaded");
    auto& collection = user_collection(impl_->bundle, type);
    const auto& preset = require_user_preset(collection, from);
    if (to == from) return {{"problems", impl_->user_problems}};
    const auto check = user_preset_name_check(collection, to);
    if (!check.at("ok").get<bool>()) throw std::invalid_argument(check.at("message").get<std::string>());
    // A case-only rename names itself; any other existing name is refused.
    if (check.at("replace").get<bool>()) throw std::invalid_argument("\"" + to + "\" already exists");
    const fs::path old_file(preset.file);
    auto old_info = old_file; old_info.replace_extension(".info");
    const auto new_file = old_file.parent_path() / (to + ".json");
    auto new_info = new_file; new_info.replace_extension(".info");
    const auto children = user_children(collection, from);
    std::map<std::string, std::string> child_files;
    for (const auto& child : children)
        if (const auto* found = collection.find_preset(child, false); found && !found->file.empty()) child_files[child] = found->file;
    const auto id_key = type == "process" ? "print_settings_id" : type == "filament" ? "filament_settings_id" : "printer_settings_id";
    // ordered_json keeps the file's key order, so only the changed keys differ.
    auto read = [](const fs::path& path) {
        std::ifstream input(path, std::ios::binary);
        auto value = nlohmann::ordered_json::parse(input, nullptr, false);
        if (value.is_discarded() || !value.is_object()) throw std::invalid_argument("Can't read " + path.filename().string());
        return value;
    };
    auto write = [](const fs::path& path, const nlohmann::ordered_json& value) {
        const auto temporary = path.parent_path() / (".rename-" + path.filename().string());
        { std::ofstream output(temporary, std::ios::binary | std::ios::trunc); output << value.dump(4) << '\n';
          if (!output) throw std::invalid_argument("Can't write " + path.filename().string()); }
        fs::rename(temporary, path);
    };
    std::error_code error;
    try {
        auto value = read(old_file);
        value["name"] = to;
        if (value.contains(id_key) && value.at(id_key).is_array()) value[id_key] = nlohmann::ordered_json::array({to});
        else value[id_key] = to;
        write(new_file, value);
        if (fs::exists(old_info)) fs::copy_file(old_info, new_info, fs::copy_options::overwrite_existing);
        // Children last but before removing the old file: a failure part way
        // leaves both names, never a child pointing at nothing.
        for (const auto& [child, path] : child_files) {
            auto child_value = read(path);
            child_value["inherits"] = to;
            write(path, child_value);
        }
    } catch (const std::exception& failure) {
        fs::remove(new_file, error); fs::remove(new_info, error);
        reload_user_folder(impl_->bundle, impl_->user_directory, impl_->user_problems);
        throw std::invalid_argument(std::string("The preset couldn't be renamed: ") + failure.what());
    }
    fs::remove(old_file, error);
    if (old_info != new_info) fs::remove(old_info, error);
    reload_user_folder(impl_->bundle, impl_->user_directory, impl_->user_problems);
    impl_->tray_types.clear();
    return {{"problems", impl_->user_problems}};
}

nlohmann::json ProfileCatalog::compare_presets(const std::string& type, const std::string& left_name, const std::string& right_name) {
    auto worker = impl_->enter_worker();
    auto& collection = user_collection(impl_->bundle, type);
    auto find = [&](const std::string& name) -> const Preset& {
        const auto* preset = collection.find_preset(name, false);
        if (!preset || preset->name != name || preset->is_default) throw std::invalid_argument("\"" + name + "\" isn't on this iPad");
        return *preset;
    };
    const auto& left = find(left_name);
    const auto& right = find(right_name);
    static const std::set<std::string> skipped{"inherits", "print_settings_id", "filament_settings_id", "printer_settings_id",
                                               "version", "from", "name", "setting_id", "filament_id", "base_id"};
    std::set<std::string> keys;
    for (auto key : PresetCollection::dirty_options(&left, &right, true)) {
        if (const auto hash = key.find('#'); hash != std::string::npos) key.erase(hash);
        if (!skipped.count(key)) keys.insert(key);
    }
    json rows = json::array();
    for (const auto& key : keys) {
        const auto* a = left.config.option(key);
        const auto* b = right.config.option(key);
        rows.push_back({{"key", key}, {"left", a ? a->serialize() : std::string()}, {"right", b ? b->serialize() : std::string()}});
    }
    return {{"left", {{"name", left.name}, {"origin", preset_origin(left)}}},
            {"right", {{"name", right.name}, {"origin", preset_origin(right)}}},
            {"rows", std::move(rows)}};
}

nlohmann::json ProfileCatalog::summary(const std::string& printer_name, const std::string& process_name) {
    auto worker = impl_->enter_worker();
    const auto& bundle = impl_->bundle;
    const Preset* printer = printer_name.empty() ? nullptr : &require_preset(bundle.printers, printer_name);
    const Preset* process = process_name.empty() ? nullptr : &require_preset(bundle.prints, process_name);
    if (process && !printer) invalid("a compatibility process filter requires a printer");
    json result{{"source_revision", kSourceRevision}, {"vendor", "BBL"}, {"offline", true},
                {"loaded_count", impl_->loaded}, {"printers", json::array()},
                {"processes", json::array()}, {"filaments", json::array()}};
    const std::filesystem::path user_root(impl_->user_directory);
    const auto printer_children = inheritance_counts(bundle.printers);
    const auto process_children = inheritance_counts(bundle.prints);
    const auto filament_children = inheritance_counts(bundle.filaments);
    result["problems"] = impl_->user_problems;
    // Several nozzle sizes on one plate (2.9.1, rack printers such as the H3C): the model's sizes,
    // as its system presets' variants, and which size and flow pairs are made.
    std::map<std::string, std::set<std::string>> model_sizes;
    for (const auto& preset : bundle.printers)
        if (preset.is_system && is_single_ext_multi_nozzle(preset.config))
            model_sizes[preset.config.opt_string("printer_model")].insert(
                format_diameter_to_str(string_to_double_decimal_point(preset.config.opt_string("printer_variant"))));
    for (const auto& preset : bundle.printers) {
        auto row = preset_metadata(preset);
        add_origin(row, bundle.printers, preset, printer_children, user_root);
        // A fresh setup starts only with hotend types the printer's own default process can serve
        // (the H3C 0.8 presets list a TPU285 hotend their processes have no settings for).
        if (const auto* process = bundle.prints.find_preset(row.value("default_print_profile", std::string()), false);
            process && row.contains("nozzle_capabilities")) {
            const auto* extruders = preset.config.option<ConfigOptionEnumsGeneric>("extruder_type");
            for (std::size_t i = 0; i < row["nozzle_capabilities"].size(); ++i) {
                auto& fresh = row["nozzle_capabilities"][i]["default_configuration"];
                if (!fresh.is_array() || !extruders || i >= extruders->size()) continue;
                json kept = json::array();
                for (const auto& entry : fresh) {
                    const auto flow = static_cast<NozzleVolumeType>(entry.at("volume_type").get<int>());
                    if (process->config.get_index_for_extruder(int(i + 1), "print_extruder_id", static_cast<ExtruderType>(extruders->values[i]),
                                                               flow, "print_extruder_variant") >= 0)
                        kept.push_back(entry);
                }
                if (!kept.empty()) fresh = std::move(kept);
            }
        }
        const auto sizes = model_sizes.find(preset.config.opt_string("printer_model"));
        if (sizes != model_sizes.end() && is_single_ext_multi_nozzle(preset.config)) {
            json made = json::array();
            for (const auto& size : sizes->second)
                for (const auto flow : get_extruder_supported_nozzle_volume_types(preset.config, 0))
                    if (nozzle_variant_exists(size, flow)) made.push_back({{"diameter", size}, {"volume_type", static_cast<int>(flow)}});
            row["several_sizes"] = {{"sizes", sizes->second}, {"anchor", canonical_multi_nozzle_printer_variant()}, {"made", std::move(made)}};
        }
        result["printers"].push_back(std::move(row));
    }
    // For a rack printer: each filament family's sizes (a filament_id has one preset per nozzle
    // size; desktop's get_filament_nozzle_diameter_options offers the sizes those presets serve).
    std::map<std::string, std::set<std::string>> family_sizes;
    if (printer && is_single_ext_multi_nozzle(printer->config)) {
        std::vector<std::pair<std::string, PresetWithVendorProfile>> siblings;
        for (const auto& preset : bundle.printers)
            if (preset.is_system && preset.config.opt_string("printer_model") == printer->config.opt_string("printer_model"))
                siblings.emplace_back(format_diameter_to_str(string_to_double_decimal_point(preset.config.opt_string("printer_variant"))),
                                      bundle.printers.get_preset_with_vendor_profile(preset));
        for (const auto& preset : bundle.filaments) {
            if (preset.is_default) continue;
            const auto filament = bundle.filaments.get_preset_with_vendor_profile(preset);
            auto& sizes = family_sizes[preset.filament_id.empty() ? "name:" + preset.name : preset.filament_id];
            for (const auto& [size, machine] : siblings)
                if (!sizes.count(size) && is_compatible_with_printer(filament, machine)) sizes.insert(size);
        }
    }
    for (const auto& preset : bundle.prints) {
        auto row = preset_metadata(preset);
        add_origin(row, bundle.prints, preset, process_children, user_root);
        if (printer) row["compatible"] = is_compatible_with_printer(
            bundle.prints.get_preset_with_vendor_profile(preset), bundle.printers.get_preset_with_vendor_profile(*printer));
        result["processes"].push_back(std::move(row));
    }
    for (const auto& preset : bundle.filaments) {
        auto row = preset_metadata(preset);
        add_origin(row, bundle.filaments, preset, filament_children, user_root);
        // What the device side needs to set up a spool (AMSMaterialsSetting
        // temperature range and colours; AMSDryControl drying defaults/limits).
        // Serialized as the profile stores them; the app parses each vector.
        json device = json::object();
        for (const auto* key : {"nozzle_temperature_range_low", "nozzle_temperature_range_high", "default_filament_colour",
                                "filament_dev_ams_drying_temperature", "filament_dev_ams_drying_time",
                                "filament_dev_ams_drying_heat_distortion_temperature", "filament_dev_drying_softening_temperature",
                                "filament_dev_drying_cooling_temperature", "filament_dev_ams_drying_ams_limitations",
                                "filament_printable", "filament_extruder_compatibility", "filament_is_support"})
            if (const auto* option = preset.config.option(key)) device[key] = option->serialize();
        // The tray_type Bambu Studio sends for this preset (get_filament_type:
        // support filaments become PLA-S / PA-S / ABS-S).
        auto tray = impl_->tray_types.find(preset.name);
        if (tray == impl_->tray_types.end()) {
            DynamicPrintConfig resolved = preset.config;
            std::string displayed;
            tray = impl_->tray_types.emplace(preset.name, resolved.get_filament_type(displayed)).first;
        }
        device["tray_type"] = tray->second;
        row["device"] = std::move(device);
        if (printer) {
            const auto filament = bundle.filaments.get_preset_with_vendor_profile(preset);
            const auto machine = bundle.printers.get_preset_with_vendor_profile(*printer);
            row["compatible"] = is_compatible_with_printer(filament, machine) &&
                (!process || is_compatible_with_print(filament, bundle.prints.get_preset_with_vendor_profile(*process), machine));
            const auto family = family_sizes.find(preset.filament_id.empty() ? "name:" + preset.name : preset.filament_id);
            if (family != family_sizes.end()) row["nozzle_sizes"] = family->second;
        }
        result["filaments"].push_back(std::move(row));
    }
    return result;
}

EffectiveProfile ProfileCatalog::compose(const nlohmann::json& selection, bool resolve_variants) {
    auto worker = impl_->enter_worker();
    if (!selection.is_object()) invalid("selection must be an object");
    const std::set<std::string> allowed{"printer", "process", "filaments", "filament_map", "filament_volume_map", "nozzle_configuration", "nozzle_volume_types", "filament_map_mode", "filament_nozzle_map", "overrides",
                                        "multi_nozzle_diameter_mode", "filament_nozzle_diameters"};
    for (auto it = selection.begin(); it != selection.end(); ++it)
        if (!allowed.count(it.key())) invalid("unknown selection field: " + it.key());
    const auto printer_name = required_string(selection, "printer");
    const auto process_name = required_string(selection, "process");
    if (!selection.contains("filaments") || !selection.at("filaments").is_array() || selection.at("filaments").empty())
        invalid("at least one ordered filament selection is required");
    if (selection.at("filaments").size() > static_cast<std::size_t>(EnforcerBlockerType::ExtruderMax))
        invalid("material count exceeds the core assignment limit");
    std::vector<std::string> materials;
    for (const auto& value : selection.at("filaments")) {
        if (!value.is_string() || value.get<std::string>().empty()) invalid("filaments must be nonempty preset names");
        materials.push_back(value.get<std::string>());
    }
    auto& bundle = impl_->bundle;
    const auto& printer = require_preset(bundle.printers, printer_name);
    const auto& process = require_preset(bundle.prints, process_name);
    const auto nozzles = extent(printer.config, "nozzle_diameter");
    if (!nozzles) invalid("printer has no nozzles");
    // Several nozzle sizes on one plate (2.9.1, H3C, desktop's "Multi-diameter mode"): each hotend has
    // its own size, each filament names the size it prints with, and the printer preset stays on the
    // model's 0.4 mm variant (canonical_multi_nozzle_printer_variant).
    bool several_sizes = false;
    if (selection.contains("multi_nozzle_diameter_mode")) {
        if (!selection.at("multi_nozzle_diameter_mode").is_boolean()) invalid("multi_nozzle_diameter_mode must be true or false");
        several_sizes = selection.at("multi_nozzle_diameter_mode").get<bool>();
    }
    std::set<std::string> model_sizes;
    SizedSlots sized_slots;
    std::vector<std::string> filament_sizes;
    if (several_sizes) {
        if (!is_single_ext_multi_nozzle(printer.config))
            invalid("Several nozzle sizes on one plate need a printer with a hotend rack");
        if (printer.config.opt_string("printer_variant") != canonical_multi_nozzle_printer_variant())
            invalid(std::string("Several nozzle sizes use this printer's ") + canonical_multi_nozzle_printer_variant() + " mm preset");
        for (const auto& preset : bundle.printers)
            if (preset.is_system && preset.config.opt_string("printer_model") == printer.config.opt_string("printer_model"))
                model_sizes.insert(format_diameter_to_str(string_to_double_decimal_point(preset.config.opt_string("printer_variant"))));
        const auto& sizes = selection.contains("filament_nozzle_diameters") ? selection.at("filament_nozzle_diameters") : json();
        if (!sizes.is_array() || sizes.size() != materials.size())
            invalid("Several nozzle sizes need one nozzle size per filament");
        for (const auto& size : sizes) {
            if (!size.is_string() || size.get<std::string>().empty()) invalid("Each filament needs a nozzle size");
            filament_sizes.push_back(format_diameter_to_str(string_to_double_decimal_point(size.get<std::string>())));
        }
    } else if (selection.contains("filament_nozzle_diameters")) {
        invalid("A nozzle size per filament needs several-sizes mode");
    }
    const auto configured_nozzles = nozzle_configuration(selection, printer, nozzles,
                                                         several_sizes ? &model_sizes : nullptr, several_sizes ? &sized_slots : nullptr);
    std::set<std::string> slot_sizes;
    std::set<std::pair<std::string, NozzleVolumeType>> slot_variants;
    for (const auto& extruder : sized_slots)
        for (const auto& [size, flow] : extruder) { slot_sizes.insert(size); slot_variants.emplace(size, flow); }
    compatible_selection(bundle, printer, process, materials,
                         several_sizes ? sibling_printers(bundle, printer, slot_sizes) : std::vector<const Preset*>{});
    auto configured_modes = mapping(selection, "nozzle_volume_types", nozzles, 0, 0, static_cast<int>(nvtCount) - 1);
    for (std::size_t i = 0; i < nozzles; ++i) {
        if (!selection.contains("nozzle_volume_types"))
            configured_modes[i] = configured_nozzles[i].size() > 1 ? nvtHybrid : configured_nozzles[i].begin()->first;
        const auto mode = static_cast<NozzleVolumeType>(configured_modes[i]);
        if (mode != nvtHybrid && !get_extruder_supported_nozzle_volume_types(printer.config, static_cast<int>(i)).count(mode))
            invalid("nozzle_volume_types names an unsupported flow mode");
    }
    auto filament_map = mapping(selection, "filament_map", materials.size(), 1, 1, static_cast<int>(nozzles));
    auto volume_map = mapping(selection, "filament_volume_map", materials.size(), 0, 0, static_cast<int>(nvtE3DHighFlow));
    ConfigOptionEnum<FilamentMapMode> route_mode(fmmAutoForFlush);
    if (selection.contains("filament_map_mode") &&
        (!selection.at("filament_map_mode").is_string() || !route_mode.deserialize(selection.at("filament_map_mode").get<std::string>())))
        invalid("unsupported filament mapping mode");
    std::vector<int> nozzle_map;
    if (selection.contains("filament_nozzle_map"))
        nozzle_map = mapping(selection, "filament_nozzle_map", selection.at("filament_nozzle_map").size(), 0, 0, std::numeric_limits<int>::max());
    if (route_mode.value == fmmNozzleManual && nozzle_map.size() != materials.size())
        invalid("Nozzle Manual requires one logical nozzle-group ID per material");
    for (int type : volume_map)
        if (type != nvtStandard && type != nvtHighFlow && type != nvtTPUHighFlow && type != nvtTPU285 && type != nvtE3DHighFlow)
            invalid("filament_volume_map must name a concrete supported nozzle volume type");

    // Re-select real immutable presets to discard any previous edited state.
    // All inheritance and Preset::normalize calls happened in the upstream loader.
    bundle.printers.select_preset_by_name(printer_name, true, true);
    bundle.prints.select_preset_by_name(process_name, true, true);
    bundle.filaments.select_preset_by_name(materials.front(), true, true);
    bundle.project_config = PresetBundle().project_config;
    // Before the nozzles are read: in this mode a rack hotend keeps its own size (NozzleInventory).
    bundle.project_config.option<ConfigOptionBool>("multi_nozzle_diameter_mode", true)->value = several_sizes;
    bundle.project_config.set_key_value("filament_map_mode", route_mode.clone());
    if (selection.contains("filament_nozzle_map"))
        bundle.project_config.option<ConfigOptionInts>("filament_nozzle_map")->values = nozzle_map;
    expand_default_purge_planes(bundle.project_config, nozzles);
    bundle.on_extruders_count_changed(static_cast<int>(nozzles), true);
    // 2.9.1: the nozzles of each extruder live in PresetBundle::nozzle_inventory, which writes the
    // nozzle keys into project_config itself. The assignment above replaced those keys, and the
    // printer was reselected, so the inventory reads the printer again (NozzleInventory.hpp).
    bundle.nozzle_inventory.close_project();
    bundle.nozzle_inventory.select_printer(bundle.printers);
    bundle.set_num_filaments(static_cast<unsigned int>(materials.size()));
    bundle.filament_presets = materials;
    auto* nozzle_types = bundle.project_config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");
    const auto* extruder_types = printer.config.option<ConfigOptionEnumsGeneric>("extruder_type");
    if (!nozzle_types || nozzle_types->size() != nozzles || !extruder_types || extruder_types->size() != nozzles)
        invalid("nozzle volume mapping does not match logical extruder count");
    for (std::size_t i = 0; i < nozzles; ++i) {
        nozzle_types->values[i] = configured_modes[i];
        for (const auto& [flow, count] : configured_nozzles[i]) {
            const auto type = static_cast<ExtruderType>(extruder_types->values[i]);
            if (count > 0 || flow == configured_modes[i])
                require_variant(printer.config, static_cast<int>(i + 1), type, flow, "printer_extruder_id", "printer_extruder_variant", "printer");
            // A hotend type the process has no settings for can't be in the setup (Bambu's H3C 0.8
            // processes have none for TPU285): say which, instead of failing later on identities.
            if (count > 0 && process.config.get_index_for_extruder(static_cast<int>(i + 1), "print_extruder_id", type, flow, "print_extruder_variant") < 0)
                invalid("The process \"" + process.name + "\" has no settings for a " + get_nozzle_volume_type_string(flow) +
                        " hotend. Leave that hotend out of the nozzle setup or choose another nozzle size.");
        }
        // The configured count per flow type is this composition's own choice (the User layer).
        // The preset's own mix keeps the preset's slot order (H3C: the TPU hotend is the eighth
        // of nine); any other mix fills the slots type by type, as desktop's count dialog does.
        const int slot_count = printer.config.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count")->values[i];
        if (several_sizes) {
            ExtruderSlots slots;
            for (const auto& [size, flow] : sized_slots[i]) slots.push_back({size, flow, NozzleSlotStatus::Normal});
            bundle.nozzle_inventory.user_set_slots(static_cast<int>(i), std::move(slots));
        } else if (configured_nozzles[i] == count_default_nozzle_volume_types(printer.config, static_cast<int>(i), slot_count)) {
            const auto diameter = format_diameter_to_str(string_to_double_decimal_point(printer.config.opt_string("printer_variant")));
            ExtruderSlots slots;
            for (int slot = 0; slot < slot_count; ++slot)
                slots.push_back({diameter, get_default_nozzle_volume_type(printer.config, static_cast<int>(i), slot), NozzleSlotStatus::Normal});
            bundle.nozzle_inventory.user_set_slots(static_cast<int>(i), std::move(slots));
        } else {
            bundle.nozzle_inventory.user_set_counts(static_cast<int>(i), configured_nozzles[i]);
        }
        nozzle_types->values[i] = configured_modes[i];
    }
    // full_config resolves variants before it exports ExtruderNozzleStat. Seed
    // the same stats in project_config so Hybrid resolves every configured flow.
    bundle.project_config.option<ConfigOptionStrings>("extruder_nozzle_stats")->values =
        save_extruder_nozzle_stats_to_string(configured_nozzles);
    if (several_sizes) {
        // Each filament on its own size: the engine moves it to that size's preset of the same filament
        // (set_filament_nozzle_diameter, as desktop's per-filament nozzle choice does).
        bundle.project_config.option<ConfigOptionStrings>("filament_diameter_map", true)->values.assign(materials.size(), std::string());
        for (std::size_t i = 0; i < materials.size(); ++i) {
            const auto& size = filament_sizes[i];
            if (!slot_sizes.count(size))
                invalid("Filament " + std::to_string(i + 1) + " prints with a " + size + " mm nozzle, but no hotend is that size");
            if (!bundle.set_filament_nozzle_diameter(i, size))
                invalid("Filament " + std::to_string(i + 1) + " has no preset for a " + size + " mm nozzle");
            materials[i] = bundle.filament_presets[i];
        }
        bundle.filaments.select_preset_by_name(materials.front(), true, true);
    }
    DynamicPrintConfig routing = printer.config;
    routing.apply(bundle.project_config);
    validate_nozzle_stats(routing, nozzles);
    auto resolution_map = filament_map;
    auto resolution_volume_map = volume_map;
    for (std::size_t i = 0; i < materials.size(); ++i) {
        const auto extruder = static_cast<std::size_t>(filament_map[i] - 1);
        if (!selection.contains("filament_volume_map")) {
            if (configured_modes[extruder] == nvtHybrid && !is_auto_filament_map_mode(route_mode.value))
                invalid("filament_volume_map is required for a mixed-flow logical extruder");
            volume_map[i] = configured_modes[extruder] == nvtHybrid ? nvtStandard : configured_modes[extruder];
        }
        const auto flow = static_cast<NozzleVolumeType>(volume_map[i]);
        const auto configured = configured_nozzles[extruder].find(flow);
        const auto& material = require_preset(bundle.filaments, materials[i]).config;
        // Several sizes: the flow must also be there at the filament's own size.
        const auto at_size = [&](NozzleVolumeType candidate) { return !several_sizes || slot_variants.count({filament_sizes[i], candidate}) > 0; };
        const bool available = configured != configured_nozzles[extruder].end() && configured->second > 0 && at_size(flow) &&
            material.get_index_for_extruder(filament_map[i], "", static_cast<ExtruderType>(extruder_types->values[extruder]), flow, "filament_extruder_variant") >= 0;
        resolution_map[i] = filament_map[i]; resolution_volume_map[i] = volume_map[i];
        if (!available && is_auto_filament_map_mode(route_mode.value)) {
            bool found = false;
            for (std::size_t e = 0; e < nozzles && !found; ++e)
                for (const auto& [candidate, count] : configured_nozzles[e])
                    if (count > 0 && at_size(candidate) &&
                        material.get_index_for_extruder(static_cast<int>(e + 1), "", static_cast<ExtruderType>(extruder_types->values[e]), candidate, "filament_extruder_variant") >= 0) {
                        resolution_map[i] = static_cast<int>(e + 1); resolution_volume_map[i] = candidate; found = true; break;
                    }
            if (!found && several_sizes)
                invalid("Filament " + std::to_string(i + 1) + " has no " + filament_sizes[i] + " mm hotend it can print with");
            if (!found) invalid("automatic grouping has no configured nozzle with an exact material variant: " + materials[i]);
        } else if (!available && several_sizes) {
            invalid("Filament " + std::to_string(i + 1) + " has no " + filament_sizes[i] + " mm " + get_nozzle_volume_type_string(flow) + " hotend");
        } else if (!available) invalid("filament_volume_map has no configured nozzle with an exact material variant");
    }

    // The process needs settings for every flow a filament prints with (checked here, after
    // automatic grouping chose the flows); an unused hotend's flow needs none.
    for (std::size_t i = 0; i < materials.size(); ++i) {
        const auto e = static_cast<std::size_t>(resolution_map[i] - 1);
        require_variant(process.config, resolution_map[i], static_cast<ExtruderType>(extruder_types->values[e]),
                        static_cast<NozzleVolumeType>(resolution_volume_map[i]), "print_extruder_id", "print_extruder_variant", "process");
    }
    EffectiveProfile output;
    output.config = bundle.full_config(true, resolution_map, resolution_volume_map);
    output.config.option<ConfigOptionInts>("filament_map")->values = filament_map;
    output.config.option<ConfigOptionInts>("filament_volume_map")->values = volume_map;
    // set_num_filaments resizes this unused map even outside Nozzle Manual.
    // Preserve an imported exact ID vector whenever the client supplied it.
    if (selection.contains("filament_nozzle_map")) output.config.option<ConfigOptionInts>("filament_nozzle_map")->values = nozzle_map;
    if (selection.contains("overrides")) apply_overrides(output.config, selection.at("overrides"));
    {
        std::size_t physical = materials.size();
        if (const auto* mixed = output.config.option<ConfigOptionBools>("filament_is_mixed"))
            for (const auto value : mixed->values) if (value && physical > 0) --physical;
        if (physical > MAX_PHYSICAL_FILAMENT_COUNT)
            invalid("A project holds up to " + std::to_string(MAX_PHYSICAL_FILAMENT_COUNT) + " filaments (mixed filaments don't count).");
    }
    const auto cardinalities = validate_cardinalities(output.config, materials.size());
    const auto errors = output.config.validate(true);
    if (!errors.empty()) invalid("effective configuration is invalid: " + json(errors).dump());
    // Fail before Engine::profiles can apply/checkpoint an unserializable
    // configuration. In particular, non-nullable vectors must not contain nil.
    (void)serialized_options(output.config);
    output.metadata = {{"source_revision", kSourceRevision}, {"composer", "Slic3r::PresetBundle::full_config(true)"},
                       {"selection", selection}, {"cardinalities", cardinalities}, {"printer", preset_metadata(printer)},
                       {"process", preset_metadata(process)}, {"filaments", json::array()}};
    for (const auto& name : materials) output.metadata["filaments"].push_back(preset_metadata(require_preset(bundle.filaments, name)));
    output.metadata["selection"]["filament_map"] = filament_map;
    output.metadata["selection"]["filament_volume_map"] = volume_map;
    output.metadata["selection"]["nozzle_configuration"] = nozzle_configuration_json(configured_nozzles);
    if (several_sizes) {
        // The hotends in slot order, runs of one size and flow kept together.
        json sized = json::array();
        for (const auto& extruder : sized_slots) {
            json runs = json::array();
            for (const auto& [size, flow] : extruder) {
                if (!runs.empty() && runs.back().at("diameter") == size && runs.back().at("volume_type") == static_cast<int>(flow))
                    runs.back()["count"] = runs.back().at("count").get<int>() + 1;
                else runs.push_back({{"diameter", size}, {"volume_type", static_cast<int>(flow)}, {"count", 1}});
            }
            sized.push_back(std::move(runs));
        }
        output.metadata["selection"]["nozzle_configuration"] = std::move(sized);
    }
    output.metadata["selection"]["nozzle_volume_types"] = configured_modes;
    output.metadata["selection"]["filament_map_mode"] = route_mode.serialize();
    output.metadata["selection"]["filament_nozzle_map"] = output.config.option<ConfigOptionInts>("filament_nozzle_map")->values;
    output.metadata["selection"]["filaments"] = materials;  // several sizes: each size's own preset
    if (several_sizes) output.metadata["selection"]["filament_nozzle_diameters"] = filament_sizes;
    if (!resolve_variants) {
        if (selection.contains("overrides")) invalid("Authoring preset baseline cannot contain resolved overrides");
        output.config = bundle.full_config(false, resolution_map, resolution_volume_map);
        output.metadata["composer"] = "Slic3r::PresetBundle::full_config(false)";
    }
    return output;
}

ProfileCatalog::DeviceRowWidths ProfileCatalog::filament_device_widths(const std::vector<std::string>& materials) {
    auto worker = impl_->enter_worker();
    return detail::filament_device_widths(impl_->bundle, materials);
}

std::string ProfileCatalog::printer_model_id(const Slic3r::DynamicPrintConfig& effective) {
    auto worker = impl_->enter_worker();
    return impl_->printer_identity(effective).second;
}

std::string ProfileCatalog::printer_vendor_id(const Slic3r::DynamicPrintConfig& effective) {
    auto worker = impl_->enter_worker();
    return impl_->printer_identity(effective).first;
}

nlohmann::json ProfileCatalog::serialized_options(const Slic3r::DynamicPrintConfig& config) {
    json result = json::object();
    for (const auto& key : config.keys()) {
        const auto* option = config.option(key);
        const auto* definition = config.def()->get(key);
        if (!definition || !option) invalid("cannot serialize unknown option: " + key);
        try {
            if (option->type() == coEnum || option->type() == coEnums) {
                // create_default_option also binds nullable enum vectors; the
                // upstream empty factory does not support coEnums + nullable.
                std::unique_ptr<ConfigOption> bound(definition->create_default_option());
                bound->set(option);
                result[key] = bound->serialize();
            } else result[key] = option->serialize();
        } catch (const std::exception& error) {
            invalid("cannot serialize " + key + " (type=" + schema_type(option->type()) +
                    ", nullable=" + (option->nullable() ? "true" : "false") + "): " + error.what());
        }
    }
    return result;
}

nlohmann::json ProfileCatalog::settings_schema(const Slic3r::ConfigDef& registry) {
    json definitions = json::array();
    json warnings = json::array();
    for (const auto& entry : registry.options) {
        const auto& definition = entry.second;
        if (definition.printer_technology == ptSLA) continue;
        json row{{"key", entry.first}, {"type", schema_type(definition.type)},
                 {"label", definition.label}, {"full_label", definition.full_label}, {"category", definition.category},
                 {"description", definition.tooltip}, {"unit", definition.sidetext},
                 {"mode", schema_mode(definition.mode)}, {"enum_choices", schema_choices(entry.first, definition, warnings)},
                 {"readonly", definition.readonly}, {"nullable", definition.nullable},
                 {"multiline", definition.multiline}, {"aliases", definition.aliases},
                 {"preset_scopes", preset_scopes(entry.first)},
                 {"per_material", resolved_per_material_option(entry.first, definition.type)},
                 {"technology", definition.printer_technology == ptFFF ? "fff" : "common"}};
        // The sentinels mean unspecified, not enormous usable input bounds.
        // Preserve declared percent and float-or-percent bounds verbatim; the
        // GUI's max_literal warning threshold is not a validation maximum.
        if (definition.min != ConfigOptionDef::min_default) row["minimum"] = definition.min;
        if (definition.max != ConfigOptionDef::max_default) row["maximum"] = definition.max;
        definitions.push_back(std::move(row));
    }
    return {{"version", 2}, {"definitions", std::move(definitions)}, {"warnings", std::move(warnings)}};
}

void ProfileCatalog::apply_overrides(Slic3r::DynamicPrintConfig& config, const nlohmann::json& overrides) {
    if (!overrides.is_object()) invalid("overrides must be canonical option to serialized string mappings");
    DynamicPrintConfig changed = config;
    const std::set<std::string> structural{"printer_technology", "printer_settings_id", "printer_model", "printer_variant",
        "print_settings_id", "filament_settings_id", "filament_ids", "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "filament_self_index",
        "nozzle_diameter", "nozzle_volume_type", "default_nozzle_volume_type", "extruder_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new",
        "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant", "filament_extruder_variant"};
    for (auto it = overrides.begin(); it != overrides.end(); ++it) {
        const auto* definition = config.def()->get(it.key());
        if (!definition || !config.has(it.key())) invalid("unknown effective option override: " + it.key());
        if (!it.value().is_string()) invalid("override must use upstream serialized string: " + it.key());
        if (structural.count(it.key())) invalid("topology/preset identity must be selected through the catalog, not overridden: " + it.key());
        validate_numeric_input(it.key(), *definition, it.value().get<std::string>());
        // Deserialize directly through the matching definition, which cannot invoke
        // legacy aliases or silently drop a retired key.
        std::unique_ptr<ConfigOption> value(definition->create_default_option());
        if (!value->deserialize(it.value().get<std::string>())) invalid("invalid serialized value for " + it.key());
        changed.set_key_value(it.key(), value.release());
    }
    if (overrides.contains("extruder_ams_count") || overrides.contains("has_filament_switcher") ||
        overrides.contains("enable_filament_dynamic_map"))
        if (auto issue = x2d_ams_issue(changed); !issue.empty()) invalid(issue);
    // A filament color is #RRGGBB or #RRGGBBAA, as desktop writes it.
    if (overrides.contains("filament_colour"))
        if (const auto* colors = changed.option<ConfigOptionStrings>("filament_colour"))
            for (std::size_t i = 0; i < colors->values.size(); ++i) {
                const auto& c = colors->values[i];
                const bool hex = (c.size() == 7 || c.size() == 9) && c[0] == '#' &&
                    std::all_of(c.begin() + 1, c.end(), [](char x) { return std::isxdigit(static_cast<unsigned char>(x)) != 0; });
                if (!hex) invalid("Filament " + std::to_string(i + 1) + "'s color must be a color like #FF8800, not \"" + c + "\"");
            }
    // A mixed filament is made of filaments of one material family (desktop refuses
    // "Mixing filaments of different types").
    const auto* mixed = changed.option<ConfigOptionBools>("filament_is_mixed");
    const auto* components = changed.option<ConfigOptionStrings>("filament_mixed_components");
    const auto* types = changed.option<ConfigOptionStrings>("filament_type");
    if (mixed && components && types && (overrides.contains("filament_is_mixed") || overrides.contains("filament_mixed_components")))
        for (std::size_t slot = 0; slot < mixed->values.size() && slot < components->values.size(); ++slot) {
            if (!mixed->values[slot]) continue;
            std::string family;
            std::istringstream parts(components->values[slot]); std::string part;
            while (std::getline(parts, part, ',')) {
                const int id = std::atoi(part.c_str());
                if (id < 1 || std::size_t(id) > types->values.size()) continue;  // validated by the engine below
                const auto& type = types->values[std::size_t(id) - 1];
                if (family.empty()) family = type;
                else if (!color_decompose_material_family_matches(family, type))
                    invalid("Mixed filament " + std::to_string(slot + 1) + " mixes " + family + " and " + type +
                            ". A mix is made of one material.");
            }
        }
    config = std::move(changed);
}

nlohmann::json ProfileCatalog::repair_value_extents(Slic3r::DynamicPrintConfig& config, std::size_t materials) {
    nlohmann::json repaired = nlohmann::json::array();
    const auto size_of = [&](const char* key) -> std::size_t {
        const auto* option = config.option(key);
        return option && option->is_vector() ? static_cast<const ConfigOptionVectorBase*>(option)->size() : 0;
    };
    const auto nozzles = size_of("nozzle_diameter");
    const auto printer_variants = size_of("printer_extruder_variant");
    const auto process_variants = size_of("print_extruder_variant");
    const auto filament_variants = size_of("filament_extruder_variant");
    if (!materials || !nozzles) return repaired;
    const auto& defaults = FullPrintConfig::defaults();
    const auto fix = [&](const std::string& key, std::size_t expected) {
        if (!expected) return;
        auto* option = config.option(key);
        if (!option || !option->is_vector()) return;
        auto* vector = static_cast<ConfigOptionVectorBase*>(option);
        if (vector->size() == expected) return;
        const auto was = option->serialize();
        if (const auto* fallback = defaults.option(key); fallback && fallback->type() == option->type()) option->set(fallback);
        vector->resize(expected);
        repaired.push_back({{"key", key}, {"was", was}, {"now", option->serialize()}});
    };
    for (const auto& key : printer_extruder_options)
        if (key != "extruder_printable_area" && key != "extruder_printable_height") fix(key, nozzles);
    for (const auto& key : printer_options_with_variant_1) fix(key, printer_variants);
    for (const auto& key : printer_options_with_variant_2) fix(key, printer_variants * 2);
    for (const auto& key : print_options_with_variant) fix(key, process_variants);
    static const std::set<std::string> identity{"filament_map", "filament_volume_map", "filament_self_index", "filament_settings_id",
                                                "filament_ids", "filament_extruder_variant", "filament_nozzle_map"};
    for (const auto& key : Preset::filament_options()) {
        const auto* value = config.option(key);
        if (value && !identity.count(key) && resolved_per_material_option(key, value->type()))
            fix(key, filament_options_with_variant.count(key) ? filament_variants : materials);
    }
    fix("flush_multiplier", nozzles);
    fix("flush_multiplier_fast", nozzles);
    fix("flush_volumes_matrix", nozzles * materials * materials);
    return repaired;
}

nlohmann::json ProfileCatalog::validate_cardinalities(const Slic3r::DynamicPrintConfig& config, std::size_t materials) {
    if (!materials) invalid("material count must be positive");
    const auto nozzles = extent(config, "nozzle_diameter");
    if (!nozzles) invalid("nozzle count must be positive");
    require_extent(config, "flush_volumes_matrix", nozzles * materials * materials, "purge matrix");
    for (const auto* key : {"flush_multiplier", "flush_multiplier_fast"})
        require_extent(config, key, nozzles, "purge nozzle");
    for (const auto* key : {"flush_volumes_matrix", "flush_multiplier", "flush_multiplier_fast"}) {
        const auto* values = dynamic_cast<const ConfigOptionFloats*>(config.option(key));
        if (!values || !std::all_of(values->values.begin(), values->values.end(), [](double value) { return std::isfinite(value); }))
            invalid(std::string("non-finite or invalid purge option: ") + key);
    }
    const auto printer_variants = extent(config, "printer_extruder_variant");
    const auto process_variants = extent(config, "print_extruder_variant");
    if (!printer_variants || !process_variants) invalid("resolved printer/process variants are empty");
    for (const auto& key : printer_extruder_options) {
        // Upstream's single-nozzle path uses printable_area. The empty default
        // extruder_printable_area is intentional (PrintConfig::get_bed_shape;
        // Print::get_extruder_shared_printable_polygon). Multi-nozzle printers
        // require their explicit polygons because that path accesses front().
        // PrintObject::detect_extruder_geometric_unprintables likewise returns
        // early for one nozzle before reading the optional per-extruder height.
        if ((key == "extruder_printable_area" || key == "extruder_printable_height") && nozzles == 1 && extent(config, key) == 0) continue;
        if (config.has(key)) require_extent(config, key, nozzles, "nozzle");
    }
    require_extent(config, "nozzle_volume_type", nozzles, "nozzle");
    const auto available_nozzles = validate_nozzle_stats(config, nozzles);
    validate_variant_identities(config, available_nozzles);
    for (const auto& key : printer_options_with_variant_1)
        if (config.has(key)) require_extent(config, key, printer_variants, "printer variant");
    for (const auto& key : printer_options_with_variant_2)
        if (config.has(key)) require_extent(config, key, printer_variants * 2, "printer variant with normal/silent modes");
    for (const auto& key : print_options_with_variant)
        if (config.has(key)) require_extent(config, key, process_variants, "process variant");
    for (const auto& key : Preset::filament_options()) {
        const auto* value = config.option(key);
        if (value && resolved_per_material_option(key, value->type()))
            require_extent(config, key, materials, "resolved material");
    }
    for (const auto* key : {"filament_map", "filament_volume_map", "filament_self_index", "filament_settings_id", "filament_ids"})
        require_extent(config, key, materials, "material identity");
    // These raw indexed paths are independently guarded, even if upstream changes
    // the membership of one of the general option sets above.
    require_extent(config, "filament_shrink", materials, "raw material shrink (PrintObjectSlice)");
    require_extent(config, "filament_bridge_speed", materials, "raw material bridge speed (PrintObject)");
    require_extent(config, "filament_extruder_variant", materials, "resolved material variant identity");
    const auto* maps = config.option<ConfigOptionInts>("filament_map");
    const auto* volumes = config.option<ConfigOptionInts>("filament_volume_map");
    const auto* extruders = config.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto* filament_variants = config.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* self = config.option<ConfigOptionInts>("filament_self_index");
    const auto* mode_option = config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    if (!mode_option) invalid("filament mapping mode is missing");
    const auto mode = mode_option->value;
    const bool automatic = is_auto_filament_map_mode(mode);
    if (!automatic && mode != fmmManual && mode != fmmNozzleManual) invalid("unknown effective filament mapping mode");
    const auto concrete_flows = get_valid_nozzle_volume_type();
    for (std::size_t i = 0; i < materials; ++i) {
        if (maps->values[i] < 1 || maps->values[i] > static_cast<int>(nozzles)) invalid("material to nozzle mapping outside nozzle bounds");
        if (!concrete_flows.count(static_cast<NozzleVolumeType>(volumes->values[i])))
            invalid("material flow mapping must name a concrete nozzle volume type");
        const auto extruder = static_cast<std::size_t>(maps->values[i] - 1);
        const auto flow = static_cast<NozzleVolumeType>(volumes->values[i]);
        const auto configured = available_nozzles[extruder].find(flow);
        if (!automatic) {
            if (configured == available_nozzles[extruder].end() || configured->second <= 0)
                invalid("material flow has no positive configured nozzle on its logical extruder; review every material slot");
            if (filament_variants->values[i] != get_extruder_variant_string(static_cast<ExtruderType>(extruders->values[extruder]), flow))
                invalid("resolved material variant disagrees with its logical extruder and flow mapping");
        } else {
            bool candidate = false;
            for (std::size_t e = 0; e < nozzles; ++e)
                for (const auto& [candidate_flow, count] : available_nozzles[e])
                    candidate |= count > 0 && filament_variants->values[i] == get_extruder_variant_string(static_cast<ExtruderType>(extruders->values[e]), candidate_flow);
            if (!candidate) invalid("automatic grouping has no configured nozzle for a retained material variant; full multi-variant authoring requires review");
        }
        if (self->values[i] != static_cast<int>(i + 1)) invalid("resolved filament variants no longer match ordered materials");
    }
    if (mode == fmmNozzleManual) {
        require_extent(config, "filament_nozzle_map", materials, "manual logical nozzle assignment");
        const auto* nozzle_map = config.option<ConfigOptionInts>("filament_nozzle_map");
        std::map<int, std::pair<int, int>> identities;
        std::map<std::pair<int, int>, std::set<int>> used_groups;
        for (std::size_t i = 0; i < materials; ++i) {
            const auto group = nozzle_map->values[i];
            if (group < 0) invalid("manual logical nozzle-group IDs must be nonnegative");
            const auto route = std::make_pair(maps->values[i], volumes->values[i]);
            auto [it, inserted] = identities.emplace(group, route);
            if (!inserted && it->second != route) invalid("one manual nozzle-group ID cannot name different extruders or flows");
            used_groups[route].insert(group);
        }
        for (const auto& [route, groups] : used_groups)
            if (groups.size() > static_cast<std::size_t>(available_nozzles[route.first - 1].at(static_cast<NozzleVolumeType>(route.second))))
                invalid("manual logical nozzle assignments exceed configured flow count");
    }
    return {{"materials", materials}, {"nozzles", nozzles}, {"printer_variants", printer_variants},
            {"process_variants", process_variants}, {"filament_variants", extent(config, "filament_extruder_variant")},
            {"purge_matrix", extent(config, "flush_volumes_matrix")}, {"purge_multipliers", extent(config, "flush_multiplier")},
            {"raw_filament_shrink", extent(config, "filament_shrink")},
            {"raw_filament_bridge_speed", extent(config, "filament_bridge_speed")}};
}

nlohmann::json ProfileCatalog::nozzle_inventory(const Slic3r::DynamicPrintConfig& config) {
    return nozzle_configuration_json(validate_nozzle_stats(config, extent(config, "nozzle_diameter")));
}

void ProfileCatalog::resolve_missing_filament_ids(Slic3r::DynamicPrintConfig& config) {
    auto worker = impl_->enter_worker();
    auto* ids = config.option<ConfigOptionStrings>("filament_ids", false);
    const auto* names = config.option<ConfigOptionStrings>("filament_settings_id");
    const auto* types = config.option<ConfigOptionStrings>("filament_type");
    if (!ids || !names || !types || names->size() != ids->size() || types->size() != ids->size()) return;
    for (std::size_t i = 0; i < ids->size(); ++i) {
        if (!ids->values[i].empty() || names->values[i].empty() || types->values[i].empty()) continue;
        const auto* preset = impl_->bundle.filaments.find_preset(names->values[i], false);
        if (!preset || !preset->is_system || preset->is_default || preset->name != names->values[i] || preset->filament_id.empty()) continue;
        const auto* preset_type = preset->config.option<ConfigOptionStrings>("filament_type");
        if (preset_type && !preset_type->values.empty() && preset_type->values.front() == types->values[i])
            ids->values[i] = preset->filament_id;
    }
}

Slic3r::DynamicPrintConfig ProfileCatalog::resolve_routing_config(const Slic3r::DynamicPrintConfig& source) {
    const auto* mode = source.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    if (!mode || is_auto_filament_map_mode(mode->value)) return source;
    const auto* maps = source.option<ConfigOptionInts>("filament_map");
    const auto* flows = source.option<ConfigOptionInts>("filament_volume_map");
    const auto* variants = source.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* types = source.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto materials = extent(source, "filament_type");
    if (!maps || !flows || !variants || !types || maps->size() != materials || flows->size() != materials || variants->size() != materials)
        invalid("active routing has incomplete material variant identities");
    std::vector<std::size_t> changed;
    for (std::size_t i = 0; i < materials; ++i) {
        if (maps->values[i] < 1 || static_cast<std::size_t>(maps->values[i]) > types->size() ||
            !get_valid_nozzle_volume_type().count(static_cast<NozzleVolumeType>(flows->values[i])))
            invalid("active routing has an invalid extruder or concrete flow");
        const auto required = get_extruder_variant_string(static_cast<ExtruderType>(types->values[maps->values[i] - 1]), static_cast<NozzleVolumeType>(flows->values[i]));
        if (required != variants->values[i]) changed.push_back(i);
    }
    if (changed.empty()) return source;
    const auto stats = validate_nozzle_stats(source, types->size());
    json selection{{"printer", source.opt_string("printer_settings_id")}, {"process", source.opt_string("print_settings_id")},
        {"filaments", source.option<ConfigOptionStrings>("filament_settings_id")->values},
        {"filament_map", maps->values}, {"filament_volume_map", flows->values}, {"filament_map_mode", mode->serialize()},
        {"filament_nozzle_map", source.option<ConfigOptionInts>("filament_nozzle_map")->values},
        {"nozzle_configuration", nozzle_configuration_json(stats)},
        {"nozzle_volume_types", source.option<ConfigOptionEnumsGeneric>("nozzle_volume_type")->values}};
    DynamicPrintConfig resolved;
    try { resolved = compose(selection).config; }
    catch (const std::exception& error) { invalid(std::string("Custom flow change needs exact retained preset variants; project preserved. ") + error.what()); }
    DynamicPrintConfig result = source;
    auto keys = filament_options_with_variant; keys.insert("filament_extruder_variant");
    for (const auto& key : keys) {
        auto* target = dynamic_cast<ConfigOptionVectorBase*>(result.option(key));
        const auto* value = dynamic_cast<const ConfigOptionVectorBase*>(resolved.option(key));
        if (!target || !value || target->size() != materials || value->size() != materials)
            invalid("Custom flow change requires a complete resolved material variant table");
        for (auto i : changed) target->set_at(value, i, i);
    }
    validate_cardinalities(result, materials);
    return result;
}

ProfileCatalog::X2DProcess ProfileCatalog::reconcile_x2d_process(DynamicPrintConfig& config, bool embedded) {
    const auto* model = config.option<ConfigOptionString>("printer_model");
    const auto* machine = config.option<ConfigOptionString>("printer_settings_id");
    const auto* id = config.option<ConfigOptionString>("print_settings_id");
    auto* saved = config.option<ConfigOptionStrings>("print_compatible_printers");
    if (!model || model->value != "Bambu Lab X2D" || !machine || !id || !saved ||
        saved->values.empty() || std::find(saved->values.begin(), saved->values.end(), machine->value) != saved->values.end())
        return X2DProcess::unchanged;
    // Older releases could carry the previous H2C process's single printer
    // restriction through an ordinary switch. Don't generalize that repair to
    // other restrictions, user presets, or a same-named embedded preset.
    if (embedded || saved->size() != 1 || saved->values.front().find("Bambu Lab H2C ") != 0)
        return X2DProcess::review;
    if (const auto* edits = config.option<ConfigOptionStrings>("different_settings_to_system"))
        for (const auto& row : edits->values) {
            const auto keys = ";" + row + ";";
            if (keys.find(";print_compatible_printers;") != std::string::npos ||
                keys.find(";compatible_printers;") != std::string::npos)
                return X2DProcess::review;
        }
    auto worker = impl_->enter_worker();
    const auto stock = [](auto& collection, const std::string& name) -> const Preset* {
        const auto* preset = collection.find_preset(name, false);
        return preset && preset->name == name && preset->is_system && !preset->is_project_embedded ? preset : nullptr;
    };
    const auto* process = stock(impl_->bundle.prints, id->value);
    const auto* printer = stock(impl_->bundle.printers, machine->value);
    const auto* stale = stock(impl_->bundle.printers, saved->values.front());
    const auto* allowed = process ? process->config.option<ConfigOptionStrings>("compatible_printers") : nullptr;
    if (!printer || printer->config.opt_string("printer_model") != model->value ||
        !stale || stale->config.opt_string("printer_model") != "Bambu Lab H2C" || !allowed ||
        std::find(allowed->values.begin(), allowed->values.end(), machine->value) == allowed->values.end())
        return X2DProcess::review;
    saved->values = allowed->values;
    return X2DProcess::corrected;
}

std::string ProfileCatalog::x2d_ams_issue(const DynamicPrintConfig& config) {
    const auto* model = config.option<ConfigOptionString>("printer_model");
    if (!model || model->value != "Bambu Lab X2D") return {};
    for (const auto* key : {"has_filament_switcher", "enable_filament_dynamic_map"})
        if (const auto* option = config.option<ConfigOptionBool>(key); option && option->value) return {};
    const auto* counts = config.option<ConfigOptionStrings>("extruder_ams_count");
    if (!counts || counts->values.empty()) return {};
    constexpr auto review = "Check the X2D AMS counts for both hotends in Prepare > Nozzle grouping > AMS for USB printing. Apply the setup and slice again.";
    if (counts->size() != 2) return review;
    if (counts->values[0].empty() && counts->values[1].empty()) return {};
    int singles = 0, fours = 0;
    for (const auto& row : counts->values) {
        // The direct-wired grammar is 1#S|4#F. Both bounds fit one digit.
        if (row.size() != 7 || row.compare(0, 2, "1#") || row.compare(3, 3, "|4#") ||
            row[2] < '0' || row[2] > '8' || row[6] < '0' || row[6] > '4') return review;
        singles += row[2] - '0';
        fours += row[6] - '0';
    }
    return singles <= 8 && fours <= 4 ? std::string{} : review;
}

Slic3r::DynamicPrintConfig ProfileCatalog::prepare_slice_config(const Slic3r::DynamicPrintConfig& source) {
    if (auto issue = x2d_ams_issue(source); !issue.empty()) invalid(issue);
    const auto materials = extent(source, "filament_type");
    validate_cardinalities(source, materials);
    DynamicPrintConfig working = source;
    const auto nozzles = extent(source, "nozzle_diameter");
    const auto* model = source.option<ConfigOptionString>("printer_model");
    const auto* switcher = source.option<ConfigOptionBool>("has_filament_switcher");
    const auto* dynamic = source.option<ConfigOptionBool>("enable_filament_dynamic_map");
    if (nozzles == 2 && model && model->value == "Bambu Lab X2D" &&
        !(switcher && switcher->value) && !(dynamic && dynamic->value)) {
        // Bambu's offline exports encode unknown AMS inventory as explicit
        // zero units per hotend. Keep any topology the author has declared.
        auto& counts = working.option<ConfigOptionStrings>("extruder_ams_count", true)->values;
        if (counts.empty()) counts.resize(nozzles);
        if (counts.size() == nozzles)
            for (auto& count : counts) if (count.empty()) count = "1#0|4#0";
    }
    const auto mode = source.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")->value;
    if (!is_auto_filament_map_mode(mode)) return working;
    const auto availability = validate_nozzle_stats(source, nozzles);
    const auto* types = source.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto* variants = source.option<ConfigOptionStrings>("filament_extruder_variant");
    auto* maps = working.option<ConfigOptionInts>("filament_map");
    auto* flows = working.option<ConfigOptionInts>("filament_volume_map");
    for (std::size_t i = 0; i < materials; ++i) {
        auto matches = [&](std::size_t extruder, NozzleVolumeType flow) {
            const auto found = availability[extruder].find(flow);
            return found != availability[extruder].end() && found->second > 0 &&
                variants->values[i] == get_extruder_variant_string(static_cast<ExtruderType>(types->values[extruder]), flow);
        };
        if (matches(static_cast<std::size_t>(maps->values[i] - 1), static_cast<NozzleVolumeType>(flows->values[i]))) continue;
        bool found = false;
        for (std::size_t e = 0; e < nozzles && !found; ++e)
            for (const auto& [flow, count] : availability[e]) if (matches(e, flow)) {
                maps->values[i] = static_cast<int>(e + 1); flows->values[i] = flow; found = true; break;
            }
        if (!found) invalid("automatic working seed has no retained exact material variant");
    }
    return working;
}

} // namespace Studio
