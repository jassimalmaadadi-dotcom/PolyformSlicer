#include "PrintPackage.hpp"
#include "PackageInternal.hpp"
#include "ProfileCatalog.hpp"
#include "ThumbnailRenderer.hpp"
#include <libslic3r/LocalesUtils.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/Print.hpp>
#include <libslic3r/Utils.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <tbb/global_control.h>
#include <tbb/task_arena.h>
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <unordered_map>

using namespace Slic3r;
namespace package = Studio::PrintPackage;
// "fs" is already boost::filesystem in the slicer headers.
namespace retained_fs = std::filesystem;
using json = nlohmann::json;
void require(bool ok, const std::string& why) { if (!ok) throw std::runtime_error(why); }
std::string read(const retained_fs::path& path) { std::ifstream input(path, std::ios::binary); require(bool(input), "read failed"); return {std::istreambuf_iterator<char>(input), {}}; }
void write(const retained_fs::path& path, const std::string& bytes) { std::ofstream out(path, std::ios::binary); out << bytes; require(bool(out), "write failed"); }
void no_staging(const retained_fs::path& directory) {
    for (const auto& entry : retained_fs::directory_iterator(directory))
        require(entry.path().filename().string().rfind(".studio-package-", 0) != 0, "owned package staging remained");
}
std::string member(const retained_fs::path& path, const std::string& name) {
    mz_zip_archive zip{}; require(open_zip_reader(&zip, path.string()), "ZIP open failed");
    struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&zip};
    const int index = mz_zip_reader_locate_file(&zip, name.c_str(), nullptr, 0); mz_zip_archive_file_stat stat{};
    require(index >= 0 && mz_zip_reader_file_stat(&zip, mz_uint(index), &stat) && stat.m_uncomp_size <= 32 * 1024 * 1024, "ZIP member missing or too large");
    std::string result(std::size_t(stat.m_uncomp_size), '\0');
    require(mz_zip_reader_extract_to_mem(&zip, mz_uint(index), result.data(), result.size(), 0), "ZIP extraction failed"); return result;
}
void replace_member(const retained_fs::path& source, const retained_fs::path& destination, const std::string& name, const std::string& bytes) {
    mz_zip_archive input{}, output{}; require(open_zip_reader(&input, source.string()), "tamper reader failed");
    struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&input};
    require(open_zip_writer(&output, destination.string()), "tamper writer failed"); bool found = false;
    for (mz_uint i = 0; i < mz_zip_reader_get_num_files(&input); ++i) {
        mz_zip_archive_file_stat stat{}; require(mz_zip_reader_file_stat(&input, i, &stat), "tamper stat failed");
        if (name == stat.m_filename) { found = true; require(mz_zip_writer_add_mem(&output, name.c_str(), bytes.data(), bytes.size(), MZ_DEFAULT_COMPRESSION), "tamper write failed"); }
        else require(mz_zip_writer_add_from_zip_reader(&output, &input, i), "tamper copy failed");
    }
    require(found && mz_zip_writer_finalize_archive(&output), "tamper archive incomplete"); close_zip_writer(&output);
}

