#include "Engine.hpp"
#include "ProfileCatalog.hpp"
#include <libslic3r/Preset.hpp>
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <stdexcept>

namespace schema_fs = std::filesystem;
using json = nlohmann::json;
using namespace Slic3r;

namespace {
void require(bool condition, const std::string& message) {
    if (!condition) throw std::runtime_error(message);
}
void write(const schema_fs::path& path, const json& value) {
    std::ofstream output(path);
    output << value.dump(2) << '\n';
    require(bool(output), "Cannot write settings schema evidence");
}
json command(Studio::Engine& engine, const json& request) {
    return json::parse(engine.execute(request.dump()));
}
}

// Usage: StudioSettingsSchemaTests <upstream resources directory> <new output directory>
int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "usage: StudioSettingsSchemaTests <resources> <new-output-directory>\n";
        return 2;
    }
    const schema_fs::path resources = schema_fs::canonical(argv[1]);
    const schema_fs::path output = schema_fs::absolute(argv[2]);
    if (schema_fs::exists(output)) {
        std::cerr << "Test output already exists\n";
        return 2;
    }
    schema_fs::create_directories(output);
    json report{{"source_revision", "56a57d00a591360cf41bf21383915ee5bf357be5"},
                {"success", false}, {"tests", json::array()}};
    auto passed = [&](const std::string& name) { report["tests"].push_back({{"name", name}, {"passed", true}}); };
    try {
        const auto schema = Studio::ProfileCatalog::settings_schema();
        write(output / "settings-schema.json", schema);
        require(schema.at("version") == 2, "Unsupported schema contract version");
        // 657 definitions in 2.9.1.70, plus the two process settings in z-maintenance.patch.
        require(schema.at("definitions").size() == 659, "Pinned FFF/common definition count changed");
        std::map<std::string, json> definitions;
        for (const auto& row : schema.at("definitions")) {
            require(definitions.emplace(row.at("key").get<std::string>(), row).second, "Duplicate schema key");
            for (const auto* field : {"key", "type", "label", "full_label", "category", "description", "unit", "mode", "technology"})
                require(row.at(field).is_string(), std::string("Non-string metadata: ") + field);
            for (const auto* field : {"readonly", "nullable", "multiline", "per_material"})
                require(row.at(field).is_boolean(), std::string("Non-boolean metadata: ") + field);
            require(row.at("aliases").is_array() && row.at("enum_choices").is_array() &&
                    row.at("preset_scopes").is_array(), "Invalid metadata arrays");
        }
        const auto& paint = definitions.at("cross_part_color_penetration");
        const auto& seam = definitions.at("seam_embedded_headroom");
        require(paint.at("preset_scopes") == json::array({"process"}) && paint.at("type") == "bool" &&
                seam.at("preset_scopes") == json::array({"process"}) && seam.at("type") == "float" &&
                seam.at("unit") == "mm" && seam.at("minimum") == 0 && seam.at("maximum") == 100,
                "Cross-part paint or embedded seam process setting lost its type, bounds or preset scope");
        std::size_t sla = 0, fallback_enums = 0, suggestions = 0, enum_values = 0, empty_choices = 0;
        std::size_t per_material = 0, shared_memberships = 0;
        const std::vector<std::pair<std::string, std::vector<std::string>>> preset_options{
            {"process", Preset::print_options()}, {"filament", Preset::filament_options()},
            {"printer", Preset::printer_options()}};
        for (const auto& entry : print_config_def.options) {
            const auto& key = entry.first;
            const auto& source = entry.second;
            if (source.printer_technology == ptSLA) {
                ++sla;
                require(!definitions.count(key), "SLA definition leaked into FFF settings: " + key);
                continue;
            }
            const auto& row = definitions.at(key);
            json memberships = json::array();
            for (const auto& scope : preset_options)
                if (std::find(scope.second.begin(), scope.second.end(), key) != scope.second.end())
                    memberships.push_back(scope.first);
            require(row.at("preset_scopes") == memberships, "Invented or missing preset membership: " + key);
            const bool filament_member = std::find(Preset::filament_options().begin(), Preset::filament_options().end(), key)
                != Preset::filament_options().end();
            const bool material_vector = filament_member && (int(source.type) & int(coVectorType)) != 0 &&
                key != "compatible_prints" && key != "compatible_printers" && !filament_dev_options.count(key);
            require(row.at("per_material") == material_vector, "Incorrect resolved material cardinality metadata: " + key);
            if (material_vector) ++per_material;
            if (memberships.size() > 1) ++shared_memberships;
            require(row.at("label") == source.label && row.at("full_label") == source.full_label && row.at("category") == source.category &&
                    row.at("description") == source.tooltip && row.at("unit") == source.sidetext &&
                    row.at("aliases") == source.aliases, "Upstream presentation metadata changed: " + key);
            require(row.at("readonly") == source.readonly && row.at("nullable") == source.nullable &&
                    row.at("multiline") == source.multiline, "Upstream flags changed: " + key);
            require(row.contains("minimum") == (source.min != ConfigOptionDef::min_default), "Invented/missing minimum: " + key);
            require(row.contains("maximum") == (source.max != ConfigOptionDef::max_default), "Invented/missing maximum: " + key);
            if (row.contains("minimum")) require(row.at("minimum") == source.min, "Minimum changed: " + key);
            if (row.contains("maximum")) require(row.at("maximum") == source.max, "Maximum changed: " + key);
            const auto& choices = row.at("enum_choices");
            if (choices.empty()) ++empty_choices;
            if (source.enum_values.empty() && source.enum_keys_map && !source.enum_keys_map->empty()) ++fallback_enums;
            if (!choices.empty() && source.type != coEnum && source.type != coEnums) ++suggestions;
            std::vector<std::string> serializable_values;
            for (const auto& value : source.enum_values)
                if ((source.type != coEnum && source.type != coEnums) ||
                    (source.enum_keys_map && source.enum_keys_map->count(value))) serializable_values.push_back(value);
            std::set<std::string> seen;
            for (std::size_t i = 0; i < choices.size(); ++i) {
                const auto value = choices[i].at("value").get<std::string>();
                require(choices[i].at("label").is_string() && seen.insert(value).second, "Invalid/duplicate enum choice: " + key);
                if (!source.enum_values.empty()) require(value == serializable_values.at(i), "Enum presentation order changed: " + key);
                if (source.type == coEnum || source.type == coEnums) {
                    require(source.enum_keys_map && source.enum_keys_map->count(value), "Choice is not a serialized enum value: " + key + "=" + value);
                    // Use the same bound factory as the settings command, including
                    // nullable enum vectors whose default clone otherwise lacks a map.
                    std::unique_ptr<ConfigOption> option(source.create_default_option());
                    require(option->deserialize(value), "Enum choice cannot deserialize: " + key + "=" + value);
                    const auto serialized = option->serialize();
                    std::unique_ptr<ConfigOption> reopened(source.create_default_option());
                    require(reopened->deserialize(serialized) && *option == *reopened,
                            "Enum choice cannot serialize/deserialize round-trip: " + key + "=" + value);
                    ++enum_values;
                }
            }
        }
        require(sla == 76 && suggestions > 0 && empty_choices > 0,
                "Pinned technology/enum/empty list test coverage lost");
        report["coverage"] = {{"fff_common", definitions.size()}, {"sla_excluded", sla},
                              {"map_fallbacks", fallback_enums}, {"non_enum_suggestions", suggestions},
                              {"empty_choices", empty_choices}, {"enum_values_round_tripped", enum_values},
                              {"per_material", per_material}, {"shared_preset_memberships", shared_memberships}};
        report["schema_warnings"] = schema.at("warnings");
        require(schema.at("warnings") == json::array({
                    {{"key", "filament_map_mode"}, {"code", "unserializable_enum_choice"}, {"value", "Default"}},
                    {{"key", "overhang_threshold_participating_cooling"}, {"code", "unserializable_enum_choice"}, {"value", "100%"}}}),
                "Unexpected upstream enum-list/serializer inconsistencies: " + schema.at("warnings").dump());
        passed("All runtime FFF/common definitions retain literal metadata, flags, explicit bounds and aliases; all SLA excluded");
        passed("Every exported runtime enum choice serializes through its real bound factory; two invalid upstream entries are reported and omitted");

        for (const auto* key : {"nozzle_temperature", "fan_min_speed", "filament_shrink", "filament_z_hop_types"})
            require(definitions.at(key).at("preset_scopes") == json::array({"filament"}) &&
                    definitions.at(key).at("per_material") == true, std::string("Lost resolved material option: ") + key);
        for (const auto* key : {"min_layer_height", "machine_max_speed_x"})
            require(definitions.at(key).at("preset_scopes") == json::array({"printer"}) &&
                    definitions.at(key).at("per_material") == false, std::string("Printer vector became material-indexed: ") + key);
        require(definitions.at("inner_wall_speed").at("preset_scopes") == json::array({"process"}) &&
                definitions.at("inner_wall_speed").at("per_material") == false, "Process variant became material-indexed");
        require(definitions.at("inherits").at("preset_scopes") == json::array({"process", "filament", "printer"}) &&
                definitions.at("inherits").at("per_material") == false, "Shared scalar membership changed");
        for (const auto* key : {"compatible_prints", "compatible_printers"})
            require(definitions.at(key).at("per_material") == false, std::string("Compatibility list became material-indexed: ") + key);
        require(filament_dev_options.size() == 8, "Pinned drying-option exclusion coverage changed");
        for (const auto& key : filament_dev_options)
            require(definitions.at(key).at("preset_scopes") == json::array({"filament"}) &&
                    definitions.at(key).at("per_material") == false, "Device drying vector became material-indexed: " + key);
        require(per_material > 0 && shared_memberships > 0, "Preset/material metadata test coverage lost");
        passed("Every preset scope comes from upstream membership; shared keys, material variants and all eight drying exclusions retain their distinct cardinality domains");

        ConfigDef fixture;
        const t_config_enum_values enum_map{{"a", 0}, {"b", 1}}, empty_map;
        auto& fallback = fixture.options["a_fallback"];
        fallback.type = coEnum;
        fallback.enum_keys_map = &enum_map;
        auto& empty = fixture.options["b_empty_map"];
        empty.type = coEnums;
        empty.enum_keys_map = &empty_map;
        fixture.options["c_null_map"].type = coEnum;
        auto& labels = fixture.options["d_missing_labels"];
        labels.type = coEnum;
        labels.enum_keys_map = &enum_map;
        labels.enum_values = {"b", "a"};
        labels.enum_labels = {"Bee"};
        const auto fixture_schema = Studio::ProfileCatalog::settings_schema(fixture);
        const auto& rows = fixture_schema.at("definitions");
        require(rows.at(0).at("enum_choices") == json::array({{{"value", "a"}, {"label", "a"}}, {{"value", "b"}, {"label", "b"}}}) &&
                rows.at(1).at("enum_choices").empty() && rows.at(2).at("enum_choices").empty() &&
                rows.at(3).at("enum_choices") == json::array({{{"value", "b"}, {"label", "Bee"}}, {{"value", "a"}, {"label", "a"}}}) &&
                fixture_schema.at("warnings").empty(), "Empty enum list/map or missing label fallback failed");
        passed("Synthetic empty enum lists, empty/null maps and partial labels preserve valid serialization values safely");

        ConfigDef cardinality_fixture;
        cardinality_fixture.options["filament_unknown_vector"].type = coFloats;
        cardinality_fixture.options["nozzle_temperature"].type = coFloat;
        const auto cardinality_rows = Studio::ProfileCatalog::settings_schema(cardinality_fixture).at("definitions");
        require(cardinality_rows.at(0).at("preset_scopes").empty() &&
                cardinality_rows.at(0).at("per_material") == false &&
                cardinality_rows.at(1).at("preset_scopes") == json::array({"filament"}) &&
                cardinality_rows.at(1).at("per_material") == false,
                "Synthetic prefix or scalar type incorrectly implied material cardinality");
        passed("Synthetic option prefixes never invent membership and scalar definitions never become material vectors");

        const auto& layer = definitions.at("layer_height");
        require(layer.at("type") == "float" && layer.at("label") == "Layer height" && layer.at("category") == "Quality" &&
                layer.at("unit") == "mm" && layer.at("minimum") == 0 && !layer.contains("maximum") && layer.at("mode") == "simple",
                "Layer height scalar contract changed");
        const auto& walls = definitions.at("wall_loops");
        require(walls.at("type") == "int" && walls.at("minimum") == 0 && walls.at("maximum") == 1000,
                "Wall-loop range must remain the actual 0..1000 range");
        const auto& density = definitions.at("sparse_infill_density");
        require(density.at("type") == "percent" && density.at("minimum") == 0 && density.at("maximum") == 100,
                "Infill percentage range changed");
        const auto& anchor = definitions.at("sparse_infill_anchor");
        require(anchor.at("type") == "float_or_percent" && !anchor.contains("minimum") && !anchor.contains("maximum") &&
                anchor.at("enum_choices").size() == 6, "Float-or-percent suggestions became bounds/restrictions");
        require(definitions.at("seam_slope_start_height").at("minimum") == 0 &&
                !definitions.at("seam_slope_start_height").contains("maximum"), "Percent value got an invented 100% maximum");
        require(definitions.at("enable_support").at("type") == "bool" &&
                definitions.at("filament_shrink").at("type") == "percents" &&
                definitions.at("small_perimeter_speed").at("type") == "floats_or_percents" &&
                definitions.at("filament_type").at("type") == "strings" &&
                definitions.at("machine_start_gcode").at("type") == "string" &&
                definitions.at("machine_start_gcode").at("multiline") == true,
                "Scalar/vector/string kinds changed");
        for (const auto* key : {"machine_max_acceleration_travel", "nozzle_volume", "start_end_points"})
            require(definitions.at(key).at("readonly") == true, std::string("Lost upstream readonly flag: ") + key);
        require(definitions.at("sparse_infill_pattern").at("enum_choices").size() == 22 &&
                definitions.at("sparse_infill_pattern").at("enum_choices").at(1) == json{{"value", "zig-zag"}, {"label", "Rectilinear"}} &&
                definitions.at("support_type").at("enum_choices").size() == 4 &&
                definitions.at("brim_type").at("enum_choices").size() == 6,
                "User-facing serialized enum choices/labels changed");
        passed("Pinned scalar/vector kinds, literal labels, percent bounds, 22 infill patterns and readonly/multiline flags");

        Studio::Engine engine(resources.string(), (output / "workspace").string());
        auto verify_read_only = [&](const std::string& phase) {
            const auto before = command(engine, {{"command", "snapshot"}, {"mesh", false}});
            const auto config = command(engine, {{"command", "config"}});
            const auto response = command(engine, {{"command", "settings_schema"}});
            require(response.at("success") == true && response.at("command") == "settings_schema" &&
                    response.at("schema") == schema && !response.contains("document"), "Engine schema response contract changed");
            require(command(engine, {{"command", "snapshot"}, {"mesh", false}}) == before &&
                    command(engine, {{"command", "config"}}) == config, "Schema mutated document/config/revision: " + phase);
            report["read_only_checks"].push_back({{"phase", phase}, {"revision", before.at("document").at("revision")}});
        };
        verify_read_only("initial");
        command(engine, {{"command", "profiles"}, {"mesh", false},
                         {"selection", {{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"},
                                        {"process", "0.20mm Standard @BBL X1C"}, {"filaments", {"Generic PLA"}}}}});
        command(engine, {{"command", "settings"}, {"mesh", false}, {"values", {{"wall_loops", "7"}}}});
        const auto edited = command(engine, {{"command", "config"}}).at("config");
        require(edited.at("wall_loops") == "7", "Settings fixture did not apply");
        verify_read_only("composed and edited");
        const auto undone = command(engine, {{"command", "undo"}, {"mesh", false}});
        require(undone.at("changed") == true && command(engine, {{"command", "config"}}).at("config").at("wall_loops") == "2",
                "Schema altered undo history");
        command(engine, {{"command", "redo"}, {"mesh", false}});
        require(command(engine, {{"command", "config"}}).at("config") == edited, "Schema altered redo history");
        passed("Engine schema command preserves empty/composed/edited config, snapshot, revision, undo and redo");
        report["success"] = true;
    } catch (const std::exception& error) {
        report["error"] = error.what();
    }
    write(output / "settings-schema-tests.json", report);
    std::cout << json{{"success", report.at("success")}, {"report", (output / "settings-schema-tests.json").string()},
                     {"error", report.value("error", "")}}.dump() << '\n';
    return report.at("success") == true ? 0 : 1;
}
