#include "CoreSliceHarness.hpp"

#include "libslic3r/Config.hpp"
#include "libslic3r/Exception.hpp"
#include "libslic3r/Format/OBJ.hpp"
#include "libslic3r/GCode/GCodeProcessor.hpp"
#include "libslic3r/LocalesUtils.hpp"
#include "libslic3r/Layer.hpp"
#include "libslic3r/Model.hpp"
#include "libslic3r/Print.hpp"
#include "libslic3r/PrintConfig.hpp"
#include "libslic3r/Thread.hpp"
#include "libslic3r/Utils.hpp"

#include <nlohmann/json.hpp>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <tbb/global_control.h>
#include <tbb/task_arena.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <set>
#include <stdexcept>

#ifndef E0_SOURCE_COMMIT
#define E0_SOURCE_COMMIT "unverified"
#endif

namespace E0 {
namespace {
namespace fs = std::filesystem;
using json = nlohmann::json;
using Clock = std::chrono::steady_clock;
constexpr const char *pinned_commit = "56a57d00a591360cf41bf21383915ee5bf357be5";
std::mutex process_slice_mutex;

json read_json(const fs::path &path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) throw std::runtime_error("Cannot open JSON: " + path.string());
    return json::parse(input);
}

void write_file(const fs::path &path, const std::string &content) {
    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    if (!output) throw std::runtime_error("Cannot create: " + path.string());
    output << content;
    output.close();
    if (!output) throw std::runtime_error("Cannot finish writing: " + path.string());
}

std::string sha256(const fs::path &path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) throw std::runtime_error("Cannot hash: " + path.string());
    using Context = std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)>;
    Context context(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    if (!context || EVP_DigestInit_ex(context.get(), EVP_sha256(), nullptr) != 1)
        throw std::runtime_error("Cannot initialize SHA256");
    char buffer[65536];
    while (input) {
        input.read(buffer, sizeof(buffer));
        if (input.gcount() && EVP_DigestUpdate(context.get(), buffer, size_t(input.gcount())) != 1)
            throw std::runtime_error("Cannot update SHA256");
    }
    if (!input.eof()) throw std::runtime_error("Cannot read: " + path.string());
    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int size = 0;
    if (EVP_DigestFinal_ex(context.get(), digest, &size) != 1 || size != 32)
        throw std::runtime_error("Cannot finish SHA256");
    std::ostringstream out;
    out << std::hex << std::setfill('0');
    for (unsigned int i = 0; i < size; ++i) out << std::setw(2) << unsigned(digest[i]);
    return out.str();
}

// Manifest assets cannot escape their stated root, including through symlinks.
fs::path asset_path(const fs::path &root, const std::string &relative) {
    const fs::path part(relative);
    if (part.empty() || part.is_absolute()) throw std::runtime_error("Asset path must be relative");
    const auto canonical_root = fs::canonical(root);
    const auto target = fs::canonical(canonical_root / part);
    const auto back = target.lexically_relative(canonical_root);
    if (back.empty() || *back.begin() == "..") throw std::runtime_error("Asset escapes root: " + relative);
    return target;
}

void verify_hash(const fs::path &path, const std::string &expected) {
    if (expected.size() != 64 || sha256(path) != expected)
        throw std::runtime_error("SHA256 mismatch: " + path.string());
}

bool valid_id(const std::string &id) {
    return !id.empty() && id.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-") == std::string::npos;
}

void apply_options(Slic3r::DynamicPrintConfig &config, const json &options) {
    if (!options.is_object()) throw std::runtime_error("Config overrides must be an object of serialized strings");
    for (const auto &item : options.items()) {
        if (!item.value().is_string()) throw std::runtime_error("Config value must be a serialized string: " + item.key());
        // Fail rather than silently substituting a newer/unknown enum/profile value.
        config.set_deserialize_strict(item.key(), item.value().get<std::string>());
    }
}