void run_case(Studio::ProfileCatalog& catalog, DynamicPrintConfig config, const retained_fs::path& directory,
              bool multi, bool tower, const std::function<void(const std::string&)>& pass) {
    retained_fs::create_directory(directory); config = Studio::ProfileCatalog::prepare_slice_config(config);
    config.set_key_value("enable_prime_tower", new ConfigOptionBool(tower));
    config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btNoBrim));
    config.set_key_value("wipe_tower_x", new ConfigOptionFloats({180, 180}));
    config.set_key_value("wipe_tower_y", new ConfigOptionFloats({180, 180}));
    PlateData earlier, current; earlier.plate_index = 0; earlier.plate_name = "Original earlier";
    current.plate_index = 1; current.plate_name = "Original sliced";
    current.config.set_key_value("curr_bed_type", config.option("curr_bed_type")->clone());
    PlateDataPtrs plates{&earlier, &current}; const std::vector<Preset*> presets;
    std::uint64_t revision = 7; bool canceled = false;
    auto now = [&] { return revision; }; auto cancellation = [&] { return canceled; };
    const auto gcode = directory / "original.gcode", original_path = directory / "original.gcode.3mf";
    package::CapturedPlate captured; package::Result original;
    {
        // A real successful slice establishes the snapshot. This scope ends
        // before any retained export, proving no Print/model/processor lifetime
        // is needed by the new path.
        Model model;
        for (int i = 0; i < (multi ? 2 : 1); ++i) {
            auto* object = model.add_object(); object->name = "Object " + std::to_string(i + 1);
            object->add_volume(make_cube(8, 8, 0.6)); object->config.set_key_value("extruder", new ConfigOptionInt(i + 1));
            auto* instance = object->add_instance(); instance->set_offset(Vec3d(100 + 25 * i, 100, 0));
            instance->loaded_id = i + 1; instance->use_loaded_id_for_label = true;
            current.objects_and_instances.emplace_back(i, 0);
        }
        Print print; print.set_BBL_Printer(true); print.set_plate_index(1); print.set_plate_name(current.plate_name);
        for (auto* object : model.objects) print.auto_assign_extruders(object);
        print.apply(model, config); std::size_t ordinal = 0; for (auto* object : print.objects()) object->set_klipper_object_id(ordinal++);
        std::vector<StringObjectException> warnings; const auto error = print.validate(&warnings); require(error.string.empty(), "fixture validation: " + error.string);
        std::unordered_map<std::string, long long> times; print.process(&times, false);
        GCodeProcessorResult processed{}; require(print.export_gcode(gcode.string(), &processed, nullptr) == gcode.string(), "fixture export redirected");
        std::vector<std::size_t> ids; for (const auto* object : print.objects()) for (const auto& instance : object->instances()) ids.push_back(instance.model_instance->loaded_id);
        auto thumbnail = package::render_revision_thumbnail(model, config, revision, ids);
        package::CompletedSlice completed{print, model, config, processed, current, presets, nullptr, {}, package::detail::hash_file(gcode), &plates, false};
        package::Request request{original_path, gcode, catalog.printer_model_id(config), revision, thumbnail, now, cancellation, {}, &captured};
        original = package::export_completed_slice(completed, request);
    }
    captured.plate.gcode_file = gcode.string();
    const auto original_gcode = read(gcode), original_hash = package::detail::hash_file(original_path);
    const auto captured_manifest = captured.manifest;
    const auto captured_image = captured.plate.plate_thumbnail.pixels;
    require(captured.plate.slice_filaments_info.size() >= std::size_t(multi ? 2 : 1), "fixture lacks expected physical material statistics");
    if (tower) require(std::any_of(captured.bounds.bbox_objs.begin(), captured.bounds.bbox_objs.end(), [](const auto& box) { return box.name == "wipe_tower"; }), "fixture lacks actual tower bounds");
    revision = 12; earlier.plate_name = "Updated earlier & name"; earlier.locked = true;
    earlier.config.set_key_value("curr_bed_type", new ConfigOptionEnum<BedType>(btPEI));
    earlier.config.set_key_value("print_sequence", new ConfigOptionEnum<PrintSequence>(PrintSequence::ByObject));
    current.plate_name = "Updated sliced & name"; current.locked = true;
    auto run = [&](const package::CapturedPlate& source, const DynamicPrintConfig& effective, const retained_fs::path& path, Export3mfProgressFn progress = {}) {
        return package::export_retained_slice(source, effective, current, presets, nullptr, {}, &plates, path, 12, now, cancellation, progress);
    };
    const auto refreshed = run(captured, config, directory / "refreshed.gcode.3mf");
    require(refreshed.receipt.at("schema_version") == 1 && refreshed.receipt.at("revision") == 12 && refreshed.receipt.at("plate_index") == 1 &&
            refreshed.receipt.at("gcode_member") == "Metadata/plate_2.gcode" && refreshed.receipt.at("physical_print_qualified") == false, "schema-1 receipt contract changed");
    require(member(refreshed.path, "Metadata/plate_2.gcode") == original_gcode, "G-code bytes changed");
    for (const auto* name : {"Metadata/plate_2.png", "Metadata/plate_2_small.png", "Metadata/plate_2.json", "Metadata/filament_sequence.json", "Metadata/slice_info.config"})
        require(member(refreshed.path, name) == member(original_path, name), "completed output changed: " + std::string(name));
    require(refreshed.expected_manifest.at("slice_elements") == original.expected_manifest.at("slice_elements") &&
            refreshed.expected_manifest.at("model_plate_records").at(0).at("plater_name") == earlier.plate_name &&
            refreshed.expected_manifest.at("model_plate_records").at(1).at("locked") == "true", "refreshed metadata mismatch");
    require(captured.manifest == captured_manifest && captured.plate.plate_thumbnail.pixels == captured_image && captured.plate.gcode_file == gcode.string() &&
            package::detail::hash_file(original_path) == original_hash && read(gcode) == original_gcode, "retained export mutated original snapshot/artifacts");
    pass(directory.filename().string() + ": real retained schema-1 package preserves G-code/images/bounds/material/nozzle facts after Print/model destruction");

    std::size_t case_id = 0;
    auto rejects = [&](const std::string& name, const std::function<void(const retained_fs::path&)>& operation) {
        const auto target = directory / ("reject-" + std::to_string(++case_id) + ".gcode.3mf"); bool refused = false;
        try { operation(target); } catch (const std::exception&) { refused = true; }
        require(refused && !retained_fs::exists(target), "invalid retained publication: " + name); no_staging(directory); pass(name);
    };
    rejects("malformed manifest", [&](const auto& out) { auto bad = captured; bad.manifest = json::array(); run(bad, config, out); });
    rejects("future source revision", [&](const auto& out) { auto bad = captured; bad.manifest["revision"] = 13; run(bad, config, out); });
    rejects("missing completed topology", [&](const auto& out) { auto bad = captured; bad.plate.nozzle_group_result.reset(); run(bad, config, out); });
    rejects("changed active effective settings", [&](const auto& out) { auto bad = config; bad.set_key_value("layer_height", new ConfigOptionFloat(0.12)); run(captured, bad, out); });
    rejects("changed first-layer/tower bounds", [&](const auto& out) { auto bad = captured; bad.bounds.bbox_all[0] += 1; run(bad, config, out); });
    rejects("changed thumbnail pixels", [&](const auto& out) { auto bad = captured; bad.plate.plate_thumbnail.pixels[0] ^= 255; run(bad, config, out); });
    rejects("malformed loaded object label", [&](const auto& out) { auto bad = captured; bad.manifest["object_labels"][0]["identify_id"] = "1x"; run(bad, config, out); });
    rejects("edited original G-code", [&](const auto& out) { write(gcode, original_gcode + ";tamper\n"); try { run(captured, config, out); } catch (...) { write(gcode, original_gcode); throw; } });
    rejects("stale current revision", [&](const auto& out) { revision = 13; try { run(captured, config, out); } catch (...) { revision = 12; throw; } });
    rejects("queued cancellation", [&](const auto& out) { canceled = true; try { run(captured, config, out); } catch (...) { canceled = false; throw; } });
    rejects("revision changes during writer", [&](const auto& out) { try { run(captured, config, out, [&](int, int, int, bool&) { revision = 13; }); } catch (...) { revision = 12; throw; } });
    rejects("cancellation during writer", [&](const auto& out) { try { run(captured, config, out, [&](int, int, int, bool&) { canceled = true; }); } catch (...) { canceled = false; throw; } });
    rejects("original changes during writer", [&](const auto& out) { bool changed = false; try { run(captured, config, out, [&](int, int, int, bool&) { if (!changed) { changed = true; write(gcode, original_gcode + ";late tamper\n"); } }); } catch (...) { write(gcode, original_gcode); throw; } });
    const auto collision = directory / "collision.gcode.3mf"; bool refused = false;
    try { run(captured, config, collision, [&](int, int, int, bool&) { if (!retained_fs::exists(collision)) write(collision, "existing owner bytes"); }); } catch (const std::exception&) { refused = true; }
    require(refused && read(collision) == "existing owner bytes", "late publication collision overwrote owner bytes"); no_staging(directory); pass("late collision preserves existing destination");
    auto xml = member(refreshed.path, "Metadata/model_settings.config");
    const auto pos = xml.find("Updated earlier &amp; name"); require(pos != std::string::npos, "independent current earlier metadata not present");
    xml.replace(pos, std::string("Updated earlier &amp; name").size(), "Tampered earlier name");
    const auto tampered = directory / "metadata-tampered.gcode.3mf"; replace_member(refreshed.path, tampered, "Metadata/model_settings.config", xml);
    refused = false; try { package::verify_archive(tampered, refreshed.expected_manifest); } catch (const std::exception&) { refused = true; }
    require(refused, "schema-1 verifier accepted stale earlier metadata"); pass("independent verifier rejects changed earlier authoring metadata");
    require(read(gcode) == original_gcode && package::detail::hash_file(original_path) == original_hash && captured.manifest == captured_manifest,
            "failure cases changed original artifact or source capture"); no_staging(directory);
}

