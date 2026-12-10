#include "ProfileCatalog.hpp"
#include <libslic3r/miniz_extension.hpp>
#include <libslic3r/Utils.hpp>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string_view>
#include <limits>
#include <map>
#include <optional>
#include <set>
#include <stdexcept>
#include <thread>

using json = nlohmann::json;
using Studio::ProfileCatalog;

namespace {
void check(bool condition, const std::string& message) {
    if (!condition) throw std::runtime_error(message);
}
template<class Function> void must_reject(Function function, const std::string& label) {
    bool rejected = false;
    try { function(); } catch (const std::exception&) { rejected = true; }
    check(rejected, "expected rejection: " + label);
}

json generic_selection() {
    return {{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"},
            {"process", "0.20mm Standard @BBL X1C"}, {"filaments", {"Generic PLA"}}};
}

json h2c_selection() {
    return {{"printer", "Bambu Lab H2C 0.4 nozzle"},
            {"process", "0.20mm Standard @BBL H2C"},
            {"filaments", {"Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"}},
            {"filament_map", {1, 2}}, {"filament_map_mode", "Manual"}};
}

void check_purge_defaults(const Studio::EffectiveProfile& profile, std::size_t materials, std::size_t nozzles) {
    const auto& defaults = Slic3r::FullPrintConfig::defaults();
    const auto& plane = defaults.option<Slic3r::ConfigOptionFloats>("flush_volumes_matrix")->values;
    const auto& volumes = defaults.option<Slic3r::ConfigOptionFloats>("flush_volumes_vector")->values;
    const auto default_materials = static_cast<std::size_t>(std::sqrt(plane.size()));
    check(default_materials * default_materials == plane.size() && volumes.size() >= 2, "upstream purge defaults malformed");
    const auto& matrix = profile.config.option<Slic3r::ConfigOptionFloats>("flush_volumes_matrix")->values;
    check(matrix.size() == nozzles * materials * materials, "purge matrix lacks a complete plane per physical nozzle");
    check(profile.metadata.at("cardinalities").at("purge_matrix") == matrix.size(), "purge extent metadata wrong");
    for (std::size_t nozzle = 0; nozzle < nozzles; ++nozzle)
        for (std::size_t from = 0; from < materials; ++from)
            for (std::size_t to = 0; to < materials; ++to) {
                const auto expected = from < default_materials && to < default_materials ? plane[from * default_materials + to] :
                    from == to ? plane.front() : volumes[0] + volumes[1];
                const auto actual = matrix[nozzle * materials * materials + from * materials + to];
                check(std::isfinite(actual) && actual == expected, "purge cell differs from upstream defaults for nozzle " + std::to_string(nozzle));
            }
    for (const auto* key : {"flush_multiplier", "flush_multiplier_fast"}) {
        const auto expected = defaults.option<Slic3r::ConfigOptionFloats>(key)->values.front();
        const auto& values = profile.config.option<Slic3r::ConfigOptionFloats>(key)->values;
        check(values.size() == nozzles, std::string(key) + " must match physical nozzle count");
        for (double value : values) check(std::isfinite(value) && value == expected, std::string(key) + " lost upstream default");
    }
}
}

// The staged app adds P3C to the engine's pinned base catalog.
int main(int argc, char** argv) {
    const bool expect_p3c = argc == 4 && std::string_view(argv[3]) == "--with-p3c";
    if (argc != 3 && !expect_p3c) {
        std::cerr << "usage: profile_catalog_tests <resources> <output-directory> [--with-p3c]\n";
        return 2;
    }
    const std::filesystem::path resources = std::filesystem::canonical(argv[1]);
    const std::filesystem::path output = std::filesystem::absolute(argv[2]);
    std::filesystem::create_directories(output / "data");
    Slic3r::set_resources_dir(resources.string());
    Slic3r::set_data_dir((output / "data").string());
    json report{{"source_revision", "56a57d00a591360cf41bf21383915ee5bf357be5"},
                {"tests", json::array()}, {"success", false}};
    auto record = [&](const std::string& name) { report["tests"].push_back({{"name", name}, {"passed", true}}); };
    try {
        ProfileCatalog catalog((resources / "profiles").string());
        const auto summary = catalog.summary("Bambu Lab X1 Carbon 0.4 nozzle", "0.20mm Standard @BBL X1C");
        check(summary.at("printers").size() > 10 && summary.at("filaments").size() > 100, "real catalog was not loaded");
        check(summary.at("processes").size() > 10, "process catalog is incomplete");
        report["catalog_counts"] = {{"printers", summary.at("printers").size()},
                                    {"processes", summary.at("processes").size()},
                                    {"filaments", summary.at("filaments").size()}};
        record("real BBL catalog and compatibility expressions");
        const auto material_metadata = [&](const std::string& name) -> const json& {
            for (const auto& row : summary.at("filaments"))
                if (row.at("name") == name) return row;
            throw std::runtime_error("missing filament metadata: " + name);
        };
        const auto& generic_metadata = material_metadata("Generic PLA");
        check(generic_metadata.at("vendor") == "BBL", "preset provider metadata changed");
        check(generic_metadata.at("filament_vendor") == "Generic" && generic_metadata.at("filament_type") == "PLA",
              "Generic filament metadata must come from its resolved options, not the BBL provider");
        const auto& bambu_metadata = material_metadata("Bambu PLA Basic @BBL H2C");
        check(bambu_metadata.at("filament_vendor") == "Bambu Lab" && bambu_metadata.at("filament_type") == "PLA",
              "inherited Bambu material metadata must remain decoded strings");
        record("filament browser metadata separates preset provider from inherited material vendor and type");
        must_reject([&] { ProfileCatalog missing((resources / "missing-profile-catalog").string()); }, "missing catalog");
        record("missing bundled catalog fails explicitly");

        auto generic = catalog.compose(generic_selection());
        auto generic_config = ProfileCatalog::serialized_options(generic.config);
        std::set<std::string> known_models;
        for (const auto& row : summary.at("printers")) if (row.contains("printer_model")) {
            auto known = generic.config;
            known.set_key_value("printer_model", new Slic3r::ConfigOptionString(row.at("printer_model").get<std::string>()));
            check(catalog.printer_vendor_id(known) == "BBL" && !catalog.printer_model_id(known).empty(), "known vendor model did not resolve");
            known_models.insert(row.at("printer_model").get<std::string>());
        }
        std::set<std::string> expected_models{
            "Bambu Lab A1 mini", "Bambu Lab A1", "Bambu Lab A2L",
            "Bambu Lab P1P", "Bambu Lab P1S", "Bambu Lab P2S",
            "Bambu Lab X1", "Bambu Lab X1 Carbon", "Bambu Lab X1E", "Bambu Lab X2D",
            "Bambu Lab H2S", "Bambu Lab H2D", "Bambu Lab H2D Pro", "Bambu Lab H2C", "Bambu Lab H3C"
        };
        if (expect_p3c) expected_models.insert("Bambu Lab P3C");
        check(known_models == expected_models, "trusted BBL model coverage changed");
        record("exact BBL model coverage for the selected resource bundle");
        auto custom_identity = generic.config;
        custom_identity.set_key_value("printer_settings_id", new Slic3r::ConfigOptionString("My inherited custom printer"));
        check(catalog.printer_vendor_id(custom_identity) == "BBL", "custom display name lost canonical model vendor");
        for (const std::string model : {"", "Bambu Lab Unlisted Printer", "Foreign Printer"}) {
            custom_identity.set_key_value("printer_model", new Slic3r::ConfigOptionString(model));
            must_reject([&] { catalog.printer_vendor_id(custom_identity); }, "unresolved vendor model");
            must_reject([&] { catalog.printer_model_id(custom_identity); }, "unresolved package model");
        }
        custom_identity.set_key_value("printer_model", new Slic3r::ConfigOptionInt(1));
        must_reject([&] { catalog.printer_vendor_id(custom_identity); }, "wrong typed printer model");
        record("all 14 trusted model identities resolve vendor; custom titles retain it; unknown empty and malformed identities reject");
        // This setting is absent from the selected child JSON. Its parent chain
        // supplies 0.20, so this observes real loader inheritance.
        check(generic.config.opt_float("layer_height") == 0.2, "process inheritance lost layer height");
        check(generic_config.at("printer_settings_id") == "Bambu Lab X1 Carbon 0.4 nozzle", "selected printer was replaced");
        check(generic_config.at("filament_shrink") == "100%", "inherited Generic PLA shrink changed");
        check(generic.metadata.at("cardinalities").at("materials") == 1, "one-material extent wrong");
        record("inherited real X1C process and Generic PLA");

        auto two_selection = generic_selection();
        two_selection["filaments"] = {"Generic PLA", "Generic PETG"};
        auto two = catalog.compose(two_selection);
        check(two.metadata.at("cardinalities").at("raw_filament_shrink") == 2, "second shrink is absent");
        check(two.metadata.at("cardinalities").at("raw_filament_bridge_speed") == 2, "second bridge speed is absent");
        check(two.config.option<Slic3r::ConfigOptionStrings>("filament_type")->values == std::vector<std::string>({"PLA", "PETG"}),
              "ordered selected materials were not composed");
        record("two real ordered filament presets with independent raw material bounds");

        auto h2c = catalog.compose(h2c_selection());
        check(h2c.metadata.at("cardinalities").at("nozzles") == 2, "H2C must retain two physical nozzles");
        check(h2c.metadata.at("cardinalities").at("filament_variants") == 2, "H2C resolved material variants wrong");
        check(h2c.metadata.at("cardinalities").at("printer_variants") == 2, "H2C Standard nozzle variants not resolved");
        check(h2c.config.option<Slic3r::ConfigOptionInts>("filament_map")->values == std::vector<int>({1, 2}), "H2C nozzle mapping changed");
        record("H2C real inheritance and separate material/nozzle/variant composition");

        auto high_selection = h2c_selection();
        high_selection["filament_volume_map"] = {0, 1};
        high_selection["nozzle_configuration"] = {{{{"volume_type", 0}, {"count", 1}}}, {{{"volume_type", 1}, {"count", 6}}}};
        const auto high = catalog.compose(high_selection);
        const auto high_config = ProfileCatalog::serialized_options(high.config);
        check(high_config.at("filament_volume_map") == "0,1", "explicit High Flow mapping lost");
        check(high_config.at("nozzle_volume_type") == "Standard,High Flow", "logical extruder flow setup lost");
        check(high.config.option<Slic3r::ConfigOptionStrings>("filament_extruder_variant")->values ==
              std::vector<std::string>({"Direct Drive Standard", "Direct Drive High Flow"}), "High Flow filament variant was not resolved");
        check(high.config.option<Slic3r::ConfigOptionFloats>("filament_max_volumetric_speed")->values[1] !=
              h2c.config.option<Slic3r::ConfigOptionFloats>("filament_max_volumetric_speed")->values[1], "nondefault flow did not change effective material speed");
        check(ProfileCatalog::serialized_options(catalog.compose(high.metadata.at("selection")).config) == high_config,
              "canonical nondefault selection does not recompose identically");
        record("explicit per-filament High Flow resolves exact upstream material variant and canonical selection roundtrip");

        auto mixed_selection = h2c_selection();
        mixed_selection["filament_map"] = {2, 2};
        mixed_selection["filament_volume_map"] = {0, 1};
        mixed_selection["nozzle_configuration"] = {{{{"volume_type", 0}, {"count", 1}}},
            {{{"volume_type", 0}, {"count", 2}}, {{"volume_type", 1}, {"count", 4}}}};
        const auto mixed = catalog.compose(mixed_selection);
        const auto mixed_config = ProfileCatalog::serialized_options(mixed.config);
        check(mixed.config.option<Slic3r::ConfigOptionEnumsGeneric>("nozzle_volume_type")->values ==
              std::vector<int>({Slic3r::nvtStandard, Slic3r::nvtHybrid}), "mixed flow must configure Hybrid logical extruder");
        check(mixed.config.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values ==
              std::vector<std::string>({"Standard#1", "Standard#2|High Flow#4"}), "mixed nozzle counts lost");
        check(mixed.metadata.at("cardinalities").at("printer_variants") == 3, "Hybrid must resolve both right-side variants");
        check(ProfileCatalog::serialized_options(catalog.compose(mixed.metadata.at("selection")).config) == mixed_config,
              "canonical mixed selection does not recompose identically");
        record("H2C right logical extruder retains mixed-flow counts and distinct per-material variants");

        auto zeros_selection = h2c_selection();
        zeros_selection["filament_volume_map"] = {0, 0};
        zeros_selection["nozzle_volume_types"] = {0, 2};
        zeros_selection["nozzle_configuration"] = {{{{"volume_type", 0}, {"count", 1}}},
            {{{"volume_type", 0}, {"count", 6}}, {{"volume_type", 1}, {"count", 0}}, {{"volume_type", 5}, {"count", 0}}}};
        const auto zeros = catalog.compose(zeros_selection);
        // 2.9.1 keeps the nozzles in NozzleInventory, which derives an extruder's flow type from its
        // slots ("the single type of counts(); Hybrid if they differ") and writes counts without zero
        // placeholders. A 2.8.4 "Hybrid" with one flow in use is therefore that flow, as the desktop
        // itself now writes it (checked against the 2.8.4 host: Standard,Hybrid and
        // "Standard#6|High Flow#0|E3D High Flow#0" there).
        check(zeros.config.option<Slic3r::ConfigOptionEnumsGeneric>("nozzle_volume_type")->values == std::vector<int>({0, 0}),
              "Hybrid with one positive flow must resolve to that flow");
        check(zeros.config.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values[1] == "Standard#6",
              "nozzle counts must be the inventory's own");
        check(ProfileCatalog::serialized_options(catalog.compose(zeros.metadata.at("selection")).config) == ProfileCatalog::serialized_options(zeros.config),
              "one-flow Hybrid changed on canonical reapply");
        record("a Hybrid selection with one positive flow resolves to that flow, as the 2.9.1 nozzle inventory does");

        auto inactive_selection = high_selection;
        inactive_selection["filament_map"] = {2, 2}; inactive_selection["filament_volume_map"] = {1, 1};
        inactive_selection["nozzle_volume_types"] = {0, 1};
        inactive_selection["nozzle_configuration"][0] = {{{"volume_type", 0}, {"count", 0}}, {{"volume_type", 1}, {"count", 0}}};
        const auto inactive = catalog.compose(inactive_selection);
        // 2.9.1: an extruder cannot be left without nozzles. NozzleInventory resolves a layer that holds
        // no nozzle of the selected diameter to the saved slots, else to the preset's own nozzle, so the
        // left extruder reads Standard#1 (2.8.4 kept "Standard#0|High Flow#0"). The materials still all
        // route to the right nozzle, which is what this case is about.
        check(inactive.config.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values[0] == "Standard#1",
              "an extruder given no nozzles must fall back to its preset's nozzle");
        check(inactive.config.option<Slic3r::ConfigOptionInts>("filament_map")->values == std::vector<int>({2, 2}),
              "materials left the right nozzle");
        check(ProfileCatalog::serialized_options(catalog.compose(inactive.metadata.at("selection")).config) == ProfileCatalog::serialized_options(inactive.config),
              "extruder without nozzles changed on canonical reapply");
        record("an extruder given no nozzles falls back to its preset's nozzle; all selected materials stay on the right nozzle");

        for (const std::string malformed : {"Future Flow#1", "Future Flow#0", "Standard#1junk", "Standard#-1", "Standard#1#2", "Hybrid#1",
                                           "Standard#1|Standard#0", "Standard#999999999999999999999999", "Standard#1|", ""}) {
            auto invalid_stats = h2c.config;
            invalid_stats.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values[0] = malformed;
            must_reject([&] { ProfileCatalog::validate_cardinalities(invalid_stats, 2); }, "malformed imported nozzle stats");
        }
        auto legacy = h2c.config;
        legacy.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values.clear();
        ProfileCatalog::validate_cardinalities(legacy, 2);
        legacy.option<Slic3r::ConfigOptionEnumsGeneric>("nozzle_volume_type")->values[1] = Slic3r::nvtHybrid;
        must_reject([&] { ProfileCatalog::validate_cardinalities(legacy, 2); }, "legacy Hybrid without stats");
        auto unsafe = mixed_selection;
        unsafe["nozzle_volume_types"] = {0, 2};
        unsafe["nozzle_configuration"][0] = {{{"volume_type", 0}, {"count", 0}}};
        must_reject([&] { catalog.compose(unsafe); }, "inactive concrete plus Hybrid would overflow pinned variant resolver");
        record("strict imported nozzle stats rejects fallback parsing and unsafe Hybrid extents while accepting concrete legacy stats");

        auto mismatched = high.config;
        mismatched.option<Slic3r::ConfigOptionInts>("filament_volume_map")->values[0] = Slic3r::nvtHighFlow;
        must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "imported material flow not configured on assigned extruder");
        mismatched.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values.clear();
        must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "legacy material flow disagrees with concrete mode");
        mismatched = high.config;
        mismatched.option<Slic3r::ConfigOptionStrings>("filament_extruder_variant")->values[1] = "Direct Drive Standard";
        must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "material variant would fall back to Standard");
        for (const auto* key : {"printer_extruder_variant", "print_extruder_variant"}) {
            mismatched = high.config;
            mismatched.option<Slic3r::ConfigOptionStrings>(key)->values[1] = "Direct Drive Standard";
            must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "missing exact printer or process flow row");
        }
        for (const auto* key : {"printer_extruder_id", "print_extruder_id"}) {
            mismatched = high.config;
            mismatched.option<Slic3r::ConfigOptionInts>(key)->values = {2, 1};
            must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "swapped printer or process logical IDs");
            mismatched = h2c.config;
            mismatched.option<Slic3r::ConfigOptionInts>(key)->values = {1, 1};
            must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "duplicate printer or process identity pairs");
        }
        mismatched = high.config;
        mismatched.option<Slic3r::ConfigOptionEnumsGeneric>("extruder_type")->values[1] = 9;
        must_reject([&] { ProfileCatalog::validate_cardinalities(mismatched, 2); }, "unknown logical extruder type");
        record("resolved routing validates positive material availability and exact filament printer process variant identities without fallback");

        auto automatic_selection = high_selection;
        automatic_selection["filament_map_mode"] = "Auto For Flush";
        auto automatic = catalog.compose(automatic_selection).config;
        automatic.option<Slic3r::ConfigOptionInts>("filament_map")->values = {2, 1};
        automatic.option<Slic3r::ConfigOptionInts>("filament_volume_map")->values = {1, 0};
        const auto authoring = ProfileCatalog::serialized_options(automatic);
        ProfileCatalog::validate_cardinalities(automatic, 2);
        const auto prepared = ProfileCatalog::prepare_slice_config(automatic);
        check(ProfileCatalog::serialized_options(automatic) == authoring, "Auto preparation rewrote authoring seeds");
        check(prepared.option<Slic3r::ConfigOptionInts>("filament_map")->values == std::vector<int>({1, 2}), "working seeds must select retained variants");
        check(prepared.option<Slic3r::ConfigOptionInts>("filament_volume_map")->values == std::vector<int>({0, 1}), "working seed flow identities differ");
        check(catalog.compose(generic_selection()).config.option<Slic3r::ConfigOptionEnum<Slic3r::FilamentMapMode>>("filament_map_mode")->value == Slic3r::fmmAutoForFlush,
              "legacy selection JSON lost the upstream automatic default");
        record("automatic seed disagreement is preserved while only working seeds resolve retained exact variants");

        auto nozzle_selection = mixed_selection;
        nozzle_selection["filament_map_mode"] = "Nozzle Manual";
        nozzle_selection["filament_nozzle_map"] = {7, 9};
        check(catalog.compose(nozzle_selection).config.option<Slic3r::ConfigOptionInts>("filament_nozzle_map")->values == std::vector<int>({7, 9}), "manual nozzle IDs rewritten");
        nozzle_selection["filament_nozzle_map"] = {7, 7};
        must_reject([&] { catalog.compose(nozzle_selection); }, "same nozzle group cannot name different flows");
        nozzle_selection["filament_nozzle_map"] = {7};
        must_reject([&] { catalog.compose(nozzle_selection); }, "nozzle manual count mismatch");
        nozzle_selection["filament_nozzle_map"] = {-1, 9};
        must_reject([&] { catalog.compose(nozzle_selection); }, "negative nozzle group ID");
        nozzle_selection = high_selection; nozzle_selection["filament_map_mode"] = "Default";
        must_reject([&] { catalog.compose(nozzle_selection); }, "global Default mode is not serializable");
        record("individual nozzle mode preserves IDs and rejects ambiguous or malformed identities");

        auto older_single = generic.config;
        older_single.option<Slic3r::ConfigOptionStrings>("extruder_nozzle_stats")->values.clear();
        older_single.erase("extruder_variant_list");
        ProfileCatalog::validate_cardinalities(older_single, 1);
        auto malformed_capabilities = older_single;
        malformed_capabilities.option<Slic3r::ConfigOptionStrings>("extruder_variant_list", true)->values = {};
        must_reject([&] { ProfileCatalog::validate_cardinalities(malformed_capabilities, 1); }, "present empty capability declaration is not older absence");
        malformed_capabilities.option<Slic3r::ConfigOptionStrings>("extruder_variant_list")->values = {"Future Extruder Future Flow"};
        must_reject([&] { ProfileCatalog::validate_cardinalities(malformed_capabilities, 1); }, "future unsupported capability declaration is not older absence");
        older_single.option<Slic3r::ConfigOptionEnumsGeneric>("nozzle_volume_type")->values[0] = Slic3r::nvtHighFlow;
        must_reject([&] { ProfileCatalog::validate_cardinalities(older_single, 1); }, "absent old capability data cannot invent High Flow");
        record("older single Standard nozzle accepts absent capabilities with exact default identities but rejects present malformed or unsupported declarations");

        for (int invalid_type : {-1, 2, 3, 4, 6}) {
            auto invalid_selection = high_selection;
            invalid_selection["filament_volume_map"] = {0, invalid_type};
            must_reject([&] { catalog.compose(invalid_selection); }, "invalid or unconfigured material flow");
            invalid_selection["nozzle_configuration"][1][0]["volume_type"] = invalid_type;
            must_reject([&] { catalog.compose(invalid_selection); }, "invalid or unsupported configured flow");
        }
        for (int count : {-1, 0, 7}) {
            auto invalid_selection = high_selection;
            invalid_selection["nozzle_configuration"][1][0]["count"] = count;
            must_reject([&] { catalog.compose(invalid_selection); }, "out-of-bounds nozzle count");
        }
        auto invalid_selection = mixed_selection;
        invalid_selection.erase("filament_volume_map");
        must_reject([&] { catalog.compose(invalid_selection); }, "ambiguous omitted mixed-flow material map");
        invalid_selection = mixed_selection; invalid_selection["nozzle_configuration"][1][1]["count"] = 5;
        must_reject([&] { catalog.compose(invalid_selection); }, "combined flow count exceeds capacity");
        invalid_selection = mixed_selection; invalid_selection["nozzle_configuration"].erase(1);
        must_reject([&] { catalog.compose(invalid_selection); }, "wrong logical extruder count");
        invalid_selection = mixed_selection; invalid_selection["filament_volume_map"] = {0};
        must_reject([&] { catalog.compose(invalid_selection); }, "wrong per-material flow count");
        invalid_selection = mixed_selection; invalid_selection["filament_map"] = {2, 3};
        must_reject([&] { catalog.compose(invalid_selection); }, "invalid logical extruder");
        invalid_selection = mixed_selection; invalid_selection["nozzle_configuration"][1].push_back({{"volume_type", 1}, {"count", 1}});
        must_reject([&] { catalog.compose(invalid_selection); }, "duplicate nozzle flow entries");
        check(ProfileCatalog::serialized_options(catalog.compose(mixed_selection).config) == mixed_config,
              "rejected composition contaminated subsequent valid selection");
        record("reject malformed and unsupported flow/count mappings without contaminating subsequent composition");

        const auto h2c_config = ProfileCatalog::serialized_options(h2c.config);
        for (int repeat = 0; repeat < 16; ++repeat) {
            const auto reapplied = catalog.compose(h2c_selection());
            check_purge_defaults(reapplied, 2, 2);
            check(ProfileCatalog::serialized_options(reapplied.config) == h2c_config, "unchanged H2C reapply changed configuration");
        }
        record("repeated unchanged two-material H2C composition preserves every purge cell and serialized option");

        // Four materials exercise the upstream no-resize branch; five exercise
        // growing beyond the default plane. Alternate printer and material
        // counts so a prior bundle topology cannot contaminate fresh defaults.
        std::map<std::string, json> composition_baselines;
        std::size_t composition_count = 0;
        for (int round = 0; round < 8; ++round) {
            for (std::size_t count : {1u, 2u, 4u, 5u, 2u}) {
                for (bool dual_nozzle : {false, true}) {
                    auto selected = dual_nozzle ? h2c_selection() : generic_selection();
                    selected["filaments"] = json::array(); selected["filament_map"] = json::array();
                    for (std::size_t slot = 0; slot < count; ++slot) {
                        selected["filaments"].push_back(dual_nozzle ?
                            (slot % 2 ? "Bambu PLA Basic @BBL H2C" : "Generic PLA @BBL H2C 0.4 nozzle") :
                            (slot % 2 ? "Generic PETG" : "Generic PLA"));
                        selected["filament_map"].push_back(dual_nozzle ? int(slot % 2 + 1) : 1);
                    }
                    const auto composed = catalog.compose(selected);
                    check_purge_defaults(composed, count, dual_nozzle ? 2 : 1);
                    const auto serialized = ProfileCatalog::serialized_options(composed.config);
                    const auto key = std::string(dual_nozzle ? "H2C/" : "X1C/") + std::to_string(count);
                    const auto prior = composition_baselines.find(key);
                    if (prior == composition_baselines.end()) composition_baselines[key] = serialized;
                    else check(prior->second == serialized, "printer/material transition changed repeated configuration: " + key);
                    ++composition_count;
                }
            }
        }
        report["purge_regression"] = {{"unchanged_h2c_repeats", 16}, {"alternating_compositions", composition_count},
                                       {"material_counts", {1, 2, 4, 5}}, {"checks", "exact upstream default cells, finite values, nozzle planes, stable full config"}};
        record("X1C and H2C transitions with one two four and five materials preserve complete default purge planes");

        auto missing_purge_plane = h2c.config;
        missing_purge_plane.option<Slic3r::ConfigOptionFloats>("flush_volumes_matrix")->values.resize(4);
        must_reject([&] { ProfileCatalog::validate_cardinalities(missing_purge_plane, 2); }, "missing second purge plane");
        record("reject incomplete physical-nozzle purge matrix");
        auto invalid_purge = h2c.config;
        invalid_purge.option<Slic3r::ConfigOptionFloats>("flush_volumes_matrix")->values.front() = std::numeric_limits<double>::quiet_NaN();
        must_reject([&] { ProfileCatalog::validate_cardinalities(invalid_purge, 2); }, "non-finite purge cell");
        record("reject non-finite purge cell before use");
        std::string serialization_error;
        try { (void)ProfileCatalog::serialized_options(invalid_purge); }
        catch (const std::exception& error) { serialization_error = error.what(); }
        check(serialization_error.find("flush_volumes_matrix (type=floats, nullable=false)") != std::string::npos &&
              serialization_error.find("Serializing NaN") != std::string::npos, "serialization error omitted option/type/nullability");
        record("serialization failure identifies the option type and nullability without raw values");

        auto modified = two_selection;
        modified["overrides"] = {{"layer_height", "0.16"}, {"filament_shrink", "99%,100%"},
                                 {"filament_enable_overhang_speed", "1,1"}, {"filament_bridge_speed", "17,23"}};
        auto effective = catalog.compose(modified);
        check(ProfileCatalog::serialized_options(effective.config).at("filament_bridge_speed") == "17,23", "material-2 bridge override lost");
        check(effective.config.opt_float("layer_height") == 0.16, "valid process override lost");
        record("typed complete effective overrides and distinct second-material bridge value");

        for (const auto& key : {"filament_shrink", "filament_bridge_speed"}) {
            auto bad = two_selection;
            bad["overrides"] = {{key, std::string(key) == "filament_shrink" ? "100%" : "23"}};
            must_reject([&] { catalog.compose(bad); }, std::string("undersized ") + key);
            record(std::string("reject undersized ") + key);
        }
        auto damaged_nozzle = h2c.config;
        damaged_nozzle.set_key_value("nozzle_diameter", new Slic3r::ConfigOptionFloatsNullable(std::vector<double>{0.4}));
        must_reject([&] { ProfileCatalog::validate_cardinalities(damaged_nozzle, 2); }, "physical nozzle extent");
        auto damaged_variant = h2c.config;
        damaged_variant.set_key_value("printer_extruder_variant", new Slic3r::ConfigOptionStrings(std::vector<std::string>{"Direct Drive Standard"}));
        must_reject([&] { ProfileCatalog::validate_cardinalities(damaged_variant, 2); }, "printer variant extent");
        for (const auto* key : {"extruder_printable_area", "extruder_printable_height"}) {
            auto missing_extent = h2c.config;
            static_cast<Slic3r::ConfigOptionVectorBase*>(missing_extent.option(key))->clear();
            must_reject([&] { ProfileCatalog::validate_cardinalities(missing_extent, 2); }, key);
            record(std::string("reject empty H2C ") + key);
        }
        record("independent material nozzle and variant bounds rejection");

        auto missing = generic_selection();
        missing["filaments"] = {"No such real filament preset"};
        must_reject([&] { catalog.compose(missing); }, "missing preset");
        record("reject missing preset");
        auto incompatible = generic_selection();
        incompatible["process"] = "0.20mm Standard @BBL H2C";
        must_reject([&] { catalog.compose(incompatible); }, "incompatible process");
        record("reject incompatible process");
        incompatible = generic_selection();
        incompatible["filaments"] = {"Generic PLA @BBL H2C"};
        must_reject([&] { catalog.compose(incompatible); }, "incompatible filament");
        record("reject incompatible filament");
        auto bad_map = h2c_selection();
        bad_map["filament_map"] = {1};
        must_reject([&] { catalog.compose(bad_map); }, "mapping missing material");
        record("reject material map count mismatch");
        bad_map["filament_map"] = {1, 3};
        must_reject([&] { catalog.compose(bad_map); }, "mapping nonexistent nozzle");
        record("reject nonexistent nozzle map");
        record("missing and incompatible presets and invalid nozzle mapping fail explicitly");

        for (const auto& override : std::vector<json>{
                 {{"not_a_core_option", "1"}}, {{"layer_height", "-0.2"}}, {{"layer_height", "0.2garbage"}},
                 {{"layer_height", "nan"}}, {{"wall_loops", "1.5"}}, {{"layer_height", 0.2}},
                 {{"filament_map", "1,3"}}, {{"layer_height", "0.2,0.3"}}}) {
            auto bad = generic_selection();
            bad["overrides"] = override;
            must_reject([&] { catalog.compose(bad); }, override.dump());
            record("reject override " + override.dump());
        }
        auto wrong_field = generic_selection(); wrong_field["filements"] = {"Generic PLA"};
        must_reject([&] { catalog.compose(wrong_field); }, "selection typo");
        check(ProfileCatalog::serialized_options(catalog.compose(generic_selection()).config) == generic_config,
              "failed selections contaminated subsequent configuration");
        record("unknown malformed out-of-range and structural overrides rejected without contamination");

        // User presets (docs/specs/presets.md batch 1): desktop's folder
        // layout and diff-only files load; broken files are listed and kept.
        {
            const auto folder = output / "user-presets";
            std::filesystem::remove_all(folder);
            std::filesystem::create_directories(folder / "process");
            std::filesystem::create_directories(folder / "filament" / "base");
            const auto write = [](const std::filesystem::path& path, const std::string& text) { std::ofstream(path) << text; };
            write(folder / "process" / "My Standard @BBL H2C.json",
                  R"({"version":"2.5.0.5","name":"My Standard @BBL H2C","from":"User","inherits":"0.20mm Standard @BBL H2C",)"
                  R"("print_settings_id":"My Standard @BBL H2C","wall_loops":"5"})");
            write(folder / "process" / "My Standard @BBL H2C.info", "sync_info = \nuser_id = \nsetting_id = \nbase_id = GP252\nupdated_time = 1\n");
            write(folder / "filament" / "base" / "Owner PETG @BBL H2C.json",
                  R"({"version":"2.5.0.5","name":"Owner PETG @BBL H2C","from":"User","inherits":"","filament_id":"Paa8e5ea",)"
                  R"("filament_settings_id":["Owner PETG @BBL H2C"],"filament_type":["PETG"],"filament_vendor":["Owner"],)"
                  R"("compatible_printers":["Bambu Lab H2C 0.4 nozzle"]})");
            write(folder / "process" / "bad.json", "{ not json");
            write(folder / "process" / "orphan.json", R"({"version":"2.5.0.5","name":"orphan","inherits":"Nope @BBL H2C","wall_loops":"3"})");
            write(folder / "process" / "future.json", R"({"version":"99.0.0.0","name":"future","inherits":"0.20mm Standard @BBL H2C"})");
            std::map<std::string, std::string> before;
            for (const auto& entry : std::filesystem::recursive_directory_iterator(folder))
                if (entry.is_regular_file()) {
                    std::ifstream input(entry.path(), std::ios::binary);
                    before[entry.path().string()] = std::string(std::istreambuf_iterator<char>(input), {});
                }
            auto loaded = catalog.load_user_presets(folder.string());
            check(loaded.at("loaded") == 2, "user presets: expected 2 loaded, got " + loaded.dump());
            check(loaded.at("problems").size() == 3, "user presets: expected 3 problems, got " + loaded.dump());
            std::set<std::string> reasons;
            for (const auto& problem : loaded.at("problems")) reasons.insert(problem.at("file").get<std::string>() + ": " + problem.at("reason").get<std::string>());
            check(reasons.count("process/orphan.json: Its base preset \"Nope @BBL H2C\" isn't on this iPad") == 1, "orphan reason missing");
            check(reasons.count("process/future.json: Made by a newer Bambu Studio") == 1, "newer-version reason missing");
            for (const auto& [path, bytes] : before) {
                std::ifstream input(path, std::ios::binary);
                check(std::string(std::istreambuf_iterator<char>(input), {}) == bytes, "a user preset file was changed or removed: " + path);
            }
            record("user presets load from desktop's folder layout; broken files are listed and never changed");
            auto rows = catalog.summary("Bambu Lab H2C 0.4 nozzle", "0.20mm Standard @BBL H2C");
            const auto row = [&](const char* list, const std::string& name) -> json {
                for (const auto& item : rows.at(list)) if (item.at("name") == name) return item;
                throw std::runtime_error("user preset missing from the catalog: " + name);
            };
            const auto process = row("processes", "My Standard @BBL H2C");
            check(process.at("origin") == "user" && process.at("root") == false && process.at("inherits") == "0.20mm Standard @BBL H2C" &&
                  process.at("compatible") == true && process.at("file") == "process/My Standard @BBL H2C.json",
                  "user process row wrong: " + process.dump());
            check(row("processes", "0.20mm Standard @BBL H2C").value("used_by", 0) == 1, "parent must count its user child");
            const auto petg = row("filaments", "Owner PETG @BBL H2C");
            check(petg.at("origin") == "user" && petg.at("root") == true && petg.at("filament_id") == "Paa8e5ea" &&
                  petg.at("compatible") == true && petg.at("filament_type") == "PETG", "user root filament row wrong: " + petg.dump());
            check(row("processes", "0.20mm Standard @BBL H2C").at("origin") == "system" && rows.at("problems").size() == 3,
                  "system rows and problems must be reported");
            auto selection = h2c_selection();
            selection["process"] = "My Standard @BBL H2C";
            const auto user = catalog.compose(selection);
            const auto parent = catalog.compose(h2c_selection());
            check(user.config.opt_int("wall_loops") == 5, "user process value did not apply");
            check(user.config.opt_float("layer_height") == parent.config.opt_float("layer_height"), "user process lost its parent's values");
            record("catalog lists user presets with origin, root and use counts; compose resolves them over the parent");
            loaded = catalog.load_user_presets(folder.string());
            rows = catalog.summary();
            int copies = 0;
            for (const auto& item : rows.at("processes")) copies += item.at("name") == "My Standard @BBL H2C";
            check(loaded.at("loaded") == 2 && copies == 1, "reloading user presets must replace, not duplicate");
            std::filesystem::remove(folder / "process" / "My Standard @BBL H2C.json");
            loaded = catalog.load_user_presets(folder.string());
            rows = catalog.summary();
            copies = 0;
            for (const auto& item : rows.at("processes")) copies += item.at("name") == "My Standard @BBL H2C";
            check(loaded.at("loaded") == 1 && copies == 0, "a preset removed in Files must leave the catalog on reload");
            check(std::filesystem::exists(folder / "process" / "My Standard @BBL H2C.info"), "reload must not delete files");
            record("reloading user presets replaces them and never deletes files");

            // Save (presets spec batch 3): diff-only files with the H2C's
            // per-nozzle rows mapped back, desktop's parent rule and names.
            const auto read_json = [](const std::filesystem::path& path) { std::ifstream input(path); return json::parse(input); };
            auto edited = catalog.compose(h2c_selection()).config;
            edited.set_deserialize_strict({{"wall_loops", "5"}, {"outer_wall_speed", "150,160"}, {"nozzle_temperature", "220,225"}});
            const auto saved = catalog.save_user_preset("process", edited, std::nullopt, "Saved Standard @BBL H2C", false);
            check(saved.at("origin") == "user" && saved.at("inherits") == "0.20mm Standard @BBL H2C" &&
                  saved.at("file") == "process/Saved Standard @BBL H2C.json", "saved process row wrong: " + saved.dump());
            const auto process_file = read_json(folder / "process" / "Saved Standard @BBL H2C.json");
            check(process_file.at("inherits") == "0.20mm Standard @BBL H2C" && process_file.at("from") == "User" &&
                  process_file.at("print_settings_id") == "Saved Standard @BBL H2C" && process_file.at("wall_loops") == "5" &&
                  !process_file.contains("layer_height"), "a saved process stores only its differences: " + process_file.dump());
            const auto ids = process_file.at("print_extruder_id"), variants = process_file.at("print_extruder_variant");
            const auto speeds = process_file.at("outer_wall_speed");
            int mapped = 0;
            for (std::size_t row = 0; row < ids.size(); ++row) {
                const bool standard = variants.at(row) == "Direct Drive Standard";
                const auto expected = !standard ? std::string("nil") : ids.at(row) == "1" ? std::string("150") : std::string("160");
                check(speeds.at(row) == expected, "outer_wall_speed row " + std::to_string(row) + " is " + speeds.at(row).dump());
                mapped += standard;
            }
            check(mapped == 2, "both nozzles' Standard rows must be written");
            std::ifstream process_info(folder / "process" / "Saved Standard @BBL H2C.info");
            const std::string info_text((std::istreambuf_iterator<char>(process_info)), {});
            check(info_text.find("base_id = GP252") != std::string::npos, "the .info file must record the parent's setting id: " + info_text);
            auto saved_selection = h2c_selection();
            saved_selection["process"] = "Saved Standard @BBL H2C";
            const auto resolved = catalog.compose(saved_selection).config;
            check(resolved.opt_int("wall_loops") == 5 && resolved.option<Slic3r::ConfigOptionFloatsNullable>("outer_wall_speed")->serialize() == "150,160",
                  "a saved process must compose back to the saved values");
            record("Save Process Preset writes desktop's diff-only file and maps each nozzle's value to its row");

            const auto filament = catalog.save_user_preset("filament", edited, std::size_t(1), "Saved PLA @BBL H2C", false);
            check(filament.at("inherits") == "Bambu PLA Basic @BBL H2C" && filament.at("filament_id") == "GFA00",
                  "a saved filament inherits its parent and keeps the AMS ID: " + filament.dump());
            const auto filament_file = read_json(folder / "filament" / "Saved PLA @BBL H2C.json");
            const auto temperatures = filament_file.at("nozzle_temperature");
            const auto filament_variants = catalog.compose(h2c_selection()).config.option<Slic3r::ConfigOptionStrings>("filament_extruder_variant")->values;
            check(temperatures.is_array() && std::count(temperatures.begin(), temperatures.end(), "225") == 1,
                  "only the filament's own variant row changes: " + temperatures.dump());
            auto filament_selection = h2c_selection();
            filament_selection["filaments"] = {"Generic PLA @BBL H2C 0.4 nozzle", "Saved PLA @BBL H2C"};
            const auto filament_resolved = catalog.compose(filament_selection).config;
            check(filament_resolved.option<Slic3r::ConfigOptionInts>("nozzle_temperature")->get_at(1) == 225 &&
                  filament_resolved.option<Slic3r::ConfigOptionInts>("nozzle_temperature")->get_at(0) == 220 &&
                  filament_variants.size() == 2, "a saved filament must compose back to its value");
            record("Save Filament Preset writes the project filament's value into its nozzle variant row");

            must_reject([&] { catalog.save_user_preset("process", edited, std::nullopt, "a/b", false); }, "slash in a preset name");
            must_reject([&] { catalog.save_user_preset("process", edited, std::nullopt, " lead", false); }, "leading space");
            must_reject([&] { catalog.save_user_preset("process", edited, std::nullopt, "0.20mm Standard @BBL H2C", false); }, "system name");
            must_reject([&] { catalog.save_user_preset("process", edited, std::nullopt, "saved standard @bbl h2c", false); }, "case-only clash");
            must_reject([&] { catalog.save_user_preset("process", edited, std::nullopt, "Saved Standard @BBL H2C", false); }, "replace without consent");
            check(catalog.check_user_preset_name("process", "Saved Standard @BBL H2C").at("replace") == true, "an existing user name offers Replace");
            edited.set_deserialize_strict({{"wall_loops", "6"}});
            catalog.save_user_preset("process", edited, std::nullopt, "Saved Standard @BBL H2C", true);
            check(read_json(folder / "process" / "Saved Standard @BBL H2C.json").at("wall_loops") == "6", "Replace must overwrite the file");
            check(!std::filesystem::exists(folder / ".studio-saving"), "the staging folder must be cleaned up");
            const auto reloaded = catalog.load_user_presets(folder.string());
            check(reloaded.at("loaded") == 3, "saved presets must load back from the folder: " + reloaded.dump());
            check(catalog.compose(saved_selection).config.opt_int("wall_loops") == 6, "a reloaded saved preset keeps its values");
            record("preset names follow desktop's rules; Replace needs consent; saved files reload");

            // Import (batch 5): plain files and desktop bundles, exact bytes,
            // roots to base/, and reasons for everything left out.
            const auto inbox = output / "preset-inbox";
            std::filesystem::remove_all(inbox);
            std::filesystem::create_directories(inbox);
            const std::string root_text = R"({"version":"2.5.0.5","name":"Inbox PETG @BBL H2C","from":"User","inherits":"","filament_id":"Pbbbbbbb",)"
                R"("filament_settings_id":["Inbox PETG @BBL H2C"],"filament_type":["PETG"],"compatible_printers":["Bambu Lab H2C 0.4 nozzle"]})";
            const std::string child_text = R"({"version":"2.5.0.5","name":"Inbox PETG Tuned","from":"User","inherits":"Inbox PETG @BBL H2C",)"
                R"("filament_settings_id":["Inbox PETG Tuned"],"nozzle_temperature":["245"]})";
            write(inbox / "Inbox Fine @BBL H2C.json",
                  R"({"version":"2.5.0.5","name":"Inbox Fine @BBL H2C","from":"User","inherits":"0.20mm Standard @BBL H2C","print_settings_id":"Inbox Fine @BBL H2C","wall_loops":"4"})");
            write(inbox / "orphan child.json", R"({"version":"2.5.0.5","name":"Lost Child","inherits":"Nowhere @BBL H2C","print_settings_id":"Lost Child"})");
            write(inbox / "future.json", R"({"version":"99.0.0.0","name":"Future","inherits":"0.20mm Standard @BBL H2C","print_settings_id":"Future"})");
            write(inbox / "notes.json", R"({"hello":"world"})");
            {
                mz_zip_archive zip{};
                const auto bundle_path = (inbox / "Owner.bbsflmt").string();
                check(mz_zip_writer_init_file(&zip, bundle_path.c_str(), 0), "test bundle writer");
                const std::string structure = R"({"bundle_type":"filament config bundle"})";
                for (const auto& [entry, text] : std::vector<std::pair<std::string, std::string>>{
                         {"Owner/Inbox PETG @BBL H2C.json", root_text}, {"Owner/Inbox PETG Tuned.json", child_text},
                         {"bundle_structure.json", structure}})
                    check(mz_zip_writer_add_mem(&zip, entry.c_str(), text.data(), text.size(), MZ_DEFAULT_COMPRESSION), "test bundle entry");
                check(mz_zip_writer_finalize_archive(&zip) && mz_zip_writer_end(&zip), "test bundle finalize");
            }
            std::vector<std::string> picked;
            for (const auto* file : {"Inbox Fine @BBL H2C.json", "orphan child.json", "future.json", "notes.json", "Owner.bbsflmt"})
                picked.push_back((inbox / file).string());
            auto result = catalog.import_user_presets(picked, false);
            std::set<std::string> names;
            for (const auto& item : result.at("imported")) names.insert(item.at("name").get<std::string>());
            check(names == std::set<std::string>{"Inbox Fine @BBL H2C", "Inbox PETG @BBL H2C", "Inbox PETG Tuned"},
                  "import must bring the process, the bundle's root and its child: " + result.dump());
            check(result.at("skipped").size() == 3, "orphan, newer and non-preset files are skipped with reasons: " + result.at("skipped").dump());
            std::ifstream copied(folder / "filament" / "base" / "Inbox PETG @BBL H2C.json", std::ios::binary);
            check(std::string((std::istreambuf_iterator<char>(copied)), {}) == root_text, "an imported root keeps its exact bytes in base/");
            check(std::filesystem::exists(folder / "filament" / "Inbox PETG Tuned.json") &&
                  std::filesystem::exists(folder / "filament" / "Inbox PETG Tuned.info") &&
                  !std::filesystem::exists(folder / ".studio-import"), "a child goes beside its root, with an .info, and staging is cleaned");
            auto inbox_rows = catalog.summary("Bambu Lab H2C 0.4 nozzle");
            bool tuned = false;
            for (const auto& item : inbox_rows.at("filaments"))
                if (item.at("name") == "Inbox PETG Tuned") tuned = item.at("filament_id") == "Pbbbbbbb" && item.at("origin") == "user";
            check(tuned, "the imported child loads with its root's AMS ID");
            result = catalog.import_user_presets({(inbox / "Inbox Fine @BBL H2C.json").string()}, false);
            check(result.at("imported").empty() && result.at("skipped").at(0).at("reason") == "Already in your presets",
                  "importing again skips without Replace: " + result.dump());
            result = catalog.import_user_presets({(inbox / "Inbox Fine @BBL H2C.json").string()}, true);
            check(result.at("imported").size() == 1, "Replace imports over the owner's own preset");
            record("Import copies preset files and Bambu bundles exactly, and says why any were left out");

            // Rename and delete (batch 6): files follow the name, children
            // follow their root, a root with children can't be deleted.
            must_reject([&] { catalog.delete_user_preset("filament", "Inbox PETG @BBL H2C"); }, "delete a root its child uses");
            must_reject([&] { catalog.delete_user_preset("process", "0.20mm Standard @BBL H2C"); }, "delete a Bambu preset");
            must_reject([&] { catalog.rename_user_preset("process", "Inbox Fine @BBL H2C", "Saved Standard @BBL H2C"); }, "rename onto another preset");
            catalog.rename_user_preset("filament", "Inbox PETG @BBL H2C", "Inbox PETG Renamed @BBL H2C");
            check(!std::filesystem::exists(folder / "filament" / "base" / "Inbox PETG @BBL H2C.json") &&
                  std::filesystem::exists(folder / "filament" / "base" / "Inbox PETG Renamed @BBL H2C.json"), "rename moves the file");
            const auto renamed = read_json(folder / "filament" / "base" / "Inbox PETG Renamed @BBL H2C.json");
            check(renamed.at("name") == "Inbox PETG Renamed @BBL H2C" && renamed.at("filament_settings_id").at(0) == "Inbox PETG Renamed @BBL H2C" &&
                  renamed.at("filament_id") == "Pbbbbbbb", "rename rewrites the name keys and keeps the rest");
            check(read_json(folder / "filament" / "Inbox PETG Tuned.json").at("inherits") == "Inbox PETG Renamed @BBL H2C",
                  "a child follows its renamed root");
            bool child_loaded = false;
            json child_rows = json::array();
            const auto after_rename = catalog.summary();
            for (const auto& item : after_rename.at("filaments"))
                if (item.at("name") == "Inbox PETG Tuned") { child_rows.push_back(item); child_loaded = item.at("inherits") == "Inbox PETG Renamed @BBL H2C"; }
            check(child_loaded, "the child still loads after the rename: " + child_rows.dump() + " problems " + after_rename.at("problems").dump());
            catalog.delete_user_preset("filament", "Inbox PETG Tuned");
            catalog.delete_user_preset("filament", "Inbox PETG Renamed @BBL H2C");
            check(!std::filesystem::exists(folder / "filament" / "Inbox PETG Tuned.json") &&
                  !std::filesystem::exists(folder / "filament" / "Inbox PETG Tuned.info") &&
                  !std::filesystem::exists(folder / "filament" / "base" / "Inbox PETG Renamed @BBL H2C.json"), "delete removes the files");
            const auto after_delete = catalog.summary();
            for (const auto& item : after_delete.at("filaments"))
                check(item.at("name") != "Inbox PETG Tuned", "a deleted preset leaves the catalog");
            record("Rename moves the file and its children follow; Delete removes files and refuses a used root");

            const auto compared = catalog.compare_presets("process", "Saved Standard @BBL H2C", "0.20mm Standard @BBL H2C");
            std::map<std::string, json> differences;
            for (const auto& row : compared.at("rows")) differences[row.at("key").get<std::string>()] = row;
            check(differences.count("wall_loops") && differences.at("wall_loops").at("left") == "6" &&
                  differences.at("wall_loops").at("right") == "2", "compare reports the user preset's change: " + compared.dump());
            check(differences.count("outer_wall_speed") && !differences.count("inherits") && !differences.count("print_settings_id"),
                  "per-nozzle vectors are one row; names and parentage are left out");
            check(catalog.compare_presets("process", "0.20mm Standard @BBL H2C", "0.20mm Standard @BBL H2C").at("rows").empty(),
                  "a preset equals itself");
            must_reject([&] { catalog.compare_presets("process", "Nope", "0.20mm Standard @BBL H2C"); }, "compare a missing preset");
            record("Compare lists every setting two presets differ in");
        }

        bool sequential_thread_succeeded = false;
        std::thread next_queue_worker([&] {
            try { sequential_thread_succeeded = !catalog.summary().at("printers").empty(); }
            catch (const std::exception&) {}
        });
        next_queue_worker.join();
        check(sequential_thread_succeeded, "serialized queue jobs must be allowed to migrate OS threads");
        record("serialized queue can migrate OS threads");

        std::ofstream(output / "generic-effective.json") << generic_config.dump(2) << '\n';
        std::ofstream(output / "two-material-effective.json") << ProfileCatalog::serialized_options(two.config).dump(2) << '\n';
        std::ofstream(output / "h2c-effective.json") << ProfileCatalog::serialized_options(h2c.config).dump(2) << '\n';
        std::ofstream(output / "material2-bridge-selection.json") << modified.dump(2) << '\n';
        report["generic"] = generic.metadata;
        report["two_material"] = two.metadata;
        report["h2c"] = h2c.metadata;
        report["success"] = true;
    } catch (const std::exception& error) { report["error"] = error.what(); }
    std::ofstream(output / "profile-tests.json") << report.dump(2) << '\n';
    std::cout << report.dump(2) << '\n';
    return report.at("success").get<bool>() ? 0 : 1;
}