json serialized_options(const Slic3r::ConfigBase &config) {
    json result = json::object();
    const auto *definitions = config.def();
    if (!definitions) throw std::runtime_error("Config snapshot requires option definitions");
    for (const auto &key : config.keys()) {
        const auto *option = config.option(key);
        if (!option) throw std::runtime_error("Config snapshot option missing: " + key);
        try {
            if (option->type() == Slic3r::coEnum || option->type() == Slic3r::coEnums) {
                // Static generic-enum fields store values without a keys_map;
                // blindly cloning/serializing them can dereference null. Use
                // the definition's factory to bind the upstream enum serializer,
                // then copy the actual value (including nullable vector values).
                // This temporary never changes the live slicing configuration.
                const auto *definition = definitions->get(key);
                if (!definition || !definition->enum_keys_map)
                    throw std::runtime_error("Enum definition/name map missing");
                std::unique_ptr<Slic3r::ConfigOption> serializer(definition->create_default_option());
                if (!serializer || serializer->type() != option->type() || serializer->nullable() != option->nullable())
                    throw std::runtime_error("Enum snapshot type/nullability differs from its definition");
                serializer->set(option);
                result[key] = serializer->serialize();
            } else {
                result[key] = config.opt_serialize(key);
            }
        } catch (const std::exception &error) {
            throw std::runtime_error("Cannot snapshot config option " + key + ": " + error.what());
        }
    }
    return result;
}

json validation_message(const Slic3r::StringObjectException &item) {
    // Aggregate return values leave type uninitialized in some upstream branches.
    // Read only initialized string fields; do not fabricate an error code.
    return {{"message", item.string}, {"option", item.opt_key}, {"params", item.params},
            {"is_warning", item.is_warning}, {"hypertext", item.hypetext}};
}

double elapsed_ms(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}
} // namespace

struct CoreSliceSession::State {
    // Construct and destroy the core object while holding the process job lock.
    // Cancellation holds this small mutex only across the atomic Print::cancel().
    std::unique_ptr<Slic3r::Print> print;
    std::mutex cancellation_mutex;
    std::atomic<bool> run_claimed{false};
    std::atomic<bool> cancellation_requested{false};
    std::atomic<long long> cancellation_time_ns{-1};
};

CoreSliceSession::CoreSliceSession() : state_(std::make_shared<State>()) {}
CoreSliceSession::~CoreSliceSession() = default;

void CoreSliceSession::cancel() noexcept {
    const auto state = state_;
    long long unset_time = -1;
    const auto now_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now().time_since_epoch()).count();
    state->cancellation_time_ns.compare_exchange_strong(unset_time, now_ns, std::memory_order_acq_rel);
    state->cancellation_requested.store(true, std::memory_order_release);
    // Print::cancel() writes its atomic user-cancellation state. No callback is
    // enqueued behind process(), no mutation/invalidation is done concurrently.
    std::lock_guard<std::mutex> guard(state->cancellation_mutex);
    if (state->print) state->print->cancel();
}

std::vector<std::string> fixture_ids(const std::string &manifest_path) {
    std::vector<std::string> result;
    // at() returns a subobject reference; retain the owning JSON for this C++17
    // range-for instead of referencing a destroyed read_json() temporary.
    const auto manifest = read_json(manifest_path);
    for (const auto &fixture : manifest.at("fixtures"))
        result.push_back(fixture.at("id").get<std::string>());
    return result;
}