int main(int argc, char** argv) {
    if (argc != 3) return 2;
    const auto resources = retained_fs::absolute(argv[1]), output = retained_fs::absolute(argv[2]); if (retained_fs::exists(output)) return 2;
    retained_fs::create_directories(output); json report = {{"success", false}, {"physical_print_qualified", false}, {"passed", json::array()}};
    auto pass = [&](const std::string& name) { report["passed"].push_back(name); std::cout << "PASS " << name << '\n'; };
    try {
        set_resources_dir(resources.string()); set_data_dir((output / "data").string()); set_temporary_dir((output / "temporary").string());
        retained_fs::create_directories(output / "data"); retained_fs::create_directories(output / "temporary"); CNumericLocalesSetter locales;
        tbb::global_control limit(tbb::global_control::max_allowed_parallelism, 2); tbb::task_arena arena(2);
        Studio::ProfileCatalog catalog((resources / "profiles").string());
        auto x1c = catalog.compose({{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"}, {"process", "0.20mm Standard @BBL X1C"}, {"filaments", {"Generic PLA"}}});
        arena.execute([&] { run_case(catalog, x1c.config, output / "x1c", false, false, pass); });
        for (const std::string mode : {"Manual", "Auto For Flush"}) {
            auto h2c = catalog.compose({{"printer", "Bambu Lab H2C 0.4 nozzle"}, {"process", "0.20mm Standard @BBL H2C"},
                {"filaments", {"Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"}}, {"filament_map_mode", mode},
                {"filament_map", {2, 2}}, {"filament_volume_map", {0, 1}},
                {"nozzle_configuration", {{{{"volume_type", 0}, {"count", 1}}}, {{{"volume_type", 0}, {"count", 2}}, {{"volume_type", 1}, {"count", 4}}}}}});
            arena.execute([&] { run_case(catalog, h2c.config, output / (mode == "Manual" ? "h2c-manual-tower" : "h2c-auto-tower"), true, true, pass); });
        }
        report["success"] = true;
    } catch (const std::exception& error) { report["error"] = error.what(); std::cerr << error.what() << '\n'; }
    write(output / "report.json", report.dump(2)); return report.at("success").get<bool>() ? 0 : 1;
}
