#include "Engine.hpp"
#include "DocumentSession.hpp"
#include "SnapshotResponse.hpp"
#include "PaintOperationReceipt.hpp"
#include "ProfileCatalog.hpp"
#include <libslic3r/FilamentMixer.hpp>
#include <libslic3r/ColorDecomposeRecipe.hpp>
#include <libslic3r/Flow.hpp>
#include <libslic3r/LocalesUtils.hpp>
#include <libslic3r/PrintBase.hpp>
#include <algorithm>
#include <cctype>
#include <climits>
#include <cmath>
#include <filesystem>
#include <optional>
#include <set>
#include <sstream>
#include <stdexcept>
#include <openssl/crypto.h>

namespace Studio {
using json = nlohmann::json;
namespace {
// Plate indices on the wire are 0-based JSON integers (plate N = index + 1).
int plate_argument(const json& request, const char* key, int fallback = INT_MIN) {
    if (!request.contains(key)) {
        if (fallback == INT_MIN) throw std::invalid_argument(std::string("Missing ") + key);
        return fallback;
    }
    const auto& value = request.at(key);
    if (!value.is_number_integer() || value.get<long long>() < 0 || value.get<long long>() >= 36)
        throw std::invalid_argument("Plate must be an index from 0 to 35");
    return value.get<int>();
}

// "calibrate"'s flow dynamics fields (the wizard's contract):
//   auto_pa_line: nozzle_diameter, plate_type (curr_bed_type value) and
//     filaments [{preset, color "#RRGGBB", extruder, nozzle_volume_type
//     ("Standard", "High Flow", "TPU High Flow", "Hybrid"), optional nozzle_pos}], 1 to 8.
//   pa_line / pa_pattern: optional extruder, print_numbers and filament (one
//     entry as above), and optional plate_type and nozzle_diameter. Without
//     extruder, print_numbers, filament and printer they are the Calibration
//     menu's tests.
//   All three: printer, the connected printer's preset name (a system preset,
//     or a user preset of that model). The test is made for that model's system
//     printer preset at nozzle_diameter, never for the open project's printer;
//     only a request without printer (older callers) uses the open project's.
//   "extruder" is the slicer's (logical) nozzle index: 0 = left, 1 = right on
//     two-nozzle printers, 0 on one-nozzle printers. The engine never converts
//     it; the printer's own (physical) extruder ids are reversed on the H2C
//     (physical 0 = right), so the app converts before sending.
//   nozzle_pos (printers with a hotend rack): the hotend the filament calibrates
//     on, as the printer numbers it (desktop's nozzle_pos_id: 0 the right
//     nozzle's hotend, 1 the left's, 0x10 + n rack hotend n). Without it, the
//     hotend on the filament's nozzle (two-nozzle printers; a one-nozzle rack
//     such as the H3C needs it). The response's calibration.filaments[] (and
//     the by-eye calibration) gives the one used, for the print's nozzle_mapping.
// Other modes ignore these fields, as before.
CalibrationOptions calibration_options(const std::string& mode, const json& request) {
    CalibrationOptions options;
    const auto filament = [](const json& value) {
        if (!value.is_object()) throw std::invalid_argument("Each calibration filament needs its preset, color, nozzle and nozzle type");
        CalibrationFilament result;
        if (!value.contains("preset") || !value.at("preset").is_string() || value.at("preset").get<std::string>().empty())
            throw std::invalid_argument("Choose a filament preset for each filament");
        result.preset = value.at("preset").get<std::string>();
        if (!value.contains("color") || !value.at("color").is_string()) throw std::invalid_argument("Each filament needs its color as #RRGGBB");
        result.colour = value.at("color").get<std::string>();
        if (!value.contains("extruder") || !value.at("extruder").is_number_integer() || value.at("extruder").is_boolean() ||
            value.at("extruder").get<long long>() < 0 || value.at("extruder").get<long long>() > 63)
            throw std::invalid_argument("Choose the left or right nozzle for each filament");
        result.extruder = value.at("extruder").get<int>();
        Slic3r::ConfigOptionEnum<Slic3r::NozzleVolumeType> type;
        if (!value.contains("nozzle_volume_type") || !value.at("nozzle_volume_type").is_string() ||
            !type.deserialize(value.at("nozzle_volume_type").get<std::string>()))
            throw std::invalid_argument("Choose each filament's nozzle type: Standard, High Flow, TPU High Flow or Hybrid");
        result.volume_type = int(type.value);
        if (value.contains("nozzle_pos")) {
            const auto& position = value.at("nozzle_pos");
            if (!position.is_number_integer() || position.is_boolean() || position.get<long long>() < 0 || position.get<long long>() > 255)
                throw std::invalid_argument("Choose the hotend for each filament");
            result.nozzle_pos = position.get<int>();
        }
        return result;
    };
    const auto printer = [&] {
        if (!request.contains("printer")) return std::string();
        if (!request.at("printer").is_string() || request.at("printer").get<std::string>().empty())
            throw std::invalid_argument("Choose your printer first");
        return request.at("printer").get<std::string>();
    };
    const auto nozzle = [&](bool required) {
        if (!request.contains("nozzle_diameter")) {
            if (required) throw std::invalid_argument("Choose the nozzle size to calibrate");
            return 0.0;
        }
        const auto& value = request.at("nozzle_diameter");
        if (!value.is_number() || !std::isfinite(value.get<double>()) || value.get<double>() <= 0 || value.get<double>() > 2)
            throw std::invalid_argument("Choose the nozzle size to calibrate");
        return value.get<double>();
    };
    const auto plate = [&](bool required) {
        if (!request.contains("plate_type")) {
            if (required) throw std::invalid_argument("Choose the build plate");
            return std::string();
        }
        if (!request.at("plate_type").is_string()) throw std::invalid_argument("Choose the build plate");
        return request.at("plate_type").get<std::string>();
    };
    if (mode == "auto_pa_line") {
        options.nozzle_diameter = nozzle(true);
        options.plate_type = plate(true);
        if (!request.contains("filaments") || !request.at("filaments").is_array() || request.at("filaments").empty() ||
            request.at("filaments").size() > 8)
            throw std::invalid_argument("Choose 1 to 8 filaments to calibrate");
        for (const auto& each : request.at("filaments")) options.filaments.push_back(filament(each));
        options.printer = printer();
    } else if (mode == "pa_line" || mode == "pa_pattern") {
        options.wizard = request.contains("extruder") || request.contains("print_numbers") || request.contains("filament") ||
                         request.contains("printer");
        if (!options.wizard) return options;
        options.printer = printer();
        if (request.contains("extruder")) {
            const auto& value = request.at("extruder");
            if (!value.is_number_integer() || value.is_boolean() || value.get<long long>() < 0 || value.get<long long>() > 63)
                throw std::invalid_argument("Choose the left or right nozzle for the test");
            options.extruder = value.get<int>();
        }
        if (request.contains("print_numbers")) {
            if (!request.at("print_numbers").is_boolean()) throw std::invalid_argument("Choose whether the test prints its values");
            options.print_numbers = request.at("print_numbers").get<bool>();
        }
        if (request.contains("filament")) options.filaments.push_back(filament(request.at("filament")));
        options.nozzle_diameter = nozzle(false);
        options.plate_type = plate(false);
    }
    return options;
}

// "open"/"append" "options" (docs: import contract). Absent = desktop's
// defaults: STEP at 0.003 mm / 0.5 rad, merged; colours skipped.
// The same global overrides and plate routing must survive a palette
// expansion whether it comes from the sidebar or a staged 3MF append.
json scoped_profile_selection(DocumentSession& document, json global_selection, bool preserve_scope, bool repair, int removed_filament) {
    if (preserve_scope && (!global_selection.contains("overrides") || !global_selection.at("overrides").contains("curr_bed_type"))) {
        const auto current = json::parse(document.config_json());
        if (current.contains("curr_bed_type")) global_selection["overrides"]["curr_bed_type"] = current.at("curr_bed_type");
    }
    if (preserve_scope && !repair) {
        const auto current = json::parse(document.config_json());
        const auto routes = json::parse(document.routing_json()).at("global");
        if (routes.contains("filament_map_mode")) global_selection["filament_map_mode"] = routes.at("filament_map_mode");
        const bool same_printer = current.value("printer_settings_id", "") == global_selection.value("printer", "");
        for (const auto* key : {"filament_map", "filament_volume_map", "filament_nozzle_map"}) {
            if (!same_printer || !routes.contains(key)) continue;
            json values = json::array();
            std::istringstream input(routes.at(key).get<std::string>()); std::string token;
            while (std::getline(input, token, ',')) {
                std::size_t consumed = 0; const auto value = std::stoll(token, &consumed);
                if (consumed != token.size()) throw std::invalid_argument("Stored global routing is malformed; project unchanged");
                values.push_back(value);
            }
            const auto count = global_selection.at("filaments").size();
            // The removed filament's entry leaves the stored routing too, so
            // the global and active-plate routing stay the same length.
            if (removed_filament > 0 && values.size() == count + 1 && std::size_t(removed_filament) <= values.size())
                values.erase(values.begin() + (removed_filament - 1));
            if (std::string(key) != "filament_nozzle_map" && count > values.size() &&
                global_selection.contains(key) && global_selection.at(key).is_array() && global_selection.at(key).size() == count) {
                auto expanded = global_selection.at(key);
                for (std::size_t i = 0; i < std::min(count, values.size()); ++i) expanded[i] = values[i];
                values = std::move(expanded);
            }
            if (std::string(key) == "filament_nozzle_map" || values.size() == count)
                global_selection[key] = std::move(values);
        }
    }
    return global_selection;
}

DocumentImportOptions import_options(const json& request) {
    DocumentImportOptions options;
    if (!request.contains("options")) return options;
    const auto& given = request.at("options");
    if (!given.is_object()) throw std::invalid_argument("Import options must be an object");
    options.geometry_only = given.value("geometry_only", false);
    if (given.contains("source_plate")) {
        const auto& plate = given.at("source_plate");
        if (!plate.is_number_integer() || plate.get<long long>() < 1 || plate.get<long long>() > 36)
            throw std::invalid_argument("Choose an authored plate from the project");
        options.source_plate = plate.get<int>();
    }
    if (given.contains("step")) {
        const auto& step = given.at("step");
        if (!step.is_object()) throw std::invalid_argument("STEP options must be an object");
        const auto number = [&](const char* key, double fallback, double low, double high) {
            if (!step.contains(key)) return fallback;
            const auto& value = step.at(key);
            if (!value.is_number() || !std::isfinite(value.get<double>()) || value.get<double>() < low || value.get<double>() > high)
                throw std::invalid_argument(std::string(key) + " must be " + (high < 0.5 ? "0.001 to 0.1" : "0.01 to 1"));
            return value.get<double>();
        };
        options.step_linear = number("linear_deflection", options.step_linear, 0.001, 0.1);
        options.step_angle = number("angle_deflection", options.step_angle, 0.01, 1.0);
        if (step.contains("split_compound")) {
            if (!step.at("split_compound").is_boolean()) throw std::invalid_argument("split_compound must be true or false");
            options.step_split = step.at("split_compound").get<bool>();
        }
    }
    if (given.contains("colors")) {
        const auto& colors = given.at("colors");
        if (colors.is_string()) {
            if (colors.get<std::string>() != "skip") throw std::invalid_argument("Colors must be \"skip\" or a list of filaments");
        } else if (colors.is_object()) {
            if (!colors.contains("filaments")) throw std::invalid_argument("Choose a project filament for each color");
            const auto& filaments = colors.at("filaments");
            if (!filaments.is_array() || filaments.empty() || filaments.size() > 16 ||
                !std::all_of(filaments.begin(), filaments.end(), [](const json& id) { return id.is_number_integer() && id.get<long long>() >= 1 && id.get<long long>() <= 32; }))
                throw std::invalid_argument("Choose a project filament for each color");
            options.color_filaments = filaments.get<std::vector<int>>();
            if (colors.contains("count")) {
                const auto& count = colors.at("count");
                if (!count.is_number_integer() || count.get<long long>() < 1 || count.get<long long>() > 16)
                    throw std::invalid_argument("Choose 2 to 16 colors");
                // One colour needs no reducing (import_colors reports count 1).
                if (count.get<long long>() > 1) options.color_count = count.get<std::size_t>();
            }
            // The palette the colours were chosen against (import_colors'),
            // so a file that changed since is refused, not painted wrongly.
            if (colors.contains("palette")) {
                const auto& palette = colors.at("palette");
                if (!palette.is_array() || palette.size() != filaments.size() ||
                    !std::all_of(palette.begin(), palette.end(), [](const json& hex) { return hex.is_string(); }))
                    throw std::invalid_argument("Choose a project filament for each color");
                options.color_palette = palette.get<std::vector<std::string>>();
            }
        } else throw std::invalid_argument("Colors must be \"skip\" or a list of filaments");
    }
    return options;
}

bool transform_settle_on_bed(const json& request) {
    const auto value = request.find("settle_on_bed");
    if (value == request.end()) return false;
    if (!value->is_boolean()) throw std::invalid_argument("settle_on_bed must be a boolean");
    return value->get<bool>();
}

// Desktop ConfigManipulation (100% sparse infill): a pattern that can't fill 100% (one not offered
// for top surfaces) switches to Rectilinear when the edit sets 100%. Returns what to tell the person.
std::optional<std::string> fit_full_infill(json& values, const json& current) {
    if (!values.is_object() || !values.contains("sparse_infill_density") || !values.at("sparse_infill_density").is_string()) return std::nullopt;
    auto density = values.at("sparse_infill_density").get<std::string>();
    if (!density.empty() && density.back() == '%') density.pop_back();
    char* end = nullptr; const double value = std::strtod(density.c_str(), &end);
    if (end == density.c_str() || value < 99.999) return std::nullopt;
    const auto pattern = values.contains("sparse_infill_pattern") && values.at("sparse_infill_pattern").is_string()
        ? values.at("sparse_infill_pattern").get<std::string>() : current.value("sparse_infill_pattern", std::string());
    const auto* solid = Slic3r::print_config_def.get("top_surface_pattern");
    if (pattern.empty() || !solid || std::find(solid->enum_values.begin(), solid->enum_values.end(), pattern) != solid->enum_values.end())
        return std::nullopt;
    std::string label = pattern;
    if (const auto* def = Slic3r::print_config_def.get("sparse_infill_pattern"))
        for (std::size_t i = 0; i < def->enum_values.size() && i < def->enum_labels.size(); ++i)
            if (def->enum_values[i] == pattern) label = def->enum_labels[i];
    values["sparse_infill_pattern"] = "zig-zag";
    return label + " infill can't print at 100%, so the infill pattern is now Rectilinear.";
}

// One edit inside a "batch": the single commands' fields and rules
// (docs/specs/lay-on-face-and-multiselect.md §4.4). Anything else is refused.
json apply_edit(DocumentSession& document, const json& op) {
    if (!op.is_object() || !op.contains("command") || !op.at("command").is_string())
        throw std::invalid_argument("Each batch edit needs a command");
    const auto name = op.at("command").get<std::string>();
    const auto object = [&] { return op.at("object_id").get<std::string>(); };
    const auto instance = [&] { return op.at("instance_id").get<std::string>(); };
    if (name == "delete") return json::parse(document.delete_instance(object(), instance()));
    if (name == "duplicate") {
        const auto& translation = op.at("translation_mm");
        if (!translation.is_array() || translation.size() != 3 ||
            !std::all_of(translation.begin(), translation.end(), [](const json& value) { return value.is_number(); }))
            throw std::invalid_argument("Duplicate requires translation_mm with exactly three numbers");
        return json::parse(document.duplicate(object(), instance(), translation.get<std::array<double,3>>()));
    }
    if (name == "transform") {
        document.transform(object(), instance(), op.at("offset_mm").get<std::array<double,3>>(),
                           op.at("rotation_degrees").get<std::array<double,3>>(), op.at("scale").get<std::array<double,3>>(),
                           transform_settle_on_bed(op));
        return json::object();
    }
    if (name == "mirror") { document.mirror(object(), instance(), op.at("axis").get<int>()); return json::object(); }
    if (name == "orient") { document.orient(object(), instance()); return json::object(); }
    if (name == "object_filament") { document.set_object_filament(object(), op.at("filament").get<int>()); return json::object(); }
    if (name == "printable") { document.set_printable(object(), instance(), op.at("printable").get<bool>()); return json::object(); }
    if (name == "move_to_plate") return json::parse(document.move_to_plate(object(), instance(), plate_argument(op, "plate")));
    throw std::invalid_argument("Unsupported batch edit: " + name);
}
} // namespace
struct Engine::Impl {
    DocumentSession document;
    detail::PaintOperationReceipt paint_receipt;
    std::unique_ptr<ProfileCatalog> profiles;
    explicit Impl(const std::string& resources, const std::string& workspace) {
        if (OPENSSL_init_crypto(OPENSSL_INIT_NO_LOAD_CONFIG, nullptr) != 1)
            throw std::runtime_error("Unable to initialize local cryptography");
        document.configure_paths(resources, workspace);
        profiles = std::make_unique<ProfileCatalog>((std::filesystem::path(resources) / "profiles").string());
        // One copy of the bundled presets: slicing, packaging and routing use
        // the catalog loaded here (both run on the same serial core worker).
        document.share_profile_catalog(profiles.get());
    }
    ~Impl() { document.share_profile_catalog(nullptr); }
};
Engine::Engine(const std::string& resources, const std::string& workspace)
    : impl_(std::make_unique<Impl>(resources, workspace)) {}
Engine::~Engine() = default;
void Engine::prepare_operation() noexcept { impl_->document.prepare_operation(); }
void Engine::cancel() noexcept { impl_->document.cancel(); }

std::string Engine::execute(const std::string& request_json, Progress progress) {
    Slic3r::CNumericLocalesSetter locale;
    const json request = json::parse(request_json);
    if (!request.is_object()) throw std::invalid_argument("Command must be a JSON object");
    const std::string command = request.at("command").get<std::string>();
    // Validate common fields before any mutation can commit. A malformed
    // display request must not change the model and then report failure.
    const bool include_mesh = request.value("mesh", true);
    const bool binary_mesh = request.value("binary_mesh", false);
    // The geometry token the app already shows: meshes are sent only when
    // the document's display geometry differs from it.
    std::string known_geometry;
    if (request.contains("known_geometry")) {
        if (!request.at("known_geometry").is_string()) throw std::invalid_argument("known_geometry must be a geometry token string");
        known_geometry = request.at("known_geometry").get<std::string>();
    }
    // The colour paint token the app already draws: the painted triangles are
    // sent only when the document's differ ("" when the app draws none).
    std::optional<std::string> known_colour_paint;
    if (request.contains("known_colour_paint")) {
        if (!request.at("known_colour_paint").is_string()) throw std::invalid_argument("known_colour_paint must be a token string");
        known_colour_paint = request.at("known_colour_paint").get<std::string>();
    }
    std::uint64_t expected_revision = UINT64_MAX;
    if (request.contains("expected_revision")) {
        const auto& value = request.at("expected_revision");
        if ((!value.is_number_unsigned() && (!value.is_number_integer() || value.get<std::int64_t>() < 0)) ||
            value.get<std::uint64_t>() == UINT64_MAX)
            throw std::invalid_argument("Expected revision must be a nonnegative document revision");
        expected_revision = value.get<std::uint64_t>();
    }
    json response = {{"success", true}, {"command", command}, {"source_commit", STUDIO_SOURCE_COMMIT}};
    bool snapshot = true;
    if (command == "catalog") {
        response["catalog"] = impl_->profiles->summary(request.value("printer", ""), request.value("process", ""));
        snapshot = false;
    } else if (command == "preset_name_check") {
        response["preset_name_check"] = impl_->profiles->check_user_preset_name(request.at("scope").get<std::string>(),
                                                                                 request.at("name").get<std::string>());
        snapshot = false;
    } else if (command == "preset_save") {
        // Writes a file only; switching the project to the new name is a
        // separate `profiles` edit (one undo step, "Save Preset As").
        std::optional<std::size_t> filament;
        if (request.contains("filament")) filament = request.at("filament").get<std::size_t>();
        response["preset"] = impl_->profiles->save_user_preset(request.at("scope").get<std::string>(), impl_->document.config_copy(),
                                                               filament, request.at("name").get<std::string>(),
                                                               request.value("replace", false));
        snapshot = false;
    } else if (command == "presets_import") {
        std::vector<std::string> paths;
        for (const auto& path : request.at("paths")) paths.push_back(path.get<std::string>());
        response["presets_import"] = impl_->profiles->import_user_presets(paths, request.value("replace", false));
        snapshot = false;
    } else if (command == "preset_delete" || command == "preset_rename") {
        // Refused for a preset the open project uses: switch to another
        // preset first, so no undo step can bring back a name that is gone.
        const auto type = request.at("type").get<std::string>();
        const auto name = request.at(command == "preset_delete" ? "name" : "from").get<std::string>();
        const auto config = impl_->document.config_copy();
        bool used = false;
        auto id = [&](const char* key) { const auto* option = config.option<Slic3r::ConfigOptionString>(key); return option ? option->value : std::string(); };
        if (type == "process") used = id("print_settings_id") == name;
        else if (type == "printer") used = id("printer_settings_id") == name;
        else if (const auto* ids = config.option<Slic3r::ConfigOptionStrings>("filament_settings_id"))
            used = std::find(ids->values.begin(), ids->values.end(), name) != ids->values.end();
        if (used) throw std::invalid_argument("This project uses \"" + name + "\". Choose another preset for it first.");
        response[command] = command == "preset_delete" ? impl_->profiles->delete_user_preset(type, name)
                                                       : impl_->profiles->rename_user_preset(type, name, request.at("to").get<std::string>());
        snapshot = false;
    } else if (command == "measure_pick") {
        auto vec3 = [&](const char* key) {
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3) throw std::invalid_argument(std::string(key) + " must be three numbers");
            return std::array<double, 3>{value.at(0).get<double>(), value.at(1).get<double>(), value.at(2).get<double>()};
        };
        response["measure_pick"] = json::parse(impl_->document.measure_pick(vec3("origin"), vec3("direction"), request.value("mode", "feature")));
        snapshot = false;
    } else if (command == "nozzle_mirrors") {
        // Read-only: what each other nozzle size uses for layer height and the line widths when
        // several sizes print on one plate (desktop OG_CustomCtrl::render_nozzle_mirrors): layer
        // heights scale with the size, line widths come from Flow::resolve_extrusion_width_for_nozzle.
        const auto config = impl_->document.config_copy();
        const double primary = Slic3r::string_to_double_decimal_point(config.opt_string("printer_variant"));
        if (!(primary > 0)) throw std::invalid_argument("The printer preset names no nozzle size");
        const bool several = Slic3r::multi_nozzle_diameter_mode_enabled(config);
        json values = json::object();
        for (const auto& entry : request.at("keys")) {
            const auto key = entry.get<std::string>();
            if (!config.has(key)) continue;
            const bool width = key == "line_width" || (key.size() > 11 && key.compare(key.size() - 11, 11, "_line_width") == 0);
            json row = json::object();
            for (const auto& size_entry : request.at("sizes")) {
                const auto size_text = size_entry.get<std::string>();
                const double size = Slic3r::string_to_double_decimal_point(size_text);
                if (!(size > 0)) continue;
                row[size_text] = width ? Slic3r::Flow::resolve_extrusion_width_for_nozzle(key, config, float(primary), float(size), several)
                                       : config.opt_float(key) * size / primary;
            }
            values[key] = std::move(row);
        }
        response["nozzle_mirrors"] = values;
        snapshot = false;
    } else if (command == "color_match") {
        // Read-only: desktop's Color Matching (MixedFilamentDialog::run_color_match). The project's
        // filaments are grouped by material family (and nozzle size, when given); each group of two
        // or more is asked for its closest recipe (recommend_from_physical_filaments), and the
        // closest color wins (CIE76 Lab distance, as calc_color_distance).
        Slic3r::ColorDecomposeRgb target;
        if (!Slic3r::color_decompose_hex_to_rgb(request.at("target").get<std::string>(), target))
            throw std::invalid_argument("color_match needs a #RRGGBB target");
        struct Group { std::string type, size; std::vector<Slic3r::ColorDecomposePhysicalFilament> filaments; };
        std::vector<Group> groups;
        for (const auto& entry : request.at("filaments")) {
            Slic3r::ColorDecomposePhysicalFilament filament;
            filament.color_hex = entry.at("color").get<std::string>();
            filament.type = entry.at("type").get<std::string>();
            filament.filament_index = entry.at("index").get<unsigned int>();
            const auto size = entry.value("nozzle_size", std::string());
            auto group = std::find_if(groups.begin(), groups.end(), [&](const Group& g) {
                return g.size == size && Slic3r::color_decompose_material_family_matches(g.type, filament.type);
            });
            if (group == groups.end()) { groups.push_back({filament.type, size, {}}); group = std::prev(groups.end()); }
            group->filaments.push_back(std::move(filament));
        }
        const auto lab = [](const Slic3r::ColorDecomposeRgb& c) {
            auto linear = [](double v) { v /= 255.0; return v > 0.04045 ? std::pow((v + 0.055) / 1.055, 2.4) : v / 12.92; };
            const double r = linear(c.r), g = linear(c.g), b = linear(c.b);
            double x = (r * 0.4124 + g * 0.3576 + b * 0.1805) / 0.95047, y = r * 0.2126 + g * 0.7152 + b * 0.0722,
                   z = (r * 0.0193 + g * 0.1192 + b * 0.9505) / 1.08883;
            auto f = [](double t) { return t > 0.008856 ? std::cbrt(t) : 7.787 * t + 16.0 / 116.0; };
            x = f(x); y = f(y); z = f(z);
            return std::array<double, 3>{116.0 * y - 16.0, 500.0 * (x - y), 200.0 * (y - z)};
        };
        const auto distance = [&](const std::string& hex) {
            Slic3r::ColorDecomposeRgb other;
            if (!Slic3r::color_decompose_hex_to_rgb(hex, other)) return std::numeric_limits<double>::max();
            const auto a = lab(target), b = lab(other);
            return std::sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
        };
        Slic3r::ColorDecomposeRecipeResult best;
        double best_distance = 0;
        for (const auto& group : groups) {
            if (group.filaments.size() < 2) continue;
            const auto recipe = Slic3r::recommend_from_physical_filaments(target, group.filaments, std::string());
            if (!recipe.valid || recipe.components.size() < 2) continue;
            const double d = distance(recipe.matched_color_hex);
            if (!best.valid || d < best_distance) { best = recipe; best_distance = d; }
        }
        json match = {{"found", best.valid}};
        if (best.valid) {
            json components = json::array(), ratios = json::array();
            int sum = 0; for (const auto& c : best.components) sum += c.ratio;
            int assigned = 0;
            for (std::size_t i = 0; i < best.components.size(); ++i) {
                components.push_back(best.components[i].filament_index);
                int share = sum > 0 && sum != 100 ? int(std::lround(100.0 * best.components[i].ratio / sum)) : best.components[i].ratio;
                if (i + 1 == best.components.size() && sum > 0) share = 100 - assigned;
                assigned += share; ratios.push_back(share);
            }
            match["components"] = components; match["shares"] = ratios;
            match["color"] = best.matched_color_hex; match["distance"] = best_distance;
        }
        response["color_match"] = match;
        snapshot = false;
    } else if (command == "blend_colors") {
        // Read-only: the color a mixed filament is shown in. FilamentMixer's own blend
        // (measured mixing-kit colors first, else its pigment model), so the swatch here
        // is the one desktop Bambu Studio shows for the same mix.
        const auto& colors = request.at("colors");
        const auto& weights = request.at("weights");
        if (!colors.is_array() || !weights.is_array() || colors.size() != weights.size() || colors.size() < 2 || colors.size() > 3)
            throw std::invalid_argument("A mix needs two or three colors and as many shares");
        std::vector<std::string> hex; std::vector<int> shares;
        for (std::size_t i = 0; i < colors.size(); ++i) {
            if (!colors[i].is_string() || !weights[i].is_number_integer()) throw std::invalid_argument("A mix needs colors as text and whole-number shares");
            const auto color = colors[i].get<std::string>();
            const auto share = weights[i].get<long long>();
            const bool valid = color.size() >= 7 && color[0] == '#' &&
                std::all_of(color.begin() + 1, color.begin() + 7, [](unsigned char c) { return std::isxdigit(c) != 0; });
            if (!valid || share < 1 || share > 100) throw std::invalid_argument("A mix needs #RRGGBB colors and shares from 1 to 100");
            hex.push_back(color.substr(0, 7)); shares.push_back(int(share));
        }
        response["color"] = Slic3r::blend_color_multi(hex, shares);
        snapshot = false;
    } else if (command == "measure_between") {
        response["measure_between"] = json::parse(impl_->document.measure_between(request.at("first").get<int>(), request.at("second").get<int>(),
                                                                                  request.value("first_center", false), request.value("second_center", false)));
        snapshot = false;
    } else if (command == "measure_assemble") {
        response["measure_assemble"] = json::parse(impl_->document.measure_assemble(request.at("first").get<int>(), request.at("second").get<int>(),
                                                                                    request.at("action").get<std::string>(),
                                                                                    request.value("distance_mm", 0.0)));
    } else if (command == "preset_compare") {
        response["preset_compare"] = impl_->profiles->compare_presets(request.at("type").get<std::string>(),
                                                                      request.at("left").get<std::string>(),
                                                                      request.at("right").get<std::string>());
        snapshot = false;
    } else if (command == "presets_load") {
        // The owner's presets folder (Files › On My iPad › Studio › Presets).
        // Read-only; the document and its routing share this catalog.
        response["presets_load"] = impl_->profiles->load_user_presets(request.at("directory").get<std::string>());
        snapshot = false;
    } else if (command == "profiles") {
        const bool preserve_scope = request.value("preserve_routing_scope", false);
        const bool change_active = request.value("apply_active_routing", false);
        const bool repair = request.value("repair_invalid_routing", false);
        const bool apply_colors = request.value("apply_filament_colors", false);
        int edit_single_color = 0;
        if (request.contains("edit_single_filament_color")) {
            const auto& value = request.at("edit_single_filament_color");
            if (!value.is_number_integer() || value.get<long long>() < 1 || value.get<long long>() > 64 ||
                !apply_colors || !preserve_scope || change_active || repair || !request.contains("expected_revision"))
                throw std::invalid_argument("A single project color edit needs a current revision and unchanged routing");
            edit_single_color = value.get<int>();
        }
        std::vector<int> synced_color_indices;
        if (request.contains("sync_filament_color_indices")) {
            const auto& values = request.at("sync_filament_color_indices");
            if (!values.is_array() || values.empty() || values.size() > 32 || !apply_colors || !preserve_scope ||
                edit_single_color || !request.contains("expected_revision"))
                throw std::invalid_argument("AMS color updates need reviewed slots and a current project revision");
            std::set<int> seen;
            for (const auto& value : values) {
                if (!value.is_number_integer() || value.get<long long>() < 1 || value.get<long long>() > 32 ||
                    !seen.insert(value.get<int>()).second)
                    throw std::invalid_argument("AMS color slots must be unique 1-based indices");
                synced_color_indices.push_back(value.get<int>());
            }
        }
        if (apply_colors && (!preserve_scope || !request.at("selection").contains("overrides") ||
                            !request.at("selection").at("overrides").contains("filament_colour")))
            throw std::invalid_argument("Filament sync requires explicit reviewed project colors");
        if (repair && (!preserve_scope || !change_active)) throw std::invalid_argument("Routing repair requires an explicit scoped setup review");
        // 1-based filament the owner removed (desktop delete filament); its
        // objects and paint move to filament 1 in the same undo step.
        int removed_filament = 0;
        if (request.contains("removed_filament")) {
            const auto& value = request.at("removed_filament");
            if (!value.is_number_integer() || value.get<long long>() < 1 || value.get<long long>() > 64)
                throw std::invalid_argument("removed_filament must be a 1-based filament number");
            if (!preserve_scope) throw std::invalid_argument("Removing a filament requires a scoped setup edit");
            removed_filament = value.get<int>();
        }
        // Desktop's Merge with: its objects and paint go to this (1-based) filament instead.
        int replace_filament = 0;
        if (request.contains("replace_filament")) {
            const auto& value = request.at("replace_filament");
            if (!value.is_number_integer() || value.get<long long>() < 1 || value.get<long long>() > 64 || removed_filament == 0 ||
                value.get<int>() == removed_filament)
                throw std::invalid_argument("replace_filament must be another 1-based filament, with removed_filament");
            replace_filament = value.get<int>();
        }
        // Color Matching: the new mix takes the target filament's place on the model (1-based both).
        std::pair<int, int> replace_on_model{0, 0};
        if (request.contains("replace_on_model")) {
            const auto& value = request.at("replace_on_model");
            if (!value.is_object() || !value.contains("from") || !value.contains("to") || !value.at("from").is_number_integer() ||
                !value.at("to").is_number_integer() || value.at("from").get<long long>() < 1 || value.at("to").get<long long>() < 1 ||
                value.at("from").get<long long>() > 64 || value.at("to").get<long long>() > 64 || !preserve_scope || removed_filament)
                throw std::invalid_argument("replace_on_model needs a scoped edit and two 1-based filaments");
            replace_on_model = {value.at("from").get<int>(), value.at("to").get<int>()};
        }
        if (!synced_color_indices.empty() && removed_filament) throw std::invalid_argument("AMS colors cannot remove a filament");
        if (edit_single_color && removed_filament) throw std::invalid_argument("A color edit cannot remove a filament");
        auto global_selection = scoped_profile_selection(impl_->document, request.at("selection"), preserve_scope, repair, removed_filament);
        auto effective = impl_->profiles->compose(global_selection);
        if (preserve_scope) {
            std::unique_ptr<EffectiveProfile> active;
            if (change_active) active = std::make_unique<EffectiveProfile>(impl_->profiles->compose(request.at("selection")));
            impl_->document.apply_profile_edit(effective.config, effective.metadata.dump(), active ? &active->config : nullptr,
                                              repair, expected_revision, apply_colors, removed_filament, replace_filament, edit_single_color, synced_color_indices,
                                              replace_on_model);
        } else impl_->document.apply_config(effective.config, effective.metadata.dump());
        response["profile"] = effective.metadata;
    } else if (command == "preset_edits") {
        // Read-only: compare the project with its current presets composed
        // fresh, for the presets the owner is about to choose.
        const auto current = impl_->profiles->compose(request.at("selection"));
        const auto proposed = impl_->profiles->compose(request.at("proposed"));
        response["preset_edits"] = json::parse(impl_->document.preset_edits(current.config, proposed.config));
        snapshot = false;
    } else if (command == "preset_diff" || command == "preset_modified") {
        // Read-only: the project's values against its current presets composed
        // fresh. Overrides are edits, so they are not part of the presets.
        auto selection = request.at("selection");
        if (!selection.is_object()) throw std::invalid_argument("selection must be an object");
        selection.erase("overrides");
        const auto presets = impl_->profiles->compose(selection);
        response[command] = json::parse(impl_->document.preset_modified(presets.config));
        snapshot = false;
    } else if (command == "routing") {
        auto effective = impl_->profiles->compose(request.at("selection"));
        std::optional<DocumentSession::X2DUSBAMS> usb_ams;
        if (const auto setup = request.find("x2d_usb_ams"); setup != request.end()) {
            auto counts = [&](const char* key, int maximum) {
                const auto& values = setup->at(key);
                if (!values.is_array() || values.size() != 2)
                    throw std::invalid_argument("USB AMS setup needs counts for both hotends");
                std::array<int, 2> result{};
                for (std::size_t i = 0; i < result.size(); ++i) {
                    const auto& value = values[i];
                    if (!value.is_number_integer() || value < 0 || value > maximum)
                        throw std::invalid_argument("USB AMS counts must be whole numbers within the X2D limits");
                    result[i] = value.get<int>();
                }
                return result;
            };
            usb_ams = DocumentSession::X2DUSBAMS{counts("single_slot", 8), counts("four_slot", 4)};
        }
        impl_->document.apply_active_plate_routing(effective.config, expected_revision,
                                                  request.value("edit_global_nozzle_groups", false), usb_ams);
        response["routing"] = json::parse(impl_->document.routing_json());
    } else if (command == "routing_estimate") {
        // Read-only nozzle grouping estimate (DocumentSession::estimate_routing).
        auto effective = impl_->profiles->compose(request.at("selection"));
        const auto estimate = json::parse(impl_->document.estimate_routing(effective.config, request.value("workers", 2u),
            [progress](const DocumentProgress& event) { if (progress) progress(event.percent, event.message); }));
        if (estimate.value("canceled", false)) response["canceled"] = true;
        response["estimate"] = estimate;
        snapshot = false;
    } else if (command == "machine_filaments") {
        // Session-only Convenience Mode context; never a printer command.
        response["changed"] = impl_->document.set_machine_filaments(request.at("extruders").dump());
    } else if (command == "open_commit") {
        if (!request.contains("open_token") || !request.at("open_token").is_number_unsigned())
            throw std::invalid_argument("Opening a prepared file requires its presentation token");
        auto encoded = response.dump();
        impl_->document.commit_open(request.at("open_token").get<std::uint64_t>());
        impl_->paint_receipt.clear();
        return encoded;
    } else if (command == "open_discard") {
        impl_->document.discard_open();
        response["revision"] = impl_->document.revision();
        snapshot = false;
    } else if (command == "open" || command == "append" || command == "validate_3mf_append") {
        auto options = import_options(request);
        options.validate_append = command == "validate_3mf_append";
        try {
            const auto report = [progress](const DocumentProgress& event) {
                if (progress) progress(event.percent, event.message);
            };
            const auto path = request.at("path").get<std::string>();
            if (command == "open") {
                const bool defer_commit = request.value("defer_commit", false);
                const DocumentSession::OpenPresentation presentation{include_mesh,
                    known_colour_paint ? &*known_colour_paint : nullptr, binary_mesh, defer_commit, [&](json result) {
                        result.update(response);
                        return result.dump();
                    }};
                auto encoded = impl_->document.import_file(path, true, options, report, false, &presentation);
                if (!defer_commit) impl_->paint_receipt.clear();
                return encoded;
            }
            if (command == "append" && request.contains("append_selection")) {
                if (expected_revision == UINT64_MAX || options.geometry_only)
                    throw std::invalid_argument("A palette expansion needs the current project revision and a normal append.");
                const bool repair = request.value("repair_invalid_routing", false);
                const auto& selection = request.at("append_selection");
                const auto global = impl_->profiles->compose(scoped_profile_selection(impl_->document, selection, true, repair, 0));
                const auto active = impl_->profiles->compose(selection);
                impl_->document.apply_profile_edit(global.config, global.metadata.dump(), &active.config,
                    repair, expected_revision, request.value("apply_filament_colors", false), 0, 0, 0, {}, {0, 0}, &options);
            }
            auto result = json::parse(impl_->document.import_file(path, false, options, report, false));
            // The app reads one flat summary; the full snapshot goes to "document".
            json summary = result.value("import", json::object());
            if (result.contains("filament_remap")) summary["filament_remap"] = result.at("filament_remap");
            response["import"] = std::move(summary);
            if (options.validate_append) snapshot = false;
        } catch (const ImportSettingsError& error) {
            if (!request.value("offer_geometry_recovery", false) || options.geometry_only || options.source_plate) throw;
            response["success"] = false;
            response["error"] = error.what();
            response["geometry_recovery_available"] = true;
            snapshot = false;
        } catch (const Slic3r::CanceledException&) {
            // Nothing changed: a cancel always comes before the commit.
            response["success"] = false;
            response["canceled"] = true;
            response["error"] = "Import canceled";
            snapshot = false;
        }
    } else if (command == "linked_plate_choices") {
        response["plates"] = json::parse(impl_->document.linked_plate_choices(request.at("path").get<std::string>()));
        snapshot = false;
    } else if (command == "import_colors") {
        // Read-only: the colours a coloured OBJ/glTF/GLB/FBX would be painted with.
        std::size_t count = 0;
        if (request.contains("count")) {
            const auto& value = request.at("count");
            if (!value.is_number_integer() || value.get<long long>() < 2 || value.get<long long>() > 16)
                throw std::invalid_argument("Choose 2 to 16 colors");
            count = value.get<std::size_t>();
        }
        try {
            response["colors"] = json::parse(impl_->document.import_colors(request.at("path").get<std::string>(), count));
        } catch (const Slic3r::CanceledException&) {
            response["success"] = false;
            response["canceled"] = true;
            response["error"] = "Import canceled";
        }
        snapshot = false;
    } else if (command == "snapshot") {
        // Read-only current state.
    } else if (command == "material_settings") {
        const auto& material=request.at("material");
        if(!material.is_number_integer()||material.is_boolean()||material.get<std::int64_t>()<0)throw std::invalid_argument("Material index must be a nonnegative integer");
        impl_->document.edit_expanded_material_settings_json(material.get<std::size_t>(),plate_argument(request,"plate",-1),expected_revision,request.at("view_token").get<std::string>(),request.at("values").dump());
    } else if (command == "settings") {
        auto values = request.at("values");
        if (const auto adjusted = fit_full_infill(values, json::parse(impl_->document.config_json()))) response["adjusted"] = *adjusted;
        impl_->document.set_config_json(values.dump());
    } else if (command == "config") {
        const auto view=json::parse(impl_->document.presentation_config_json());
        response["config"] = view.at("config");
        if(view.contains("configuration_view"))response["configuration_view"]=view.at("configuration_view");
        response["routing"] = json::parse(impl_->document.routing_json());
        snapshot = false;
    } else if (command == "setting_rules") {
        const auto& relations = request.contains("relations") ? request.at("relations") : json(false);
        if (!relations.is_boolean()) throw std::invalid_argument("relations must be a boolean");
        response["setting_rules"] = json::parse(impl_->document.setting_rules_json(relations.get<bool>()));
        snapshot = false;
    } else if (command == "settings_schema") {
        response["schema"] = ProfileCatalog::settings_schema();
        response["model_scopes"] = json::parse(DocumentSession::model_setting_scopes_json());
        snapshot = false;
    } else if (command == "transform") {
        impl_->document.transform(request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>(),
            request.at("offset_mm").get<std::array<double,3>>(), request.at("rotation_degrees").get<std::array<double,3>>(),
            request.at("scale").get<std::array<double,3>>(), transform_settle_on_bed(request));
    } else if (command == "duplicate") {
        const auto& translation = request.at("translation_mm");
        if (!translation.is_array() || translation.size() != 3 ||
            !std::all_of(translation.begin(), translation.end(), [](const json& value) { return value.is_number(); }))
            throw std::invalid_argument("Duplicate requires translation_mm with exactly three numbers");
        response["duplicate"] = json::parse(impl_->document.duplicate(
            request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>(),
            translation.get<std::array<double,3>>()));
    } else if (command == "delete") {
        response["delete"] = json::parse(impl_->document.delete_instance(
            request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>()));
    } else if (command == "add_primitive") {
        response["added"] = json::parse(impl_->document.add_primitive(
            request.at("kind").get<std::string>(), request.value("size_mm", 20.0)));
    } else if (command == "arrange") {
        // scope "all" (default, desktop toolbar Arrange / A), "plate" (the
        // active plate or "plate", desktop plate icon / Shift+A).
        const auto scope = request.value("scope", std::string("all"));
        if (scope != "all" && scope != "plate") throw std::invalid_argument("Arrange scope must be all or plate");
        const int plate = scope == "all" ? -2 : plate_argument(request, "plate", -1);
        response["arrange"] = json::parse(impl_->document.arrange(request.value("spacing_mm", 6.0), plate, request.value("rotate", false),
            request.value("multi_material", true), request.value("align_y", false), request.value("adaptive_plate_packing", false)));
    } else if (command == "reorder_object") {
        // Desktop's object-list drag: the print-by-object order. One undo step.
        response["reordered"] = json::parse(impl_->document.reorder_object(request.at("object_id").get<std::string>(), request.at("to").get<int>()));
    } else if (command == "plate_add") {
        response["plate"] = json::parse(impl_->document.plate_add());
    } else if (command == "plate_delete") {
        response["plate"] = json::parse(impl_->document.plate_delete(plate_argument(request, "plate")));
    } else if (command == "plate_move") {
        response["plate"] = json::parse(impl_->document.plate_move(plate_argument(request, "plate"), plate_argument(request, "to")));
    } else if (command == "plate_rename") {
        impl_->document.plate_rename(plate_argument(request, "plate"), request.at("name").get<std::string>());
    } else if (command == "plate_lock") {
        impl_->document.plate_lock(plate_argument(request, "plate"), request.at("locked").get<bool>());
    } else if (command == "plate_select") {
        impl_->document.plate_select(plate_argument(request, "plate"));
    } else if (command == "prime_tower_transform") {
        const auto& position = request.at("position_mm");
        if (!position.is_array() || position.size() != 2 || !position[0].is_number() || !position[1].is_number() || !request.at("rotation_degrees").is_number())
            throw std::invalid_argument("Prime tower position and rotation need numbers");
        response["changed"] = impl_->document.transform_prime_tower(plate_argument(request, "plate"),
            position.get<std::array<double, 2>>(), request.at("rotation_degrees").get<double>());
    } else if (command == "plate_settings") {
        const auto& settings = request.at("settings");
        if (!settings.is_object()) throw std::invalid_argument("Plate settings must be an object");
        response["plate_settings"] = json::parse(impl_->document.plate_settings(plate_argument(request, "plate"), settings.dump()));
    } else if (command == "move_to_plate") {
        response["move"] = json::parse(impl_->document.move_to_plate(request.at("object_id").get<std::string>(),
            request.at("instance_id").get<std::string>(), plate_argument(request, "plate")));
    } else if (command == "orient") {
        impl_->document.orient(request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>());
    } else if (command == "mirror") {
        impl_->document.mirror(request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>(),
                               request.at("axis").get<int>());
    } else if (command == "object_filament") {
        impl_->document.set_object_filament(request.at("object_id").get<std::string>(), request.at("filament").get<int>());
    } else if (command == "model_settings" || command == "object_settings") {
        // object_settings is the object-only form: {object_id, set, remove}.
        json body = request;
        if (command == "object_settings") {
            body = {{"targets", json::array({{{"object_id", request.at("object_id")}}})},
                    {"set", request.contains("set") ? request.at("set") : json::object()},
                    {"erase", request.contains("remove") ? request.at("remove") : json::array()},
                    {"reset", request.contains("reset") ? request.at("reset") : json(false)}};
        }
        // A part's own 100% infill with a pattern that can't do it switches to Rectilinear (desktop does
        // this for a part's settings without asking). With several parts or a single part's piece, the
        // switch happens when any of them would be left with such a pattern.
        if (body.contains("set") && body.at("set").is_object() && body.contains("targets") && body.at("targets").is_array()) {
            const auto global = json::parse(impl_->document.config_json());
            const auto objects = json::parse(impl_->document.snapshot_json(false)).at("objects");
            const auto merged = [](json base, const json& own) {
                if (own.is_object()) for (auto it = own.begin(); it != own.end(); ++it) base[it.key()] = it.value();
                return base;
            };
            for (const auto& target : body.at("targets")) {
                if (!target.is_object() || !target.contains("object_id")) continue;
                json effective = global;
                for (const auto& object : objects) {
                    if (object.at("id") != target.at("object_id")) continue;
                    effective = merged(effective, object.value("config", json::object()));
                    if (target.contains("volume_id") && object.contains("volumes"))
                        for (const auto& volume : object.at("volumes"))
                            if (volume.at("id") == target.at("volume_id")) effective = merged(effective, volume.value("config", json::object()));
                }
                json trial = body.at("set");
                if (const auto adjusted = fit_full_infill(trial, effective)) {
                    body["set"] = trial; response["adjusted"] = *adjusted;
                    break;
                }
            }
        }
        const auto result = json::parse(impl_->document.model_settings(body.dump()));
        response["model_settings"] = result.at("model_settings");
        response["changed"] = result.at("changed");
    } else if (command == "printable") {
        impl_->document.set_printable(request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>(),
                                      request.at("printable").get<bool>());
    } else if (command == "rename") {
        impl_->document.rename(request.at("object_id").get<std::string>(), request.at("name").get<std::string>());
    } else if (command == "layer_height_profile") {
        response["layer_height"] = json::parse(impl_->document.layer_height_profile(request.at("object_id").get<std::string>()));
        snapshot = false;
    } else if (command == "layer_height_stroke" || command == "layer_height_preview") {
        // Preview: the stroke so far, never stored. Stroke: stored, one undo step.
        std::vector<DocumentSession::LayerHeightSample> samples;
        for (const auto& sample : request.at("samples"))
            samples.push_back({sample.at("z").get<double>(), sample.at("action").get<int>(), sample.value("strength", 0.005)});
        const bool commit = command == "layer_height_stroke";
        response["layer_height"] = json::parse(impl_->document.layer_height_stroke(request.at("object_id").get<std::string>(), samples,
                                                                                   request.value("band_mm", 2.0), commit));
        // A preview changes nothing: no snapshot, so the app keeps its document.
        snapshot = commit;
    } else if (command == "layer_height_smooth") {
        response["layer_height"] = json::parse(impl_->document.layer_height_smooth(request.at("object_id").get<std::string>(),
                                                                                   request.value("radius", 5), request.value("keep_min", false)));
    } else if (command == "adaptive_layers") {
        impl_->document.adaptive_layers(request.at("object_id").get<std::string>(), request.value("quality", 0.5),
                                        request.value("reset", false));
    } else if (command == "lay_on_face") {
        // Desktop GLGizmoFlatten + Selection::flattening_rotate + drop to bed.
        const auto& normal = request.at("normal");
        if (!normal.is_array() || normal.size() != 3 ||
            !std::all_of(normal.begin(), normal.end(), [](const json& value) { return value.is_number(); }))
            throw std::invalid_argument("Lay on face needs a direction with three finite numbers");
        response["lay_on_face"] = json::parse(impl_->document.lay_on_face(
            request.at("object_id").get<std::string>(), request.at("instance_id").get<std::string>(),
            normal.get<std::array<double,3>>(), request.value("snap_degrees", 3.0)));
        response["changed"] = response["lay_on_face"]["changed"];
    } else if (command == "add_volume" || command == "delete_volume" || command == "volume_type" || command == "volume_transform" ||
               command == "volume_filament" || command == "rename_volume") {
        // Parts and modifiers (docs/specs/modifiers-and-per-object-settings.md §4).
        const auto oid = request.at("object_id").get<std::string>();
        auto ids = [&] {
            const auto& value = request.at("volume_ids");
            if (!value.is_array() || value.empty() || !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_string(); }))
                throw std::invalid_argument("Choose one or more parts");
            return value.get<std::vector<std::string>>();
        };
        auto vector = [&](const char* key) {
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 ||
                !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_number(); }))
                throw std::invalid_argument(std::string(key) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        if (command == "add_volume") {
            response["added"] = json::parse(impl_->document.add_volume(oid, request.value("instance_id", std::string()),
                request.at("type").get<std::string>(), request.at("shape").get<std::string>(), request.value("size_mm", 0.0),
                request.value("placement", std::string()), request.value("name", std::string()), request.value("path", std::string())));
        } else if (command == "delete_volume") {
            response["deleted"] = impl_->document.delete_volumes(oid, ids());
        } else if (command == "volume_type") {
            response["changed"] = impl_->document.set_volume_type(oid, ids(), request.at("type").get<std::string>());
        } else if (command == "volume_transform") {
            impl_->document.transform_volume(oid, request.at("volume_id").get<std::string>(), vector("offset_mm"),
                                             vector("rotation_degrees"), vector("scale"));
        } else if (command == "volume_filament") {
            impl_->document.set_volume_filament(oid, ids(), request.at("filament").get<int>());
        } else {
            impl_->document.rename_volume(oid, request.at("volume_id").get<std::string>(), request.at("name").get<std::string>());
        }
    } else if (command == "paint_section") {
        snapshot = false;
        const auto plane = request.value("section", json::array());
        if (!plane.is_array() || !std::all_of(plane.begin(), plane.end(), [](const auto& v) { return v.is_number(); }))
            throw std::invalid_argument("Section view needs numeric coordinates");
        response["section_geometry"] = json::parse(impl_->document.paint_section(request.at("object_id").get<std::string>(),
            request.at("instance_id").get<std::string>(), plane.get<std::vector<double>>()));
    } else if (command == "paint_begin" || command == "paint_stroke" || command == "paint_undo" || command == "paint_redo" ||
               command == "paint_erase_all" || command == "paint_gap_fill" || command == "paint_end") {
        // Painting (docs/specs/painting.md): only paint_end with a change edits the project.
        snapshot = false;
        std::string operation_id;
        if (request.contains("operation_id")) {
            if (!request.at("operation_id").is_string()) throw std::invalid_argument("Paint operation identity must be a string");
            operation_id = request.at("operation_id").get<std::string>();
        }
        auto authoring = request;
        // Display cache tokens can change when a reply was accepted but its
        // presentation failed. They do not change the authored operation.
        for (const auto* key : {"known_geometry", "known_colour_paint", "mesh", "binary_mesh"}) authoring.erase(key);
        const bool replay = command != "paint_begin" && !operation_id.empty() &&
            impl_->paint_receipt.begin(operation_id, authoring.dump(), impl_->document.revision());
        if (replay) {
            if (command == "paint_end") {
                response["changed"] = impl_->paint_receipt.changed();
                snapshot = impl_->paint_receipt.changed();
            } else response["paint"] = json::parse(impl_->document.paint_state());
        } else if (command == "paint_begin") {
            response["paint"] = json::parse(impl_->document.paint_begin(request.at("object_id").get<std::string>(),
                request.at("instance_id").get<std::string>(), request.at("kind").get<std::string>()));
            impl_->paint_receipt.clear();
        } else if (command == "paint_stroke") {
            auto triple = [](const json& value, const char* what) {
                if (!value.is_array() || value.size() != 3 ||
                    !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_number(); }))
                    throw std::invalid_argument(std::string(what) + " needs three numbers");
                return value.get<std::array<double, 3>>();
            };
            std::vector<DocumentSession::PaintRay> rays;
            for (const auto& ray : request.at("rays")) rays.push_back({triple(ray.at("origin"), "A brush ray"), triple(ray.at("direction"), "A brush ray")});
            response["paint"] = json::parse(impl_->document.paint_stroke(rays, triple(request.at("camera"), "The camera"),
                request.value("tool", std::string("circle")), request.value("radius_mm", 2.0), request.at("state").get<int>(),
                request.value("stroke_start", false),
                DocumentSession::PaintToolOptions{request.value("angle_deg", 30.0), request.value("height_mm", 2.0), request.value("overhang_deg", 0.0),
                                                  request.value("section", std::vector<double>())}));
        } else if (command == "paint_undo" || command == "paint_redo") {
            response["paint"] = json::parse(impl_->document.paint_step(command == "paint_redo"));
        } else if (command == "paint_erase_all") {
            response["paint"] = json::parse(impl_->document.paint_erase_all());
        } else if (command == "paint_gap_fill") {
            response["paint"] = json::parse(impl_->document.paint_gap_fill(request.value("area_mm2", 1.0)));
        } else {
            const auto result = json::parse(impl_->document.paint_end(request.value("commit", true)));
            response["changed"] = result.at("changed");
            snapshot = result.at("changed").get<bool>();
        }
        if (!replay && command != "paint_begin" && !operation_id.empty())
            impl_->paint_receipt.complete(impl_->document.revision(), command == "paint_end" && response.value("changed", false));
    } else if (command == "split") {
        // Desktop's Split to objects / to parts: one undo step.
        response["split"] = json::parse(impl_->document.split(request.at("object_id").get<std::string>(),
            request.value("volume_id", std::string()), request.value("to", std::string("objects"))));
    } else if (command == "export_stl") {
        // Desktop's Export as STL: read-only.
        snapshot = false;
        response["triangles"] = impl_->document.export_stl(request.at("object_id").get<std::string>(), request.at("path").get<std::string>());
    } else if (command == "restore_translated_project") {
        const auto key = request.at("journal").value("schema_version", 0) == 2 ? "pose_base_matrices" : "pose_base_offsets_mm";
        response[key] = json::parse(impl_->document.restore_translated_project(
            request.at("path").get<std::string>(), request.at("journal").dump()));
    } else if (command == "restore_empty_project") {
        impl_->document.restore_empty_project(request.at("path").get<std::string>(),
            request.contains("setup") && !request.at("setup").is_null() ? request.at("setup").dump() : std::string());
    } else if (command == "new_project") {
        // Desktop's New Project: the presets stay, the model and plates start over.
        impl_->document.new_project();
    } else if (command == "invalidate_cut") {
        // Desktop's Invalidate cut info: one undo step.
        response["changed"] = impl_->document.invalidate_cut(request.at("object_id").get<std::string>());
    } else if (command == "convert_units") {
        // Desktop's Convert from inch / meter and Restore: one undo step.
        response["converted"] = json::parse(impl_->document.convert_units(request.at("object_id").get<std::string>(),
                                                                          request.at("type").get<std::string>()));
    } else if (command == "copy_objects") {
        // Desktop's Copy: the clipboard changes, the project doesn't.
        snapshot = false;
        response["copied"] = json::parse(impl_->document.copy_objects(request.at("object_ids").get<std::vector<std::string>>()));
    } else if (command == "paste_objects") {
        // Desktop's Paste: one undo step.
        std::vector<std::array<double, 2>> centers;
        for (const auto& center : request.at("centers")) {
            if (!center.is_array() || center.size() != 2 || !center[0].is_number() || !center[1].is_number())
                throw std::invalid_argument("Each pasted object needs an X and Y");
            centers.push_back({center[0].get<double>(), center[1].get<double>()});
        }
        response["pasted"] = json::parse(impl_->document.paste_objects(centers));
    } else if (command == "export_stl_all") {
        // Desktop's Export all objects as one STL / as STLs: read-only.
        snapshot = false;
        response["stl"] = json::parse(impl_->document.export_stl_all(request.at("path").get<std::string>(),
            request.value("separate", false), request.value("boolean", false)));
    } else if (command == "layer_range") {
        // Desktop's Height range modifier: one undo step.
        auto pair = [&](const char* key) {
            std::array<double, 2> value{0, 0};
            if (!request.contains(key)) return value;
            const auto& item = request.at(key);
            if (!item.is_array() || item.size() != 2 || !item[0].is_number() || !item[1].is_number())
                throw std::invalid_argument("A height range needs its start and end");
            return item.get<std::array<double, 2>>();
        };
        response["layer_ranges"] = json::parse(impl_->document.layer_range(request.at("object_id").get<std::string>(),
            request.at("action").get<std::string>(), pair("range"), pair("to")));
    } else if (command == "add_text" || command == "edit_text") {
        // Desktop's Text tool: one undo step.
        DocumentSession::TextOptions options;
        options.rotation_deg = request.value("rotation_deg", 0.0);
        options.char_gap_mm = request.value("char_gap_mm", 0.0);
        options.font_name = request.value("font_name", std::string());
        auto point = [&](const char* key) -> std::optional<std::array<double, 3>> {
            if (!request.contains(key)) return std::nullopt;
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 || !std::all_of(value.begin(), value.end(), [](const json& v) { return v.is_number(); }))
                throw std::invalid_argument(std::string(key) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        options.position = point("position");
        options.normal = point("normal");
        if (command == "add_text")
            response["added"] = json::parse(impl_->document.add_text(request.at("object_id").get<std::string>(),
                request.value("instance_id", std::string()), request.at("text").get<std::string>(), request.at("font_path").get<std::string>(),
                request.value("size_mm", 10.0), request.value("depth_mm", 1.5), request.value("type", std::string("part")),
                request.value("placement", std::string("top")), options));
        else
            response["edited"] = json::parse(impl_->document.edit_text(request.at("object_id").get<std::string>(),
                request.at("volume_id").get<std::string>(), request.at("text").get<std::string>(), request.at("font_path").get<std::string>(),
                request.value("size_mm", 10.0), request.value("depth_mm", 1.5), request.value("type", std::string("part")), options));
    } else if (command == "brim_ears") {
        // Desktop's Brim ears: one undo step.
        std::array<double, 2> position{0, 0};
        if (request.contains("position")) {
            const auto& value = request.at("position");
            if (!value.is_array() || value.size() != 2 || !value[0].is_number() || !value[1].is_number())
                throw std::invalid_argument("An ear needs a place on the plate");
            position = value.get<std::array<double, 2>>();
        }
        response["brim_ears"] = json::parse(impl_->document.brim_ears(request.at("object_id").get<std::string>(),
            request.at("action").get<std::string>(), position, request.value("index", -1), request.value("diameter_mm", 8.0),
            request.value("max_angle", 125.0), request.value("detection_radius", 1.0)));
    } else if (command == "add_svg") {
        // Desktop's SVG tool: one undo step.
        DocumentSession::TextOptions options;
        options.rotation_deg = request.value("rotation_deg", 0.0);
        auto point = [&](const char* key) -> std::optional<std::array<double, 3>> {
            if (!request.contains(key)) return std::nullopt;
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 || !std::all_of(value.begin(), value.end(), [](const json& v) { return v.is_number(); }))
                throw std::invalid_argument(std::string(key) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        options.position = point("position");
        options.normal = point("normal");
        response["added"] = json::parse(impl_->document.add_svg(request.at("object_id").get<std::string>(),
            request.value("instance_id", std::string()), request.at("path").get<std::string>(),
            request.value("width_mm", 20.0), request.value("depth_mm", 1.5), request.value("type", std::string("part")),
            request.value("placement", std::string("top")), request.value("name", std::string()), options));
    } else if (command == "edit_svg") {
        response["edited"] = json::parse(impl_->document.edit_svg(request.at("object_id").get<std::string>(),
            request.at("volume_id").get<std::string>(), request.value("width_mm", 20.0), request.value("depth_mm", 1.5),
            request.value("type", std::string("part"))));
    } else if (command == "mesh_boolean") {
        // Desktop's Mesh boolean between two parts: one undo step.
        response["combined"] = json::parse(impl_->document.mesh_boolean(request.at("object_id").get<std::string>(),
            request.at("a").get<std::string>(), request.at("b").get<std::string>(), request.at("operation").get<std::string>()));
    } else if (command == "simplify") {
        // Desktop's Simplify model: one undo step.
        // "max_error" (desktop's Detail level) replaces "keep"; "replace_previous"
        // swaps the simplify step just made for this one (the panel's preview).
        response["simplified"] = json::parse(impl_->document.simplify(request.at("object_id").get<std::string>(),
            request.value("volume_id", std::string()), request.value("keep", 0.5), request.value("max_error", 0.0),
            request.value("replace_previous", false)));
    } else if (command == "simplify_discard") {
        response["changed"] = impl_->document.discard_simplify(request.at("object_id").get<std::string>());
    } else if (command == "repair_mesh") {
        // Bambu's built-in mesh repair on the parts that report errors: one undo step.
        response["repaired"] = json::parse(impl_->document.repair_mesh(request.at("object_id").get<std::string>(),
            request.value("volume_id", std::string())));
    } else if (command == "gcode_preview") {
        // Desktop's preview-only G-code: read-only, the project is untouched.
        int plate = 0;
        if (request.contains("plate")) {
            // 1-based here (a sliced 3MF's plate_N.gcode); absent = the first sliced plate.
            const auto& value = request.at("plate");
            if (!value.is_number_integer() || value.get<long long>() < 1 || value.get<long long>() > 36)
                throw std::invalid_argument("Plate must be 1 to 36");
            plate = value.get<int>();
        }
        response["gcode_preview"] = json::parse(impl_->document.gcode_preview(request.at("path").get<std::string>(),
                                                                              request.at("output_directory").get<std::string>(), plate, request.value("binary_overview", false)));
        snapshot = false;
    } else if (command == "export_toolpaths") {
        // Desktop's Export toolpaths as OBJ: read-only.
        snapshot = false;
        response["toolpaths"] = json::parse(impl_->document.export_toolpaths_obj(request.at("gcode_path").get<std::string>(),
            request.at("path").get<std::string>(), request.value("options", json::object()).dump()));
    } else if (command == "calibrate") {
        // Desktop's Calibration menu: a new project with the test model. The
        // flow dynamics wizard adds auto_pa_line and, for the by-eye pa_line
        // and pa_pattern, a nozzle, a filament and printed values, made for
        // the connected printer ("printer"). Every "extruder" here is the
        // slicer's logical index (0 = left, 1 = right), used as sent, never
        // converted from the printer's physical ids (calibration_options).
        const auto mode = request.at("mode").get<std::string>();
        response["calibrated"] = json::parse(impl_->document.calibrate(mode,
            request.value("start", 0.0), request.value("end", 0.0), request.value("step", 0.0), request.value("pass", 1),
            calibration_options(mode, request)));
    } else if (command == "subdivide") {
        // Desktop's Subdivision mesh: one undo step.
        response["subdivided"] = json::parse(impl_->document.subdivide(request.at("object_id").get<std::string>(),
            request.value("volume_id", std::string())));
    } else if (command == "replace_volume") {
        // Desktop's Replace with STL: one undo step.
        response["replaced"] = json::parse(impl_->document.replace_volume(request.at("object_id").get<std::string>(),
            request.at("volume_id").get<std::string>(), request.at("path").get<std::string>()));
    } else if (command == "assemble") {
        const auto& ids = request.at("object_ids");
        if (!ids.is_array() || !std::all_of(ids.begin(), ids.end(), [](const json& item) { return item.is_string(); }))
            throw std::invalid_argument("Choose the objects to assemble");
        response["assembled"] = json::parse(impl_->document.assemble(ids.get<std::vector<std::string>>()));
    } else if (command == "merge_parts") {
        response["merged_parts"] = json::parse(impl_->document.merge_parts(request.at("object_id").get<std::string>(), request.value("discard_part_assembly_poses", false)));
    } else if (command == "mesh_boolean_objects") {
        auto ids = [&](const char* key) {
            if (!request.contains(key)) return std::vector<std::string>();
            const auto& list = request.at(key);
            if (!list.is_array() || !std::all_of(list.begin(), list.end(), [](const json& item) { return item.is_string(); }))
                throw std::invalid_argument("Choose the objects to combine");
            return list.get<std::vector<std::string>>();
        };
        response["boolean"] = json::parse(impl_->document.mesh_boolean_objects(ids("a"), ids("b"), request.at("operation").get<std::string>(),
                                                                              request.value("keep_originals", false)));
    } else if (command == "mesh_boolean_parts") {
        auto ids = [&](const char* key) {
            if (!request.contains(key)) return std::vector<std::string>();
            const auto& list = request.at(key);
            if (!list.is_array() || !std::all_of(list.begin(), list.end(), [](const json& item) { return item.is_string(); }))
                throw std::invalid_argument("Choose the parts to combine");
            return list.get<std::vector<std::string>>();
        };
        response["boolean"] = json::parse(impl_->document.mesh_boolean_parts(request.at("object_id").get<std::string>(), ids("a"), ids("b"),
                                                                            request.at("operation").get<std::string>(),
                                                                            request.value("keep_originals", false)));
    } else if (command == "cut") {
        // Desktop Cut by plane (planar mode, no connectors): one undo step.
        auto vector = [&](const char* key, const char* what) {
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 ||
                !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_number(); }))
                throw std::invalid_argument(std::string(what) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        auto orientation = [&](const char* key, DocumentSession::CutOrientation fallback) {
            if (!request.contains(key)) return fallback;
            const auto value = request.at(key).get<std::string>();
            if (value == "keep") return DocumentSession::CutOrientation::keep;
            if (value == "place_on_cut") return DocumentSession::CutOrientation::place_on_cut;
            if (value == "flip") return DocumentSession::CutOrientation::flip;
            throw std::invalid_argument("After cut must be keep, place_on_cut or flip");
        };
        DocumentSession::CutOptions options;
        options.keep_upper = request.value("keep_upper", true);
        options.keep_lower = request.value("keep_lower", true);
        options.cut_to_parts = request.value("cut_to_parts", false);
        options.upper = orientation("upper", options.upper);
        options.lower = orientation("lower", options.lower);
        options.dovetail = request.value("dovetail", false);
        if (request.contains("groove")) {
            const auto& groove = request.at("groove");
            if (!groove.is_object()) throw std::invalid_argument("groove must be an object");
            options.groove_depth_mm = groove.value("depth_mm", 0.0);
            options.groove_width_mm = groove.value("width_mm", 0.0);
            options.flap_angle_deg = groove.value("flap_angle_deg", 60.0);
            options.groove_angle_deg = groove.value("groove_angle_deg", 0.0);
            options.groove_depth_tolerance = groove.value("depth_tolerance", options.groove_depth_tolerance);
            options.groove_width_tolerance = groove.value("width_tolerance", options.groove_width_tolerance);
        }
        if (request.contains("connectors")) {
            const auto& connectors = request.at("connectors");
            if (!connectors.is_array()) throw std::invalid_argument("connectors must be a list");
            for (const auto& item : connectors) {
                DocumentSession::CutConnectorSpec spec;
                const auto& position = item.at("position");
                if (!position.is_array() || position.size() != 3 ||
                    !std::all_of(position.begin(), position.end(), [](const json& value) { return value.is_number(); }))
                    throw std::invalid_argument("A connector's position needs three numbers");
                spec.position = position.get<std::array<double, 3>>();
                spec.type = item.value("type", spec.type);
                spec.shape = item.value("shape", spec.shape);
                spec.style = item.value("style", spec.style);
                spec.size_mm = item.value("size_mm", spec.size_mm);
                spec.depth_mm = item.value("depth_mm", spec.depth_mm);
                spec.size_tolerance = item.value("size_tolerance", spec.size_tolerance);
                spec.depth_tolerance = item.value("depth_tolerance", spec.depth_tolerance);
                spec.snap_gap = item.value("snap_gap", spec.snap_gap);
                spec.snap_bulge = item.value("snap_bulge", spec.snap_bulge);
                options.connectors.push_back(spec);
            }
        }
        if (request.contains("pieces")) {
            const auto& pieces = request.at("pieces");
            if (!pieces.is_array() || !std::all_of(pieces.begin(), pieces.end(), [](const json& item) { return item.is_boolean(); }))
                throw std::invalid_argument("pieces must be a list of true (above) or false (below)");
            for (const auto& item : pieces) options.piece_sides.push_back(item.get<bool>());
        }
        response["cut"] = json::parse(impl_->document.cut(request.at("object_id").get<std::string>(),
                                                          request.at("instance_id").get<std::string>(),
                                                          vector("center", "The cut plane's position"),
                                                          request.contains("rotation") ? vector("rotation", "The cut plane's rotation")
                                                                                       : std::array<double, 3>{0, 0, 0},
                                                          options));
    } else if (command == "cut_section") {
        auto vector = [&](const char* key, const char* what) {
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 ||
                !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_number(); }))
                throw std::invalid_argument(std::string(what) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        response["cut_section"] = json::parse(impl_->document.cut_section(request.at("object_id").get<std::string>(),
                                                                          request.at("instance_id").get<std::string>(),
                                                                          vector("center", "The cut plane's position"),
                                                                          request.contains("rotation") ? vector("rotation", "The cut plane's rotation")
                                                                                                       : std::array<double, 3>{0, 0, 0}));
        snapshot = false;
    } else if (command == "cut_pieces") {
        auto vector = [&](const char* key, const char* what) {
            const auto& value = request.at(key);
            if (!value.is_array() || value.size() != 3 ||
                !std::all_of(value.begin(), value.end(), [](const json& item) { return item.is_number(); }))
                throw std::invalid_argument(std::string(what) + " needs three numbers");
            return value.get<std::array<double, 3>>();
        };
        response["cut_pieces"] = json::parse(impl_->document.cut_pieces(request.at("object_id").get<std::string>(),
                                                                        request.at("instance_id").get<std::string>(),
                                                                        vector("center", "The cut plane's position"),
                                                                        request.contains("rotation") ? vector("rotation", "The cut plane's rotation")
                                                                                                     : std::array<double, 3>{0, 0, 0}));
        snapshot = false;
    } else if (command == "custom_gcode_set") {
        // Desktop layer-slider markers: pause, filament change, custom G-code, template.
        const int plate = request.contains("plate") ? plate_argument(request, "plate") : -1;
        response["custom_gcode"] = json::parse(impl_->document.set_custom_gcode(plate, request.at("z").get<double>(),
            request.at("type").get<std::string>(), request.value("filament", 0), request.value("gcode", std::string()),
            request.value("replace", false)));
        response["changed"] = true;
    } else if (command == "custom_gcode_delete") {
        const int plate = request.contains("plate") ? plate_argument(request, "plate") : -1;
        response["changed"] = impl_->document.delete_custom_gcode(plate, request.at("z").get<double>(), request.value("type", std::string()));
    } else if (command == "custom_gcode_clear") {
        const int plate = request.contains("plate") ? plate_argument(request, "plate") : -1;
        const std::optional<double> above = request.contains("above_z") ? std::optional(request.at("above_z").get<double>()) : std::nullopt;
        response["changed"] = impl_->document.clear_custom_gcode(plate, above);
    } else if (command == "flush_matrix") {
        response["flush_matrix"] = json::parse(impl_->document.flush_matrix_json());
        snapshot = false;
    } else if (command == "custom_gcode") {
        response["custom_gcode"] = json::parse(impl_->document.custom_gcode_json());
        snapshot = false;
    } else if (command == "batch") {
        // Several one-step edits as ONE undo step; all or nothing.
        const auto& ops = request.at("ops");
        if (!ops.is_array() || ops.empty() || ops.size() > 4096) throw std::invalid_argument("A batch needs 1 to 4096 edits");
        impl_->document.begin_edit_group();
        json results = json::array();
        try { for (const auto& op : ops) results.push_back(apply_edit(impl_->document, op)); }
        catch (...) { impl_->document.end_edit_group(false); throw; }
        const bool changed = impl_->document.end_edit_group(true);
        response["batch"] = {{"results", results}, {"changed", changed}};
        response["changed"] = changed;
    } else if (command == "undo") {
        response["changed"] = impl_->document.undo();
    } else if (command == "redo") {
        response["changed"] = impl_->document.redo();
    } else if (command == "save") {
        // "recovery": the automatic copy after each edit is written without
        // the reopen-and-compare check. Save/Export to Files always verify.
        const auto& recovery = request.contains("recovery") ? request.at("recovery") : json(false);
        if (!recovery.is_boolean()) throw std::invalid_argument("recovery must be a boolean");
        response["save"] = json::parse(impl_->document.save_project(request.at("path").get<std::string>(), !recovery.get<bool>()));
    } else if (command == "slice_revalidate") {
        if(expected_revision==UINT64_MAX)throw std::invalid_argument("Retained slice requires the current document revision");
        const auto& wants_package=request.contains("package")?request.at("package"):json(false);
        if(!wants_package.is_boolean())throw std::invalid_argument("Retained slice package flag must be boolean");
        std::optional<DocumentPackageRequest> package;
        if(wants_package.get<bool>()){
            const auto& accept=request.contains("accept_conflicts")?request.at("accept_conflicts"):json(false);
            const auto& preview=request.contains("allow_preview_only_on_package_failure")?request.at("allow_preview_only_on_package_failure"):json(false);
            if(!accept.is_boolean()||!preview.is_boolean())throw std::invalid_argument("Retained slice package flags must be boolean");
            package=DocumentPackageRequest{expected_revision,accept.get<bool>(),preview.get<bool>()};
        }
        const int plate=plate_argument(request,"plate",-1);
        auto result=impl_->document.revalidate_slice(request.at("token").get<std::string>(),plate,expected_revision,request.at("output_directory").get<std::string>(),package);
        response["plate"]=plate;response["success"]=result.success;response["reused"]=result.reused;response["canceled"]=result.canceled;response["stale"]=result.stale;response["error"]=result.error;response["revision"]=result.revision;
        response["conflict_confirmation_required"]=result.conflict_confirmation_required;response["artifact_revision"]=result.artifact_revision;response["slice_input_id"]=result.slice_input_id;response["retained_slice_token"]=result.retained_slice_token;
        response["gcode_path"]=result.gcode_path;response["preview_path"]=result.preview_path;
        if(!result.package_path.empty())response["package_path"]=result.package_path;
        if(!result.package_receipt_json.empty())response["package_receipt"]=json::parse(result.package_receipt_json);
        if(!result.report_json.empty())response["report"]=json::parse(result.report_json);
    } else if (command == "slice_all_package") {
        if (request.contains("allow_preview_only_on_package_failure"))
            throw std::invalid_argument("Preview-only fallback is unavailable for all-plate export");
        if (!request.contains("expected_revision") || !request.at("expected_revision").is_number_unsigned())
            throw std::invalid_argument("All-plate export requires the current document revision");
        const auto& accept = request.contains("accept_conflicts") ? request.at("accept_conflicts") : json(false);
        if (!accept.is_boolean()) throw std::invalid_argument("accept_conflicts must be a boolean");
        auto result = impl_->document.slice_all_package(request.at("output_directory").get<std::string>(), request.value("workers", 2u),
            [progress](const DocumentProgress& event) { if (progress) progress(event.percent, event.message); },
            DocumentPackageRequest{request.at("expected_revision").get<std::uint64_t>(), accept.get<bool>()});
        response["success"] = result.success; response["canceled"] = result.canceled; response["stale"] = result.stale;
        response["conflict_confirmation_required"] = result.conflict_confirmation_required;
        response["error"] = result.error; response["revision"] = result.revision;
        // Never populate one-plate package_path/package_receipt or G-code fields.
        if (result.success) { response["collection_path"] = result.package_path; response["collection_receipt"] = json::parse(result.package_receipt_json); }
        if (!result.report_json.empty()) response["report"] = json::parse(result.report_json);
    } else if (command == "slice_all") {
        // Desktop "Slice all": every non-empty plate, one after another, into
        // <output_directory>/plate_<N>. Stops at cancellation or a stale revision.
        const std::filesystem::path root = request.at("output_directory").get<std::string>();
        const auto view = json::parse(impl_->document.plate_summary_json());
        const auto expected = impl_->document.revision();
        json plates = json::array(); bool all = true, canceled = false;
        std::vector<int> indices;
        for (const auto& plate : view.at("plates")) if (!plate.at("instances").empty()) indices.push_back(plate.at("index").get<int>());
        if (indices.empty()) throw std::invalid_argument("There are no objects to slice");
        for (std::size_t n = 0; n < indices.size(); ++n) {
            const int index = indices[n];
            auto result = impl_->document.slice((root / ("plate_" + std::to_string(index + 1))).string(), request.value("workers", 2u),
                [&](const DocumentProgress& event) {
                    if (progress) progress(int((n * 100 + std::size_t(std::clamp(event.percent, 0, 100))) / indices.size()),
                                           "Plate " + std::to_string(index + 1) + ": " + event.message);
                }, 200000, std::nullopt, index, nullptr, request.value("binary_overview", false));
            json entry = {{"plate", index}, {"success", result.success}, {"canceled", result.canceled}, {"stale", result.stale},
                          {"error", result.error}, {"revision", result.revision}, {"gcode_path", result.gcode_path}, {"preview_path", result.preview_path}};
            entry["artifact_revision"]=result.artifact_revision;entry["slice_input_id"]=result.slice_input_id;entry["retained_slice_token"]=result.retained_slice_token;
            if (!result.report_json.empty()) entry["report"] = json::parse(result.report_json);
            plates.push_back(std::move(entry));
            all = all && result.success;
            if (result.canceled || result.stale || impl_->document.revision() != expected) { canceled = result.canceled; break; }
        }
        response["success"] = all && plates.size() == indices.size();
        response["canceled"] = canceled;
        response["revision"] = expected;
        response["plates"] = std::move(plates);
        if (!response["success"].get<bool>() && !canceled) {
            for (const auto& entry : response["plates"]) if (!entry["success"].get<bool>()) {
                response["error"] = "Plate " + std::to_string(entry["plate"].get<int>() + 1) + ": " + entry["error"].get<std::string>(); break;
            }
        }
    } else if (command == "slice" || command == "slice_package") {
        std::optional<DocumentPackageRequest> package;
        if (command == "slice" && request.contains("allow_preview_only_on_package_failure"))
            throw std::invalid_argument("Preview-only fallback requires a package slice");
        if (command == "slice_package") {
            if (!request.contains("expected_revision") || !request.at("expected_revision").is_number_unsigned())
                throw std::invalid_argument("Sliced package export requires the current document revision");
            const auto& accept = request.contains("accept_conflicts") ? request.at("accept_conflicts") : json(false);
            if (!accept.is_boolean()) throw std::invalid_argument("accept_conflicts must be a boolean");
            const auto& preview_only = request.contains("allow_preview_only_on_package_failure") ? request.at("allow_preview_only_on_package_failure") : json(false);
            if (!preview_only.is_boolean()) throw std::invalid_argument("allow_preview_only_on_package_failure must be a boolean");
            package = DocumentPackageRequest{request.at("expected_revision").get<std::uint64_t>(), accept.get<bool>(), preview_only.get<bool>()};
        }
        const int plate = plate_argument(request, "plate", -1);
        auto result = impl_->document.slice(request.at("output_directory").get<std::string>(), request.value("workers", 2u),
            [progress](const DocumentProgress& event) { if (progress) progress(event.percent, event.message); }, 200000, package, plate, nullptr, request.value("binary_overview", false));
        response["plate"] = plate < 0 ? impl_->document.active_plate() : plate;
        response["success"] = result.success;
        response["canceled"] = result.canceled;
        response["stale"] = result.stale;
        response["conflict_confirmation_required"] = result.conflict_confirmation_required;
        response["error"] = result.error;
        response["revision"] = result.revision;
        response["gcode_path"] = result.gcode_path;
        response["preview_path"] = result.preview_path;
        response["artifact_revision"] = result.artifact_revision;
        response["slice_input_id"] = result.slice_input_id;
        response["retained_slice_token"] = result.retained_slice_token;
        if (!result.package_path.empty()) response["package_path"] = result.package_path;
        if (!result.package_receipt_json.empty()) response["package_receipt"] = json::parse(result.package_receipt_json);
        if (!result.report_json.empty()) response["report"] = json::parse(result.report_json);
    } else if (command == "fixture") {
        impl_->document.create_parity_fixture();
    } else {
        throw std::invalid_argument("Unsupported command: " + command);
    }
    if (command == "new_project" || command == "restore_empty_project" ||
        command == "restore_translated_project" || command == "fixture" || command == "calibrate")
        impl_->paint_receipt.clear();
    if (snapshot) {
        return detail::snapshot_response_json(std::move(response), impl_->document.revision(), [&] {
            return impl_->document.snapshot_value(include_mesh, document_display_triangle_budget, known_geometry,
                                                 known_colour_paint ? &*known_colour_paint : nullptr, binary_mesh);
        });
    }
    return response.dump();
}
} // namespace Studio