SliceResult CoreSliceSession::run(const SliceRequest &request, ProgressCallback progress) {
    const auto state = state_; // Retained independently of the owner's handle.
    SliceResult result;
    json report = {{"schema_version", 1}, {"fixture_id", request.fixture_id},
                   {"source_commit", E0_SOURCE_COMMIT}, {"success", false},
                   {"pipeline", "apply_validate_process_export_gcode"},
                   {"config_snapshot_serialization", "definition_created_enum_option_copy"},
                   {"thumbnail_mode", "none"}, {"oracle_status", "not_yet_produced"},
                   {"warnings", json::array()}, {"progress", json::array()},
                   {"limitations", {"no 3MF package round trip", "no painted 3MF fixture", "no H2C profile",
                                     "no device qualification", "no retained-format symbol probe"}}};
    std::mutex progress_mutex;
    std::mutex diagnostic_mutex;
    fs::path staging, final_gcode, report_path, diagnostic_path;
    bool diagnostic_write_failed = false;
    size_t diagnostic_status_count = 0;
    bool output_owned = false;
    const auto start = Clock::now();
    // Append-only phase/status evidence survives a worker that never reaches
    // its terminal report. It does not change core scheduling/settings.
    auto diagnostic = [&](const std::string &event, const json &details = json::object()) {
        std::lock_guard<std::mutex> guard(diagnostic_mutex);
        if (diagnostic_path.empty() || !output_owned) return;
        // Keep runaway status emission bounded while always retaining phases.
        if (event == "core_status" && diagnostic_status_count++ >= 256) return;
        try {
            std::ofstream stream(diagnostic_path, std::ios::binary | std::ios::app);
            stream << json{{"event", event}, {"elapsed_ms", elapsed_ms(start)},
                           {"fixture_id", request.fixture_id}, {"details", details},
                           {"cancellation_requested", state->cancellation_requested.load(std::memory_order_acquire)}}.dump() << '\n';
            stream.flush();
            if (!stream) diagnostic_write_failed = true;
        } catch (...) { diagnostic_write_failed = true; }
    };
    if (state->run_claimed.exchange(true, std::memory_order_acq_rel)) {
        result.status = "already_run";
        result.error = "Create a new CoreSliceSession for each job";
        report["status"] = result.status;
        report["error"] = result.error;
        result.report_json = report.dump(2);
        return result;
    }
    // Upstream static IDs, resources, and material/nozzle caches are process-wide.
    std::unique_lock<std::mutex> process_lock(process_slice_mutex, std::try_to_lock);
    if (!process_lock.owns_lock()) {
        result.status = "core_busy";
        result.error = "One active E0 core job is allowed per process";
        report["status"] = result.status;
        report["error"] = result.error;
        result.report_json = report.dump(2);
        return result;
    }
    auto check_cancel = [&] {
        if (state->cancellation_requested.load(std::memory_order_acquire)) throw Slic3r::CanceledException();
        if (state->print && state->print->canceled()) throw Slic3r::CanceledException();
    };
    try {
        check_cancel();
        // The target is sandboxed and does not use desktop openssl.cnf/module
        // paths. Apply this policy before any EVP digest or core object setup.
        if (OPENSSL_init_crypto(OPENSSL_INIT_NO_LOAD_CONFIG, nullptr) != 1)
            throw std::runtime_error("OpenSSL initialization without external configuration failed");
        report["crypto_initialization"] = {{"policy", "OPENSSL_INIT_NO_LOAD_CONFIG"},
                                            {"checked_success", true},
                                            {"external_config", "disabled"},
                                            {"intended_provider", "built-in default; runtime readiness unqualified"}};
        if (request.max_workers != 1 && request.max_workers != 2 && request.max_workers != 4)
            throw std::runtime_error("E0 max_workers must be 1, 2 or 4");
        tbb::global_control worker_limit(tbb::global_control::max_allowed_parallelism, request.max_workers);
        // Thread.cpp's locale/name initializer creates a barrier sized from the
        // current arena's max_concurrency(). A global limit alone leaves the
        // default arena wider than the admitted workers and deadlocks that
        // barrier. Keep both widths equal without changing any slicing code.
        tbb::task_arena worker_arena(static_cast<int>(request.max_workers));
        report["max_workers"] = request.max_workers;
        report["scheduler"] = {{"policy", "matching_global_control_and_task_arena"},
                               {"global_max_allowed_parallelism", request.max_workers},
                               {"default_arena_max_concurrency", tbb::this_task_arena::max_concurrency()},
                               {"bounded_arena_max_concurrency", worker_arena.max_concurrency()}};
        {
            std::lock_guard<std::mutex> guard(state->cancellation_mutex);
            state->print = std::make_unique<Slic3r::Print>();
            if (state->cancellation_requested.load(std::memory_order_acquire)) state->print->cancel();
        }
        if (!valid_id(request.fixture_id)) throw std::runtime_error("Invalid fixture id");
        const auto manifest_path = fs::canonical(request.manifest_path);
        const auto root = manifest_path.parent_path();
        const auto manifest = read_json(manifest_path);
        if (manifest.at("schema_version") != 1) throw std::runtime_error("Unsupported manifest schema");
        if (manifest.at("upstream").at("commit") != pinned_commit || std::string(E0_SOURCE_COMMIT) != pinned_commit)
            throw std::runtime_error("E0 source identity is unverified or differs from pinned source");
        json fixture;
        for (const auto &item : manifest.at("fixtures"))
            if (item.at("id") == request.fixture_id) {
                if (!fixture.is_null()) throw std::runtime_error("Duplicate fixture id");
                fixture = item;
            }
        if (fixture.is_null()) throw std::runtime_error("Fixture not found");
        const auto config_path = asset_path(root, fixture.at("config").at("path"));
        verify_hash(config_path, fixture.at("config").at("sha256"));
        const auto config_definition = read_json(config_path);
        fs::path resources = request.resource_directory.empty() ? root / "resources" : fs::path(request.resource_directory);
        report["resource_hashes"] = json::object();
        for (const auto &asset : manifest.at("resources")) {
            const auto name = asset.at("path").get<std::string>();
            verify_hash(asset_path(resources, name), asset.at("sha256"));
            report["resource_hashes"][name] = asset.at("sha256");
        }
        const auto output = fs::absolute(request.output_directory);
        if (request.output_directory.empty()) throw std::runtime_error("Output directory is required");
        fs::create_directories(output);
        staging = output / (request.fixture_id + ".partial.gcode");
        final_gcode = output / (request.fixture_id + ".gcode");
        report_path = output / (request.fixture_id + ".report.json");
        diagnostic_path = output / (request.fixture_id + ".phases.jsonl");
        const auto effective_path = output / (request.fixture_id + ".effective-config.json");
        // Preserve all evidence from previous runs. Choose a fresh output directory.
        for (const auto &path : {staging, final_gcode, report_path, effective_path, diagnostic_path})
            if (fs::exists(path)) throw std::runtime_error("Output already exists: " + path.string());
        output_owned = true;
        report["diagnostic_event_file"] = diagnostic_path.filename().string();
        diagnostic("output_prepared");
        const auto data = request.data_directory.empty() ? output / "data" : fs::path(request.data_directory);
        const auto temporary = request.temporary_directory.empty() ? output / "temporary" : fs::path(request.temporary_directory);
        fs::create_directories(data);
        fs::create_directories(temporary);
        Slic3r::set_resources_dir(fs::canonical(resources).string());
        Slic3r::set_data_dir(fs::canonical(data).string());
        Slic3r::set_temporary_dir(fs::canonical(temporary).string());
        Slic3r::set_logging_level(1); // Error logging only; no LogSink/upload initialization.
        Slic3r::set_current_thread_name("E0Slice");
        Slic3r::CNumericLocalesSetter numeric_locale;
        if (!Slic3r::is_decimal_separator_point()) throw std::runtime_error("Numeric locale is not C");

        report["manifest_sha256"] = sha256(manifest_path);
        report["fixture_definition"] = fixture;
        report["config_input_sha256"] = fixture.at("config").at("sha256");
        report["intended_algorithms"] = fixture.at("intended_algorithms");
        report["paths"] = {{"resources", fs::canonical(resources).string()}, {"data", fs::canonical(data).string()},
                           {"temporary", fs::canonical(temporary).string()}};
        // Match PresetBundle::construct_full_config/GCodeProcessor initialization:
        // apply() creates each dynamic option through its ConfigOptionDef factory.
        // The full_print_config() cloning constructor retains null keys_map fields
        // from static generic-enum defaults instead of binding those definitions.
        Slic3r::DynamicPrintConfig config;
        config.apply(Slic3r::FullPrintConfig::defaults());
        report["configuration_initialization"] = "definition_bound_apply_full_print_defaults";
        config.set_num_extruders(config_definition.at("extruders").get<unsigned int>());
        config.set_num_filaments(config_definition.at("filaments").get<unsigned int>());
        apply_options(config, config_definition.at("overrides"));
        // This pinned slicer directly indexes shrink by perimeter filament ID
        // in PrintObjectSlice.cpp. set_num_filaments() does not resize this key.
        // Require an explicit sufficient vector; never silently broadcast/pad.
        const auto filament_count = config_definition.at("filaments").get<unsigned int>();
        const auto *input_shrink = config.option<Slic3r::ConfigOptionPercents>("filament_shrink");
        report["preflight_filament_shrink"] = {{"required_count", filament_count},
                                               {"input_value_count", input_shrink ? input_shrink->values.size() : 0}};
        if (!input_shrink || input_shrink->values.size() < filament_count)
            throw std::runtime_error("filament_shrink requires an explicit value for every configured filament");
        const auto *scripts = config.option<Slic3r::ConfigOptionStrings>("post_process");
        if (!scripts || !scripts->values.empty()) throw std::runtime_error("External post-processing is unsupported in E0");
        const auto config_errors = config.validate(true);
        if (!config_errors.empty()) {
            report["config_errors"] = config_errors;
            throw std::runtime_error("Fixture configuration failed validation");
        }

        Slic3r::Model model;
        size_t triangles = 0;
        report["objects"] = json::array();
        size_t label = 1;
        for (const auto &object_definition : fixture.at("objects")) {
            check_cancel();
            const auto mesh_path = asset_path(root, object_definition.at("mesh").at("path"));
            verify_hash(mesh_path, object_definition.at("mesh").at("sha256"));
            Slic3r::TriangleMesh mesh;
            Slic3r::ObjInfo colors;
            std::string import_message;
            if (!Slic3r::load_obj(mesh_path.string().c_str(), &mesh, colors, import_message) || mesh.empty())
                throw std::runtime_error("OBJ import failed: " + import_message);
            triangles += mesh.facets_count();
            auto *object = model.add_object();
            object->name = object_definition.at("name").get<std::string>();
            object->add_volume(std::move(mesh), Slic3r::ModelVolumeType::MODEL_PART, false);
            auto *instance = object->add_instance();
            const auto offset = object_definition.at("offset_mm").get<std::vector<double>>();
            if (offset.size() != 3 || !std::isfinite(offset[0]) || !std::isfinite(offset[1]) || !std::isfinite(offset[2]))
                throw std::runtime_error("Invalid instance offset");
            instance->set_offset(Slic3r::Vec3d(offset[0], offset[1], offset[2]));
            instance->use_loaded_id_for_label = true;
            instance->loaded_id = label++; // Stable machine object labels across process histories.
            Slic3r::DynamicPrintConfig object_config;
            apply_options(object_config, object_definition.at("overrides"));
            object->config.assign_config(std::move(object_config));
            object->ensure_on_bed();
            state->print->auto_assign_extruders(object);
            report["objects"].push_back({{"name", object->name}, {"mesh_sha256", object_definition.at("mesh").at("sha256")},
                                         {"config", serialized_options(object->config.get())}, {"offset_mm", offset}});
        }
        if (model.objects.empty()) throw std::runtime_error("Fixture contains no objects");
        report["triangle_count"] = triangles;
        diagnostic("model_prepared", {{"triangle_count", triangles}});
        state->print->set_status_callback([&, progress](const Slic3r::PrintBase::SlicingStatus &status) {
            const SliceProgress event{status.percent, status.text, status.flags, status.warning_step};
            {
                std::lock_guard<std::mutex> guard(progress_mutex);
                report["progress"].push_back({{"percent", event.percent}, {"message", event.message},
                                               {"flags", event.flags}, {"warning_step", event.warning_step}});
                if (status.flags & (Slic3r::PrintBase::SlicingStatus::UPDATE_PRINT_STEP_WARNINGS |
                                    Slic3r::PrintBase::SlicingStatus::UPDATE_PRINT_OBJECT_STEP_WARNINGS))
                    report["warnings"].push_back({{"message", status.text}, {"step", status.warning_step},
                                                   {"level", int(status.warning_level)}});
            }
            diagnostic("core_status", {{"percent", event.percent}, {"message", event.message}, {"flags", event.flags}});
            if (progress) {
                try { progress(event); }
                catch (...) {
                    std::lock_guard<std::mutex> guard(progress_mutex);
                    report["warnings"].push_back({{"message", "Progress receiver threw an exception"}});
                }
            }
        });
        auto phase = Clock::now();
        diagnostic("apply_started");
        worker_arena.execute([&] { state->print->apply(model, config); });
        // get_instance_name() also reads this field for non-Bambu object
        // comments, although GCode::set_object_info() initializes it only for
        // Klipper exclusion. Apply that existing zero-based policy through the
        // public setter; leave ModelInstance/Bambu stable label IDs unchanged.
        report["object_label_initialization"] = {{"policy", "zero_based_Print_objects_ordinal_after_apply"},
                                                 {"objects", json::array()}};
        size_t object_ordinal = 0;
        for (auto *object : state->print->objects()) {
            object->set_klipper_object_id(object_ordinal++);
            report["object_label_initialization"]["objects"].push_back(
                {{"model_object_name", object->model_object()->name},
                 {"klipper_object_id", object->get_klipper_object_id()}});
        }
        report["timings_ms"]["apply"] = elapsed_ms(phase);
        diagnostic("apply_finished");
        check_cancel();
        const auto &applied_shrink = state->print->config().filament_shrink.values;
        report["preflight_filament_shrink"]["applied_value_count"] = applied_shrink.size();
        if (applied_shrink.size() < filament_count)
            throw std::runtime_error("Applied filament_shrink vector cannot cover every configured filament");
        const auto effective = serialized_options(state->print->full_print_config());
        write_file(effective_path, effective.dump(2) + "\n");
        report["effective_config_sha256"] = sha256(effective_path);
        report["effective_config_file"] = effective_path.filename().string();
        diagnostic("effective_config_written");
        // 2.9.1: validate returns every warning, not only the last.
        std::vector<Slic3r::StringObjectException> warnings;
        phase = Clock::now();
        diagnostic("validate_started");
        const auto error = worker_arena.execute([&] { return state->print->validate(&warnings); });
        report["timings_ms"]["validate"] = elapsed_ms(phase);
        diagnostic("validate_finished", {{"error", error.string}});
        for (const auto &warning : warnings)
            if (!warning.string.empty()) report["warnings"].push_back(validation_message(warning));
        if (!error.string.empty()) {
            report["validation_error"] = validation_message(error);
            throw std::runtime_error(error.string);
        }
        if (state->print->empty()) throw std::runtime_error("Print is empty after apply");
        check_cancel();
        std::unordered_map<std::string, long long> slice_times;
        phase = Clock::now();
        worker_arena.execute([&] {
            diagnostic("process_started", {{"arena_max_concurrency", tbb::this_task_arena::max_concurrency()},
                                           {"global_max_allowed_parallelism", request.max_workers}});
            state->print->process(&slice_times, false);
        });
        report["timings_ms"]["process"] = elapsed_ms(phase);
        diagnostic("process_finished");
        report["core_slice_times"] = slice_times;
        check_cancel();
        Slic3r::GCodeProcessorResult processor_result{};
        phase = Clock::now();
        diagnostic("export_started");
        const fs::path exported = worker_arena.execute([&] {
            return state->print->export_gcode(staging.string(), &processor_result, nullptr);
        });
        report["timings_ms"]["export"] = elapsed_ms(phase);
        diagnostic("export_finished");
        if (exported != staging || !fs::is_regular_file(staging) || fs::file_size(staging) == 0)
            throw std::runtime_error("Export did not produce the requested nonempty staging file");
        check_cancel();
        for (const auto &item : processor_result.warnings)
            report["warnings"].push_back({{"message", item.msg}, {"level", item.level},
                                           {"code", item.error_code}, {"params", item.params}});
        size_t layers = 0, support_layers = 0;
        for (const auto *object : state->print->objects()) {
            layers += object->layer_count();
            support_layers += object->support_layer_count();
        }
        report["model_layer_count"] = layers;
        report["support_layer_count"] = support_layers;
        report["move_count"] = processor_result.moves.size();
        std::set<unsigned int> extrusion_tools;
        json extrusion_roles = json::object();
        for (const auto &move : processor_result.moves) {
            if (!move.position.allFinite() || !std::isfinite(move.delta_extruder) || !std::isfinite(move.feedrate))
                throw std::runtime_error("Non-finite processed G-code move");
            if (move.type == Slic3r::EMoveType::Extrude) {
                extrusion_tools.insert(move.extruder_id);
                const auto role = std::to_string(int(move.extrusion_role));
                if (!extrusion_roles.contains(role)) extrusion_roles[role] = 0;
                extrusion_roles[role] = extrusion_roles[role].get<size_t>() + 1;
            }
        }
        report["extrusion_tools"] = extrusion_tools;
        report["extrusion_role_move_counts"] = extrusion_roles;
        report["toolpath_outside"] = processor_result.toolpath_outside;
        if (processor_result.toolpath_outside) throw std::runtime_error("Processed G-code leaves printable area");
        if (layers == 0 || extrusion_tools.empty()) throw std::runtime_error("Export contains no model extrusion");
        if (request.fixture_id == "support_overhang" && support_layers == 0)
            throw std::runtime_error("Support fixture produced no support layers");
        if (request.fixture_id == "two_material" &&
            (extrusion_tools != std::set<unsigned int>{0, 1} || processor_result.filament_change_count_map.empty()))
            throw std::runtime_error("Two-material fixture did not extrude both tools with filament changes");
        report["filaments_count"] = processor_result.filaments_count;
        report["filament_change_count"] = processor_result.filament_change_count_map;
        report["gcode_sha256"] = sha256(staging);
        report["gcode_bytes"] = fs::file_size(staging);
        report["gcode_file"] = final_gcode.filename().string();
        fs::rename(staging, final_gcode);
        result.success = true;
        result.status = "slice_exported_unqualified";
    } catch (const Slic3r::CanceledException &error) {
        result.canceled = true;
        result.status = "canceled";
        result.error = error.what();
    } catch (const Slic3r::SlicingErrors &error) {
        result.status = "failed";
        result.error = error.what();
        report["slicing_exception"] = error.what();
        report["slicing_errors"] = json::array();
        for (const auto &item : error.errors_) {
            json detail = {{"message", item.what()}, {"print_object_id", item.objectId()}};
            if (state->print) {
                for (const auto *object : state->print->objects()) {
                    if (object->id().id == item.objectId() && object->model_object()) {
                        detail["model_object_name"] = object->model_object()->name;
                        // Observe only bounded live failure state; do not repair
                        // settings, rerun phases, or read an out-of-range value.
                        try {
                            const auto &print_config = state->print->config();
                            const auto print_snapshot = serialized_options(print_config);
                            detail["print_config"] = json::object();
                            for (const auto *key : {"filament_shrink", "filament_diameter", "filament_flow_ratio",
                                                   "filament_map", "filament_map_2", "filament_nozzle_map",
                                                   "filament_volume_map", "filament_is_support", "nozzle_diameter",
                                                   "initial_layer_line_width", "initial_layer_speed"}) {
                                if (print_snapshot.contains(key)) detail["print_config"][key] = print_snapshot.at(key);
                            }
                            detail["model_layer_count"] = object->layer_count();
                            if (!object->layers().empty()) {
                                const auto *layer = object->layers().front();
                                detail["first_layer"] = {{"print_z", layer->print_z}, {"height", layer->height},
                                                         {"has_extrusions", layer->has_extrusions()}, {"regions", json::array()}};
                                for (const auto *region : layer->regions()) {
                                    if (detail["first_layer"]["regions"].size() >= 8) break;
                                    const auto &region_config = region->region().config();
                                    const auto region_snapshot = serialized_options(region_config);
                                    json region_state = {{"slice_surface_count", region->slices.surfaces.size()},
                                                         {"perimeter_entity_count", region->perimeters.entities.size()},
                                                         {"fill_entity_count", region->fills.entities.size()},
                                                         {"config", json::object()}};
                                    for (const auto *key : {"wall_filament", "solid_infill_filament", "sparse_infill_filament",
                                                           "wall_loops", "wall_generator", "inner_wall_line_width",
                                                           "outer_wall_line_width", "sparse_infill_density",
                                                           "bottom_shell_layers", "top_shell_layers"}) {
                                        if (region_snapshot.contains(key)) region_state["config"][key] = region_snapshot.at(key);
                                    }
                                    const int filament = region_config.wall_filament.value - 1;
                                    region_state["filament_shrink_required_index"] = filament;
                                    region_state["filament_shrink_value_count"] = print_config.filament_shrink.values.size();
                                    region_state["filament_shrink_index_present"] = filament >= 0 &&
                                        size_t(filament) < print_config.filament_shrink.values.size();
                                    detail["first_layer"]["regions"].push_back(region_state);
                                }
                            }
                        } catch (const std::exception &snapshot_error) {
                            detail["state_snapshot_error"] = snapshot_error.what();
                        }
                        break;
                    }
                }
            }
            report["slicing_errors"].push_back(detail);
            result.error += std::string("\n") + item.what();
        }
        diagnostic("slicing_errors", report["slicing_errors"]);
    } catch (const std::exception &error) {
        result.status = "failed";
        result.error = error.what();
    } catch (...) {
        result.status = "failed";
        result.error = "Unknown core exception";
    }
    // No core work remains when this callback is cleared; do not retain stack references.
    diagnostic("worker_cleanup_started", {{"status", result.status}});
    {
        std::lock_guard<std::mutex> guard(state->cancellation_mutex);
        if (state->print) state->print->set_status_silent();
        state->print.reset(); // Workers stopped; no deletion can race cancel().
    }
    diagnostic("worker_cleanup_finished");
    if (!result.success && output_owned) {
        std::error_code ec;
        fs::remove(staging, ec);
        fs::remove(staging.string() + ".tmp", ec); // Upstream export's own temporary suffix.
        report["incomplete_gcode_removed"] = !fs::exists(staging) && !fs::exists(staging.string() + ".tmp");
    }
    report["success"] = result.success;
    report["canceled"] = result.canceled;
    report["cancellation_requested"] = state->cancellation_requested.load(std::memory_order_acquire);
    const auto cancellation_ns = state->cancellation_time_ns.load(std::memory_order_acquire);
    if (cancellation_ns >= 0) {
        const auto finished_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now().time_since_epoch()).count();
        report["cancel_to_worker_cleanup_ms"] = double(finished_ns - cancellation_ns) / 1e6;
    }
    report["status"] = result.status;
    report["error"] = result.error;
    report["timings_ms"]["total"] = elapsed_ms(start);
    diagnostic("worker_terminal", {{"status", result.status}, {"success", result.success}, {"canceled", result.canceled}});
    report["diagnostic_event_write_failed"] = diagnostic_write_failed;
    result.report_json = report.dump(2);
    if (output_owned && !report_path.empty()) {
        try { write_file(report_path, result.report_json + "\n"); }
        catch (const std::exception &error) {
            result.success = false;
            result.status = "report_write_failed";
            result.error = error.what();
            report["success"] = false;
            report["status"] = result.status;
            report["error"] = result.error;
            result.report_json = report.dump(2);
        }
    }
    return result;
}
} // namespace E0
