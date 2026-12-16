// CGAL first: later headers define names (PTR, _) its own headers use (mesh repair, repair_like_desktop).
#include <boost/next_prior.hpp> // CGAL 5 uses boost::prior without including it
#include <CGAL/Exact_predicates_inexact_constructions_kernel.h>
#include <CGAL/Surface_mesh.h>
#include <CGAL/Polygon_mesh_processing/border.h>
#include <CGAL/Polygon_mesh_processing/manifoldness.h>
#include <CGAL/Polygon_mesh_processing/repair_polygon_soup.h>
#include <CGAL/Polygon_mesh_processing/repair.h>
#include <CGAL/Polygon_mesh_processing/orient_polygon_soup.h>
#include <CGAL/Polygon_mesh_processing/polygon_soup_to_polygon_mesh.h>
#include <CGAL/Polygon_mesh_processing/stitch_borders.h>
#include <CGAL/Polygon_mesh_processing/triangulate_hole.h>
#include "DocumentSession.hpp"
#include "SettingRules.hpp"
#include "DocumentTriangleBudget.hpp"
#include "ProfileCatalog.hpp"
#include "FilamentDeviceRows.hpp"
#include "PresetDiff.hpp"
#include "PrintPackage.hpp"
#include "PackageInternal.hpp"
#include "ThumbnailRenderer.hpp"
#include "SliceStatistics.hpp"
#include "PlateLayout.hpp"
#include <libslic3r/QuadricEdgeCollapse.hpp>
#include <libslic3r/FilamentMixer.hpp>
#include <libslic3r/FlushVolCalc.hpp>
#include "SliceArtifactTransaction.hpp"

#include <libslic3r/Exception.hpp>
#include <libslic3r/Format/OBJ.hpp>
#include <libslic3r/Format/STL.hpp>
#include <libslic3r/Format/bbs_3mf.hpp>
#include <libslic3r/GCode/GCodeProcessor.hpp>
#include <libslic3r/Layer.hpp>
#include <libslic3r/LocalesUtils.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/ModelArrange.hpp>
#include <libslic3r/Orient.hpp>
#include <libslic3r/Slicing.hpp>
#include <libslic3r/TriangleMesh.hpp>
#include <libslic3r/Flow.hpp>
#include <numeric>
#include <libslic3r/MultiNozzleUtils.hpp>
#include <libslic3r/Preset.hpp>
#include <libslic3r/PresetBundle.hpp>
#include <libslic3r/AABBMesh.hpp>
#include <libslic3r/Measure.hpp>
#include <libslic3r/CutUtils.hpp>
#include <libslic3r/TriangleMeshSlicer.hpp>
#include <libslic3r/TriangleMeshDeal.hpp>
#include <libslic3r/Emboss.hpp>
#include <libslic3r/EmbossShape.hpp>
#include <libslic3r/NSVGUtils.hpp>
#include <libslic3r/MeshBoolean.hpp>
#include "PaintSession.hpp"
#include "PaintSection.hpp"
#include <libslic3r/Print.hpp>
#include <libslic3r/BuildVolume.hpp>
#include <libslic3r/ClipperUtils.hpp>
#include <libslic3r/GCode/WipeTower.hpp>
#include <libslic3r/Thread.hpp>
#include <libslic3r/Utils.hpp>
#include <libslic3r/Log.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <expat.h>
#include <boost/property_tree/ptree.hpp>
#include <boost/property_tree/xml_parser.hpp>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <tbb/global_control.h>
#include <tbb/parallel_pipeline.h>
#include <tbb/task_arena.h>
#include <tbb/task_scheduler_observer.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <malloc/malloc.h>
#include <sys/sysctl.h>
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif
#endif

#include <fcntl.h>
#include <stdio.h>
#include <cerrno>
#include <cstring>
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <iostream>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <map>
#include <memory>
#include <optional>
#include <limits>
#include <string_view>
#include <mutex>
#include <set>
#include <sstream>
#include <stdexcept>
#include <tuple>
#include <unordered_map>
#if defined(__APPLE__)
#include <sys/clonefile.h>
#include <libslic3r/Format/ModelIO.hpp>
#endif

namespace Studio {
namespace {
using namespace Slic3r;
using json = nlohmann::json;
namespace fs = std::filesystem;
std::mutex core_mutex;
constexpr double degrees = 180.0 / 3.14159265358979323846;
constexpr std::size_t max_source_triangles = detail::max_source_triangles;
constexpr char display_part_limit_message[] =
    "This project has too many parts for the current 3D display budget. Split it into smaller projects or combine parts in Bambu Studio, then open it again.";

std::size_t minimum_display_triangles(std::size_t facets) {
    return std::min<std::size_t>(12, facets);
}

template<class V> json xyz(const V& v) { return json::array({v.x(), v.y(), v.z()}); }
std::string identifier(ObjectID id) { return std::to_string(id.id); }
json bounds(const BoundingBoxf3& box) { return {{"min", xyz(box.min)}, {"max", xyz(box.max)}}; }
json options(const DynamicPrintConfig& c) { return ProfileCatalog::serialized_options(c); }
json matrix(const Transform3d& t) {
    json out = json::array();
    for (int c = 0; c < 4; ++c) for (int r = 0; r < 4; ++r) out.push_back(t.matrix()(r,c));
    return out;
}
class Digest {
    std::unique_ptr<EVP_MD_CTX,decltype(&EVP_MD_CTX_free)> ctx{EVP_MD_CTX_new(),EVP_MD_CTX_free};
public:
    Digest(){if(!ctx||EVP_DigestInit_ex(ctx.get(),EVP_sha256(),nullptr)!=1)throw std::runtime_error("Cannot initialize semantic digest");}
    void add(const std::string& s){add(s.data(),s.size());}
    void add(const void* bytes,std::size_t size){if(EVP_DigestUpdate(ctx.get(),bytes,size)!=1)throw std::runtime_error("Cannot update semantic digest");}
    std::string finish(){unsigned char bytes[32];unsigned int size=0;if(EVP_DigestFinal_ex(ctx.get(),bytes,&size)!=1||size!=32)throw std::runtime_error("Cannot finish semantic digest");std::ostringstream out;out<<std::hex<<std::setfill('0');for(auto b:bytes)out<<std::setw(2)<<unsigned(b);return out.str();}
};
// Cheap, non-cryptographic identity for display geometry (FNV-1a 64). Used
// only to decide whether the app already shows the same meshes.
struct Fingerprint {
    std::uint64_t h=1469598103934665603ull;
    void add(const void* bytes,std::size_t size){const auto* b=static_cast<const unsigned char*>(bytes);for(std::size_t i=0;i<size;++i){h^=b[i];h*=1099511628211ull;}}
    template<class T> void value(const T& v){add(&v,sizeof v);}
    void matrix(const Transform3d& t){add(t.matrix().data(),sizeof(double)*16);}
    std::string hex() const {std::ostringstream out;out<<std::hex<<std::setfill('0')<<std::setw(16)<<h;return out.str();}
};
// While a slice runs, some of its TBB workers use real-time (time-constraint)
// scheduling. On a normal launch iPadOS keeps a long many-thread job on the
// efficiency cores with the performance cores idle, whatever QoS, workgroup or
// Game Mode the app asks for; real-time threads run on the performance cores.
// Owner's Pumpkin (2026-10-31): 48.3 s -> 34.2 s, and the app scrolled more
// smoothly during the slice.
//
// Real-time threads run on the performance cores only (measured 2026-11-12:
// eight of them kept an M4's four performance cores busy and left its six
// efficiency cores idle; the iPad's own slice records show the same, with the
// efficiency cores 11 to 24% busy). So in the many-thread phases only as many
// workers as there are performance cores are real-time ("spread"), and the
// others stay ordinary threads, which the system runs on the efficiency
// cores. G-code export is mostly one long stage at a time, run by whichever
// worker picks it up: for it every worker is real-time again ("performance"),
// so that stage never lands on an efficiency core.
//
// Scheduling only: the work is unchanged. Every thread promoted for a slice
// returns to standard scheduling when the slice ends. In the launch
// environment (diagnostics) STUDIO_SLICE_REALTIME=0 turns it off and
// STUDIO_SLICE_REALTIME=all keeps every worker real-time throughout, as
// builds before 124.12 did.
class SliceArenaScheduling final : public tbb::task_scheduler_observer {
public:
    explicit SliceArenaScheduling(tbb::task_arena& arena) : tbb::task_scheduler_observer(arena) {
#if defined(__APPLE__)
        const char* value = std::getenv("STUDIO_SLICE_REALTIME");
        if (value && std::strcmp(value, "0") == 0) return;
        int levels = 0, cores = 0; std::size_t size = sizeof(int);
        const bool two_kinds = ::sysctlbyname("hw.nperflevels", &levels, &size, nullptr, 0) == 0 && levels >= 2;
        size = sizeof(int);
        if (two_kinds && ::sysctlbyname("hw.perflevel0.logicalcpu", &cores, &size, nullptr, 0) == 0 && cores > 0) performance_cores_ = std::size_t(cores);
        if (value && std::strcmp(value, "all") == 0) performance_cores_ = 0;
        spread_ = performance_cores_ > 0;
        observe(true);
#endif
    }
    ~SliceArenaScheduling() override {
        observe(false);
#if defined(__APPLE__)
        // A worker still in the arena gets no exit callback after observe(false),
        // so each promoted thread is returned here, from this thread.
        std::lock_guard<std::mutex> lock(mutex_);
        for (const auto& worker : workers_) if (worker.realtime) set_standard(worker.thread);
#endif
    }
    // The many-thread phases: real-time workers for the performance cores, ordinary ones for the rest.
    void spread() { apply(true); }
    // One long stage at a time: every worker on the performance cores.
    void performance() { apply(false); }
    void on_scheduler_entry(bool worker) override {
#if defined(__APPLE__)
        thread_local std::uint64_t entered_for = 0;
        if (!worker || entered_for == generation_) return;
        entered_for = generation_;
        const auto thread = pthread_mach_thread_np(pthread_self());
        std::lock_guard<std::mutex> lock(mutex_);
        workers_.push_back({thread, wants_realtime(workers_.size()) && set_realtime(thread)});
#else
        (void)worker;
#endif
    }
private:
    static std::uint64_t next_generation() { static std::atomic<std::uint64_t> value{0}; return ++value; }
    const std::uint64_t generation_ = next_generation();
#if defined(__APPLE__)
    struct Worker { thread_act_t thread; bool realtime; };
    // The first workers to arrive take the performance cores.
    bool wants_realtime(std::size_t index) const { return !spread_ || performance_cores_ == 0 || index < performance_cores_; }
    static bool set_realtime(thread_act_t thread) {
        mach_timebase_info_data_t base{}; mach_timebase_info(&base);
        const auto ticks = [&](double nanoseconds) { return std::uint32_t(nanoseconds * base.denom / base.numer); };
        // 10 ms period, 5 ms computation, 10 ms constraint, preemptible.
        thread_time_constraint_policy_data_t policy{ticks(10e6), ticks(5e6), ticks(10e6), 1};
        return thread_policy_set(thread, THREAD_TIME_CONSTRAINT_POLICY, reinterpret_cast<thread_policy_t>(&policy),
                                 THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
    }
    static void set_standard(thread_act_t thread) {
        thread_standard_policy_data_t policy{};
        thread_policy_set(thread, THREAD_STANDARD_POLICY, reinterpret_cast<thread_policy_t>(&policy), THREAD_STANDARD_POLICY_COUNT);
    }
    void apply(bool spread) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (performance_cores_ == 0 || spread_ == spread) return;
        spread_ = spread;
        for (std::size_t index = 0; index < workers_.size(); ++index) {
            auto& worker = workers_[index];
            const bool wanted = wants_realtime(index);
            if (wanted == worker.realtime) continue;
            if (wanted) worker.realtime = set_realtime(worker.thread);
            else { set_standard(worker.thread); worker.realtime = false; }
        }
    }
    std::mutex mutex_;
    std::vector<Worker> workers_;
    std::size_t performance_cores_ = 0;   // 0: one kind of core, or "all": every worker real-time
    bool spread_ = false;
#else
    void apply(bool) {}
#endif
};

void write_file(const fs::path& path, const std::string& text) {
    std::ofstream f(path, std::ios::binary | std::ios::trunc);
    if (!f) throw std::runtime_error("Cannot create " + path.string());
    f << text;
    f.close();
    if (!f) throw std::runtime_error("Cannot finish writing " + path.string());
}

// PlateData owns value containers/configuration; copying each record also copies
// its thumbnail pixels and nested vectors. Raw PlateDataPtrs copies would alias
// membership across the current document and undo snapshots.
struct OwnedPlates final : PlateDataPtrs {
    OwnedPlates() = default;
    OwnedPlates(const OwnedPlates& other) {
        reserve(other.size());
        try {
            for (const auto* plate : other) {
                if (!plate) throw std::runtime_error("Project contains a missing plate record");
                auto copy = std::make_unique<PlateData>(*plate);
                push_back(copy.get());
                copy.release();
            }
        } catch (...) { release_PlateData_list(*this); throw; }
    }
    OwnedPlates(OwnedPlates&& other) noexcept { swap(other); }
    OwnedPlates& operator=(OwnedPlates&& other) noexcept {
        if (this != &other) { release_PlateData_list(*this); swap(other); }
        return *this;
    }
    OwnedPlates& operator=(const OwnedPlates&) = delete;
    ~OwnedPlates() { release_PlateData_list(*this); }
};

struct ImportedWorkingView {
    std::string key;
    DynamicPrintConfig config;
    DynamicPrintConfig slice_variants;
    json status;
};
static std::atomic<std::uint64_t> next_document_identity{1};
struct Document {
    const std::uint64_t identity=next_document_identity.fetch_add(1);
    std::unique_ptr<Model> model = std::make_unique<Model>();
    DynamicPrintConfig config;
    mutable std::unique_ptr<ImportedWorkingView> imported_working;
    OwnedPlates plates;
    std::vector<Preset*> presets;
    BBLProject project;
    json provenance = json::object();
    json warnings = json::array();
    json auxiliaries = json::object();
    std::optional<std::string> saved_ams_slots;
    // Native ownership record paired with this Model. Upstream exposes only
    // lazy, mutating path getters; exports/history use this noncreating value.
    fs::path auxiliary_directory;
    std::string source;
    bool project_loaded = false;
    // Saved by a different Bambu Studio build: settings this engine doesn't
    // know, or values shaped differently. Only these get the preset conform.
    bool foreign_settings = false;
    // Slicing/import context (desktop PartPlateList current plate). Not part
    // of undo history or the 3MF; clamped whenever plates change.
    int active_plate = 0;
    // Desktop's calibration test (Print::set_calib_params) until the next project.
    Calib_Params calib;
    // The settings that test changed: the value before it, and the value it set.
    std::map<std::string, std::pair<std::string, std::string>> calib_changes;
    Document() { config.apply(FullPrintConfig::defaults()); }
    ~Document() {
        for (auto* p : presets) delete p;
        for (auto* p : project.profiles) delete p;
    }
    Document(const Document&) = delete;
    Document& operator=(const Document&) = delete;
};

constexpr auto x2d_process_review =
    "The saved process restricts which printers can use it. Check the X2D printer and select a compatible process before slicing.";

ProfileCatalog::X2DProcess reconcile_x2d_process(ProfileCatalog& catalog, const Document& document,
                                               DynamicPrintConfig& config) {
    const auto* model = config.option<ConfigOptionString>("printer_model");
    if (!model || model->value != "Bambu Lab X2D") return ProfileCatalog::X2DProcess::unchanged;
    const auto* process = config.option<ConfigOptionString>("print_settings_id");
    const auto* printer = config.option<ConfigOptionString>("printer_settings_id");
    const auto same_name = [&](const Preset* preset) {
        return preset && ((preset->type == Preset::TYPE_PRINT && process && preset->name == process->value) ||
                          (preset->type == Preset::TYPE_PRINTER && printer && preset->name == printer->value));
    };
    const bool embedded = std::any_of(document.presets.begin(), document.presets.end(), same_name);
    return catalog.reconcile_x2d_process(config, embedded);
}

bool expanded_variant_authoring(const DynamicPrintConfig& config) {
    const auto* materials=config.option<ConfigOptionStrings>("filament_type");
    const auto* variants=config.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* self=config.option<ConfigOptionInts>("filament_self_index");
    return materials && !materials->values.empty() && ((variants && variants->size()>materials->size()) || (self && self->size()>materials->size()));
}
const std::vector<std::string> routing_keys{"filament_map_mode", "filament_map", "filament_volume_map", "filament_nozzle_map"};
constexpr auto ams_drying_limits_key = "filament_dev_ams_drying_ams_limitations";

DynamicPrintConfig active_config(const DynamicPrintConfig& global, const DynamicPrintConfig* plate) {
    DynamicPrintConfig effective = global;
    if (plate) {
        effective.apply(*plate);
        // Desktop get_real_filament_maps/get_real_filament_volume_maps treat
        // an explicitly empty plate vector as inheritance, preserving it on disk.
        for (const auto* key : {"filament_map", "filament_volume_map"})
            if (const auto* maps = plate->option<ConfigOptionInts>(key); maps && maps->values.empty() && global.option(key))
                effective.set_key_value(key, global.option(key)->clone());
        if (const auto* mode = plate->option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode"); mode && mode->value == fmmDefault)
            effective.set_key_value("filament_map_mode", global.option("filament_map_mode")->clone());
    }
    return effective;
}

// Desktop stores End layers as INT_MAX-1 in plate filament sequences even
// though those option definitions declare max 16 (PlateSettingsDialog.cpp:6-7),
// and never validates plate configs against that limit. Validate the rest.
// A plate's own spiral vase relies on per-object companion settings
// (PartPlate::set_vase_mode_related_object_config) that the global CLI-only
// spiral check cannot see; the GUI validates without it (validate(false)).
auto validate_effective(DynamicPrintConfig config, const DynamicPrintConfig* plate = nullptr) {
    for (const auto* key : {"first_layer_print_sequence", "other_layers_print_sequence", "other_layers_print_sequence_nums"}) config.erase(key);
    if (plate && plate->has("spiral_mode")) config.erase("spiral_mode");
    return config.validate(true);
}

void stage_plate_routing(const DynamicPrintConfig& global, DynamicPrintConfig& plate, const DynamicPrintConfig& requested, bool private_estimate = false) {
    // Desktop persists routing on the plate. Resolved preset variants are
    // private slice inputs, never nonstandard plate metadata.
    for (const auto& key : routing_keys) {
        const auto* value = requested.option(key);
        if (!value) throw std::runtime_error("Routing transaction is missing " + key);
        const auto* inherited = global.option(key);
        if (key == "filament_nozzle_map") {
            // An estimate's override is private, never serialized as plate metadata.
            if (private_estimate) { plate.set_key_value(key, value->clone()); continue; }
            // Only Custom nozzle grouping authors nozzle IDs. In every other mode
            // they are derived, so a request that merely carries a default or a
            // differently sized list is not an edit: the plate keeps inheriting
            // the project's IDs and nothing is serialized for it.
            const auto* requested_mode = requested.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
            if (requested_mode && requested_mode->value != fmmNozzleManual) continue;
            if (!inherited || *inherited != *value)
                throw std::runtime_error("Editing individual nozzle IDs on a plate is not supported by desktop project serialization; keep the imported IDs or choose Custom");
            continue;
        }
        if (!plate.has(key) && inherited && *inherited == *value) continue;
        if (key == "filament_volume_map") {
            const auto* flows = dynamic_cast<const ConfigOptionInts*>(value);
            if (!flows || std::any_of(flows->values.begin(), flows->values.end(), [](int flow) { return flow > 1; }))
                throw std::runtime_error("Desktop plate metadata currently reloads only Standard and High Flow overrides. Keep TPU/E3D routing inherited from the global setup; the project was not changed");
        }
        plate.set_key_value(key, value->clone());
    }
    // Upstream serializes map overrides only when a plate mode is present.
    if ((plate.has("filament_map") || plate.has("filament_volume_map")) && !plate.has("filament_map_mode"))
        plate.set_key_value("filament_map_mode", requested.option("filament_map_mode")->clone());

}

// The active plate's position in the plate list (0 for an empty list).
std::size_t active_index(const Document& document) {
    if (document.plates.empty()) return 0;
    return std::size_t(std::clamp(document.active_plate, 0, int(document.plates.size()) - 1));
}

// Routing edits apply to the active plate (desktop: the current plate's
// filament grouping). Every other plate is copied unchanged.
OwnedPlates editable_plates(const Document& document) {
    OwnedPlates staged(document.plates);
    if (staged.empty()) {
        auto plate = std::make_unique<PlateData>(); plate->plate_index = 0; plate->plate_name = "Plate 1";
        for (std::size_t o = 0; o < document.model->objects.size(); ++o)
            for (std::size_t i = 0; i < document.model->objects[o]->instances.size(); ++i)
                plate->objects_and_instances.emplace_back(static_cast<int>(o), static_cast<int>(i));
        staged.push_back(plate.release());
    }
    return staged;
}

// Older projects stored fewer AMS device columns. Project one new preset
// onto those columns without changing the saved settings of its neighbors.
std::unique_ptr<ConfigOption> legacy_filament_device_row(const std::string& key,
                                                        const ConfigOptionVectorBase& values,
                                                        std::size_t width) {
    if (width == values.size() || detail::legacy_device_width(key, values.size()) != width) return nullptr;
    if (key == ams_drying_limits_key) {
        const auto* types = dynamic_cast<const ConfigOptionStrings*>(&values);
        if (!types) return nullptr;
        std::vector<std::string> legacy;
        for (const auto& type : types->values)
            if (type == "0" || type == "1") legacy.push_back(type);
        if (legacy.size() > width) return nullptr;
        legacy.resize(width);
        return std::make_unique<ConfigOptionStrings>(std::move(legacy));
    }
    std::unique_ptr<ConfigOption> row(values.clone());
    static_cast<ConfigOptionVectorBase*>(row.get())->resize(width);
    return row;
}

// Match retained overrides to the original slot even when adjacent slots
// use the same preset and removing one shifts the others to the left.
void retain_unchanged_profile_values(const DynamicPrintConfig& previous, DynamicPrintConfig& next,
                                     int removed_filament, ProfileCatalog& catalog, const json& selection) {
    auto same = [&](const std::string& key) { return previous.option(key) && next.option(key) && *previous.option(key) == *next.option(key); };
    const bool same_printer = same("printer_settings_id"), same_process = same("print_settings_id");
    const bool same_materials = same("filament_settings_id");
    const auto* old_materials = previous.option<ConfigOptionStrings>("filament_settings_id");
    const auto* new_materials = next.option<ConfigOptionStrings>("filament_settings_id");
    const auto previous_widths = !same_materials && old_materials
        ? catalog.filament_device_widths(old_materials->values) : ProfileCatalog::DeviceRowWidths{};
    const auto next_widths = !same_materials && new_materials
        ? catalog.filament_device_widths(new_materials->values) : ProfileCatalog::DeviceRowWidths{};
    std::optional<DynamicPrintConfig> authored_defaults;
    const auto includes = [](const std::vector<std::string>& keys, const std::string& key) {
        return std::find(keys.begin(), keys.end(), key) != keys.end();
    };
    const bool same_printer_model = same("printer_model");
    const auto scope_unchanged = [&](const std::string& key) {
        // Desktop stores this list under a separate project key, but it
        // describes the chosen process preset, not a project-wide override.
        if (key == "print_compatible_printers") return same_process;
        if (key == "extruder_ams_count" || key == "has_filament_switcher" || key == "enable_filament_dynamic_map")
            return same_printer_model;
        if (includes(Preset::filament_options(), key)) return same_materials;
        if (includes(Preset::printer_options(), key)) return same_printer;
        if (includes(Preset::print_options(), key)) return same_process;
        return true; // Project-only values retain their scope across preset choices.
    };
    const std::set<std::string> structural{
        "printer_settings_id", "print_settings_id", "filament_settings_id", "filament_ids", "filament_self_index",
        "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "nozzle_volume_type",
        "default_nozzle_volume_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new", "extruder_nozzle_count",
        "extruder_nozzle_volume_type", "extruder_max_nozzle_count", "extruder_type", "nozzle_diameter",
        "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant", "filament_extruder_variant",
        // 2.9.1: the per-slot hotend lists belong with the counts above; the several-sizes mode and
        // each filament's size are part of the print setup too, so they come from the new setup.
        "extruder_nozzle_diameter", "extruder_nozzle_slot", "multi_nozzle_diameter_mode", "filament_diameter_map",
        "curr_bed_type"};
    auto row_map = [&](const std::string& id_key, const std::string& variant_key) {
        std::vector<int> result;
        const auto* old_ids = previous.option<ConfigOptionInts>(id_key); const auto* new_ids = next.option<ConfigOptionInts>(id_key);
        const auto* old_variants = previous.option<ConfigOptionStrings>(variant_key); const auto* new_variants = next.option<ConfigOptionStrings>(variant_key);
        if (!old_ids || !new_ids || !old_variants || !new_variants) return result;
        if (old_ids->size() != old_variants->size() || new_ids->size() != new_variants->size()) return result;
        for (std::size_t i = 0; i < new_ids->size(); ++i) {
            int match = -1;
            for (std::size_t j = 0; j < old_ids->size(); ++j)
                if (old_ids->values[j] == new_ids->values[i] && old_variants->values[j] == new_variants->values[i]) { match = static_cast<int>(j); break; }
            result.push_back(match);
        }
        return result;
    };
    const auto printer_rows = row_map("printer_extruder_id", "printer_extruder_variant");
    const auto process_rows = row_map("print_extruder_id", "print_extruder_variant");
    const auto* old_filaments = previous.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* new_filaments = next.option<ConfigOptionStrings>("filament_extruder_variant");
    // Keep imported options/absences that the selected preset does not emit,
    // including legacy project-only fields and omitted empty host options.
    for (const auto& key : previous.keys()) if (!next.has(key) && !structural.count(key) && scope_unchanged(key))
        next.set_key_value(key, previous.option(key)->clone());
    for (const auto& key : next.keys()) {
        // Legacy single-nozzle projects can omit this list while using implicit
        // Standard flow. Composed explicit counts need its supported-flow declaration.
        if (key == "extruder_variant_list") continue;
        if (!previous.has(key) && !structural.count(key) && scope_unchanged(key)) next.erase(key);
    }
    if (previous.has("extruder_nozzle_stats_new"))
        next.set_key_value("extruder_nozzle_stats_new", next.option("extruder_nozzle_stats")->clone());
    for (const auto& key : next.keys()) {
        if (structural.count(key) || !previous.has(key)) continue;
        const auto* source = previous.option(key);
        auto* target = next.option(key);
        if (same_printer && old_materials && new_materials && new_materials->size() > old_materials->size() &&
            (key == "flush_volumes_matrix" || key == "flush_volumes_vector")) {
            const auto* old_values = dynamic_cast<const ConfigOptionFloats*>(source);
            auto* values = dynamic_cast<ConfigOptionFloats*>(target);
            const auto old_count = old_materials->size(), new_count = new_materials->size();
            const auto nozzles = next.option<ConfigOptionFloats>("nozzle_diameter")->size();
            if (old_values && values && key == "flush_volumes_matrix" &&
                old_values->size() == nozzles * old_count * old_count && values->size() == nozzles * new_count * new_count) {
                for (std::size_t e = 0; e < nozzles; ++e)
                    for (std::size_t from = 0; from < std::min(old_count, new_count); ++from)
                        for (std::size_t to = 0; to < std::min(old_count, new_count); ++to)
                            values->values[(e * new_count + from) * new_count + to] = old_values->values[(e * old_count + from) * old_count + to];
            } else if (old_values && values && key == "flush_volumes_vector" && old_values->size() == 2 * old_count && values->size() == 2 * new_count) {
                std::copy_n(old_values->values.begin(), 2 * std::min(old_count, new_count), values->values.begin());
            }
            continue;
        }
        const std::vector<int>* rows = nullptr; std::size_t stride = 1;
        if (printer_options_with_variant_2.count(key)) { if (!same_printer) continue; rows = &printer_rows; stride = 2; }
        else if (printer_options_with_variant_1.count(key)) { if (!same_printer) continue; rows = &printer_rows; }
        else if (print_options_with_variant.count(key)) { if (!same_process) continue; rows = &process_rows; }
        if (rows) {
            auto* values = dynamic_cast<ConfigOptionVectorBase*>(target); const auto* old_values = dynamic_cast<const ConfigOptionVectorBase*>(source);
            if (!values || !old_values || values->size() != rows->size() * stride) continue;
            for (std::size_t i = 0; i < rows->size(); ++i) if ((*rows)[i] >= 0)
                for (std::size_t j = 0; j < stride; ++j) {
                    const auto old_index = static_cast<std::size_t>((*rows)[i]) * stride + j;
                    if (old_index < old_values->size()) values->set_at(source, i * stride + j, old_index);
                }
        } else if (includes(Preset::filament_options(), key)) {
            auto* values = dynamic_cast<ConfigOptionVectorBase*>(target); const auto* old_values = dynamic_cast<const ConfigOptionVectorBase*>(source);
            // Declared device-specific filament settings carry a fixed group
            // per material (for example AMS dryer variants). Preserve every
            // cell for unchanged material identities, not only scalar rows.
            if(filament_dev_options.count(key)&&values&&old_values&&old_materials&&new_materials&&old_materials->size()&&new_materials->size()) {
                const auto old_count = old_materials->size();
                const auto new_count = new_materials->size();
                if (same_materials) {
                    target->set(source);
                    continue;
                }
                const auto before = detail::device_row_offsets(previous_widths, key, old_count, old_values->size());
                const ConfigOptionVectorBase* composed_rows = values;
                // The resolved multi-material config keeps a single cell per
                // material. Use the authored preset rows when preserving a
                // project with full or legacy multi-cell device settings.
                const auto widths = next_widths.find(key);
                const bool explicit_override = selection.is_object() && selection.contains("overrides") &&
                                               selection.at("overrides").contains(key);
                if (old_values->size() > old_count && values->size() == new_count &&
                    widths != next_widths.end() && widths->second.size() == new_count &&
                    std::any_of(widths->second.begin(), widths->second.end(), [](std::size_t width) { return width > 1; }) &&
                    selection.is_object() && !explicit_override) {
                    if (!authored_defaults) {
                        auto presets = selection;
                        presets.erase("overrides");
                        authored_defaults = catalog.compose(presets, false).config;
                    }
                    if (const auto* authored = dynamic_cast<const ConfigOptionVectorBase*>(authored_defaults->option(key)))
                        composed_rows = authored;
                }
                const auto after = detail::device_row_offsets(next_widths, key, new_count, composed_rows->size());
                if (before.empty() || after.empty()) {
                    // A material-changing edit cannot safely redistribute an unknown table.
                    throw std::invalid_argument("Couldn't match the saved drying settings to each filament. Your project was kept.");
                }
                const auto previous_width = before[1];
                const auto catalog_widths = previous_widths.find(key);
                bool old_legacy = catalog_widths != previous_widths.end() && catalog_widths->second.size() == old_count;
                bool old_uniform = true;
                for (std::size_t slot = 0; slot < old_count; ++slot) {
                    const auto width = before[slot + 1] - before[slot];
                    old_uniform &= width == previous_width;
                    old_legacy = old_legacy && width == detail::legacy_device_width(key, catalog_widths->second[slot]);
                }
                std::unique_ptr<ConfigOption> merged(values->clone());
                auto* output = static_cast<ConfigOptionVectorBase*>(merged.get());
                output->clear();
                for (std::size_t slot = 0; slot < new_count; ++slot) {
                    const auto old = removed_filament > 0 && slot + 1 >= std::size_t(removed_filament) ? slot + 1 : slot;
                    const bool retained = old < old_count && old_materials->values[old] == new_materials->values[slot];
                    const auto begin = retained ? before[old] : after[slot];
                    const auto end = retained ? before[old + 1] : after[slot + 1];
                    if (end == begin) continue;
                    const ConfigOption* row_source = retained ? source : composed_rows;
                    std::unique_ptr<ConfigOption> row(row_source->clone());
                    auto* cells = static_cast<ConfigOptionVectorBase*>(row.get());
                    cells->set(row_source, begin, end - begin);
                    const auto width = end - begin;
                    const auto saved_width = old_legacy ? detail::legacy_device_width(key, width) : previous_width;
                    // Match Bambu's resolved one-cell representation for a
                    // compact project when the new authored preset has a full row.
                    if (!retained && old_uniform && previous_width == 1 && width > 1 && !explicit_override) {
                        cells->resize(1);
                    } else if (!retained && same_printer && (old_legacy || old_uniform) && width != saved_width) {
                        auto legacy = legacy_filament_device_row(key, *cells, saved_width);
                        if (legacy) row = std::move(legacy);
                    }
                    output->append(row.get());
                }
                next.set_key_value(key, merged.release());
                continue;
            }
            const auto* old_ids=previous.option<ConfigOptionInts>("filament_self_index");
            const auto* new_ids=next.option<ConfigOptionInts>("filament_self_index");
            if(filament_options_with_variant.count(key)&&values&&old_values&&old_materials&&new_materials&&old_ids&&new_ids&&old_filaments&&new_filaments&&
               values->size()==new_ids->size()&&old_values->size()==old_ids->size()&&new_filaments->size()==new_ids->size()&&old_filaments->size()==old_ids->size()) {
                for(std::size_t row=0;row<new_ids->size();++row) {
                    const int material=new_ids->values[row];if(material<1||std::size_t(material)>new_materials->size())throw std::runtime_error("Invalid retained material identity");
                    const int old_material=removed_filament>0&&material>=removed_filament?material+1:material;
                    if(old_material<1||std::size_t(old_material)>old_materials->size()||old_materials->values[old_material-1]!=new_materials->values[material-1])continue;
                    std::optional<std::size_t> match;
                    for(std::size_t old=0;old<old_ids->size();++old)if(old_ids->values[old]==old_material&&old_filaments->values[old]==new_filaments->values[row]){
                        if(match)throw std::runtime_error("Ambiguous retained material variant; project preserved");match=old;
                    }
                    if(match)values->set_at(source,row,*match);
                }
                continue;
            }
            if (!values || !old_values || !old_materials || !new_materials || old_values->size() != old_materials->size() || values->size() != new_materials->size()) {
                if (same_materials && source->type() == target->type()) target->set(source);
                continue;
            }
            for (std::size_t i = 0; i < values->size(); ++i) {
                const std::size_t old = removed_filament > 0 && i + 1 >= static_cast<std::size_t>(removed_filament) ? i + 1 : i;
                if (old >= old_values->size()) break;
                const bool same_variant = !filament_options_with_variant.count(key) ||
                    (old_filaments && new_filaments && old < old_filaments->size() && i < new_filaments->size() && old_filaments->values[old] == new_filaments->values[i]);
                if (old_materials->values[old] == new_materials->values[i] && same_variant) values->set_at(source, i, old);
            }
        } else if (scope_unchanged(key) && source->type() == target->type()) {
            if (source->is_vector() && static_cast<const ConfigOptionVectorBase*>(source)->size() != static_cast<ConfigOptionVectorBase*>(target)->size()) continue;
            target->set(source);
        }
    }
}

json completed_routing(Print& print, const GCodeProcessorResult& processed,
                       const DynamicPrintConfig& authoring, const DynamicPrintConfig& working,
                       const DynamicPrintConfig& slice_variants) {
    const auto* maps = authoring.option<ConfigOptionInts>("filament_map");
    const auto* flows = authoring.option<ConfigOptionInts>("filament_volume_map");
    const auto* nozzle_ids = authoring.option<ConfigOptionInts>("filament_nozzle_map");
    const auto* types = authoring.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto* variants = authoring.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* expanded_variants = slice_variants.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* owners = slice_variants.option<ConfigOptionInts>("filament_self_index");
    std::set<std::pair<int, std::string>> exact_variants;
    if (expanded_variants && owners) {
        for (std::size_t i = 0; i < owners->size(); ++i)
            exact_variants.emplace(owners->values[i], expanded_variants->values[i]);
    }
    const auto mode = authoring.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")->value;
    const bool manual = mode == fmmManual || mode == fmmNozzleManual;
    const auto group = print.get_layered_nozzle_group_result();
    if (!group || !processed.nozzle_group_result) throw std::runtime_error("Completed slice has no actual nozzle-group routing");
    const auto used = group->get_used_filaments();
    if (used.empty()) throw std::runtime_error("Completed routing has no used materials");
    std::set<unsigned int> used_set(used.begin(), used.end());
    std::map<unsigned int, std::set<std::tuple<int, int, int>>> actual;
    std::map<int, int> requested_groups;
    std::map<int, int> actual_groups;
    std::size_t checked = 0;
    auto verify = [&](unsigned int material, int layer) {
        if (material >= maps->size() || material >= variants->size()) throw std::runtime_error("Actual routing material is outside the project configuration");
        const auto nozzle = group->get_nozzle_for_filament(static_cast<int>(material), layer);
        if (!nozzle || nozzle->extruder_id < 0 || static_cast<std::size_t>(nozzle->extruder_id) >= types->size() || nozzle->group_id < 0)
            throw std::runtime_error("Actual used-layer nozzle routing is incomplete");
        if (manual && (nozzle->extruder_id + 1 != maps->values[material] || nozzle->volume_type != flows->values[material]))
            throw std::runtime_error("Custom filament routing was not honored by the completed layer plan; G-code was not committed");
        const auto required = get_extruder_variant_string(static_cast<ExtruderType>(types->values[nozzle->extruder_id]), nozzle->volume_type);
        const bool exact_variant = expanded_variants
            ? exact_variants.count({static_cast<int>(material + 1), required}) != 0
            : variants->values[material] == required;
        if (!exact_variant && authoring.opt_string("printer_model") == "Bambu Lab X2D") {
            const auto* materials = authoring.option<ConfigOptionStrings>("filament_type");
            const auto* seeds = working.option<ConfigOptionInts>("filament_map");
            const auto* seed_flows = working.option<ConfigOptionInts>("filament_volume_map");
            const auto side = [](int value) { return value == 1 ? "left (main)" : "right (auxiliary)"; };
            std::string message = "Filament " + std::to_string(material + 1);
            if (materials && material < materials->size()) message += " (" + materials->values[material] + ")";
            message += " has no saved profile for the " + std::string(side(nozzle->extruder_id + 1)) +
                       " hotend selected by Auto. Open Nozzle grouping > Custom";
            // Only suggest the seed when the retained variant really exists.
            // The user still reviews all assignments and applies the change.
            if (seeds && seed_flows && material < seeds->size() && material < seed_flows->size()) {
                const int seed = seeds->values[material];
                if ((seed == 1 || seed == 2) && static_cast<std::size_t>(seed) <= types->size() &&
                    seed != nozzle->extruder_id + 1) {
                    const auto name = get_extruder_variant_string(static_cast<ExtruderType>(types->values[seed - 1]),
                                                                  static_cast<NozzleVolumeType>(seed_flows->values[material]));
                    if (expanded_variants ? exact_variants.count({static_cast<int>(material + 1), name}) != 0
                                          : variants->values[material] == name)
                        message += " and review the " + std::string(side(seed)) + " hotend for this filament";
                }
            }
            throw std::runtime_error(message + ". Check the filament source for each hotend and slice again.");
        }
        if (!exact_variant)
            throw std::runtime_error("Automatic grouping selected a material variant not retained by this project. Choose Custom routing or review full variant support; G-code was not committed");
        if (mode == fmmNozzleManual) {
            const auto [it, inserted] = requested_groups.emplace(nozzle_ids->values[material], nozzle->group_id);
            if (!inserted && it->second != nozzle->group_id) throw std::runtime_error("Custom nozzle-group identity was not preserved across used layers");
            const auto [reverse, unique] = actual_groups.emplace(nozzle->group_id, nozzle_ids->values[material]);
            if (!unique && reverse->second != nozzle_ids->values[material]) throw std::runtime_error("Distinct custom nozzle-group identities were collapsed by the completed layer plan");
        }
        actual[material].emplace(nozzle->extruder_id + 1, static_cast<int>(nozzle->volume_type), nozzle->group_id);
        ++checked;
    };
    if (group->get_layer_count()) {
        for (std::size_t layer = 0; layer < group->get_layer_count(); ++layer)
            for (const auto material : group->get_used_filaments(static_cast<int>(layer))) verify(material, static_cast<int>(layer));
    } else for (const auto material : used) verify(material, -1);
    for (const auto material : used) if (!actual.count(material)) verify(material, -1);
    std::size_t extrusion_moves = 0;
    // Desktop's PA line test is all custom G-code (GCode.cpp writes the lines in
    // place of the model), so in that calibration its custom extrusions count.
    const bool custom_test = print.calib_params().mode == CalibMode::Calib_PA_Line;
    for (const auto& move : processed.moves)
        if (move.type == EMoveType::Extrude && (custom_test || (move.extrusion_role != erCustom && move.extrusion_role != erNone))) {
            if (!used_set.count(move.extruder_id) || !actual.count(move.extruder_id))
                throw std::runtime_error("Completed extrusion moves reference a material with no verified nozzle routing");
            ++extrusion_moves;
        }
    if (!extrusion_moves) throw std::runtime_error("Completed routing has no verified extrusion moves");
    // Match Print::wipe_tower's final config, per-side Fast multiplier and
    // float arithmetic. Bind the effective table to this plate for H2C's
    // physical hotend reassignment, which can change which pairs purge.
    const auto& applied = print.config();
    const auto count = applied.filament_colour.values.size();
    const auto sides = applied.nozzle_diameter.values.size();
    const auto& matrix = applied.flush_volumes_matrix.values;
    const auto& multipliers = applied.prime_volume_mode == pvmFast ? applied.flush_multiplier_fast : applied.flush_multiplier;
    std::vector<float> effective;
    if (count > 0 && count <= 32 && sides > 0 && sides <= 2 && matrix.size() == count * count * sides &&
        multipliers.size() == sides) {
        effective.reserve(matrix.size());
        for (std::size_t i = 0; i < matrix.size(); ++i) {
            const float volume = float(matrix[i]) * float(multipliers.get_at(i / (count * count)));
            if (!std::isfinite(volume) || volume < 0.f) { effective.clear(); break; }
            effective.push_back(volume);
        }
    }
    json flush_review = nullptr;
    if (!effective.empty()) {
        flush_review = {{"filaments", count}, {"sides", sides}, {"effective_mm3", effective}};
        if (group->is_support_dynamic_nozzle_map())
            flush_review["groups"] = processed.nozzle_change_sequence;
    }
    const auto peak_flush = [&]() -> json {
        const auto& materials = processed.filament_change_sequence;
        const auto& nozzles = processed.nozzle_change_sequence;
        if (materials.size() != nozzles.size() || materials.empty() || effective.empty()) return nullptr;
        float peak = 0.f;
        std::map<unsigned int, unsigned int> last;
        for (std::size_t i = 0; i < materials.size(); ++i) {
            const auto material = materials[i], nozzle = nozzles[i];
            if (material >= count || nozzle > unsigned(std::numeric_limits<int>::max())) return nullptr;
            auto [entry, first] = last.emplace(nozzle, material);
            if (first || entry->second == material) continue;
            const auto route = group->get_nozzle_from_id(int(nozzle));
            if (!route || route->extruder_id < 0 || std::size_t(route->extruder_id) >= sides) return nullptr;
            const auto cell = (std::size_t(route->extruder_id) * count + entry->second) * count + material;
            peak = std::max(peak, effective[cell]);
            entry->second = material;
        }
        return peak;
    }();
    json routes = json::array();
    bool differs = false;
    for (const auto& [material, nozzles] : actual) {
        json entries = json::array();
        for (const auto& [extruder, flow, group_id] : nozzles) {
            entries.push_back({{"logical_extruder", extruder}, {"volume_type", flow}, {"nozzle_group", group_id}});
            differs |= extruder != maps->values[material] || flow != flows->values[material];
        }
        routes.push_back({{"material", material + 1}, {"nozzles", entries}});
    }
    return {{"mode", ConfigOptionEnum<FilamentMapMode>(mode).serialize()}, {"scope", "active_plate"},
            {"authoring_filament_map", maps->values}, {"authoring_filament_volume_map", flows->values},
            {"working_filament_map", working.option<ConfigOptionInts>("filament_map")->values},
            {"working_filament_volume_map", working.option<ConfigOptionInts>("filament_volume_map")->values},
            {"completed", routes}, {"dynamic", group->is_support_dynamic_nozzle_map()},
            {"filament_sequence", processed.filament_change_sequence},
            {"peak_flush_mm3", peak_flush}, {"flush_review", std::move(flush_review)},
            {"layer_count", group->get_layer_count()}, {"checked_layer_assignments", checked},
            {"checked_extrusion_moves", extrusion_moves}, {"manual_assignments_verified", manual},
            {"differs_from_authoring_seeds", differs}, {"variant_scope", expanded_variants ? "verified authored material variants" : "retained material variants; full automatic variant authoring not yet available"}};
}

fs::path existing_auxiliary_directory(const Document& document) {
    if (document.auxiliaries.empty()) return {};
    // Model::get_auxiliary_file_temp_path() lazily creates backup directories
    // and mutates the authoring model. A read/export must never call it here.
    if (document.auxiliary_directory.empty())
        throw std::runtime_error("Project auxiliary files are missing; the project was not changed");
    const auto& source = document.auxiliary_directory;
    if (!fs::is_directory(fs::symlink_status(source)))
        throw std::runtime_error("Project auxiliary files are missing or linked; the project was not changed");
    return source;
}

void verify_existing_auxiliaries(const Document& document, const fs::path& source,
                                const std::function<void()>& checkpoint) {
    for (const auto& entry : document.auxiliaries.items()) {
        checkpoint();
        const auto separator = entry.key().find('/');
        if (separator == std::string::npos) throw std::runtime_error("Project auxiliary metadata is malformed");
        const fs::path relative = entry.key().substr(separator + 1);
        if (relative.empty() || relative.is_absolute() || relative.lexically_normal() != relative)
            throw std::runtime_error("Project auxiliary metadata contains an unsupported path");
        for (const auto& part : relative) if (part == "..") throw std::runtime_error("Project auxiliary metadata leaves its directory");
        const auto path = source / relative;
        if (!fs::is_regular_file(fs::symlink_status(path)) || fs::file_size(path) != entry.value().at("bytes").get<std::uint64_t>())
            throw std::runtime_error("Project auxiliary files are missing or changed; reopen the original project before exporting");
        std::ifstream input(path, std::ios::binary); if (!input) throw std::runtime_error("Project auxiliary files could not be read");
        std::array<unsigned char, 65536> bytes{}; mz_ulong crc = MZ_CRC32_INIT;
        while (input) { checkpoint(); input.read(reinterpret_cast<char*>(bytes.data()), bytes.size()); crc = mz_crc32(crc, bytes.data(), std::size_t(input.gcount())); }
        if (!input.eof() || crc != entry.value().at("crc32").get<mz_ulong>())
            throw std::runtime_error("Project auxiliary content changed after import; reopen the original project before exporting");
    }
}

// Auxiliary payloads are never modified in place, so each history/staged copy
// shares their blocks as APFS clones (copy-on-write, near instant). Anything
// that can't be cloned (another file system, special files) is copied.
void copy_auxiliary_tree(const fs::path& source, const fs::path& target) {
#if defined(__APPLE__)
    for (auto entry = fs::recursive_directory_iterator(source); entry != fs::recursive_directory_iterator(); ++entry) {
        const auto destination = target / fs::relative(entry->path(), source);
        if (!entry->is_symlink() && entry->is_directory()) { fs::create_directories(destination); continue; }
        if (!entry->is_symlink() && entry->is_regular_file() && !fs::exists(fs::symlink_status(destination)) &&
            clonefile(entry->path().c_str(), destination.c_str(), 0) == 0) continue;
        fs::copy(entry->path(), destination, fs::copy_options::recursive | fs::copy_options::overwrite_existing);
    }
#else
    fs::copy(source, target, fs::copy_options::recursive | fs::copy_options::overwrite_existing);
#endif
}

std::unique_ptr<Model> copy_document_model(const Document& document, fs::path* copied_auxiliary = nullptr) {
    auto copy = std::make_unique<Model>(*document.model);
    if (copied_auxiliary) copied_auxiliary->clear();
    // Upstream Model copies intentionally omit their temporary backup path.
    // Each history/staged model needs its own owned auxiliary files: sharing
    // that path would let one model's destructor delete another's payloads.
    if (!document.auxiliaries.empty()) {
        const fs::path source = existing_auxiliary_directory(document);
        if (!fs::is_directory(source)) throw std::runtime_error("Project auxiliary files are missing; duplicate/edit history was not changed");
        // get_backup_path's upstream default contains seconds + Model ID. A
        // same-ID history copy created in that second could erase the source.
        // Reserve a fresh owned directory before asking for its auxiliary path.
        static std::atomic<std::uint64_t> sequence{0};
        const auto parent = fs::path(temporary_dir()) / "studio-model-snapshots";
        fs::create_directories(parent);
        fs::path reserved;
        do {
            reserved = parent / (std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "-" +
                                 std::to_string(sequence.fetch_add(1)));
        } while (!fs::create_directory(reserved));
        copy->set_backup_path(reserved.string());
        const fs::path target = reserved / "Auxiliaries";
        fs::create_directories(target);
        copy_auxiliary_tree(source, target);
        if (copied_auxiliary) *copied_auxiliary = target;
    }
    return copy;
}

void reset_single_plate(Document& d) {
    release_PlateData_list(d.plates);
    auto* plate = new PlateData;
    plate->plate_index = 0;
    plate->plate_name = "Plate 1";
    for (std::size_t o = 0; o < d.model->objects.size(); ++o)
        for (std::size_t i = 0; i < d.model->objects[o]->instances.size(); ++i)
            plate->objects_and_instances.emplace_back(int(o), int(i));
    d.plates.push_back(plate);
}

// Reject unknown package parts explicitly: the pinned importer otherwise skips
// these silently. Derived G-code/thumbnail parts are recognized but invalidated.
constexpr char ams_slot_member[] = "Metadata/mapped_ams_slots.json";

json inspect_package(const std::string& path, bool strict = true,
                     std::optional<std::string>* saved_ams_slots = nullptr) {
    mz_zip_archive zip{};
    if (!open_zip_reader(&zip, path)) throw std::runtime_error("Malformed or unreadable 3MF ZIP");
    struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&zip};
    const std::set<std::string> known = {
        "[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model", "3D/_rels/3dmodel.model.rels",
        "Metadata/project_settings.config", "Metadata/model_settings.config", "Metadata/_rels/model_settings.config.rels",
        "Metadata/slice_info.config", "Metadata/filament_sequence.json", "Metadata/assembly_tree.json",
        "Metadata/assembly_step.json", "Metadata/assembly_model.json", "Metadata/layer_heights_profile.txt",
        "Metadata/layer_config_ranges.xml", "Metadata/brim_ear_points.txt", "Metadata/custom_gcode_per_layer.xml",
        "Metadata/cut_information.xml", ams_slot_member};
    json derived = json::array(), auxiliaries = json::object(), parts = json::array(), dropped = json::array();
    std::set<std::string> unique_names;
    std::uint64_t uncompressed = 0;
    const auto count = mz_zip_reader_get_num_files(&zip);
    if (count > 10000) throw std::runtime_error("3MF contains too many archive entries");
    for (mz_uint i = 0; i < count; ++i) {
        mz_zip_archive_file_stat stat{};
        if (!mz_zip_reader_file_stat(&zip, i, &stat)) throw std::runtime_error("Invalid 3MF archive directory");
        std::string name(stat.m_filename);
        std::replace(name.begin(), name.end(), '\\', '/');
        fs::path part(name);
        if (part.is_absolute() || name.find("../") != std::string::npos || name.find(':') != std::string::npos)
            throw std::runtime_error("Unsafe 3MF archive path");
        constexpr mz_uint64 expanded_limit = 1024ULL * 1024 * 1024;
        if (stat.m_uncomp_size > expanded_limit - uncompressed)
            throw std::runtime_error("3MF exceeds 1 GiB expanded document limit");
        uncompressed += stat.m_uncomp_size;
        if (stat.m_is_directory) continue;
        std::string folded=name;std::transform(folded.begin(),folded.end(),folded.begin(),[](unsigned char c){return char(std::tolower(c));});
        if(!unique_names.insert(folded).second)throw std::runtime_error("3MF contains ambiguous duplicate archive paths");
        parts.push_back(name);
        const auto ext = part.extension().string();
        const bool model_part = name.rfind("3D/Objects/", 0) == 0 && (ext == ".model" || ext == ".rels");
        const bool preset = name.rfind("Metadata/process_settings_",0)==0 || name.rfind("Metadata/machine_settings_",0)==0 ||
                            name.rfind("Metadata/filament_settings_",0)==0 || name.rfind("Metadata/print_setting_",0)==0;
        const bool auxiliary = name.rfind("Auxiliaries/",0)==0;
        const bool cached = name.rfind("Metadata/",0)==0 && (ext==".gcode" || ext==".png" || name.rfind("Metadata/plate_",0)==0);
        // A newer Bambu Studio keeps the SVG behind an embossed shape so it can
        // be edited again. The shape itself is in the model; only the editable
        // source is left out (and the open says so).
        std::string lower_ext = ext; std::transform(lower_ext.begin(), lower_ext.end(), lower_ext.begin(), [](unsigned char c) { return char(std::tolower(c)); });
        if (name.rfind("3D/", 0) == 0 && lower_ext == ".svg") { dropped.push_back(name); continue; }
        if (strict && !known.count(name) && !model_part && !preset && !auxiliary && !cached)
            throw std::runtime_error("Unsupported 3MF package part (not discarded): " + name);
        if (name == ams_slot_member && saved_ams_slots) {
            if (stat.m_uncomp_size > 1024 * 1024)
                throw std::runtime_error("The saved AMS slot map is too large to open.");
            std::string bytes(std::size_t(stat.m_uncomp_size), '\0');
            if (!mz_zip_reader_extract_to_mem(&zip, i, bytes.data(), bytes.size(), 0))
                throw std::runtime_error("The saved AMS slot map could not be read.");
            const auto map = json::parse(bytes, [](int depth, json::parse_event_t, json&) {
                if (depth > 32) throw std::runtime_error("The saved AMS slot map is too deeply nested.");
                return true;
            }, false);
            if (!map.is_object() || !map.contains("slots") || !map.at("slots").is_array())
                throw std::runtime_error("The saved AMS slot map is incomplete.");
            *saved_ams_slots = std::move(bytes);
        }
        if (cached) derived.push_back(name);
        if (auxiliary) auxiliaries[name]={{"crc32",stat.m_crc32},{"bytes",stat.m_uncomp_size}};
    }
    return {{"derived",derived},{"auxiliaries",auxiliaries},{"parts",parts},{"dropped",dropped}};
}

bool dense_mesh_memory_available() {
#if defined(__APPLE__)
    constexpr std::uint64_t GiB = 1024ull * 1024 * 1024;
    std::uint64_t physical = 0;
    std::size_t length = sizeof(physical);
    if (::sysctlbyname("hw.memsize", &physical, &length, nullptr, 0) || physical < 7 * GiB) return false;
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    return os_proc_available_memory() >= 2 * GiB;
#else
    return true;
#endif
#else
    return false;
#endif
}

void count_indexed_geometry(detail::IndexedMeshBudget& budget, const Model& model) {
    for (const auto* object : model.objects) {
        for (const auto* volume : object->volumes) {
            const auto& mesh = volume->mesh().its;
            budget.add_faces(mesh.indices.size(), object->instances.size());
            budget.add_storage(mesh.indices.capacity(), sizeof(mesh.indices.front()));
            budget.add_storage(mesh.vertices.capacity(), sizeof(mesh.vertices.front()));
            for (const auto* annotation : {&volume->supported_facets, &volume->seam_facets,
                                           &volume->mmu_segmentation_facets, &volume->fuzzy_skin_facets}) {
                const auto& data = annotation->get_data();
                budget.add_storage(data.first.capacity(), sizeof(data.first.front()));
                const auto bits = data.second.capacity();
                budget.add_storage(bits / 8 + (bits % 8 != 0), 1);
            }
        }
    }
}

void validate_geometry_budget(const Model& model, const Model* incoming = nullptr) {
    detail::IndexedMeshBudget budget;
    count_indexed_geometry(budget, model);
    if (incoming) count_indexed_geometry(budget, *incoming);
    if (budget.faces > detail::max_source_triangles) budget.validate(dense_mesh_memory_available());
}

void validate_model(const Model& model) {
    if (model.objects.empty()) throw std::runtime_error("Document has no model objects");
    validate_geometry_budget(model);
    for (const auto* object : model.objects) {
        if (object->volumes.empty() || object->instances.empty()) throw std::runtime_error("Object has no volumes or instances");
        for (const auto* volume : object->volumes) {
            const auto& mesh = volume->mesh().its;
            if (mesh.indices.empty()) throw std::runtime_error("Document contains an empty volume");
            for (const auto& vertex : mesh.vertices) if (!vertex.allFinite()) throw std::runtime_error("Non-finite mesh vertex");
            if (!volume->get_matrix().matrix().allFinite()) throw std::runtime_error("Non-finite volume transform");
        }
        for (const auto* instance : object->instances)
            if (!instance->get_matrix().matrix().allFinite()) throw std::runtime_error("Non-finite instance transform");
    }
}

// Match the pinned Bambu 3MF reader (bbs_3mf.cpp:2410-2430) before a
// newly imported mesh becomes document state. A sole volume's translation is
// carried by each instance; its rotation/scale and every world vertex stay
// unchanged. Existing project objects are never rewritten by this adapter.
void canonicalize_new_single_volume_origin(ModelObject& object) {
    if (object.volumes.size() != 1 || object.instances.empty()) return;
    auto* volume = object.volumes.front();
    const auto transform = volume->get_transformation();
    const auto& first = object.instances.front()->get_transformation();
    if ((first * transform).get_offset().isApprox(first.get_offset())) return;
    // A part without its own assembly transform inherits its editable one.
    // Preserve that separate assembly-space placement before moving the bed
    // translation into each instance. Existing explicit assembly poses stay exact.
    if (!volume->is_assemble_initialized() &&
        std::any_of(object.instances.begin(), object.instances.end(),
                    [](ModelInstance* instance) { return instance->is_assemble_initialized(); }))
        volume->set_assemble_transformation(transform);
    for (auto* instance : object.instances)
        instance->set_offset((instance->get_transformation() * transform).get_offset());
    volume->set_offset(Vec3d::Zero());
    object.invalidate_bounding_box();
}

void canonicalize_new_single_volume_origins(Model& model) {
    for (auto* object : model.objects) canonicalize_new_single_volume_origin(*object);
}

// New geometry goes to the active plate (desktop: the current plate). Preserve
// every existing plate or reject; never collapse a project to make an append
// appear successful. A genuinely empty document may create its first plate.
void validate_append_destination(const Document& document) {
    if (document.plates.empty() && document.model->objects.empty()) return;
    if (document.plates.empty())
        throw std::runtime_error("Import model needs a destination plate; the current project is unchanged.");
    const auto* plate = document.plates[active_index(document)];
    if (!plate || plate->plate_index < 0)
        throw std::runtime_error("Import model needs a valid destination plate; the current project is unchanged.");
    if (plate->locked)
        throw std::runtime_error("The destination plate is locked. Unlock it or choose another plate before adding a model.");
    std::set<std::pair<int, int>> members;
    std::set<int> indices;
    const auto& objects = document.model->objects;
    for (const auto* candidate : document.plates) {
        if (!candidate || candidate->plate_index < 0 || !indices.insert(candidate->plate_index).second)
            throw std::runtime_error("Import model needs unambiguous plate identities; the current project is unchanged.");
        for (const auto& member : candidate->objects_and_instances) {
            if (member.first < 0 || std::size_t(member.first) >= objects.size() || member.second < 0 ||
                std::size_t(member.second) >= objects[member.first]->instances.size() || !members.insert(member).second)
                throw std::runtime_error("Import model needs unambiguous object/instance plate membership; the current project is unchanged.");
        }
    }
    std::size_t instances = 0;
    for (const auto* object : objects) instances += object->instances.size();
    if (members.size() != instances)
        throw std::runtime_error("Import model needs a plate assignment for every instance; the current project is unchanged.");
}

// These fields are derived from the old geometry. The pinned exporter writes
// cached images and their references even when is_sliced_valid is false. Keep
// authoring state (name, lock, membership, config) and project auxiliary files.
void invalidate_plate_artifacts(PlateData& plate) {
    plate.obj_inst_map.clear();
    plate.is_sliced_valid = false;
    plate.gcode_file.clear(); plate.gcode_file_md5.clear();
    plate.thumbnail_file.clear(); plate.no_light_thumbnail_file.clear();
    plate.top_file.clear(); plate.pick_file.clear(); plate.pattern_bbox_file.clear();
    plate.plate_thumbnail.reset();
    plate.gcode_prediction.clear(); plate.gcode_weight.clear(); plate.first_layer_time.clear();
    plate.slice_filaments_info.clear(); plate.mixed_filaments_info.clear(); plate.skipped_objects.clear();
    plate.layer_filaments.clear(); plate.filament_change_sequence.clear(); plate.nozzle_change_sequence.clear();
    plate.optimal_assignment.clear(); plate.pause_printing.clear(); plate.nozzle_group_result.reset();
    plate.filament_maps.clear(); plate.limit_filament_maps.clear(); plate.nozzles_info.clear(); plate.warnings.clear();
    plate.is_support_used = false; plate.toolpath_outside = false; plate.is_label_object_enabled = false;
    plate.support_material_on_wipe_tower = false; plate.timelapse_warning_code = 0;
}

// Count before cloning the current document. A separately valid import must
// not push the combined document past the same production triangle ceiling.
void validate_combined_triangle_budget(const Model& current, const Model& incoming) {
    validate_geometry_budget(current, &incoming);
}

void restore_plate_membership(Document& document,const std::string& path,bool legacy_single_extruder);

// Validate decoded member names at every depth before the upstream loader can
// collapse them. Keep raw value text separately: a JSON DOM cannot preserve
// large integer/decimal lexemes, and unknown rows are not engine configuration.
using RawProjectRows = std::map<std::string, std::string>;
RawProjectRows unique_project_rows(const std::string& text) {
    if(text.size()>64*1024*1024)throw std::runtime_error("Project settings exceed the supported metadata size");
    std::vector<std::set<std::string>> members;
    const auto parsed=json::parse(text,[&](int, json::parse_event_t event,json& value){
        if(event==json::parse_event_t::object_start)members.emplace_back();
        else if(event==json::parse_event_t::key){if(members.empty()||!members.back().insert(value.get<std::string>()).second)throw std::runtime_error("Project settings contain duplicate JSON object members; previous document preserved");}
        else if(event==json::parse_event_t::object_end)members.pop_back();
        return true;
    });
    if(!parsed.is_object())throw std::runtime_error("Project settings must be an object");
    std::size_t i=0;const auto space=[&]{while(i<text.size()&&std::isspace(static_cast<unsigned char>(text[i])))++i;};
    const auto quoted=[&]{if(text.at(i)!='"')throw std::runtime_error("Invalid project settings member");++i;while(i<text.size()){if(text[i]=='\\'){i+=2;continue;}if(text[i++]=='"')return;}throw std::runtime_error("Unterminated project settings string");};
    RawProjectRows result;space();++i;space();
    while(i<text.size()&&text[i]!='}'){
        const auto key_begin=i;quoted();const auto key=json::parse(text.substr(key_begin,i-key_begin)).get<std::string>();space();if(text.at(i++)!=':')throw std::runtime_error("Invalid project settings separator");space();const auto begin=i;
        int nesting=0;while(i<text.size()){
            const char c=text[i];if(c=='"'){quoted();continue;}
            if(c=='['||c=='{'){++nesting;++i;continue;}
            if(c==']'||c=='}'){if(nesting==0)break;--nesting;++i;continue;}
            if(c==','&&nesting==0)break;++i;
        }
        auto end=i;while(end>begin&&std::isspace(static_cast<unsigned char>(text[end-1])))--end;
        if(!result.emplace(key,text.substr(begin,end-begin)).second)throw std::runtime_error("Duplicate project settings member");space();if(text.at(i)==','){++i;space();}else break;
    }
    return result;
}
RawProjectRows read_project_rows(const std::string& path) {
    mz_zip_archive reader{};if(!open_zip_reader(&reader,path))throw std::runtime_error("Malformed or unreadable 3MF ZIP");
    struct Close {mz_zip_archive* zip;~Close(){close_zip_reader(zip);}} close{&reader};
    std::optional<std::string> settings;
    for(mz_uint i=0;i<mz_zip_reader_get_num_files(&reader);++i){mz_zip_archive_file_stat stat{};if(!mz_zip_reader_file_stat(&reader,i,&stat))throw std::runtime_error("Cannot inspect project settings");
        if(std::string(stat.m_filename)!="Metadata/project_settings.config")continue;
        if(settings||stat.m_uncomp_size>64*1024*1024)throw std::runtime_error("Project has duplicate or oversized settings entries");
        settings=std::string(std::size_t(stat.m_uncomp_size),'\0');if(!mz_zip_reader_extract_to_mem(&reader,i,settings->data(),settings->size(),0))throw std::runtime_error("Cannot read project settings");
    }
    if (!settings) return {};
    try { return unique_project_rows(*settings); }
    catch (const json::exception&) { throw ImportSettingsError("The 3MF project settings contain invalid JSON."); }
    catch (const std::runtime_error& error) { throw ImportSettingsError(error.what()); }
}
void preserve_project_metadata(const Document& document,const fs::path& path) {
    const auto opaque=document.provenance.value("opaque_project_rows",json::object());
    if (opaque.empty() && !document.saved_ams_slots) return;
    if(!opaque.is_object())throw std::runtime_error("Invalid opaque authoring metadata");
    const auto rewritten=fs::path(path.string()+".opaque");if(fs::exists(rewritten)||fs::is_symlink(rewritten))throw std::runtime_error("Opaque metadata staging already exists");
    struct Cleanup{fs::path p;~Cleanup(){std::error_code ignored;fs::remove(p,ignored);}} cleanup{rewritten};
    mz_zip_archive reader{},writer{};if(!open_zip_reader(&reader,path.string()))throw std::runtime_error("Cannot read staged project");bool reading=true,writing=false;
    try{
        if(!mz_zip_writer_init_file_v2(&writer,rewritten.c_str(),0,MZ_ZIP_FLAG_WRITE_ZIP64))throw std::runtime_error("Cannot stage opaque authoring metadata");writing=true;std::size_t settings_count=0;
        for(mz_uint i=0;i<mz_zip_reader_get_num_files(&reader);++i){mz_zip_archive_file_stat stat{};if(!mz_zip_reader_file_stat(&reader,i,&stat))throw std::runtime_error("Cannot inspect staged project");
            bool copied=false;if(std::string(stat.m_filename)=="Metadata/project_settings.config"){
                if(++settings_count!=1||stat.m_uncomp_size>64*1024*1024)throw std::runtime_error("Invalid staged project settings");
                std::string text(std::size_t(stat.m_uncomp_size),'\0');if(!mz_zip_reader_extract_to_mem(&reader,i,text.data(),text.size(),0))throw std::runtime_error("Cannot read staged settings");auto rows=unique_project_rows(text);std::string additions;
                for(const auto& item:opaque.items()){
                    if(!item.value().is_string()||document.config.has(item.key()))throw std::runtime_error("Opaque producer row collides with a known authored setting; export refused");
                    const auto value=item.value().get<std::string>();unique_project_rows("{"+json(item.key()).dump()+":"+value+"}");
                    const auto found=rows.find(item.key());if(found!=rows.end()){if(found->second!=value)throw std::runtime_error("Exporter changed an opaque producer row; export refused");continue;}
                    if(!rows.empty()||!additions.empty())additions+=",";additions+=json(item.key()).dump()+":"+value;
                }
                const auto end=text.find_last_not_of(" \t\r\n");if(end==std::string::npos||text[end]!='}')throw std::runtime_error("Invalid staged settings object");text.insert(end,additions);rows=unique_project_rows(text);
                for(const auto& item:opaque.items())if(rows.at(item.key())!=item.value().get<std::string>())throw std::runtime_error("Opaque producer row was not preserved exactly");
                copied=mz_zip_writer_add_mem(&writer,stat.m_filename,text.data(),text.size(),MZ_DEFAULT_COMPRESSION);
            }else copied=mz_zip_writer_add_from_zip_reader(&writer,&reader,i);
            if(!copied)throw std::runtime_error("Cannot preserve staged project entry");
        }
        if (document.saved_ams_slots) {
            const auto& bytes = *document.saved_ams_slots;
            if (mz_zip_reader_locate_file(&reader, ams_slot_member, nullptr, 0) >= 0 ||
                !mz_zip_writer_add_mem(&writer, ams_slot_member, bytes.data(), bytes.size(), MZ_DEFAULT_COMPRESSION))
                throw std::runtime_error("Could not preserve the saved AMS slot map.");
        }
        if(settings_count!=1||!mz_zip_writer_finalize_archive(&writer))throw std::runtime_error("Cannot finalize opaque authoring metadata");const bool closed=mz_zip_writer_end(&writer);writing=false;if(!closed)throw std::runtime_error("Cannot close opaque metadata");if(!close_zip_reader(&reader))throw std::runtime_error("Cannot close staged project");reading=false;fs::rename(rewritten,path);
    }catch(...){if(writing)mz_zip_writer_end(&writer);if(reading)close_zip_reader(&reader);throw;}
}

// Support only this observed declared alias. Validate before any import so
// malformed or ambiguous input cannot replace the current document.
std::optional<std::string> preflight_supported_speed_alias(RawProjectRows& rows, const ConfigDef& definitions) {
    const std::string alias="perimeter_feed_rate", canonical="inner_wall_speed";
    const auto found=rows.find(alias); if(found==rows.end()) return std::nullopt;
    std::vector<std::string> targets;
    for (const auto& entry:definitions.options)
        if (std::find(entry.second.aliases.begin(),entry.second.aliases.end(),alias)!=entry.second.aliases.end()) targets.push_back(entry.first);
    const auto* target=definitions.get(canonical);
    if (targets.size()!=1 || targets.front()!=canonical || definitions.get(alias) || !target || target->type!=coFloats || !target->nullable || rows.count(canonical))
        throw std::runtime_error("Ambiguous legacy speed setting; previous project preserved");
    for (const auto& other:target->aliases)
        if (other!=alias && rows.count(other)) throw std::runtime_error("Multiple aliases for a speed setting; previous project preserved");
    const auto value=json::parse(found->second); std::vector<std::string> tokens;
    if (value.is_string()) {
        const auto text=value.get<std::string>();std::size_t start=0;
        for (;;) { const auto end=text.find(',',start);tokens.push_back(text.substr(start,end==std::string::npos?end:end-start));if(end==std::string::npos)break;start=end+1; }
    } else if (value.is_array()) {
        for (const auto& element:value) {
            if (!element.is_string()) throw std::runtime_error("Invalid legacy speed array; previous project preserved");
            auto token=element.get<std::string>();
            if(token.find(',')!=std::string::npos)throw std::runtime_error("Ambiguous legacy speed element; previous project preserved");
            tokens.push_back(std::move(token));
        }
    } else throw std::runtime_error("Invalid legacy speed shape; previous project preserved");
    if(tokens.empty())throw std::runtime_error("Empty legacy speed setting; previous project preserved");
    for (auto& token:tokens) {
        const auto first=token.find_first_not_of(" \t\r\n");const auto last=token.find_last_not_of(" \t\r\n");
        if(first==std::string::npos)throw std::runtime_error("Empty legacy speed value; previous project preserved");
        token=token.substr(first,last-first+1);
        if(token=="nil")continue; // Exact spelling used by nullable upstream vectors.
        std::istringstream input(token);input.imbue(std::locale::classic());double number=0;
        if(!(input>>number))throw std::runtime_error("Invalid legacy speed value; previous project preserved");
        input>>std::ws;
        if(!input.eof() || !std::isfinite(number) || number<target->min || number>target->max)
            throw std::runtime_error("Invalid legacy speed value; previous project preserved");
    }
    std::string serialized;
    for(size_t i=0;i<tokens.size();++i){if(i)serialized+=",";serialized+=tokens[i];}
    const auto raw=found->second;rows.erase(found);rows.emplace(canonical,raw);
    return serialized;
}

// Older Bambu archives store one prime volume for the project. The desktop
// parser aliases that row to today's per-material option. Canonicalize its
// single value before conformance or export can replace the authored volume.
std::vector<double> legacy_prime_volume(const RawProjectRows& rows, const ConfigDef& definitions) {
    const auto prime = rows.find("prime_volume"), wiping = rows.find("wiping_volume");
    if (prime == rows.end() && wiping == rows.end()) return {};
    if (prime != rows.end() && wiping != rows.end())
        throw ImportSettingsError("Project contains conflicting legacy prime volume settings; previous project preserved.");
    const auto alias = prime != rows.end() ? prime : wiping;
    const char* target = "filament_prime_volume";
    const auto* definition = definitions.get(target);
    const auto invalid = [] {
        return ImportSettingsError("Project contains an invalid saved prime volume; previous project preserved.");
    };
    // Old automatic saves could retain the alias alongside an edited modern
    // row. Use the modern row verbatim when both are present.
    const auto explicit_row = rows.find(target);
    const auto authored = json::parse((explicit_row != rows.end() ? explicit_row : alias)->second);
    std::vector<double> parsed;
    const auto parse_cell = [&](const std::string& cell) {
        std::istringstream input(cell);
        input.imbue(std::locale::classic());
        double value;
        if (!(input >> value)) throw invalid();
        input >> std::ws;
        if (!input.eof() || !std::isfinite(value) || !definition || value < definition->min || value > definition->max ||
            parsed.size() >= std::size_t(EnforcerBlockerType::ExtruderMax)) throw invalid();
        parsed.push_back(value);
    };
    if (authored.is_array()) {
        for (const auto& cell : authored) {
            if (!cell.is_string()) throw invalid();
            parse_cell(cell.get_ref<const std::string&>());
        }
    } else if (authored.is_string()) {
        const auto& cells = authored.get_ref<const std::string&>();
        for (std::size_t start = 0;;) {
            const auto end = cells.find(',', start);
            parse_cell(cells.substr(start, end == std::string::npos ? end : end - start));
            if (end == std::string::npos) break;
            start = end + 1;
        }
    } else throw invalid();
    if (parsed.empty()) throw invalid();
    return parsed;
}

void migrate_legacy_prime_volume(RawProjectRows& rows, DynamicPrintConfig& config,
                                 ConfigSubstitutionContext& substitutions, std::vector<double> parsed) {
    if (parsed.empty()) return;
    const auto alias = rows.find(rows.count("prime_volume") ? "prime_volume" : "wiping_volume");
    const auto* materials = config.option<ConfigOptionStrings>("filament_type");
    auto* values = config.option<ConfigOptionFloats>("filament_prime_volume");
    if (!materials || materials->size() == 0 || materials->size() > std::size_t(EnforcerBlockerType::ExtruderMax) || !values)
        throw ImportSettingsError("Project contains an invalid saved prime volume; previous project preserved.");
    if (parsed.size() == 1 && !rows.count("filament_prime_volume")) parsed.resize(materials->size(), parsed.front());
    if (parsed.size() != materials->size())
        throw ImportSettingsError("Project prime volumes do not match its filaments; previous project preserved.");
    values->values = std::move(parsed);
    auto& unknown = substitutions.unrecogized_keys;
    unknown.erase(std::remove(unknown.begin(), unknown.end(), alias->first), unknown.end());
    rows.erase(alias);
}

std::size_t filament_count(const DynamicPrintConfig& config);
constexpr auto singleton_filament_metadata = "PolyformSingletonFilamentsV1";

std::string part_guid_digest(const ModelVolume& part) {
    Digest digest;
    digest.add(part.part_guid());
    return digest.finish();
}

// Desktop's reader erases the volume's extruder setting when an object has
// just one volume. Store the effective slot in the standard object setting
// for interoperability, and bind the two authored scopes to the saved part.
void store_singleton_filaments(Model& model, const DynamicPrintConfig& config) {
    json records = json::array();
    const auto count = filament_count(config);
    for (std::size_t index = 0; index < model.objects.size(); ++index) {
        auto* object = model.objects[index];
        if (object->volumes.size() != 1) continue;
        auto& part = *object->volumes.front();
        if (!part.is_model_part() || !part.config.has("extruder")) continue;
        const int slot = part.config.opt_int("extruder");
        if (slot == 0) continue;
        const int parent = object->config.has("extruder") ? object->config.opt_int("extruder") : 1;
        if (slot < 0 || std::size_t(slot) > count || parent < 0 || std::size_t(parent) > count)
            throw std::runtime_error("A single-part object refers to a missing project filament");
        part.ensure_part_guid();
        records.push_back({index, part_guid_digest(part), parent, slot});
        object->config.set_key_value("extruder", new ConfigOptionInt(slot));
    }
    if (records.empty()) return;
    // Model copies share ModelInfo. Keep the archive-only state out of the
    // live document, history and the source model's existing metadata.
    model.model_info = model.model_info ? std::make_shared<ModelInfo>(*model.model_info) : std::make_shared<ModelInfo>();
    model.model_info->metadata_items[singleton_filament_metadata] = records.dump();
}

void restore_singleton_filaments(Document& document) {
    if (!document.model->model_info) return;
    auto& metadata = document.model->model_info->metadata_items;
    const auto saved = metadata.find(singleton_filament_metadata);
    if (saved == metadata.end()) return;
    const auto invalid = [] { return std::runtime_error("Project contains invalid single-part filament metadata"); };
    if (saved->second.size() > 2 * 1024 * 1024) throw invalid();
    const auto records = json::parse(saved->second, nullptr, false);
    if (!records.is_array()) throw invalid();
    auto& objects = document.model->objects;
    const auto count = filament_count(document.config);
    std::set<std::size_t> indices;
    bool stale = false;
    for (const auto& record : records) {
        if (!record.is_array() || record.size() != 4 || !record[0].is_number_unsigned() ||
            !record[1].is_string() || !record[2].is_number_unsigned() || !record[3].is_number_unsigned())
            throw invalid();
        const auto index = record[0].get<std::size_t>();
        const auto& guid = record[1].get_ref<const std::string&>();
        const auto parent = record[2].get<std::uint64_t>(), slot = record[3].get<std::uint64_t>();
        if (guid.size() != 64 || guid.find_first_not_of("0123456789abcdef") != std::string::npos ||
            !slot || parent > std::numeric_limits<int>::max() || slot > std::numeric_limits<int>::max() ||
            !indices.insert(index).second)
            throw invalid();
        // A desktop editor can preserve custom root metadata as it updates or
        // removes the bound part. Leave the newer standard assignment intact.
        if (index >= objects.size() || parent > count || slot > count ||
            objects[index]->volumes.size() != 1 || !objects[index]->volumes.front()->is_model_part() ||
            objects[index]->volumes.front()->part_guid().empty() ||
            part_guid_digest(*objects[index]->volumes.front()) != guid ||
            !objects[index]->config.has("extruder") || objects[index]->config.opt_int("extruder") != int(slot)) {
            stale = true;
            continue;
        }
        objects[index]->config.set_key_value("extruder", new ConfigOptionInt(int(parent)));
        objects[index]->volumes.front()->config.set_key_value("extruder", new ConfigOptionInt(int(slot)));
    }
    metadata.erase(saved);
    if (stale) document.warnings.push_back({{"message", "Some single-part filament overrides no longer match this project. The current object filaments were kept."}});
}

std::unique_ptr<Document> read_project(const std::string& path) {
    auto producer_rows = read_project_rows(path);
    auto d = std::make_unique<Document>();
    auto prime_values = legacy_prime_volume(producer_rows, *d->config.def());
    std::optional<std::string> alias_value;
    try { alias_value = preflight_supported_speed_alias(producer_rows, *d->config.def()); }
    catch (const std::runtime_error& error) { throw ImportSettingsError(error.what()); }
    // The upstream loader ignores object-valued config entries. Reject an
    // object under a known option (or alias) before it can become a default.
    for (const auto& [key, raw] : producer_rows) {
        if (!json::parse(raw).is_object()) continue;
        const auto* definitions = d->config.def();
        bool known = definitions->get(key) != nullptr;
        if (!known) for (const auto& entry : definitions->options) {
            if (std::find(entry.second.aliases.begin(), entry.second.aliases.end(), key) != entry.second.aliases.end()) { known = true; break; }
        }
        if (known) throw ImportSettingsError("Project setting "+key+" has an unsupported object value; previous project preserved");
    }
    const auto package = inspect_package(path, true, &d->saved_ams_slots);
    const auto& derived = package.at("derived");
    d->auxiliaries = package.at("auxiliaries");
    if (d->saved_ams_slots)
        d->warnings.push_back({{"message","This project includes a saved AMS slot map. Review the filament slots before printing."}});
    // Like desktop (Plater load_files with ForwardCompatibilitySubstitutionRule
    // Enable): a project from a newer Bambu Studio opens; settings this engine
    // doesn't know are dropped or set to their nearest value, and listed.
    ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::Enable);
    bool is_bambu = false;
    Semver version;
    const auto strategy = LoadStrategy::LoadModel | LoadStrategy::LoadConfig | LoadStrategy::LoadAuxiliary |
                          LoadStrategy::AddDefaultInstances | LoadStrategy::CheckVersion | LoadStrategy::Silence;
    // Missing options must stay absent until Bambu has applied its migrations.
    // Preloaded defaults would suppress migrations such as auxiliary fan inheritance.
    DynamicPrintConfig loaded_config;
    if (!load_bbs_3mf(path.c_str(), &loaded_config, &substitutions, d->model.get(), &d->plates, &d->presets,
                     &is_bambu, &version, nullptr, strategy, &d->project))
        throw std::runtime_error("Bambu 3MF import failed; previous document preserved");
    if (!is_bambu) throw std::runtime_error("This file is not a Bambu Studio project; open it as a 3MF model instead");
    d->config = std::move(loaded_config);
    if (alias_value) {
        CNumericLocalesSetter numeric_locale; // Same numeric locale discipline as load_from_json.
        ConfigSubstitutionContext strict(ForwardCompatibilitySubstitutionRule::Disable);
        d->config.set_deserialize("inner_wall_speed", *alias_value, strict);
        auto& unrecognized=substitutions.unrecogized_keys;
        unrecognized.erase(std::remove(unrecognized.begin(),unrecognized.end(),"perimeter_feed_rate"),unrecognized.end());
    }
    migrate_legacy_prime_volume(producer_rows, d->config, substitutions, std::move(prime_values));
    // These widths were introduced for interlocking infill. Older profiles only
    // supplied the ordinary extrusion width. A new 0.4 mm default can invalidate
    // a thick-layer project before the unrelated feature is even used.
    const auto* layer = d->config.option<ConfigOptionFloat>("layer_height");
    const auto* width = d->config.option<ConfigOptionFloat>("line_width");
    if (layer && width && layer->value >= 0.4 && width->value > layer->value) {
        for (const auto* key : {"skin_infill_line_width", "skeleton_infill_line_width"})
            if (!producer_rows.count(key) && !d->config.has(key))
                d->config.set_key_value(key, new ConfigOptionFloat(width->value));
    }
    const bool nonopaque_known_changes = !substitutions.empty();
    if (nonopaque_known_changes) throw ImportSettingsError("This project contains a known setting this engine cannot preserve; the source and previous document were preserved");
    json unknown_settings = json::array();
    if (!substitutions.empty() || !substitutions.unrecogized_keys.empty()) {
        json& keys = unknown_settings;
        for (const auto& substitution : substitutions.substitutions)
            if (substitution.opt_def) keys.push_back({{"key", substitution.opt_def->opt_key}, {"was", substitution.old_value},
                                                      {"now", substitution.new_value ? substitution.new_value->serialize() : std::string()}});
        for (const auto& key : substitutions.unrecogized_keys) keys.push_back({{"key", key}, {"was", ""}, {"now", ""}});
    }
    if (!d->auxiliaries.empty()) {
        // Only the fresh, not-yet-admitted imported Model may initialize this
        // path. Verify every known part before it can become document state.
        d->auxiliary_directory = d->model->get_auxiliary_file_temp_path();
        verify_existing_auxiliaries(*d, existing_auxiliary_directory(*d), [] {});
    }
    // Restore definition defaults after loading, including fields that project
    // export intentionally omits. Keep every parsed or migrated value.
    const auto& defaults=FullPrintConfig::defaults();
    DynamicPrintConfig complete;complete.apply(defaults);complete.apply(d->config);
    const auto* saved_diameters = complete.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const auto* saved_modes = complete.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");
    const auto* saved_materials = complete.option<ConfigOptionStrings>("filament_type");
    const auto* saved_grouping = complete.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    const bool legacy_single_extruder = (version.maj() == 1 || (version.maj() == 2 && version.min() <= 3)) &&
        saved_diameters && saved_diameters->size() == 1 && saved_modes && saved_modes->values == std::vector<int>{nvtStandard};
    const bool expanded = expanded_variant_authoring(complete);
    if (legacy_single_extruder && saved_materials && saved_materials->size() > 1 &&
        saved_materials->size() <= std::size_t(EnforcerBlockerType::ExtruderMax) &&
        saved_grouping && is_auto_filament_map_mode(saved_grouping->value)) {
        // Desktop's legacy single extruder projects sometimes save only the
        // first entry. Every slot can only use extruder 1 at Standard flow.
        if (auto* maps = complete.option<ConfigOptionInts>("filament_map"); maps && !maps->values.empty() &&
            maps->size() < saved_materials->size() &&
            std::all_of(maps->values.begin(), maps->values.end(), [](int route) { return route == 1; }))
            maps->resize(saved_materials->size());
        if (!producer_rows.count("filament_volume_map"))
            complete.option<ConfigOptionInts>("filament_volume_map", true)->values.assign(saved_materials->size(), nvtStandard);
        if (!producer_rows.count("filament_nozzle_map"))
            complete.option<ConfigOptionInts>("filament_nozzle_map", true)->values.assign(saved_materials->size(), 0);
        if (!expanded && !producer_rows.count("filament_self_index")) {
            auto& indices = complete.option<ConfigOptionInts>("filament_self_index", true)->values;
            indices.resize(saved_materials->size());
            std::iota(indices.begin(), indices.end(), 1);
        }
        const auto* extruders = complete.option<ConfigOptionEnumsGeneric>("extruder_type");
        if (!expanded && !producer_rows.count("filament_extruder_variant") && extruders && extruders->size() == 1) {
            const auto variant = get_extruder_variant_string(static_cast<ExtruderType>(extruders->values.front()), nvtStandard);
            complete.option<ConfigOptionStrings>("filament_extruder_variant", true)->values.assign(saved_materials->size(), variant);
        }
        if (version.maj() == 1 && !expanded) {
            // Early producers saved these per-filament settings as one shared
            // cell. Extend its exact value as desktop's vector lookup does.
            for (const auto* key : {"filament_scarf_seam_type", "filament_scarf_gap", "filament_scarf_height",
                                    "filament_scarf_length", "filament_shrink", "supertack_plate_temp",
                                    "supertack_plate_temp_initial_layer", "overhang_threshold_participating_cooling"}) {
                auto* values = dynamic_cast<ConfigOptionVectorBase*>(complete.option(key));
                if (values && values->size() == 1) values->resize(saved_materials->size());
            }
        }
    }
    // Bambu's check_project_config checks variant coverage on the merged
    // defaults, but the extruder count against the actual producer options.
    // Preserve the explicit early single-extruder migration above.
    if (complete.has("extruder_variant_list")) {
        const auto* colours = complete.option<ConfigOptionStrings>("filament_colour");
        const auto* self = complete.option<ConfigOptionInts>("filament_self_index");
        const auto* variants = complete.option<ConfigOptionStrings>("filament_extruder_variant");
        const auto count = colours ? colours->size() : 0;
        const auto rows = variants ? variants->size() : 0;
        if (rows < count || rows != (self ? self->size() : count))
            throw ImportSettingsError("The project’s filament settings do not cover all of its colors.");
    }
    if (const auto* diameters = d->config.option<ConfigOptionFloatsNullable>("nozzle_diameter"); diameters && diameters->size() > 1) {
        const auto* types = dynamic_cast<const ConfigOptionVectorBase*>(d->config.option("extruder_type"));
        if (!types || types->size() != diameters->size())
            throw ImportSettingsError("The project does not specify an extruder type for each nozzle.");
    }
    const auto expand_omitted_default = [&](const std::string& key, std::size_t expected) {
        if (expected <= 1 || producer_rows.count(key)) return;
        const auto* fallback = defaults.option(key);
        auto* values = dynamic_cast<ConfigOptionVectorBase*>(complete.option(key));
        if (fallback && values && values->size() == 1 && fallback->type() == values->type() && *values == *fallback)
            values->resize(expected);
    };
    if (saved_diameters && saved_diameters->size() <= std::size_t(EnforcerBlockerType::ExtruderMax))
        expand_omitted_default("flush_multiplier_fast", saved_diameters->size());

    if (saved_materials && saved_materials->size() <= std::size_t(EnforcerBlockerType::ExtruderMax)) {
        const auto count = saved_materials->size();
        const auto* variants = complete.option<ConfigOptionStrings>("filament_extruder_variant");
        const auto rows = expanded && variants ? variants->size() : count;
        const std::set<std::string> excluded{
            "compatible_prints", "compatible_printers", "filament_self_index", "filament_extruder_variant",
            "filament_map", "filament_volume_map", "filament_nozzle_map", "filament_settings_id", "filament_ids"};
        if (rows <= count * 16) {
            for (const auto& key : Preset::filament_options())
                if (!excluded.count(key)) expand_omitted_default(key, filament_options_with_variant.count(key) ? rows : count);
        }
    }

    if(expanded) {
        const auto count=saved_materials->size();
        const auto concrete_flows = get_valid_nozzle_volume_type();
        const bool legacy_fixed_hotends = version.maj() == 2 && version.min() <= 3 &&
            saved_diameters && !saved_diameters->values.empty() && saved_modes &&
            (saved_diameters->size() == 1 || producer_rows.count("nozzle_volume_type") > 0) &&
            saved_modes->size() == saved_diameters->size() &&
            std::all_of(saved_modes->values.begin(), saved_modes->values.end(), [&](int mode) {
                return concrete_flows.count(static_cast<NozzleVolumeType>(mode)) > 0;
            });
        if (legacy_fixed_hotends && !producer_rows.count("extruder_nozzle_stats") &&
            !producer_rows.count("extruder_nozzle_stats_new")) {
            // These projects describe a fixed hotend per logical extruder.
            // Use their saved flows without substituting today's printer presets.
            if (!producer_rows.count("extruder_max_nozzle_count"))
                complete.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count", true)->values.assign(saved_modes->size(), 1);
            auto& stats = complete.option<ConfigOptionStrings>("extruder_nozzle_stats", true)->values;
            stats.clear();
            for (const auto mode : saved_modes->values)
                stats.push_back(get_nozzle_volume_type_string(static_cast<NozzleVolumeType>(mode)) + "#1");
        }
        // Desktop keeps only the active prefix for each filament. Accept
        // trailing Standard padding on import without changing any saved route.
        auto* volume_map = complete.option<ConfigOptionInts>("filament_volume_map");
        if (volume_map && volume_map->size() > count &&
            std::all_of(volume_map->values.begin() + count, volume_map->values.end(), [](int flow) { return flow == nvtStandard; }))
            volume_map->values.resize(count);
        auto* diameter_map = complete.option<ConfigOptionStrings>("filament_diameter_map");
        if (!producer_rows.count("filament_diameter_map") && diameter_map && diameter_map->values.empty())
            diameter_map->values.resize(count);
        auto* cooling_rate = complete.option<ConfigOptionFloatsNullable>("hotend_cooling_rate_on_rack");
        const auto* nozzle_diameters = complete.option<ConfigOptionFloatsNullable>("nozzle_diameter");
        if (!producer_rows.count("hotend_cooling_rate_on_rack") && cooling_rate && nozzle_diameters &&
            *cooling_rate == *defaults.option("hotend_cooling_rate_on_rack"))
            cooling_rate->resize(nozzle_diameters->size());
        if (legacy_fixed_hotends) {
            // Newer defaults and the old scalar top-surface ratio are shared
            // by every row of their respective variant tables.
            for (const auto process : {true, false}) {
                const auto* ids = complete.option<ConfigOptionInts>(process ? "print_extruder_id" : "printer_extruder_id");
                if (!ids || ids->size() <= 1) continue;
                const auto& keys = process ? print_options_with_variant : printer_options_with_variant_1;
                for (const auto& key : keys) {
                    auto* values = dynamic_cast<ConfigOptionVectorBase*>(complete.option(key));
                    if (!values || values->size() != 1) continue;
                    const auto saved = producer_rows.find(key);
                    const auto* fallback = defaults.option(key);
                    const bool default_value = saved == producer_rows.end() && fallback && *values == *fallback;
                    const bool scalar_ratio = key == "top_solid_infill_flow_ratio" && saved != producer_rows.end() &&
                        json::parse(saved->second).is_primitive();
                    if (default_value || scalar_ratio) values->resize(ids->size());
                }
            }
        }
    }
    d->config=std::move(complete);
    restore_singleton_filaments(*d);
    // Values shaped for another Bambu Studio version (per nozzle type, per
    // variant) can't slice here; reset those to this engine's defaults and say
    // so. A project saved by this same version with mis-sized values is
    // damaged, not foreign: it keeps the explicit routing review instead.
    // Opaque unknown rows are retained as they are. A project made by another
    // Bambu Studio build may still size its known vectors for that build; it is
    // marked here and conformed on import unless it carries expanded variant rows.
    d->foreign_settings = nonopaque_known_changes || !unknown_settings.empty() || version.maj() != SEMVER.maj() ||
                          version.min() != SEMVER.min() || version.patch() != SEMVER.patch();
    if (!unknown_settings.empty())
        d->warnings.push_back({{"message", "Made with a different Bambu Studio version. " + std::to_string(unknown_settings.size()) +
                                (unknown_settings.size() == 1 ? " setting" : " settings") +
                                " are preserved in the project archive but are not interpreted by this engine."},
                               {"settings", unknown_settings}});
    // Match desktop Plater.cpp's explicit project-open policy: the new key has
    // untranslated nozzle types, while the legacy archive key can be downgraded.
    const auto* new_stats=d->config.option<ConfigOptionStrings>("extruder_nozzle_stats_new");
    if(new_stats&&!new_stats->values.empty()&&std::none_of(new_stats->values.begin(),new_stats->values.end(),[](const auto& v){return v.empty();}))
        d->config.option<ConfigOptionStrings>("extruder_nozzle_stats",true)->values=new_stats->values;
    // Older expanded projects recorded counts by flow but not the four
    // per-slot fields. Use the engine's legacy reconstruction for that case.
    const std::array<const char*, 4> per_slot_nozzle_options{
        "extruder_nozzle_count", "extruder_nozzle_volume_type", "extruder_nozzle_diameter", "extruder_nozzle_slot"};
    const auto* saved_stats = d->config.option<ConfigOptionStrings>("extruder_nozzle_stats");
    if (expanded_variant_authoring(d->config) && saved_stats && !saved_stats->values.empty() &&
        std::none_of(per_slot_nozzle_options.begin(), per_slot_nozzle_options.end(),
                     [&](const auto* key) { return producer_rows.count(key) || d->config.option(key) == nullptr; })) {
        (void)ProfileCatalog::nozzle_inventory(d->config);
        const auto& limits = d->config.option<ConfigOptionIntsNullable>("extruder_max_nozzle_count")->values;
        const auto& diameters = d->config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->values;
        if (limits.size() > std::size_t(EnforcerBlockerType::ExtruderMax) ||
            std::any_of(limits.begin(), limits.end(), [](int limit) {
                return limit < 0 || limit > int(EnforcerBlockerType::ExtruderMax);
            }))
            throw std::runtime_error("The project lists more hotend slots than this slicer supports.");
        auto full_stats = build_extruder_full_stat_from_nozzle_stat(
            ExtruderNozzleStat(get_extruder_nozzle_stats(saved_stats->values)), limits, "");
        for (std::size_t e = 0; e < diameters.size(); ++e) {
            auto slots = full_stats.get_extruder_stats(e);
            const auto diameter = format_diameter_to_str(diameters[e]);
            for (auto& slot : slots)
                if (!slot.second.empty()) slot.first = diameter;
            full_stats.set_extruder_stats(e, slots);
        }
        sync_per_slot_nozzle_options_from_full_stat(d->config, full_stats);
    }
    // A sliced print file (.gcode.3mf) carries G-code and previews but no
    // model to edit; say what it is instead of "no model objects".
    if (d->model->objects.empty() && !derived.empty())
        throw std::runtime_error("This is a sliced print file, not a project. Open the project it was sliced from, or print it from the printer's storage.");
    validate_model(*d->model);
    // The upstream map is keyed only by object and drops repeated instances.
    // Rebind every serialized plate member by its stable imported identity.
    restore_plate_membership(*d,path,legacy_single_extruder);
    // Desktop builds its plate list in plate-index order and renumbers by
    // position (PartPlateList::load_from_3mf_structure); keep that invariant.
    std::stable_sort(d->plates.begin(),d->plates.end(),[](const PlateData* a,const PlateData* b){return a->plate_index<b->plate_index;});
    if(d->plates.size()>std::size_t(plates::max_count))throw std::runtime_error("This project has more than 36 plates, which Bambu Studio does not support");
    for (std::size_t i = 0; i < d->plates.size(); ++i) {
        auto& plate = *d->plates[i];
        plate.plate_index = int(i);
        // The loader puts these derived slice_info.config flags in the plate
        // config. They are generated print results, not model_settings.config
        // overrides. Keep the project values and recompute them when slicing.
        plate.config.erase("enable_filament_dynamic_map");
        plate.config.erase("has_filament_switcher");
    }
    d->source = path;
    d->project_loaded = true;
    d->provenance = {{"kind", "bambu_3mf"}, {"source", fs::path(path).filename().string()}};
    d->provenance["opaque_project_rows"] = json::object();
    d->provenance["nonopaque_known_changes"] = nonopaque_known_changes;
    d->provenance["producer_version"]=version.to_string();
    std::set<std::string> unrecognized(substitutions.unrecogized_keys.begin(), substitutions.unrecogized_keys.end());
    for (const auto& [key,value] : producer_rows)
        if (key!="name" && key!="from" && key!="version" && !d->config.def()->get(key)) unrecognized.insert(key);
    for (const auto& key : unrecognized) {
        const auto found=producer_rows.find(key);
        if (found==producer_rows.end()) throw ImportSettingsError("Unrecognized producer setting has no exact global source row; import refused");
        d->provenance["opaque_project_rows"][key]=found->second;
    }
    d->provenance["unrecognized_setting_keys"]=unrecognized;
    if (const auto& dropped = package.at("dropped"); !dropped.empty())
        d->warnings.push_back({{"message", "Embossed SVG shapes are kept as shapes; their editable SVG source can't be kept here."}, {"parts", dropped}});
    if (!derived.empty()) d->warnings.push_back({{"message", "The slice saved in this project will be redone when you slice."}, {"parts", derived}});
    if (d->plates.empty()) reset_single_plate(*d);
    return d;
}

// Generic 3MF is a model import, not a foreign slicer-project conversion. The
// upstream LoadModel flag alone still reads vendor model/layer/cut metadata
// and splits repeated instances. Build only validated core meshes/components
// through upstream Model APIs, keeping foreign metadata out of print config.
using XmlTree = boost::property_tree::ptree;
std::string lower_ascii(std::string value) {
    std::transform(value.begin(),value.end(),value.begin(),[](unsigned char c){return char(std::tolower(c));});return value;
}
XmlTree parse_model_xml(const std::string& text) {
    // Bound nesting before the tree parser allocates recursively. No DTD or
    // entity declarations are needed by a core 3MF model or OPC relationship.
    struct Safety {XML_Parser parser=nullptr;unsigned depth=0;bool limited=false;} safety;
    safety.parser=XML_ParserCreate(nullptr);if(!safety.parser)throw std::runtime_error("Cannot read 3MF XML");
    XML_SetUserData(safety.parser,&safety);
    XML_SetElementHandler(safety.parser,[](void* user,const char*,const char**){auto& s=*static_cast<Safety*>(user);if(++s.depth>64){s.limited=true;XML_StopParser(s.parser,XML_FALSE);}},
        [](void* user,const char*){--static_cast<Safety*>(user)->depth;});
    XML_SetStartDoctypeDeclHandler(safety.parser,[](void* user,const char*,const char*,const char*,int){auto& s=*static_cast<Safety*>(user);s.limited=true;XML_StopParser(s.parser,XML_FALSE);});
    const bool valid=XML_Parse(safety.parser,text.data(),int(text.size()),XML_TRUE)==XML_STATUS_OK;XML_ParserFree(safety.parser);
    if(!valid)throw std::runtime_error(safety.limited?"3MF contains unsupported XML declarations or excessive nesting; export a standard mesh 3MF":"3MF contains malformed XML");
    XmlTree tree;std::istringstream stream(text);
    try {boost::property_tree::read_xml(stream,tree,boost::property_tree::xml_parser::no_comments);}
    catch(const std::exception&){throw std::runtime_error("3MF contains malformed XML");}
    return tree;
}
struct ModelPackage {
    static constexpr mz_uint64 max_tree_xml_bytes = 128ULL * 1024 * 1024;
    mz_zip_archive zip{};
    json inventory;
    explicit ModelPackage(const std::string& path):inventory(inspect_package(path,false)) {
        if(!open_zip_reader(&zip,path))throw std::runtime_error("Cannot read the 3MF archive");
    }
    ~ModelPackage(){close_zip_reader(&zip);}
    std::string resolve(const std::string& target) const {
        std::string name;
        for(std::size_t i=0;i<target.size();++i) {
            if(target[i]=='%') {
                const auto hex=[](unsigned char c)->int {if(c>='0'&&c<='9')return c-'0';if(c>='a'&&c<='f')return c-'a'+10;if(c>='A'&&c<='F')return c-'A'+10;return -1;};
                if(i+2>=target.size()||hex(target[i+1])<0||hex(target[i+2])<0)throw std::runtime_error("3MF contains an invalid model path");
                name.push_back(char(hex(target[i+1])*16+hex(target[i+2])));i+=2;
            } else name.push_back(target[i]);
        }
        std::replace(name.begin(),name.end(),'\\','/');
        if(!name.empty()&&name.front()=='/')name.erase(0,1);
        if(name.empty()||name.front()=='/'||name.find(':')!=std::string::npos||name.find_first_of("?#")!=std::string::npos||name.find('\0')!=std::string::npos)
            throw std::runtime_error("3MF contains an unsafe or external model reference");
        for(const auto& component:fs::path(name))if(component=="..")throw std::runtime_error("3MF contains an unsafe model reference");
        name=fs::path(name).lexically_normal().generic_string();
        for(const auto& part:inventory.at("parts"))if(lower_ascii(part.get<std::string>())==lower_ascii(name))return part.get<std::string>();
        throw std::runtime_error("3MF references a missing model file");
    }
    mz_zip_archive_file_stat entry(const std::string& name) {
        const int index = mz_zip_reader_locate_file(&zip, name.c_str(), nullptr, MZ_ZIP_FLAG_CASE_SENSITIVE);
        mz_zip_archive_file_stat info{};
        if (index < 0 || !mz_zip_reader_file_stat(&zip, mz_uint(index), &info))
            throw std::runtime_error("3MF model XML is missing");
        return info;
    }
    std::string read(const std::string& name) {
        const auto info = entry(name);
        if (info.m_uncomp_size > max_tree_xml_bytes)
            throw std::runtime_error("3MF model XML exceeds the 128 MiB limit");
        std::string text(std::size_t(info.m_uncomp_size), '\0');
        if (!mz_zip_reader_extract_to_mem(&zip, info.m_file_index, text.data(), text.size(), 0))
            throw std::runtime_error("Cannot read 3MF model data");
        return text;
    }

    static XML_Parser bounded_model_xml_parser(const XML_Char* separator) {
        constexpr std::size_t max_allocation = 4 * 1024 * 1024;
        const XML_Memory_Handling_Suite memory{
            [](std::size_t size) -> void* { return size <= max_allocation ? std::malloc(size) : nullptr; },
            [](void* pointer, std::size_t size) -> void* { return size <= max_allocation ? std::realloc(pointer, size) : nullptr; },
            std::free};
        return XML_ParserCreate_MM(nullptr, &memory, separator);
    }

    bool stream_model_xml(const mz_zip_archive_file_stat& info, XML_Parser parser,
                          const std::function<void()>& check_cancel) {
        struct Stream {
            XML_Parser parser;
            mz_uint64 maximum;
            const std::function<void()>& check_cancel;
            mz_uint64 received = 0;
            std::exception_ptr error{};
        } stream{parser, info.m_uncomp_size, check_cancel};
        const bool complete = mz_zip_reader_extract_to_callback(&zip, info.m_file_index,
            [](void* user, mz_uint64 offset, const void* bytes, std::size_t size) -> std::size_t {
                auto& state = *static_cast<Stream*>(user);
                try { if (state.check_cancel) state.check_cancel(); }
                catch (...) { state.error = std::current_exception(); return 0; }
                if (offset != state.received || size > state.maximum - state.received ||
                    size > std::size_t(std::numeric_limits<int>::max()) ||
                    XML_Parse(state.parser, static_cast<const char*>(bytes), int(size), XML_FALSE) != XML_STATUS_OK)
                    return 0;
                state.received += size;
                return size;
            }, &stream, 0);
        if (stream.error) std::rethrow_exception(stream.error);
        return complete && stream.received == stream.maximum && XML_Parse(parser, nullptr, 0, XML_TRUE) == XML_STATUS_OK;
    }

    // Older editable exports can put all Bambu objects in the main member.
    // Classify its XML without retaining a full string or property tree.
    // inspect_package has already bounded the total expanded archive size.
    bool declares_large_bambu_project(const mz_zip_archive_file_stat& info,
                                      const std::function<void()>& check_cancel) {
        static constexpr char separator[] = "\x1f";
        static constexpr std::string_view model_tag = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "model";
        static constexpr std::string_view metadata_tag = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "metadata";
        static constexpr std::string_view application_prefix = "BambuStudio-";
        struct Parser {
            XML_Parser parser;
            unsigned depth = 0;
            unsigned application_count = 0;
            std::size_t prefix_bytes = 0;
            bool is_core_model = false;
            bool reading_application = false;
            bool prefix_matches = true;
            bool stopped = false;
            ~Parser() { if (parser) XML_ParserFree(parser); }
            void reject() { stopped = true; XML_StopParser(parser, XML_FALSE); }
        } state{bounded_model_xml_parser(separator)};
        if (!state.parser) throw std::runtime_error("Cannot read 3MF XML");
        XML_SetUserData(state.parser, &state);
        XML_SetElementHandler(state.parser,
            [](void* user, const XML_Char* name, const XML_Char** attributes) {
                auto& p = *static_cast<Parser*>(user);
                if (++p.depth > 64) { p.reject(); return; }
                if (p.depth == 1) p.is_core_model = name == model_tag;
                if (p.reading_application) { p.reject(); return; }
                if (p.depth != 2 || !p.is_core_model || name != metadata_tag) return;
                for (const auto* pair = attributes; *pair; pair += 2) {
                    if (std::string_view(pair[0]) != "name" || std::string_view(pair[1]) != "Application") continue;
                    if (++p.application_count != 1) { p.reject(); return; }
                    p.reading_application = true;
                    break;
                }
            },
            [](void* user, const XML_Char*) {
                auto& p = *static_cast<Parser*>(user);
                if (p.depth == 2) p.reading_application = false;
                --p.depth;
            });
        XML_SetCharacterDataHandler(state.parser,
            [](void* user, const XML_Char* value, int size) {
                auto& p = *static_cast<Parser*>(user);
                if (!p.reading_application || !p.prefix_matches || p.prefix_bytes == application_prefix.size()) return;
                const auto count = std::min(std::size_t(size), application_prefix.size() - p.prefix_bytes);
                p.prefix_matches = std::string_view(value, count) == application_prefix.substr(p.prefix_bytes, count);
                p.prefix_bytes += count;
            });
        XML_SetStartDoctypeDeclHandler(state.parser, [](void* user, const XML_Char*, const XML_Char*, const XML_Char*, int) {
            static_cast<Parser*>(user)->reject();
        });
        if (!stream_model_xml(info, state.parser, check_cancel)) {
            if (state.stopped)
                throw std::runtime_error("3MF contains unsupported XML declarations, metadata or excessive nesting");
            throw std::runtime_error("3MF contains malformed or excessive model XML");
        }
        return state.is_core_model && state.application_count == 1 && state.prefix_matches &&
            state.prefix_bytes == application_prefix.size();
    }
    // Count the exact build component, without trusting a face_count summary or
    // retaining upstream's per-face strings for a model we cannot edit.
    bool linked_mesh_exceeds_face_limit(const mz_zip_archive_file_stat& info, std::string_view object_id,
                                        const std::function<void()>& check_cancel) {
        static constexpr std::array<std::string_view, 6> tags = {
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "model",
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "resources",
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "object",
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "mesh",
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "triangles",
            "http://schemas.microsoft.com/3dmanufacturing/core/2015/02\x1f" "triangle"};
        struct Scan {
            XML_Parser parser;
            std::string_view object_id;
            unsigned depth = 0, matched = 0, objects = 0, meshes = 0, face_groups = 0;
            std::size_t faces = 0;
            ~Scan() { if (parser) XML_ParserFree(parser); }
        } scan{bounded_model_xml_parser("\x1f"), object_id};
        if (!scan.parser) throw std::runtime_error("Cannot read 3MF XML");
        XML_SetUserData(scan.parser, &scan);
        XML_SetElementHandler(scan.parser,
            [](void* user, const XML_Char* name, const XML_Char** attrs) {
                auto& state = *static_cast<Scan*>(user);
                if (++state.depth > 64) { XML_StopParser(state.parser, XML_FALSE); return; }
                if (state.depth != state.matched + 1 || state.depth > tags.size() ||
                    tags[state.depth - 1] != name) return;
                if (state.depth == 3) {
                    bool matches = false;
                    for (auto attr = attrs; *attr; attr += 2)
                        if (std::string_view(attr[0]) == "id" && state.object_id == attr[1]) matches = true;
                    if (!matches) return;
                    ++state.objects;
                }
                if (state.depth == 4) ++state.meshes;
                if (state.depth == 5) ++state.face_groups;
                if (state.depth == 6) ++state.faces;
                ++state.matched;
            },
            [](void* user, const XML_Char*) {
                auto& state = *static_cast<Scan*>(user);
                if (state.matched == state.depth) --state.matched;
                --state.depth;
            });
        XML_SetStartDoctypeDeclHandler(scan.parser, [](void* user, const XML_Char*, const XML_Char*, const XML_Char*, int) {
            XML_StopParser(static_cast<Scan*>(user)->parser, XML_FALSE);
        });
        return stream_model_xml(info, scan.parser, check_cancel) &&
            scan.objects == 1 && scan.meshes == 1 && scan.face_groups == 1 &&
            scan.faces > detail::IndexedMeshBudget::max_faces;
    }

    void validate_content_type(const std::string& model) {
        const auto types=parse_model_xml(read(resolve("[Content_Types].xml")));
        if(types.size()!=1)throw std::runtime_error("3MF has invalid package content types");
        const auto& root=*types.begin();const auto colon=root.first.find(':');const auto prefix=colon==std::string::npos?std::string():root.first.substr(0,colon+1);
        const auto namespace_key=prefix.empty()?"xmlns":"xmlns:"+prefix.substr(0,prefix.size()-1);
        if(root.first!=prefix+"Types"||root.second.get<std::string>("<xmlattr>."+namespace_key,"")!="http://schemas.openxmlformats.org/package/2006/content-types")throw std::runtime_error("3MF has invalid package content types");
        std::string declared,override_type;
        for(const auto& entry:root.second) {
            if(entry.first==prefix+"Default"&&lower_ascii(entry.second.get<std::string>("<xmlattr>.Extension",""))==lower_ascii(fs::path(model).extension().string().substr(1)))declared=entry.second.get<std::string>("<xmlattr>.ContentType","");
            if(entry.first==prefix+"Override"&&resolve(entry.second.get<std::string>("<xmlattr>.PartName",""))==model)override_type=entry.second.get<std::string>("<xmlattr>.ContentType","");
        }
        if((override_type.empty()?declared:override_type)!="application/vnd.ms-package.3dmanufacturing-3dmodel+xml")throw std::runtime_error("3MF does not declare a supported model format");
    }
    std::string model_part() {
        const auto relations=parse_model_xml(read(resolve("_rels/.rels")));
        std::string target;unsigned model_count=0;
        if(relations.size()!=1)throw std::runtime_error("3MF has an invalid package relationship document");
        const auto& root=*relations.begin();const auto colon=root.first.find(':');const auto prefix=colon==std::string::npos?std::string():root.first.substr(0,colon+1);
        const auto namespace_key=prefix.empty()?"xmlns":"xmlns:"+prefix.substr(0,prefix.size()-1);
        if(root.first!=prefix+"Relationships"||root.second.get<std::string>("<xmlattr>."+namespace_key,"")!="http://schemas.openxmlformats.org/package/2006/relationships")throw std::runtime_error("3MF has invalid package relationships");
        for(const auto& item:root.second)if(item.first!="<xmlattr>") {
            if(item.first!=prefix+"Relationship")throw std::runtime_error("3MF has invalid package relationships");
            const auto type=item.second.get<std::string>("<xmlattr>.Type","");
            if(type=="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel") {
                const auto mode=item.second.get<std::string>("<xmlattr>.TargetMode","Internal");
                if(++model_count!=1||mode!="Internal")
                    throw std::runtime_error("3MF must contain one local build model");
                target=item.second.get<std::string>("<xmlattr>.Target","");
            }
        }
        return resolve(target);
    }
};
std::string xml_attribute(const XmlTree& node,const std::string& name,const std::string& fallback="") {return node.get<std::string>("<xmlattr>."+name,fallback);}
double model_number(const std::string& text) {
    std::size_t end=0;double value=0;
    try{value=std::stod(text,&end);}catch(...){throw std::runtime_error("3MF contains an invalid numeric value");}
    if(end!=text.size()||!std::isfinite(value)||std::abs(value)>1e8)throw std::runtime_error("3MF contains an invalid or excessive coordinate");
    return value;
}
int model_index(const std::string& text,bool positive=false) {
    if(text.empty()||text.find_first_not_of("0123456789")!=std::string::npos)throw std::runtime_error("3MF contains an invalid object or vertex reference");
    long long value=0;try{value=std::stoll(text);}catch(...){throw std::runtime_error("3MF reference is out of range");}
    if(value<(positive?1:0)||value>std::numeric_limits<int>::max())throw std::runtime_error("3MF reference is out of range");
    return int(value);
}
// Plate extraction is limited to Bambu's split-production archives. It copies
// selected model members verbatim, so vertices, indices, paint and precision
// go through exactly the same reader as a regular project.
struct LinkedPlateProject {
    static constexpr std::size_t metadata_limit = 8 * 1024 * 1024;
    static constexpr std::size_t plate_xml_limit = 128 * 1024 * 1024;
    static constexpr char main_part[] = "3D/3dmodel.model";
    static constexpr char settings_part[] = "Metadata/model_settings.config";
    static constexpr char model_rels[] = "3D/_rels/3dmodel.model.rels";
    struct Plate {
        std::string name;
        std::set<int> objects;
    };
    ModelPackage package;
    XmlTree main, settings;
    std::map<int, Plate> plates;
    std::map<int, std::vector<std::string>> models;
    std::map<int, std::size_t> ordinals;
    std::size_t faces = 0, placed = 0;
    int selected_position = 0;

    static std::string metadata(const XmlTree& node, const char* key) {
        std::string value;
        bool found = false;
        for (const auto& item : node) {
            if (item.first != "metadata" || xml_attribute(item.second, "key") != key) continue;
            if (found) throw std::runtime_error("3MF contains ambiguous plate metadata");
            found = true;
            value = xml_attribute(item.second, "value");
        }
        return value;
    }

    XmlTree xml(const char* member) {
        if (package.entry(member).m_uncomp_size > metadata_limit)
            throw std::runtime_error("3MF plate metadata exceeds the allowed size");
        return parse_model_xml(package.read(member));
    }

    bool contains(const char* name) {
        return mz_zip_reader_locate_file(&package.zip, name, nullptr, MZ_ZIP_FLAG_CASE_SENSITIVE) >= 0;
    }

    explicit LinkedPlateProject(const std::string& path) : package(path) {}

    bool read() {
        if (!contains(main_part) || !contains(settings_part) || !contains(model_rels) ||
            !contains("Metadata/project_settings.config")) return false;
        if (package.entry(main_part).m_uncomp_size > metadata_limit) return false;
        // Cheap early out for normal files. This is a routing hint, not the
        // admission guard. The core still checks actual allocation and faces.
        std::uint64_t model_bytes = 0;
        for (const auto& part : package.inventory.at("parts")) {
            const auto name = part.get<std::string>();
            if (name.rfind("3D/Objects/", 0) == 0 && fs::path(name).extension() == ".model")
                model_bytes += package.entry(name).m_uncomp_size;
        }
        if (model_bytes < 64 * 1024 * 1024) return false;
        main = xml(main_part);
        const auto& root = main.get_child("model");
        if (root.get<std::string>("<xmlattr>.xmlns", "") != "http://schemas.microsoft.com/3dmanufacturing/core/2015/02" ||
            root.get<std::string>("<xmlattr>.xmlns:p", "") != "http://schemas.microsoft.com/3dmanufacturing/production/2015/06")
            return false;
        bool bambu = false;
        for (const auto& entry : root)
            if (entry.first == "metadata" && xml_attribute(entry.second, "name") == "Application")
                bambu = entry.second.data().rfind("BambuStudio-", 0) == 0;
        if (!bambu) return false;

        settings = xml(settings_part);
        std::map<int, std::size_t> object_faces;
        for (const auto& entry : settings.get_child("config")) {
            if (entry.first == "object") {
                const auto id = model_index(xml_attribute(entry.second, "id"), true);
                std::size_t count = 0;
                for (const auto& member : entry.second) {
                    if (member.first != "part") continue;
                    const auto face_count = member.second.get_optional<std::string>("mesh_stat.<xmlattr>.face_count");
                    if (!face_count) return false;
                    count += model_index(*face_count);
                }
                if (!count || !object_faces.emplace(id, count).second) return false;
                faces += count;
            } else if (entry.first == "plate") {
                const int id = model_index(metadata(entry.second, "plater_id"), true);
                if (id > Studio::plates::max_count || plates.count(id)) return false;
                auto& plate = plates[id];
                plate.name = metadata(entry.second, "plater_name");
                for (const auto& member : entry.second) {
                    if (member.first != "model_instance") continue;
                    if (model_index(metadata(member.second, "instance_id")) != 0 ||
                        !plate.objects.insert(model_index(metadata(member.second, "object_id"), true)).second) return false;
                }
            } else if (entry.first != "assemble") return false;
        }
        if (plates.size() < 2 || faces <= detail::max_source_triangles ||
            plates.begin()->first != 1 || plates.rbegin()->first != static_cast<int>(plates.size())) return false;

        for (const auto& entry : root.get_child("resources")) {
            // Embedded or nested root resources need a different extraction
            // strategy. Leave those files on the existing open path.
            if (entry.first != "object") return false;
            const int id = model_index(xml_attribute(entry.second, "id"), true);
            if (!models.emplace(id, std::vector<std::string>{}).second) return false;
            const auto components = entry.second.get_child_optional("components");
            if (!components || entry.second.get_child_optional("mesh")) return false;
            for (const auto& component : *components) {
                if (component.first != "component") return false;
                const auto name = package.resolve(xml_attribute(component.second, "p:path"));
                if (name.rfind("3D/Objects/", 0) != 0 || fs::path(name).extension() != ".model") return false;
                models.at(id).push_back(name);
            }
            if (models.at(id).empty()) return false;
        }
        for (const auto& entry : root.get_child("build")) {
            if (entry.first == "<xmlattr>") continue;
            if (entry.first != "item" || !xml_attribute(entry.second, "p:path").empty()) return false;
            const int id = model_index(xml_attribute(entry.second, "objectid"), true);
            const auto ordinal = ordinals.size() + 1;
            if (!models.count(id) || !object_faces.count(id) || !ordinals.emplace(id, ordinal).second) return false;
            placed += object_faces.at(id);
        }
        std::set<int> assigned;
        for (const auto& [id, plate] : plates)
            for (int object : plate.objects)
                if (!ordinals.count(object) || !assigned.insert(object).second) return false;
        return assigned.size() == ordinals.size() && ordinals.size() == models.size() && models.size() == object_faces.size() &&
            ((faces > detail::IndexedMeshBudget::max_faces || placed > detail::IndexedMeshBudget::max_faces) ||
             !dense_mesh_memory_available());
    }

    std::set<std::string> selected_models(const Plate& plate) const {
        std::set<std::string> files;
        for (int object : plate.objects) files.insert(models.at(object).begin(), models.at(object).end());
        return files;
    }

    // Bound the parser's selected working set before loading any model.
    bool supports(const Plate& plate) {
        if (plate.objects.empty()) return false;
        std::uint64_t size = package.entry(main_part).m_uncomp_size;
        for (const auto& path : selected_models(plate)) size += package.entry(path).m_uncomp_size;
        return size <= plate_xml_limit;
    }

    // Only load leaf model documents. Refuse a forged summary, hidden nested
    // dependencies, or tokens large enough to defeat streaming XML admission.
    void validate_selected_models(const Plate& plate, const std::function<void()>& check_cancel) {
        std::map<std::string, std::size_t> counts;
        for (int object : plate.objects)
            for (const auto& member : models.at(object)) ++counts[member];
        const auto limit = dense_mesh_memory_available() ? detail::IndexedMeshBudget::max_faces : detail::max_source_triangles;
        std::size_t placed_faces = 0;
        for (const auto& [name, copies] : counts) {
            check_cancel();
            constexpr std::size_t allocation_limit = 4 * 1024 * 1024;
            const XML_Memory_Handling_Suite memory{
                [](std::size_t size) -> void* { return size <= allocation_limit ? std::malloc(size) : nullptr; },
                [](void* pointer, std::size_t size) -> void* { return size <= allocation_limit ? std::realloc(pointer, size) : nullptr; },
                std::free};
            struct Scan {
                XML_Parser parser;
                std::size_t remaining;
                const std::function<void()>& check_cancel;
                std::size_t faces = 0, vertices = 0, depth = 0;
                std::exception_ptr error;
                ~Scan() { if (parser) XML_ParserFree(parser); }
                void reject() { XML_StopParser(parser, XML_FALSE); }
            } scan{XML_ParserCreate_MM(nullptr, &memory, nullptr), (limit - placed_faces) / copies, check_cancel};
            if (!scan.parser) throw std::runtime_error("Could not inspect the selected plate");
            XML_SetUserData(scan.parser, &scan);
            XML_SetElementHandler(scan.parser, [](void* user, const XML_Char* raw_tag, const XML_Char**) {
                auto& scan = *static_cast<Scan*>(user);
                std::string_view tag(raw_tag);
                if (const auto separator = tag.find(':'); separator != tag.npos) tag.remove_prefix(separator + 1);
                if (++scan.depth > 64 || tag == "component" ||
                    (tag == "triangle" && ++scan.faces > scan.remaining) ||
                    (tag == "vertex" && ++scan.vertices > detail::IndexedMeshBudget::max_faces)) scan.reject();
            }, [](void* user, const XML_Char*) { --static_cast<Scan*>(user)->depth; });
            XML_SetStartDoctypeDeclHandler(scan.parser, [](void* user, const XML_Char*, const XML_Char*, const XML_Char*, int) {
                static_cast<Scan*>(user)->reject();
            });
            const auto entry = package.entry(name);
            const bool read = mz_zip_reader_extract_to_callback(&package.zip, entry.m_file_index,
                [](void* user, mz_uint64, const void* bytes, std::size_t size) -> std::size_t {
                    auto& scan = *static_cast<Scan*>(user);
                    try { scan.check_cancel(); }
                    catch (...) { scan.error = std::current_exception(); return 0; }
                    if (size > std::size_t(std::numeric_limits<int>::max()) ||
                        XML_Parse(scan.parser, static_cast<const char*>(bytes), int(size), XML_FALSE) != XML_STATUS_OK) return 0;
                    return size;
                }, &scan, 0);
            if (scan.error) std::rethrow_exception(scan.error);
            if (!read || XML_Parse(scan.parser, nullptr, 0, XML_TRUE) != XML_STATUS_OK || !scan.faces)
                throw std::runtime_error("The selected plate has unsupported linked geometry or exceeds its memory limit. Open another plate, or save this plate separately in Bambu Studio.");
            placed_faces += scan.faces * copies;
        }
    }

    json choices() {
        json result = json::array();
        for (const auto& [id, plate] : plates) result.push_back({{"id", id}, {"name", plate.name}, {"available", supports(plate)}});
        return result;
    }

    template <class Predicate> static void remove_xml_entries(XmlTree& tree, Predicate matches) {
        for (auto item = tree.begin(); item != tree.end();) {
            if (matches(*item)) item = tree.erase(item);
            else ++item;
        }
    }

    static std::string xml_text(const XmlTree& tree) {
        std::ostringstream stream;
        boost::property_tree::write_xml(stream, tree);
        return stream.str();
    }

    void write(int selection, const fs::path& target, const std::function<void()>& check_cancel) {
        if (!plates.count(selection) || !supports(plates.at(selection)))
            throw std::runtime_error("This plate is too large or has no objects. Choose a different plate.");
        for (const auto* name : {"Metadata/assembly_tree.json", "Metadata/assembly_step.json",
                                "Metadata/layer_heights_profile.txt", "Metadata/layer_config_ranges.xml",
                                "Metadata/brim_ear_points.txt", ams_slot_member})
            if (contains(name))
                throw std::runtime_error("This project contains shared editing data. Save the desired plate as its own project in Bambu Studio, then open that copy.");

        const auto& plate = plates.at(selection);
        validate_selected_models(plate, check_cancel);
        const auto files = selected_models(plate);
        auto relationships = xml(model_rels);
        auto& links = relationships.get_child("Relationships");
        remove_xml_entries(links, [&](const auto& entry) {
            return entry.first == "Relationship" && !files.count(package.resolve(xml_attribute(entry.second, "Target")));
        });
        auto& root = main.get_child("model");
        remove_xml_entries(root.get_child("resources"), [&](const auto& entry) {
            return !plate.objects.count(model_index(xml_attribute(entry.second, "id"), true));
        });
        remove_xml_entries(root.get_child("build"), [&](const auto& entry) {
            return entry.first == "item" && !plate.objects.count(model_index(xml_attribute(entry.second, "objectid"), true));
        });
        auto& config = settings.get_child("config");
        std::set<std::string> retained_guids, retained_links;
        for (const auto& entry : config) {
            if (entry.first != "object") continue;
            const auto id = model_index(xml_attribute(entry.second, "id"), true);
            for (const auto& part : entry.second) {
                if (part.first != "part") continue;
                const auto guid = xml_attribute(part.second, "uuid");
                if (guid.empty()) continue;
                if (plate.objects.count(id)) {
                    retained_guids.insert(guid);
                    const auto linked = xml_attribute(part.second, "assembly_src_guid", metadata(part.second, "assembly_src_guid"));
                    if (!linked.empty()) retained_links.insert(linked);
                }
            }
        }
        for (const auto& link : retained_links) if (!retained_guids.count(link))
            throw std::runtime_error("The selected plate links to another plate's assembly. Save it separately in Bambu Studio before opening it.");
        remove_xml_entries(config, [&](const auto& entry) {
            return entry.first == "object" && !plate.objects.count(model_index(xml_attribute(entry.second, "id"), true));
        });
        for (auto& entry : config) {
            if (entry.first == "assemble") {
                remove_xml_entries(entry.second, [&](const auto& item) {
                    return !plate.objects.count(model_index(xml_attribute(item.second, "object_id"), true));
                });
            } else if (entry.first == "plate") {
                const auto id = metadata(entry.second, "plater_id");
                // Empty placeholders let the usual importer preserve the
                // original slot indexes until we rebase onto plate zero.
                if (model_index(id, true) != selection) {
                    XmlTree marker;
                    marker.put("<xmlattr>.key", "plater_id");
                    marker.put("<xmlattr>.value", id);
                    entry.second.clear();
                    entry.second.add_child("metadata", marker);
                }
            }
        }
        std::map<std::string, std::string> rewritten = {{main_part, xml_text(main)}, {settings_part, xml_text(settings)},
                                                       {model_rels, xml_text(relationships)}};
        if (contains("Metadata/cut_information.xml")) {
            constexpr auto cuts_part = "Metadata/cut_information.xml";
            auto cuts = xml(cuts_part);
            auto& objects = cuts.get_child("objects");
            std::map<std::size_t, std::size_t> new_indices;
            for (int id : plate.objects) new_indices.emplace(ordinals.at(id), 0);
            std::size_t new_index = 0;
            for (auto& [old, assigned] : new_indices) assigned = ++new_index;
            remove_xml_entries(objects, [&](const auto& entry) {
                return !new_indices.count(model_index(xml_attribute(entry.second, "id"), true));
            });
            for (auto& object : objects) {
                const auto& cut = object.second.get_child("cut_id");
                if (model_index(xml_attribute(cut, "id")) != 0 || model_index(xml_attribute(cut, "connectors_cnt")) != 0)
                    throw std::runtime_error("The selected plate has linked cut parts. Save it separately in Bambu Studio before opening it.");
                object.second.put("<xmlattr>.id", new_indices.at(model_index(xml_attribute(object.second, "id"), true)));
            }
            rewritten.emplace(cuts_part, xml_text(cuts));
        }
        if (contains("Metadata/assembly_model.json")) {
            constexpr auto assembly_part = "Metadata/assembly_model.json";
            if (package.entry(assembly_part).m_uncomp_size > metadata_limit) throw std::runtime_error("3MF assembly metadata exceeds the allowed size");
            auto assembly = json::parse(package.read(assembly_part), [](int depth, json::parse_event_t, json&) {
                if (depth > 32) throw std::runtime_error("3MF assembly is too deeply nested");
                return true;
            });
            const auto retain = [&](auto&& visit, json& node) -> bool {
                const auto type = node.at("type").get<std::string>();
                if (type == "leaf") {
                    const auto guid = node.at("volume").get<std::string>();
                    // Desktop binds leaves by Prepare part GUID. Other
                    // plates and unbound assembly leaves remain in the source.
                    return retained_guids.count(guid) != 0;
                }
                if (type != "group") throw std::runtime_error("This project's assembly contains unrecognized part links");
                auto& children = node.at("nodes");
                if (!children.is_array()) throw std::runtime_error("3MF contains invalid assembly metadata");
                for (auto child = children.begin(); child != children.end();) {
                    if (visit(visit, *child)) ++child;
                    else child = children.erase(child);
                }
                return !children.empty();
            };
            auto& children = assembly.at("nodes");
            if (!children.is_array()) throw std::runtime_error("3MF contains invalid assembly metadata");
            for (auto child = children.begin(); child != children.end();) {
                if (retain(retain, *child)) ++child;
                else child = children.erase(child);
            }
            rewritten.emplace(assembly_part, assembly.dump());
        }

        mz_zip_archive output{};
        if (!mz_zip_writer_init_file_v2(&output, target.string().c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64))
            throw std::runtime_error("Could not prepare the selected plate");
        struct Close { mz_zip_archive& archive; ~Close() { mz_zip_writer_end(&archive); } } close{output};
        for (const auto& part : package.inventory.at("parts")) {
            check_cancel();
            const auto name = part.get<std::string>();
            if (name.rfind("3D/Objects/", 0) == 0 && !files.count(name)) continue;
            // Cached toolpaths and per-plate result images are regenerated.
            if (std::find(package.inventory.at("derived").begin(), package.inventory.at("derived").end(), part) != package.inventory.at("derived").end() ||
                name == "Metadata/slice_info.config") continue;
            const auto found = rewritten.find(name);
            const bool copied = found == rewritten.end() ?
                mz_zip_writer_add_from_zip_reader(&output, &package.zip, package.entry(name).m_file_index) :
                mz_zip_writer_add_mem(&output, name.c_str(), found->second.data(), found->second.size(), MZ_DEFAULT_COMPRESSION);
            if (!copied) throw std::runtime_error("Could not copy the selected plate");
        }
        if (!mz_zip_writer_finalize_archive(&output)) throw std::runtime_error("Could not finalize the selected plate");
        selected_position = int(std::distance(plates.begin(), plates.find(selection)));
    }
};

void restore_plate_membership(Document& document,const std::string& path,bool legacy_single_extruder) {
    if(document.plates.empty())return;
    ModelPackage package(path);const auto xml=parse_model_xml(package.read(package.resolve("Metadata/model_settings.config")));
    if(xml.size()!=1||xml.begin()->first!="config")throw std::runtime_error("3MF contains invalid plate assignments");
    struct Member {PlateData* plate;int object;int instance;std::size_t identity;};
    std::vector<Member> members;std::set<int> seen_plates;std::map<std::size_t,std::pair<int,int>> identities;
    const auto metadata=[](const XmlTree& node,const std::string& key){
        std::string value;
        for(const auto& entry:node)if(entry.first=="metadata"&&xml_attribute(entry.second,"key")==key){if(!value.empty())throw std::runtime_error("3MF contains ambiguous plate assignments");value=xml_attribute(entry.second,"value");}
        return value;
    };
    for(const auto& entry:xml.begin()->second)if(entry.first=="plate") {
        const int index=model_index(metadata(entry.second,"plater_id"),true)-1;
        if(!seen_plates.insert(index).second)throw std::runtime_error("3MF contains duplicate plates");
        PlateData* plate=nullptr;for(auto* candidate:document.plates)if(candidate->plate_index==index){if(plate)throw std::runtime_error("3MF contains duplicate plate identities");plate=candidate;}
        if(!plate)throw std::runtime_error("3MF plate assignments do not match the loaded project");
        // The pinned XML loader ignores failed enum parsing, truncates malformed
        // integer lists, clamps extruders below1, and converts plate flows >1 to
        // Standard. Reject those lossy cases before the staged import commits.
        std::set<std::string> routing_fields;
        for (const auto& item : entry.second) if (item.first == "metadata") {
            const auto key = xml_attribute(item.second, "key"), value = xml_attribute(item.second, "value");
            if (key != "filament_map_mode" && key != "filament_maps" && key != "filament_volume_maps") continue;
            if (!routing_fields.insert(key).second) throw std::runtime_error("3MF contains duplicate plate routing metadata; previous project preserved");
            if (key == "filament_map_mode") {
                ConfigOptionEnum<FilamentMapMode> mode;
                // Pinned bbs_3mf.cpp treats legacy Auto as inherited mode.
                if (value != "Auto" && !mode.deserialize(value))
                    throw std::runtime_error("3MF contains an unknown plate grouping mode that desktop would replace with Auto; previous project preserved");
                continue;
            }
            const auto material_count = document.config.option<ConfigOptionStrings>("filament_type")->size();
            bool standard_padding = true;
            std::istringstream tokens(value); std::string token; std::size_t count = 0;
            while (tokens >> token) {
                long long number = 0; std::size_t consumed = 0;
                try { number = std::stoll(token, &consumed); }
                catch (const std::exception&) { throw std::runtime_error("3MF contains malformed plate routing numbers; previous project preserved"); }
                if (consumed != token.size()) throw std::runtime_error("3MF contains truncated plate routing numbers; previous project preserved");
                if (key == "filament_maps" && (number < 1 || number > static_cast<long long>(document.config.option<ConfigOptionFloats>("nozzle_diameter")->size())))
                    throw std::runtime_error("3MF plate extruder assignment is outside the configured logical extruders; previous project preserved");
                if (key == "filament_volume_maps" && (number < 0 || number > 1))
                    throw std::runtime_error("3MF contains a plate flow override that the pinned desktop loader cannot preserve. Only Standard and High Flow plate overrides are supported; previous project preserved");
                if (count >= material_count && number != nvtStandard) standard_padding = false;
                ++count;
            }
            if (count && count != material_count) {
                const auto effective = active_config(document.config, &plate->config);
                const auto* mode = effective.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
                if (legacy_single_extruder && key == "filament_maps" && count < material_count &&
                    material_count <= std::size_t(EnforcerBlockerType::ExtruderMax) && mode && is_auto_filament_map_mode(mode->value)) {
                    // The parser already verified every entry names the sole
                    // extruder. Desktop pads remaining material slots with 1.
                    plate->config.option<ConfigOptionInts>("filament_map", true)->values.assign(material_count, 1);
                } else if (key == "filament_volume_maps" && count > material_count && standard_padding) {
                    auto* flows = plate->config.option<ConfigOptionInts>("filament_volume_map");
                    if (!flows || flows->size() != count)
                        throw std::runtime_error("Studio couldn't read the saved nozzle choices for plate " + std::to_string(index + 1) + ". Your current project was kept.");
                    flows->values.resize(material_count);
                } else {
                    throw std::runtime_error("The nozzle choices on plate " + std::to_string(index + 1) +
                        " don't match its filament slots. Review that plate in Bambu Studio. Your current project was kept.");
                }
            }
        }
        for(const auto& member:entry.second)if(member.first=="model_instance") {
            Member record{plate,model_index(metadata(member.second,"object_id"),true),model_index(metadata(member.second,"instance_id")),std::size_t(model_index(metadata(member.second,"identify_id"),true))};
            const auto identity=identities.emplace(record.identity,std::make_pair(record.object,record.instance));
            if(!identity.second&&identity.first->second!=std::make_pair(record.object,record.instance))throw std::runtime_error("3MF contains conflicting instance identities");
            members.push_back(record);
        }
    }
    if(seen_plates.size()!=document.plates.size())throw std::runtime_error("3MF is missing plate assignments; the previous project is unchanged");
    // The importer also assigns loaded_id through its lossy map. Anchor each
    // serialized object using a surviving identified instance, then recover
    // all of that object's explicit instance indices and stable identities.
    std::map<int,int> object_indices;
    for(const auto& member:members) {
        std::vector<std::pair<int,int>> matches;
        for(std::size_t o=0;o<document.model->objects.size();++o)for(std::size_t i=0;i<document.model->objects[o]->instances.size();++i)
            if(document.model->objects[o]->instances[i]->loaded_id==member.identity)matches.emplace_back(int(o),int(i));
        if(matches.size()>1||(matches.size()==1&&matches.front().second!=member.instance))throw std::runtime_error("3MF instance identities do not match its plate assignments");
        if(matches.size()==1){const auto inserted=object_indices.emplace(member.object,matches.front().first);if(!inserted.second&&inserted.first->second!=matches.front().first)throw std::runtime_error("3MF contains ambiguous object identities");}
    }
    for(auto* plate:document.plates)plate->objects_and_instances.clear();
    // Keep existing cross-plate membership intact. Editing commands that need
    // one unambiguous plate reject it; opening the document does not discard it.
    std::set<std::tuple<int,int,int>> assigned;
    for(const auto& member:members) {
        const auto found=object_indices.find(member.object);
        if(found==object_indices.end())throw std::runtime_error("3MF plate membership cannot be matched to its objects");
        const auto& instances=document.model->objects[found->second]->instances;
        if(std::size_t(member.instance)>=instances.size()||!assigned.emplace(member.plate->plate_index,found->second,member.instance).second)throw std::runtime_error("3MF plate membership is invalid or duplicated");
        auto* instance=instances[member.instance];
        if(instance->loaded_id!=0&&instance->loaded_id!=member.identity)throw std::runtime_error("3MF contains conflicting instance identities");
        instance->loaded_id=member.identity;member.plate->objects_and_instances.emplace_back(found->second,member.instance);
    }
}
Transform3d core_transform(const std::string& text,double unit=1) {
    auto result=Transform3d::Identity();if(text.empty())return result;
    std::istringstream stream(text);std::string token;
    for(int c=0;c<4;++c)for(int r=0;r<3;++r){if(!(stream>>token))throw std::runtime_error("3MF transform must contain twelve values");result(r,c)=model_number(token)*(c==3?unit:1);}
    if(stream>>token)throw std::runtime_error("3MF transform must contain twelve values");
    if(std::abs(result.linear().determinant())<1e-12)throw std::runtime_error("3MF contains a collapsed transform");
    return result;
}
constexpr char core_3mf_namespace[] = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02";

XmlTree core_xml(const XmlTree& input,const std::string& tag,const std::string& prefix,double unit, bool recovery = false) {
    static const std::map<std::string,std::set<std::string>> children={
        {"model",{"resources","build","metadata"}},{"resources",{"object","basematerials"}},{"object",{"mesh","components","metadata"}},
        {"basematerials",{"base"}},{"base",{}},
        {"mesh",{"vertices","triangles"}},{"vertices",{"vertex"}},{"triangles",{"triangle"}},
        {"components",{"component"}},{"build",{"item","metadata"}},{"vertex",{}},{"triangle",{}},{"component",{}},{"item",{}}};
    static const std::map<std::string,std::set<std::string>> attributes={
        {"model",{"unit","xml:lang","requiredextensions"}},{"resources",{}},{"object",{"id","name","partnumber","type","thumbnail"}},
        {"basematerials",{"id"}},{"base",{"name","displaycolor"}},
        {"mesh",{}},{"vertices",{}},{"triangles",{}},{"vertex",{"x","y","z"}},{"triangle",{"v1","v2","v3"}},
        {"components",{}},{"component",{"objectid","transform"}},{"build",{}},{"item",{"objectid","transform","printable","partnumber"}}};
    XmlTree output;std::set<std::string> seen_attributes;
    if(input.data().find_first_not_of(" \t\r\n")!=std::string::npos)throw std::runtime_error("3MF contains unexpected text in its model geometry");
    if(auto attrs=input.get_child_optional("<xmlattr>"))for(const auto& attr:*attrs) {
        if(!seen_attributes.insert(attr.first).second)throw std::runtime_error("3MF contains duplicate model attributes");
        if(attr.first=="xmlns"||attr.first.rfind("xmlns:",0)==0) {
            const auto core_namespace=prefix.empty()?"xmlns":"xmlns:"+prefix.substr(0,prefix.size()-1);
            if(attr.first==core_namespace&&attr.second.data()!=core_3mf_namespace)
                throw std::runtime_error("This 3MF changes its model format within the geometry. Export a plain mesh 3MF or STL.");
            continue;
        }
        if(!attributes.at(tag).count(attr.first)) {
            if (attr.first.size() >= 5 && attr.first.compare(attr.first.size()-5, 5, ":path") == 0)
                throw std::runtime_error("This 3MF contains an unresolved linked model reference.");
            if (recovery && tag == "triangle" && (attr.first == "paint_color" || attr.first == "paint_seam" ||
                attr.first == "paint_supports" || attr.first == "paint_fuzzy_skin")) continue;
            // Other apps (Shapr3D, CAD exporters) tag objects with production
            // UUIDs and triangles with material/colour references. Desktop
            // ignores both; the geometry stays exactly as the core spec says.
            static const std::set<std::string> material_references={"pid","pindex","p1","p2","p3"};
            if(attr.first.find(':')!=std::string::npos||material_references.count(attr.first))continue;
            throw std::runtime_error("This 3MF uses unsupported materials, colors, textures, or extensions. Export a plain mesh 3MF or STL.");
        }
        if(attr.first=="requiredextensions"&&!attr.second.data().empty())throw std::runtime_error("This 3MF requires an unsupported extension. Export a plain mesh 3MF or STL.");
        if(attr.first=="type"&&attr.second.data()!="model")throw std::runtime_error("This 3MF contains non-model objects. Export the printable meshes as 3MF or STL.");
        if(attr.first=="thumbnail"||attr.first=="requiredextensions")continue;
        output.put("<xmlattr>."+attr.first,attr.second.data());
    }
    if(tag=="vertex")for(const auto* axis:{"x","y","z"}) {std::ostringstream value;value<<std::setprecision(17)<<model_number(xml_attribute(input,axis))*unit;output.put(std::string("<xmlattr>.")+axis,value.str());}
    if(tag=="component"||tag=="item") {
        const auto transform=core_transform(xml_attribute(input,"transform"),unit);std::ostringstream value;value<<std::setprecision(17);
        for(int c=0;c<4;++c)for(int r=0;r<3;++r){if(c||r)value<<' ';value<<transform(r,c);}output.put("<xmlattr>.transform",value.str());
        const auto printable=xml_attribute(input,"printable");if(!printable.empty()&&printable!="0"&&printable!="1"&&printable!="true"&&printable!="false")throw std::runtime_error("3MF contains an invalid printable flag");
        if(tag=="item"&&!printable.empty())output.put("<xmlattr>.printable",printable=="0"||printable=="false"?"0":"1");
    }
    for(const auto& node:input)if(node.first!="<xmlattr>") {
        // Elements from other 3MF extensions (colour groups, base materials,
        // textures) carry no geometry; skip them like desktop. Geometry that
        // needs an extension is still refused through requiredextensions.
        if(node.first.rfind(prefix,0)!=0||node.first.substr(prefix.size()).find(':')!=std::string::npos)continue;
        const auto name=node.first.substr(prefix.size());
        if(!children.at(tag).count(name))throw std::runtime_error("This 3MF contains unsupported model data: "+name+". Export a plain mesh 3MF or STL.");
        if(name!="metadata")output.add_child(name,core_xml(node.second,name,prefix,unit,recovery));
    }
    return output;
}
using TriangleKey=std::array<long long,9>;
using GeometryCounts=std::map<TriangleKey,std::size_t>;
void count_triangle(GeometryCounts& counts,const std::array<Vec3d,3>& points) {
    std::array<std::array<long long,3>,3> vertices;
    for(int i=0;i<3;++i)for(int j=0;j<3;++j){const double value=points[i][j];if(!std::isfinite(value)||std::abs(value)>1e8)throw std::runtime_error("3MF transformed geometry is out of range");vertices[i][j]=std::llround(value*1000);}
    std::sort(vertices.begin(),vertices.end());TriangleKey key{};for(int i=0;i<3;++i)for(int j=0;j<3;++j)key[i*3+j]=vertices[i][j];++counts[key];
}
GeometryCounts import_core_geometry(const XmlTree& root,Model& model, bool check_display_budget,
                                    const std::function<void()>& check_cancel) {
    struct Object {std::string name;std::vector<Vec3d> vertices;std::vector<std::array<int,3>> triangles;std::vector<std::pair<int,Transform3d>> components;};
    std::map<int,Object> objects;
    if(root.count("resources")!=1||root.count("build")!=1)throw std::runtime_error("3MF needs one resources section and one build section");
    std::size_t source_count=0;
    // Base material resources are display properties. Keep the project's own
    // filament settings when importing geometry from another application.
    for(const auto& entry:root.get_child("resources"))if(entry.first=="object") {
        const auto& node=entry.second;const int id=model_index(xml_attribute(node,"id"),true);
        if(objects.count(id)||node.count("mesh")+node.count("components")!=1)throw std::runtime_error("3MF contains duplicate or incomplete objects");
        auto& object=objects[id];object.name=xml_attribute(node,"name","Object "+std::to_string(id));
        if(node.count("mesh")) {
            const auto& mesh=node.get_child("mesh");if(mesh.count("vertices")!=1||mesh.count("triangles")!=1)throw std::runtime_error("3MF contains an incomplete mesh");
            for(const auto& v:mesh.get_child("vertices"))if(v.first=="vertex") {
                const Vec3d source(model_number(xml_attribute(v.second,"x")),model_number(xml_attribute(v.second,"y")),model_number(xml_attribute(v.second,"z")));
                // Native triangle storage uses float coordinates. Check that
                // conversion loses less than a micron, then compare geometry
                // using those representable vertices (no rounding-bin false
                // rejection for values such as 10.0005 mm).
                const Vec3d stored=source.cast<float>().cast<double>();
                if((source-stored).cwiseAbs().maxCoeff()>0.0005)throw std::runtime_error("3MF coordinates are too large to preserve their precision; move the model closer to the origin and export again");
                object.vertices.push_back(stored);
            }
            for(const auto& t:mesh.get_child("triangles"))if(t.first=="triangle") {
                std::array<int,3> indices{model_index(xml_attribute(t.second,"v1")),model_index(xml_attribute(t.second,"v2")),model_index(xml_attribute(t.second,"v3"))};
                for(int index:indices)if(std::size_t(index)>=object.vertices.size())throw std::runtime_error("3MF triangle references a missing vertex");
                source_count = detail::checked_triangle_total(source_count, 1);
                object.triangles.push_back(indices);
            }
            if(object.triangles.empty())throw std::runtime_error("3MF contains an empty mesh");
        } else {
            for(const auto& c:node.get_child("components"))if(c.first=="component")object.components.emplace_back(model_index(xml_attribute(c.second,"objectid"),true),core_transform(xml_attribute(c.second,"transform")));
            if(object.components.empty())throw std::runtime_error("3MF contains an empty assembly");
        }
    }
    GeometryCounts result;std::size_t expanded=0, display_minimum=0;std::set<int> active;
    std::function<void(int,const Transform3d&,int)> visit=[&](int id,const Transform3d& transform,int depth){
        if(depth>10||!objects.count(id)||!active.insert(id).second)throw std::runtime_error("3MF contains a missing, cyclic, or excessively nested component");
        const auto& object=objects.at(id);
        if (check_display_budget) {
            display_minimum += minimum_display_triangles(object.triangles.size());
            if (display_minimum > document_display_triangle_budget)
                throw std::runtime_error(display_part_limit_message);
        }
        for(const auto& triangle:object.triangles){if(++expanded>max_source_triangles)throw std::runtime_error("3MF build exceeds the 3 million triangle limit");std::array<Vec3d,3> points;for(int i=0;i<3;++i)points[i]=transform*object.vertices[triangle[i]];count_triangle(result,points);}
        for(const auto& component:object.components)visit(component.first,transform*component.second,depth+1);active.erase(id);
    };
    // Validate every placed triangle before constructing any upstream mesh.
    for(const auto& item:root.get_child("build"))if(item.first=="item"){
        if (check_cancel) check_cancel();
        visit(model_index(xml_attribute(item.second,"objectid"),true),core_transform(xml_attribute(item.second,"transform")),0);
    }
    if(result.empty())throw std::runtime_error("3MF has no model geometry in its build");
    std::function<void(int,const Transform3d&,ModelObject&)> add_parts=[&](int id,const Transform3d& transform,ModelObject& target){
        const auto& object=objects.at(id);
        if(!object.triangles.empty()) {
            indexed_triangle_set mesh;mesh.vertices.reserve(object.vertices.size());mesh.indices.reserve(object.triangles.size());
            for(const auto& vertex:object.vertices)mesh.vertices.push_back(vertex.cast<float>());
            for(const auto& triangle:object.triangles)mesh.indices.emplace_back(triangle[0],triangle[1],triangle[2]);
            TriangleMesh triangle_mesh(std::move(mesh));if(triangle_mesh.volume()<0)triangle_mesh.flip_triangles();
            // Match bbs_3mf.cpp:5493-5527: center the mesh first, then
            // compose the component placement with that local center offset.
            // Replacing the offset would move geometry under rotation/scale.
            auto* volume=target.add_volume(std::move(triangle_mesh),ModelVolumeType::MODEL_PART,true);
            volume->name=object.name;
            volume->set_transformation(Geometry::Transformation(transform) * volume->get_transformation());
            volume->calculate_convex_hull();
        }
        for(const auto& component:object.components)add_parts(component.first,transform*component.second,target);
    };
    std::map<int,ModelObject*> built;
    for(const auto& item:root.get_child("build"))if(item.first=="item") {
        const int id=model_index(xml_attribute(item.second,"objectid"),true);auto found=built.find(id);
        if(found==built.end()){auto* object=model.add_object();object->name=objects.at(id).name;add_parts(id,Transform3d::Identity(),*object);found=built.emplace(id,object).first;}
        auto* instance=found->second->add_instance();instance->set_transformation(Geometry::Transformation(core_transform(xml_attribute(item.second,"transform"))));
        const auto printable=xml_attribute(item.second,"printable","1");instance->printable=printable!="0"&&printable!="false";
    }
    return result;
}
// A project from a newer Bambu Studio can store per-filament variant lists
// unresolved (one entry per nozzle variant). Rebuild the config from the
// project's own presets, keep every project value whose shape still fits, and
// list the ones taken from the presets. Leaves the config alone when it is
// already valid or the presets aren't available here.
void conform_project_config(Document& d, ProfileCatalog& catalog) {
    const auto* types = d.config.option<ConfigOptionStrings>("filament_type");
    if (!types || types->values.empty()) return;
    try {
        ProfileCatalog::validate_cardinalities(d.config, types->values.size());
        // Plates as the slicer sees them: plate routing is resolved first.
        for (const auto* plate : d.plates) {
            auto effective = active_config(d.config, &plate->config);
            const bool scoped = plate->config.has("filament_map_mode") || plate->config.has("filament_map") || plate->config.has("filament_volume_map");
            if (scoped) continue;  // routed plates are checked against their routing when they slice
            ProfileCatalog::validate_cardinalities(effective, types->values.size());
        }
        return;
    } catch (const std::exception&) {}
    const auto text = [&](const char* key) { const auto* option = d.config.option<ConfigOptionString>(key); return option ? option->value : std::string(); };
    json filaments = json::array();
    if (const auto* ids = d.config.option<ConfigOptionStrings>("filament_settings_id")) for (const auto& id : ids->values) filaments.push_back(id);
    const json selection = {{"printer", text("printer_settings_id")}, {"process", text("print_settings_id")}, {"filaments", filaments}};
    EffectiveProfile composed;
    bool generic_layout = false;
    try { composed = catalog.compose(selection); }
    catch (const std::exception&) {
        // The project's own (user) presets aren't on this iPad: borrow the
        // printer's default process and Bambu's generic filament of each type
        // for the layout only. The project's values still win where they fit.
        const auto fallback_process = text("default_print_profile");
        const auto at = fallback_process.find(" @");
        const auto suffix = at == std::string::npos ? std::string() : fallback_process.substr(at);
        // Bambu names some generics per nozzle size ("Generic PLA @BBL H2C 0.4 nozzle").
        const auto printer = text("printer_settings_id");
        const auto nozzle_at = printer.rfind(" nozzle");
        const auto size_at = nozzle_at == std::string::npos ? std::string::npos : printer.rfind(' ', nozzle_at - 1);
        const auto nozzle = size_at == std::string::npos ? std::string() : printer.substr(size_at);
        std::string last_error;
        for (const auto& pattern : {suffix + nozzle, suffix, std::string()}) {
            json generics = json::array();
            for (const auto& type : types->values) generics.push_back("Generic " + type + pattern);
            try { composed = catalog.compose({{"printer", printer}, {"process", fallback_process}, {"filaments", generics}}); generic_layout = true; break; }
            catch (const std::exception& error) { last_error = error.what(); }
        }
        if (!generic_layout) {
            if (std::getenv("STUDIO_CONFORM_TRACE")) std::cerr << "conform: generic presets unavailable: " << last_error << std::endl;
            return;
        }
    }
    // First keep every project value whose shape fits; if the nozzle identity
    // then disagrees with itself, take that identity from the presets too.
    static const std::set<std::string> nozzle_identity{"extruder_nozzle_stats", "extruder_nozzle_stats_new", "nozzle_volume_type",
        "extruder_type", "printer_extruder_variant", "printer_extruder_id", "print_extruder_variant", "print_extruder_id",
        "filament_extruder_variant", "filament_map", "filament_volume_map", "filament_nozzle_map", "filament_map_mode"};
    // What the note below names: the nozzle setup, and settings the project changed
    // itself (the file lists those against its system presets). A setting that only
    // followed a preset, or did not exist when the file was saved, takes this
    // version's preset value without a word: that is an ordinary version change.
    std::set<std::string> authored;
    if (const auto* different = d.config.option<ConfigOptionStrings>("different_settings_to_system"))
        for (const auto& entry : different->values) {
            std::size_t start = 0;
            while (start <= entry.size()) {
                const auto end = entry.find(';', start);
                const auto key = entry.substr(start, end == std::string::npos ? std::string::npos : end - start);
                if (!key.empty()) authored.insert(key);
                if (end == std::string::npos) break;
                start = end + 1;
            }
        }
    // Settings that belong to a preset; everything else in the file is the project's own
    // (purge volumes, filament colors, the nozzle setup).
    static const std::set<std::string> preset_keys = [] {
        std::set<std::string> keys;
        for (const auto* list : {&Preset::print_options(), &Preset::filament_options(), &Preset::printer_options()})
            keys.insert(list->begin(), list->end());
        return keys;
    }();
    const auto& defaults = FullPrintConfig::defaults();
    // A value the file never set is the engine's default: replacing that loses nothing.
    const auto worth_a_note = [&](const std::string& key, const ConfigOption* mine, const ConfigOption* preset) {
        if (mine->serialize() == preset->serialize()) return false;
        const auto* initial = defaults.option(key);
        // Compared by value: a default generic enum list has no names to serialize with.
        if (initial && initial->type() == mine->type() && *initial == *mine) return false;
        return nozzle_identity.count(key) > 0 || authored.count(key) > 0 || preset_keys.count(key) == 0;
    };
    DynamicPrintConfig merged;
    json from_presets;
    bool valid = false;
    for (const bool keep_identity : {true, false}) {
        merged = composed.config;
        // full_config omits this working map. Preserve its imported/default
        // presence and exact value rather than making readback add it anew.
        if(const auto* map=d.config.option("filament_map_2"))merged.set_key_value("filament_map_2",map->clone());
        from_presets = json::array();
        for (const auto& key : d.config.keys()) {
            const auto* mine = d.config.option(key);
            const auto* preset = merged.option(key);
            if (!mine || !preset || mine->type() != preset->type()) continue;
            const bool fits = !mine->is_vector() || static_cast<const ConfigOptionVectorBase*>(mine)->size() == static_cast<const ConfigOptionVectorBase*>(preset)->size();
            if (!fits || (!keep_identity && nozzle_identity.count(key))) {
                if (worth_a_note(key, mine, preset)) from_presets.push_back(key);
                continue;
            }
            merged.set_key_value(key, mine->clone());
        }
        try { ProfileCatalog::validate_cardinalities(merged, filaments.size()); valid = true; break; }
        catch (const std::exception& error) {
            if (std::getenv("STUDIO_CONFORM_TRACE")) std::cerr << "conform: merged config still invalid: " << error.what() << std::endl;
        }
    }
    if (!valid) return;
    d.config = std::move(merged);
    // Plate settings shaped for the other layout would undo the repair:
    // those plates use the project's value instead.
    for (auto* plate : d.plates) {
        for (const auto& key : plate->config.keys()) {
            const auto* mine = plate->config.option(key);
            const auto* global = d.config.option(key);
            if (std::find(routing_keys.begin(), routing_keys.end(), key) != routing_keys.end()) continue;
            if (mine && global && mine->is_vector() && global->is_vector() &&
                static_cast<const ConfigOptionVectorBase*>(mine)->size() != static_cast<const ConfigOptionVectorBase*>(global)->size()) {
                plate->config.erase(key);
                from_presets.push_back("plate " + std::to_string(plate->plate_index + 1) + ": " + key);
            }
        }
    }
    if (generic_layout)
        d.warnings.push_back({{"message", "This project uses presets that aren't on this iPad. Its settings were kept; the nozzle layout came from Bambu's generic presets."}});
    if (!from_presets.empty())
        d.warnings.push_back({{"message", std::to_string(from_presets.size()) + (from_presets.size() == 1 ? " setting" : " settings") +
                                " didn't fit this version's nozzle layout and came from the project's presets."},
                              {"settings", from_presets}});
}

ImportedWorkingView imported_working_view(const Document& document, const std::string& resources, const DynamicPrintConfig* authored_override=nullptr, const DynamicPrintConfig* plate_override=nullptr) {
    const auto& authored=authored_override?*authored_override:document.config;
    if (!expanded_variant_authoring(authored)) throw std::logic_error("Expanded authoring view requires an expanded source table");
    const auto active = active_index(document);
    const auto* plate = plate_override ? plate_override : document.plates.empty() ? nullptr : &document.plates[active]->config;
    auto source = active_config(authored, plate);
    Digest signature;signature.add(options(authored).dump());signature.add(plate ? options(*plate).dump() : "no-plate");signature.add(resources);signature.add(document.source);signature.add(document.provenance.value("opaque_project_rows",json::object()).dump());signature.add(document.provenance.value("producer_version",std::string()));
    const auto key=signature.finish();if(!authored_override && document.imported_working && document.imported_working->key==key)return *document.imported_working;
    const auto require=[](bool ok,const char* message){if(!ok)throw std::runtime_error(message);};
    // Some desktop dual-nozzle projects save one default multiplier even
    // though their printer cannot use fast purge. Keep the authored singleton
    // for editable export. Only the inactive working table needs every slot.
    auto* fast_multiplier = source.option<ConfigOptionFloats>("flush_multiplier_fast");
    const auto* default_fast_multiplier = FullPrintConfig::defaults().option("flush_multiplier_fast");
    const auto* nozzles = source.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const auto* supports_fast_purge = source.option<ConfigOptionBool>("support_fast_purge_mode");
    const auto* purge_mode = source.option<ConfigOptionEnum<PrimeVolumeMode>>("prime_volume_mode");
    const bool compact_inactive_fast_purge = fast_multiplier && fast_multiplier->size() == 1 &&
        default_fast_multiplier && *fast_multiplier == *default_fast_multiplier && nozzles &&
        nozzles->size() > 1 && nozzles->size() <= std::size_t(EnforcerBlockerType::ExtruderMax) &&
        supports_fast_purge && !supports_fast_purge->value && purge_mode && purge_mode->value == pvmDefault;
    if (compact_inactive_fast_purge) fast_multiplier->resize(nozzles->size());
    const auto* materials=source.option<ConfigOptionStrings>("filament_type");
    const auto* variants=source.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* self=source.option<ConfigOptionInts>("filament_self_index");
    const auto* maps=source.option<ConfigOptionInts>("filament_map");
    const auto* flows=source.option<ConfigOptionInts>("filament_volume_map");
    const auto* types=source.option<ConfigOptionEnumsGeneric>("extruder_type");
    require(materials&&variants&&self&&maps&&flows&&types,"Expanded project has incomplete authored variant identities");
    const auto count=materials->size(),rows=variants->size();
    require(count>0&&rows>count&&self->size()==rows&&maps->size()==count&&flows->size()==count,"Expanded project has ambiguous material row extents");
    std::set<std::pair<int,std::string>> identities;std::vector<std::size_t> selected;
    for(std::size_t i=0;i<rows;++i)require(self->values[i]>=1&&std::size_t(self->values[i])<=count&&identities.emplace(self->values[i],variants->values[i]).second,"Expanded project has invalid or duplicate material variant identities");
    (void)ProfileCatalog::nozzle_inventory(source); // Existing physical-count/capacity guard.
    const auto* stats=source.option<ConfigOptionStrings>("extruder_nozzle_stats_new");
    if(!stats||stats->values.empty()||std::any_of(stats->values.begin(),stats->values.end(),[](const auto& s){return s.empty();}))stats=source.option<ConfigOptionStrings>("extruder_nozzle_stats");
    require(stats&&!stats->values.empty()&&std::none_of(stats->values.begin(),stats->values.end(),[](const auto& s){return s.empty();}),"Expanded project lacks exact untranslated physical inventory");
    const auto inventory=get_extruder_nozzle_stats(stats->values);
    require(inventory.size()==types->size(),"Expanded project's physical inventory extent is inconsistent");
    for(const char* scope:{"printer","print"}) {
        const auto* ids=source.option<ConfigOptionInts>(std::string(scope)+"_extruder_id");
        const auto* names=source.option<ConfigOptionStrings>(std::string(scope)+"_extruder_variant");
        require(ids&&names&&ids->size()==names->size(),"Expanded project has incomplete printer or process variant identities");
        std::set<std::pair<int,std::string>> unique;
        for(std::size_t i=0;i<ids->size();++i)require(ids->values[i]>=1&&std::size_t(ids->values[i])<=types->size()&&unique.emplace(ids->values[i],names->values[i]).second,"Expanded project has invalid or duplicate printer/process variant identities");
        const auto* modes=source.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");require(modes&&modes->size()==types->size(),"Expanded project has incomplete physical flow modes");
        for(std::size_t e=0;e<inventory.size();++e)for(const auto& [flow,n]:inventory[e])if(n>0||int(flow)==modes->values[e]) {
            const auto expected=get_extruder_variant_string(static_cast<ExtruderType>(types->values[e]),flow);
            require(unique.count({int(e+1),expected})==1,"Expanded project lacks an exact printer/process variant for a potentially selected flow; legacy resolution was not called");
        }
    }
    const auto material_index=[&](std::size_t material,std::size_t extruder,NozzleVolumeType flow){
        require(extruder<types->size(),"Expanded project has an invalid saved logical extruder");
        const auto variant=get_extruder_variant_string(static_cast<ExtruderType>(types->values[extruder]),flow);
        std::optional<std::size_t> found;for(std::size_t i=0;i<rows;++i)if(self->values[i]==int(material+1)&&variants->values[i]==variant){require(!found,"Expanded project has an ambiguous material variant");found=i;}
        require(bool(found),"Expanded project has no exact material variant for a potentially selected flow");return *found;
    };
    // Auto seeds may point at a different configured nozzle. Resolve only
    // this working view to an exact retained identity, leaving saved routing intact.
    auto resolution_maps=maps->values,resolution_flows=flows->values;
    const auto* route_mode=source.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    require(route_mode,"Expanded project has no routing mode");
    for(std::size_t m=0;m<count;++m){
        for(std::size_t e=0;e<inventory.size();++e)for(const auto& [flow,n]:inventory[e])if(n>0)(void)material_index(m,e,flow);
        require(maps->values[m]>=1&&std::size_t(maps->values[m])<=inventory.size(),"Expanded project has an invalid saved plate mapping");
        auto e=std::size_t(maps->values[m]-1);auto flow=static_cast<NozzleVolumeType>(flows->values[m]);auto found=inventory[e].find(flow);
        if(found==inventory[e].end()||found->second<=0) {
            require(is_auto_filament_map_mode(route_mode->value),"Manual plate route has no matching physical nozzle; project preserved");
            bool available=false;
            for(std::size_t candidate=0;candidate<inventory.size()&&!available;++candidate)for(const auto& [candidate_flow,n]:inventory[candidate])if(n>0){e=candidate;flow=candidate_flow;available=true;break;}
            require(available,"Automatic route has no configured exact material variant");
            resolution_maps[m]=int(e+1);resolution_flows[m]=int(flow);
        }
        selected.push_back(material_index(m,e,flow));
    }
    const auto project_vector=[](const ConfigOption* original,const std::vector<std::size_t>& indices){
        std::unique_ptr<ConfigOption> expected(original->clone());
        auto* vector=static_cast<ConfigOptionVectorBase*>(expected.get());
        for(std::size_t i=0;i<indices.size();++i)vector->set_at(original,i,indices[i]);
        vector->resize(indices.size());
        return expected;
    };
    std::vector<std::vector<std::size_t>> material_rows_by_slot(count);
    for(std::size_t row=0;row<rows;++row)material_rows_by_slot[self->values[row]-1].push_back(row);
    std::vector<std::size_t> grouped_rows;
    for(const auto& indices:material_rows_by_slot)grouped_rows.insert(grouped_rows.end(),indices.begin(),indices.end());

    // Bambu's preset loader expects the variants of each material together.
    // Group only its temporary input. Selection and editing still refer to raw row indices.
    auto preset_input=authored;
    if (compact_inactive_fast_purge) preset_input.set_key_value("flush_multiplier_fast", fast_multiplier->clone());

    const auto group_material_option=[&](const std::string& key) {
        const auto* option=source.option(key);
        if(option&&option->is_vector()&&static_cast<const ConfigOptionVectorBase*>(option)->size()==rows)
            preset_input.set_key_value(key,project_vector(option,grouped_rows).release());
    };
    for(const auto& option:filament_options_with_variant)group_material_option(option);
    group_material_option("filament_self_index");

    // The loader restores variant overrides against the current system preset.
    // Keep that restoration off the temporary tables we validate and supply below.
    if (auto* dirty = preset_input.option<ConfigOptionStrings>("different_settings_to_system")) {
        require(dirty->size() <= count + 2, "The project's saved preset settings are unreadable.");
        for (std::size_t group = 0; group < dirty->values.size(); ++group) {
            std::vector<std::string> keys;
            require(unescape_strings_cstyle(dirty->values[group], keys), "The project's saved preset settings are unreadable.");
            keys.erase(std::remove_if(keys.begin(), keys.end(), [&](const std::string& option) {
                if (group == 0) return print_options_with_variant.count(option) != 0;
                if (group == count + 1)
                    return printer_options_with_variant_1.count(option) || printer_options_with_variant_2.count(option);
                return filament_options_with_variant.count(option) != 0;
            }), keys.end());
            dirty->values[group] = escape_strings_cstyle(keys);
        }
    }

    PresetBundle bundle;bundle.setup_directories();const auto loaded=bundle.load_vendor_configs_from_json((fs::path(resources)/"profiles").string(),"BBL",PresetBundle::LoadConfigBundleAttribute::LoadSystem,ForwardCompatibilitySubstitutionRule::Disable);
    require(loaded.first.empty()&&loaded.second>0,"Expanded working view could not load the exact bundled definitions");
    const auto producer=document.provenance.value("producer_version",std::string());require(!producer.empty(),"Expanded project is missing its parsed producer version");
    const auto* material_names = source.option<ConfigOptionStrings>("filament_settings_id");
    const auto device_widths = material_names
        ? detail::filament_device_widths(bundle, material_names->values) : ProfileCatalog::DeviceRowWidths{};
    std::map<std::string, std::vector<std::size_t>> device_offsets;
    bool incomplete_drying_limits = false;
    for (const auto& option : filament_dev_options) {
        const auto* raw = source.option(option);
        if (!raw) continue;
        const auto* cells = dynamic_cast<const ConfigOptionVectorBase*>(raw);
        require(cells != nullptr, "Saved filament drying settings have an invalid format.");
        auto offsets = detail::device_row_offsets(device_widths, option, count, cells->size());
        if (option == ams_drying_limits_key && offsets.empty()) {
            incomplete_drying_limits = true;
            source.erase(option);
            preset_input.erase(option);
            continue;
        }
        require(!offsets.empty(), "Couldn't match the saved drying settings to each filament. Your project was kept.");
        device_offsets.emplace(option, std::move(offsets));
    }
    bundle.load_config_model(document.source,preset_input,Semver(producer));

    // Preset inheritance may reorder or replace its variant table. Supply the
    // saved identities and their data together before asking Bambu to select rows.
    const auto restore_scope=[&](DynamicPrintConfig& config,const std::string& scope,
                                 const std::set<std::string>& options,std::size_t stride) {
        const auto id=scope+"_extruder_id",variant=scope+"_extruder_variant";
        const auto* ids=source.option<ConfigOptionInts>(id);
        config.set_key_value(id,ids->clone());
        config.set_key_value(variant,source.option(variant)->clone());
        for(const auto& key:options) {
            if(key==id||key==variant)continue;
            const auto* value=source.option(key);
            if(value&&value->is_vector()&&static_cast<const ConfigOptionVectorBase*>(value)->size()==ids->size()*stride)
                config.set_key_value(key,value->clone());
        }
    };
    restore_scope(bundle.printers.get_edited_preset().config,"printer",printer_options_with_variant_1,1);
    restore_scope(bundle.printers.get_edited_preset().config,"printer",printer_options_with_variant_2,2);
    restore_scope(bundle.prints.get_edited_preset().config,"print",print_options_with_variant,1);
    for(const char* key:{"extruder_type","nozzle_volume_type","nozzle_diameter"})
        bundle.project_config.set_key_value(key,source.option(key)->clone());
    // 2.9.1: the bundle's nozzles live in its nozzle_inventory; the project's own counts are its User layer here.
    for(std::size_t e=0;e<inventory.size();++e)bundle.nozzle_inventory.user_set_counts(int(e),inventory[e]);
    const auto restored=save_extruder_nozzle_stats_to_string(ExtruderNozzleStat(inventory).get_raw_stat());
    require(restored==stats->values,"Expanded working view changed the physical inventory representation");
    bundle.project_config.option<ConfigOptionStrings>("extruder_nozzle_stats",true)->values=restored;bundle.project_config.option<ConfigOptionStrings>("extruder_nozzle_stats_new",true)->values=restored;
    const auto exact=[](const ConfigOption* a,const ConfigOption* b){return a&&b&&a->type()==b->type()&&*a==*b;};
    // Repeated names may alias the edited preset across material slots.
    // Compose independent copies from exact authored per-material variants.
    auto printer_preset=bundle.printers.get_edited_preset();
    auto process_preset=bundle.prints.get_edited_preset();
    std::vector<Preset> material_presets;material_presets.reserve(count);
    require(bundle.filament_presets.size()==count,"Preset import changed the material count");
    for(std::size_t m=0;m<count;++m){
        const auto* loaded=bundle.filaments.find_preset(bundle.filament_presets[m],true);
        require(loaded!=nullptr,"Preset import lost a material profile");
        auto independent=*loaded;
        const auto& indices=material_rows_by_slot[m];
        require(!indices.empty(),"Material has no exact authored variant rows");
        for(const auto& option:filament_options_with_variant){
            const auto* original=source.option(option);if(!original)continue;
            require(original->is_vector(),"Authored material variant option is not a vector");
            if(static_cast<const ConfigOptionVectorBase*>(original)->size()!=rows)continue; // Existing same-shape checks still handle these rows.
            std::unique_ptr<ConfigOption> copy(original->clone());auto* vector=static_cast<ConfigOptionVectorBase*>(copy.get());
            for(std::size_t r=0;r<indices.size();++r)vector->set_at(original,r,indices[r]);vector->resize(indices.size());
            independent.config.set_key_value(option,copy.release());
        }
        for(const auto& option:filament_dev_options){
            const auto* original=source.option(option);if(!original)continue;
            const auto& offsets = device_offsets.at(option);
            std::unique_ptr<ConfigOption> copy(original->clone());
            auto* cells = static_cast<ConfigOptionVectorBase*>(copy.get());
            const auto width = offsets[m + 1] - offsets[m];
            if (width) cells->set(original, offsets[m], width);
            else cells->clear();
            independent.config.set_key_value(option, copy.release());
        }
        material_presets.push_back(std::move(independent));
    }
    auto full=bundle.full_config(false,resolution_maps,resolution_flows);
    // The calibration constructor deliberately omits UI/preset metadata groups.
    // Use it only for independent material variants; keep the normal bundle's
    // complete schema/metadata, then validate every copied value below.
    const auto independent_full=PresetBundle::construct_full_config(printer_preset,process_preset,bundle.project_config,material_presets,false,resolution_maps,resolution_flows);
    const auto apply_independent_materials=[&](DynamicPrintConfig& target,const DynamicPrintConfig& independent,std::size_t extent){
        auto keys=filament_options_with_variant;keys.insert("filament_self_index");
        for(const auto& option:keys){const auto* raw=source.option(option);if(!raw||!raw->is_vector()||static_cast<const ConfigOptionVectorBase*>(raw)->size()!=rows)continue;
            const auto* value=independent.option(option);require(value&&value->type()==raw->type()&&value->is_vector()&&static_cast<const ConfigOptionVectorBase*>(value)->size()==extent,"Independent material composition changed a required variant extent");target.set_key_value(option,value->clone());
        }
    };
    apply_independent_materials(full,independent_full,rows);
    for(const auto& option:filament_dev_options)if(const auto* original=source.option(option)){
        const auto* independent=independent_full.option(option);require(exact(original,independent),"Independent material composition changed device-specific authoring rows");full.set_key_value(option,independent->clone());
    }
    // Verify both machine and material tables before invoking the legacy resolver.
    for(const char* name:{"printer_extruder_id","printer_extruder_variant","print_extruder_id","print_extruder_variant"})
        require(exact(source.option(name),full.option(name)),"Studio couldn't match the saved printer and filament settings.");
    for(const char* name:{"filament_extruder_variant","filament_self_index"}) {
        const auto expected=project_vector(source.option(name),grouped_rows);
        require(exact(expected.get(),full.option(name)),"Studio couldn't match the saved printer and filament settings.");
    }
    auto working=bundle.full_config(true,resolution_maps,resolution_flows);
    const auto independent_working=PresetBundle::construct_full_config(printer_preset,process_preset,bundle.project_config,material_presets,true,resolution_maps,resolution_flows);
    apply_independent_materials(working,independent_working,count);
    const auto selected_scope_rows=[&](const char* scope) {
        const auto ids_name=std::string(scope)+"_extruder_id",names_name=std::string(scope)+"_extruder_variant";
        const auto* original_ids=source.option<ConfigOptionInts>(ids_name);const auto* original_names=source.option<ConfigOptionStrings>(names_name);
        const auto* resolved_ids=working.option<ConfigOptionInts>(ids_name);const auto* resolved_names=working.option<ConfigOptionStrings>(names_name);
        require(original_ids&&original_names&&resolved_ids&&resolved_names&&resolved_ids->size()==resolved_names->size(),"Working printer/process identities are incomplete");
        std::vector<std::size_t> indices;
        for(std::size_t r=0;r<resolved_ids->size();++r){std::optional<std::size_t> found;for(std::size_t i=0;i<original_ids->size();++i)if(original_ids->values[i]==resolved_ids->values[r]&&original_names->values[i]==resolved_names->values[r]){require(!found,"Working printer/process identity is ambiguous");found=i;}require(bool(found),"Working printer/process identity has no exact authored source row");indices.push_back(*found);}return indices;
    };
    const auto printer_rows=selected_scope_rows("printer"),process_rows=selected_scope_rows("print");
    std::size_t material_rows=0;
    // New per-material fields may be saved as one schema-default cell by
    // older producers. Keep compact authoring intact and expand only these
    // defaults for the engine. Other partial material tables are ambiguous.
    static const std::set<std::string> compact_material_defaults{
        "filament_idle_travel_cooling_enabled", "filament_pre_heating_enabled",
        "filament_prime_tower_speed_factor_curve", "filament_retract_length_toolchange",
        "filament_retract_restart_extra_toolchange", "fins_extrude_safe_temp",
        "min_temperature_when_ec"};
    const auto* multi_diameter = source.option<ConfigOptionBool>("multi_nozzle_diameter_mode");
    const bool single_installed_nozzle = inventory.size() == 1 &&
        std::count_if(inventory.front().begin(), inventory.front().end(), [](const auto& flow) { return flow.second > 0; }) == 1 &&
        std::any_of(inventory.front().begin(), inventory.front().end(), [](const auto& flow) { return flow.second == 1; }) &&
        (!multi_diameter || !multi_diameter->value);
    const bool trace_extents = std::getenv("STUDIO_CONFORM_TRACE") != nullptr;
    bool unsupported_extent = false;
    for(const auto& option:source.keys()){
        const auto* original=source.option(option);const auto* derived=working.option(option);require(bool(original),"Expanded authored option is missing");
        const bool material_variant=filament_options_with_variant.count(option)||option=="filament_extruder_variant"||option=="filament_self_index";
        const bool printer_variant=printer_options_with_variant_1.count(option)||printer_options_with_variant_2.count(option)||option=="printer_extruder_id"||option=="printer_extruder_variant";
        const bool process_variant=print_options_with_variant.count(option)||option=="print_extruder_id"||option=="print_extruder_variant";
        if(material_variant&&original->is_vector()&&static_cast<const ConfigOptionVectorBase*>(original)->size()==rows){
            const auto expected_full=project_vector(original,grouped_rows);
            require(exact(expected_full.get(),full.option(option)),"Preset import changed an authored material setting.");
            const auto expected=project_vector(original,selected);
            require(exact(expected.get(),derived),"Working material row differs from the exact saved-route source row");
            ++material_rows;continue;
        }
        if((printer_variant||process_variant)&&original->is_vector()){
            const auto* identity_ids=source.option<ConfigOptionInts>(printer_variant?"printer_extruder_id":"print_extruder_id");
            const std::size_t stride=printer_variant&&printer_options_with_variant_2.count(option)?2:1;
            if(static_cast<const ConfigOptionVectorBase*>(original)->size()==identity_ids->size()*stride) {
                require(exact(original,full.option(option)),"Preset import changed an authored machine or process setting.");
                const auto& row_indices=printer_variant?printer_rows:process_rows;
                std::vector<std::size_t> cells;
                for(const auto row:row_indices)for(std::size_t component=0;component<stride;++component)cells.push_back(row*stride+component);
                const auto expected=project_vector(original,cells);
                require(exact(expected.get(),derived),"Working printer/process values differ from their exact authored source identities");
                continue;
            }
        }
        if(filament_dev_options.count(option)){
            require(exact(original,full.option(option)),"Preset import changed authored device-specific filament data");working.set_key_value(option,original->clone());continue;
        }
        const bool same_shape=derived&&original->type()==derived->type()&&(!original->is_vector()||static_cast<const ConfigOptionVectorBase*>(original)->size()==static_cast<const ConfigOptionVectorBase*>(derived)->size());
        // Saved preset metadata retains its own length, independent of
        // resolved rows. In particular, system presets can gain compatible
        // printer profiles after the project was saved.
        const auto* inheritance = option == "inherits_group" ? dynamic_cast<const ConfigOptionStrings*>(original) : nullptr;
        if (same_shape || option == "filament_map_2" || option == "extruder_nozzle_stats_new" ||
            option == "different_settings_to_system" || option == "upward_compatible_machine" ||
            option == "wrapping_exclude_area" || (inheritance && inheritance->size() == count + 2)) {
            working.set_key_value(option, original->clone());
            continue;
        }
        if (compact_material_defaults.count(option) && original->is_vector() && derived && derived->type() == original->type() &&
            static_cast<const ConfigOptionVectorBase*>(original)->size() == 1 &&
            static_cast<const ConfigOptionVectorBase*>(derived)->size() == count) {
            const auto* def = print_config_def.get(option);
            if (def && def->default_value && def->default_value->type() == original->type() &&
                def->default_value->serialize() == original->serialize()) {
                working.set_key_value(option, project_vector(original, std::vector<std::size_t>(count, 0)).release());
                continue;
            }
        }
        // Without an explicit slot or diameter assignment, the single
        // installed nozzle has one dense slot and no per-material size choice.
        // Use only these verified resolver outputs for an empty authored table.
        if (single_installed_nozzle && option == "extruder_nozzle_slot") {
            const auto* saved = dynamic_cast<const ConfigOptionInts*>(original);
            const auto* resolved = dynamic_cast<const ConfigOptionInts*>(derived);
            if (saved && saved->values.empty() && resolved && resolved->values == std::vector<int>{0}) continue;
        }
        if (single_installed_nozzle && option == "filament_diameter_map") {
            const auto* saved = dynamic_cast<const ConfigOptionStrings*>(original);
            const auto* resolved = dynamic_cast<const ConfigOptionStrings*>(derived);
            if (saved && saved->values.empty() && resolved && resolved->size() == count &&
                std::all_of(resolved->values.begin(), resolved->values.end(), [](const auto& diameter) { return diameter.empty(); }))
                continue;
        }
        if (!trace_extents)
            throw std::runtime_error("Studio couldn't match the saved settings to its slicer version.");
        unsupported_extent = true;
        const auto extent=[](const ConfigOption* value) {
            return value&&value->is_vector()?static_cast<const ConfigOptionVectorBase*>(value)->size():0;
        };
        std::cerr << "project setting extent: " << option << " " << extent(original) << " -> " << extent(derived) << '\n';
    }
    if (incomplete_drying_limits)
        working.option<ConfigOptionStrings>(ams_drying_limits_key, true)->values.clear();
    require(!unsupported_extent, "Studio couldn't match the saved settings to its slicer version.");
    require(material_rows>1,"Expanded working view did not preserve the authored material table");
    for (const char* name : {"extruder_nozzle_stats", "nozzle_volume_type", "nozzle_diameter", "extruder_type"})
        require(exact(source.option(name), working.option(name)), "Working view changed the physical nozzle inventory");
    // Older archives only wrote the legacy count key. The working copy can
    // carry the newer spelling provided it mirrors those exact saved counts.
    const auto* saved_new_stats = source.option("extruder_nozzle_stats_new");
    require(exact(saved_new_stats ? saved_new_stats : stats, working.option("extruder_nozzle_stats_new")),
            "Working view changed the physical nozzle inventory");
    const auto validation=ProfileCatalog::validate_cardinalities(working,count);
    ImportedWorkingView view;
    if (is_auto_filament_map_mode(route_mode->value)) {
        // Apply the entire verified table at slice time. The seed view is still
        // used for settings edits, thumbnails and package metadata.
        auto keys = filament_options_with_variant;
        keys.insert("filament_self_index");
        const std::set<std::string> compact_per_material{
            "filament_flush_temp_fast", "filament_retract_length_toolchange", "filament_retract_restart_extra_toolchange"};
        std::vector<std::size_t> grouped_materials;
        for (const auto row : grouped_rows) grouped_materials.push_back(std::size_t(self->values[row] - 1));
        for (const auto& option : keys) {
            const auto* raw = dynamic_cast<const ConfigOptionVectorBase*>(source.option(option));
            if (!raw) continue;
            if (raw->size() == rows) {
                view.slice_variants.set_key_value(option, full.option(option)->clone());
            } else if (raw->size() == count && compact_per_material.count(option)) {
                // These settings can be saved once per material. Share each
                // saved cell across that material's variants in the engine copy.
                view.slice_variants.set_key_value(option, project_vector(raw, grouped_materials).release());
            } else {
                // The exact original variant data is incomplete. Continue with
                // the resolved seed and its existing post-slice safety check.
                view.slice_variants.clear();
                break;
            }
        }
    }
    view.key=key;view.config=std::move(working);view.status={{"view_token",key},{"resolved_seed_maps",resolution_maps},{"resolved_seed_flows",resolution_flows},{"selected_raw_rows",selected},{"selected_printer_rows",printer_rows},{"selected_process_rows",process_rows},{"material_edits","fenced_single_variant_only"},{"state","validated_expanded_authoring"},{"validated",true},{"editable",true},{"slice_allowed",true},{"display_seed_only",false},{"typed_authored_rows_preserved",true},{"complete_source_fidelity_qualified",false},{"unrecognized_source_keys",document.provenance.value("unrecognized_setting_keys",json::array())},{"resolved_materials",count},{"expanded_material_variant_rows",rows},{"checked_material_option_rows",material_rows},{"validation",validation}};
    if(!authored_override)document.imported_working=std::make_unique<ImportedWorkingView>(view);return view;
}

// Apply a resolved editor delta to its exact authoring rows. The source table,
// including other nozzles and unused materials, remains the persistent state.
DynamicPrintConfig merge_imported_working_edits(const Document& document, const std::string& resources,
                                               const DynamicPrintConfig& edited) {
    const auto view=imported_working_view(document, resources);
    DynamicPrintConfig result=document.config;
    const auto count=view.config.option<ConfigOptionStrings>("filament_type")->size();
    std::vector<std::set<std::string>> dirty(count+2);
    if(const auto* old=result.option<ConfigOptionStrings>("different_settings_to_system")) {
        if(old->size()>dirty.size())throw std::runtime_error("Invalid preset difference group count; project preserved");
        for(std::size_t i=0;i<old->size();++i){std::vector<std::string> keys;if(!unescape_strings_cstyle(old->values[i],keys))throw std::runtime_error("Invalid preset difference keys; project preserved");dirty[i].insert(keys.begin(),keys.end());}
    }
    const std::set<std::string> identities{"filament_type","filament_settings_id","filament_self_index","filament_extruder_variant",
        "printer_settings_id","print_settings_id","printer_extruder_id","printer_extruder_variant","print_extruder_id","print_extruder_variant",
        "nozzle_diameter","extruder_type","nozzle_volume_type","extruder_nozzle_stats","extruder_nozzle_stats_new"};
    const auto in_scope=[](const std::vector<std::string>& keys,const std::string& key){return std::find(keys.begin(),keys.end(),key)!=keys.end();};
    std::vector<std::string> changed;
    for(const auto& key:edited.keys()) {
        const auto* before=view.config.option(key);const auto* after=edited.option(key);const auto* raw=result.option(key);
        if(before&&after&&before->type()==after->type()&&*before==*after)continue;
        if(!before||!after||!raw||before->type()!=after->type()||raw->type()!=after->type()||identities.count(key))
            throw std::runtime_error("Setting "+key+" requires a print setup edit; source variants were preserved");
        changed.push_back(key);
        const bool filament=filament_options_with_variant.count(key);
        const bool printer=printer_options_with_variant_1.count(key)||printer_options_with_variant_2.count(key);
        const bool process=print_options_with_variant.count(key);
        if((filament||printer||process)&&raw->is_vector()) {
            const auto rows=view.status.at(filament?"selected_raw_rows":printer?"selected_printer_rows":"selected_process_rows").get<std::vector<std::size_t>>();
            const std::size_t stride=printer&&printer_options_with_variant_2.count(key)?2:1;
            const auto* selected=dynamic_cast<const ConfigOptionVectorBase*>(after);
            const auto* original=dynamic_cast<const ConfigOptionVectorBase*>(before);
            auto replacement=std::unique_ptr<ConfigOption>(raw->clone());auto* table=static_cast<ConfigOptionVectorBase*>(replacement.get());
            if(!selected||!original||selected->size()!=rows.size()*stride||original->size()!=selected->size())throw std::runtime_error("Edited variant extent changed; project preserved");
            for(std::size_t i=0;i<rows.size();++i)for(std::size_t c=0;c<stride;++c) {
                const auto target=rows[i]*stride+c, source=i*stride+c;
                if(target>=table->size())throw std::runtime_error("Edited variant row is missing; project preserved");
                table->set_at(after,target,source);
                if(filament&&original->vserialize()[source]!=selected->vserialize()[source])dirty[i+1].insert(key);
            }
            result.set_key_value(key,replacement.release());
        } else {
            if(raw->is_vector()&&static_cast<const ConfigOptionVectorBase*>(raw)->size()!=static_cast<const ConfigOptionVectorBase*>(after)->size())
                throw std::runtime_error("Edited material extent changed; project preserved");
            result.set_key_value(key,after->clone());
            if(in_scope(Preset::filament_options(),key))for(std::size_t i=0;i<count;++i)dirty[i+1].insert(key);
        }
        if(in_scope(Preset::print_options(),key))dirty.front().insert(key);
        if(in_scope(Preset::printer_options(),key))dirty.back().insert(key);
    }
    std::vector<std::string> encoded;for(const auto& group:dirty)encoded.push_back(escape_strings_cstyle(std::vector<std::string>(group.begin(),group.end())));
    result.set_key_value("different_settings_to_system",new ConfigOptionStrings(std::move(encoded)));
    const auto resolved=imported_working_view(document,resources,&result);
    for(const auto& key:changed){const auto* wanted=edited.option(key);const auto* actual=resolved.config.option(key);if(!actual||wanted->type()!=actual->type()||*wanted!=*actual)throw std::runtime_error("Edited source row did not resolve exactly: "+key);}
    return result;
}

void preflight_large_linked_mesh(ModelPackage& package, const XmlTree& root,
                                 const std::function<void()>& check_cancel) {
    if (xml_attribute(root, "xmlns:p") != "http://schemas.microsoft.com/3dmanufacturing/production/2015/06") return;
    const auto only_child = [](const XmlTree& parent, std::string_view name) -> const XmlTree* {
        const XmlTree* match = nullptr;
        for (const auto& [tag, node] : parent) {
            if (tag == "<xmlattr>") continue;
            if (tag != name || match) return nullptr;
            match = &node;
        }
        return match;
    };
    const auto resources = root.get_child_optional("resources");
    const auto build = root.get_child_optional("build");
    if (!resources || !build) return;
    const auto* item = only_child(*build, "item");
    const auto* object = only_child(*resources, "object");
    if (!item || !object || !xml_attribute(*item, "p:path").empty()) return;
    const auto id = xml_attribute(*object, "id");
    if (id.empty() || xml_attribute(*item, "objectid") != id) return;
    const auto* components = only_child(*object, "components");
    if (!components) return;
    const auto* component = only_child(*components, "component");
    if (!component) return;
    const auto target = xml_attribute(*component, "p:path");
    const auto target_id = xml_attribute(*component, "objectid");
    if (target.rfind("/3D/Objects/", 0) != 0 || fs::path(target).extension() != ".model" || target_id.empty()) return;
    const int index = mz_zip_reader_locate_file(&package.zip, target.c_str() + 1, nullptr, MZ_ZIP_FLAG_CASE_SENSITIVE);
    mz_zip_archive_file_stat info{};
    if (index >= 0 && mz_zip_reader_file_stat(&package.zip, mz_uint(index), &info) &&
        info.m_uncomp_size > ModelPackage::max_tree_xml_bytes &&
        package.linked_mesh_exceeds_face_limit(info, target_id, check_cancel))
        throw std::runtime_error("This project exceeds the 4 million triangle limit for full-resolution editing. Your current project and original file were preserved.");
}

// Only Bambu's local, one-level production links are recoverable. Flatten
// them into the core reader's object table without loading any vendor config.
// Object IDs are scoped to a part, so never resolve a missing ID in another file.
void resolve_recovery_meshes(ModelPackage& package, XmlTree& root, const std::string& part,
                             std::size_t model_count, const std::function<void()>& check_cancel) {
    constexpr auto production = "http://schemas.microsoft.com/3dmanufacturing/production/2015/06";
    const auto check_model = [&](XmlTree& model) {
        if (xml_attribute(model, "xmlns") != core_3mf_namespace ||
            xml_attribute(model, "xmlns:p") != production ||
            xml_attribute(model, "unit", "millimeter") != xml_attribute(root, "unit", "millimeter") ||
            model.count("resources") != 1 || model.count("build") != 1)
            throw std::runtime_error("This linked 3MF has incompatible model files.");
        auto& attrs = model.get_child("<xmlattr>");
        if (xml_attribute(model, "requiredextensions") == "p") attrs.erase("requiredextensions");
    };
    if (model_count == 1 && xml_attribute(root, "requiredextensions") != "p") return;
    check_model(root);
    if (model_count == 1) return;
    if (part != LinkedPlateProject::main_part || model_count > 257)
        throw std::runtime_error("This 3MF has too many or unsupported linked models for geometry recovery.");
    const auto rels = package.resolve(LinkedPlateProject::model_rels);
    if (package.entry(rels).m_uncomp_size > LinkedPlateProject::metadata_limit)
        throw std::runtime_error("3MF model relationships exceed the allowed size.");
    const auto relationships = parse_model_xml(package.read(rels));
    if (relationships.size() != 1 || relationships.begin()->first != "Relationships" ||
        xml_attribute(relationships.begin()->second, "xmlns") != "http://schemas.openxmlformats.org/package/2006/relationships")
        throw std::runtime_error("3MF has invalid model relationships.");
    std::map<std::string, std::map<int, int>> links;
    for (const auto& [tag, rel] : relationships.begin()->second) {
        if (tag == "<xmlattr>") continue;
        const auto target = xml_attribute(rel, "Target");
        if (tag != "Relationship" || xml_attribute(rel, "TargetMode", "Internal") != "Internal" ||
            xml_attribute(rel, "Type") != "http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" ||
            target.rfind("/3D/Objects/", 0) != 0 || fs::path(target).extension() != ".model" ||
            package.resolve(target) != target.substr(1) || !links.try_emplace(target).second)
            throw std::runtime_error("3MF has an unsafe or ambiguous linked model.");
    }
    if (links.size() + 1 != model_count) throw std::runtime_error("3MF model links are incomplete.");
    auto& resources = root.get_child("resources");
    std::set<int> reserved;
    for (const auto& [tag, object] : resources)
        if (tag == "object") reserved.insert(model_index(xml_attribute(object, "id"), true));
    for (const auto& [tag, item] : root.get_child("build"))
        if (tag == "item" && !reserved.count(model_index(xml_attribute(item, "objectid"), true)))
            throw std::runtime_error("3MF build references a missing object.");
    int next = 1;
    for (auto& [tag, object] : resources) {
        if (tag != "object") continue;
        if (object.count("components") != 1) throw std::runtime_error("Unsupported linked 3MF assembly.");
        for (auto& [name, component] : object.get_child("components")) {
            if (name != "component") continue;
            auto link = links.find(xml_attribute(component, "p:path"));
            if (link == links.end() || xml_attribute(object, "xmlns:p", production) != production ||
                xml_attribute(object.get_child("components"), "xmlns:p", production) != production ||
                xml_attribute(component, "xmlns:p", production) != production)
                throw std::runtime_error("3MF component has an undeclared model link.");
            const int id = model_index(xml_attribute(component, "objectid"), true);
            while (reserved.count(next)) ++next;
            const auto [entry, inserted] = link->second.emplace(id, next);
            if (inserted) ++next;
            auto& attrs = component.get_child("<xmlattr>");
            attrs.erase("p:path");
            attrs.put("objectid", entry->second);
        }
    }
    auto bytes = package.entry(part).m_uncomp_size;
    for (const auto& [target, ids] : links) {
        if (check_cancel) check_cancel();
        const auto path = target.substr(1);
        bytes += package.entry(path).m_uncomp_size;
        if (bytes > ModelPackage::max_tree_xml_bytes)
            throw std::runtime_error("3MF geometry recovery exceeds the 128 MiB XML limit.");
        package.validate_content_type(path);
        auto xml = parse_model_xml(package.read(path));
        if (xml.size() != 1 || xml.begin()->first != "model" || ids.empty())
            throw std::runtime_error("3MF contains an invalid or unused linked model.");
        auto& model = xml.begin()->second;
        check_model(model);
        if (!xml_attribute(model, "requiredextensions").empty() || model.get_child("build").count("item"))
            throw std::runtime_error("3MF contains an unsupported nested build.");
        std::set<int> seen;
        for (auto& [tag, object] : model.get_child("resources")) {
            if (tag != "object") throw std::runtime_error("3MF contains unsupported linked resources.");
            const auto id = model_index(xml_attribute(object, "id"), true);
            if (!ids.count(id) || !seen.insert(id).second || object.count("mesh") != 1 || object.count("components"))
                throw std::runtime_error("3MF contains ambiguous or nested linked meshes.");
            object.put("<xmlattr>.id", ids.at(id));
            resources.add_child("object", object);
        }
        if (seen.size() != ids.size()) throw std::runtime_error("3MF component references a missing mesh.");
    }
}

std::unique_ptr<Document> read_3mf(const std::string& path,const Document& current,
                                   const std::function<void()>& check_cancel = {}, bool check_display_budget = false,
                                   bool geometry_only = false) {
    ModelPackage package(path);
    const auto part = package.model_part();
    const auto main = package.entry(part);
    if (main.m_uncomp_size > ModelPackage::max_tree_xml_bytes) {
        if (geometry_only || part != "3D/3dmodel.model" || !package.declares_large_bambu_project(main, check_cancel))
            throw std::runtime_error("3MF model XML exceeds the 128 MiB limit for mesh import");
        package.validate_content_type(part);
        package.resolve("Metadata/project_settings.config");
        package.resolve("Metadata/model_settings.config");
        return read_project(path);
    }
    auto xml = parse_model_xml(package.read(part));
    if(xml.size()!=1)throw std::runtime_error("3MF contains an invalid model document");
    auto& named=*xml.begin();const auto colon=named.first.find(':');const std::string prefix=colon==std::string::npos?"":named.first.substr(0,colon+1);
    if(named.first!=prefix+"model")throw std::runtime_error("3MF contains no model element");
    auto& root=named.second;
    const auto ns = root.get_optional<std::string>(
        prefix.empty() ? "<xmlattr>.xmlns" : "<xmlattr>.xmlns:" + prefix.substr(0, prefix.size() - 1));
    // Some mesh exporters, including JSCAD, omit the default namespace. Read
    // their unprefixed geometry only through the validated generic package path.
    if (ns ? *ns != core_3mf_namespace : !prefix.empty())
        throw std::runtime_error("3MF uses an unsupported model format");
    bool is_bambu_project=false;
    if (ns) {
        for (const auto& node : root) {
            if (node.first == prefix + "metadata" && xml_attribute(node.second, "name") == "Application" &&
                node.second.data().rfind("BambuStudio-", 0) == 0) {
                is_bambu_project = true;
                break;
            }
        }
    }
    if(is_bambu_project && !geometry_only) {
        if (prefix.empty()) preflight_large_linked_mesh(package, root, check_cancel);
        // The upstream Bambu loader constructs its own model. Release the
        // classification tree before it starts to avoid retaining both.
        xml.clear();
        return read_project(path);
    }
    std::size_t models=0;for(const auto& name:package.inventory.at("parts"))if(lower_ascii(fs::path(name.get<std::string>()).extension().string())==".model")++models;
    if (geometry_only && is_bambu_project && prefix.empty())
        resolve_recovery_meshes(package, root, part, models, check_cancel);
    else if(models!=1)throw std::runtime_error("This 3MF contains linked model files. Export a single-model mesh 3MF or STL to preserve all geometry.");
    package.validate_content_type(part);
    const std::map<std::string,double> units={{"micron",0.001},{"millimeter",1},{"centimeter",10},{"inch",25.4},{"foot",304.8},{"meter",1000}};
    const auto unit=xml_attribute(root,"unit","millimeter");if(!units.count(unit))throw std::runtime_error("3MF contains an unsupported measurement unit");
    auto normalized=core_xml(root,"model",prefix,units.at(unit),geometry_only);normalized.put("<xmlattr>.unit","millimeter");normalized.put("<xmlattr>.xmlns",core_3mf_namespace);
    xml.clear();
    auto d=std::make_unique<Document>();
    const auto expected=import_core_geometry(normalized,*d->model,check_display_budget,check_cancel);
    canonicalize_new_single_volume_origins(*d->model);
    validate_model(*d->model);GeometryCounts actual;
    for(const auto* object:d->model->objects)for(const auto* instance:object->instances)for(const auto* volume:object->volumes) {
        const auto transform=instance->get_matrix()*volume->get_matrix();const auto& mesh=volume->mesh().its;
        for(const auto& triangle:mesh.indices){std::array<Vec3d,3> points;for(int i=0;i<3;++i)points[i]=transform*mesh.vertices[triangle[i]].cast<double>();count_triangle(actual,points);}
    }
    std::size_t repaired_slivers=0;
    if(actual!=expected){
        // Mesh loading stores float coordinates, so a coordinate sitting on a
        // half-micron can round the other way: match those within 2 µm. Mesh
        // loading also drops zero-area triangles, as desktop's repair does.
        // Anything else that changed is refused.
        const auto zero_area=[](const TriangleKey& key){
            const Vec3d a(key[0],key[1],key[2]),b(key[3],key[4],key[5]),c(key[6],key[7],key[8]);
            return (b-a).cross(c-a).norm()<1.0;
        };
        const auto close=[](const TriangleKey& x,const TriangleKey& y){
            for(int v=0;v<3;++v){bool found=false;
                for(int w=0;w<3&&!found;++w)found=std::abs(x[v*3]-y[w*3])<=2&&std::abs(x[v*3+1]-y[w*3+1])<=2&&std::abs(x[v*3+2]-y[w*3+2])<=2;
                if(!found)return false;}
            return true;
        };
        std::vector<TriangleKey> missing,extra;std::size_t source_triangles=0;
        for(const auto& [key,count]:expected){source_triangles+=count;const auto found=actual.find(key);const auto have=found==actual.end()?0:found->second;for(std::size_t i=have;i<count;++i)missing.push_back(key);}
        for(const auto& [key,count]:actual){const auto found=expected.find(key);const auto have=found==expected.end()?0:found->second;for(std::size_t i=have;i<count;++i)extra.push_back(key);}
        std::vector<bool> used(extra.size(),false);std::size_t changed=0,slivers=0;
        for(const auto& key:missing){
            bool matched=false;
            for(std::size_t j=0;j<extra.size()&&!matched;++j)if(!used[j]&&close(key,extra[j])){used[j]=true;matched=true;}
            if(matched)continue;
            if(zero_area(key))++slivers;else ++changed;
        }
        const auto unmatched_extra=std::count(used.begin(),used.end(),false);
        if(changed||unmatched_extra)throw std::runtime_error("This 3MF could not preserve all model geometry and placement ("+std::to_string(changed+unmatched_extra)+" of "+std::to_string(source_triangles)+" triangles changed). Export a plain mesh 3MF or STL; the previous project is unchanged.");
        repaired_slivers=slivers;
    }
    d->config=current.config;d->source=path;d->provenance=current.provenance;d->provenance["kind"]="generic_3mf";d->provenance["source"]=fs::path(path).filename().string();
    if(repaired_slivers)d->warnings.push_back({{"message",std::to_string(repaired_slivers)+" zero-area triangles were removed, as Bambu Studio does."}});
    // Like desktop's import from other apps: rest every object on the bed and,
    // when the build starts off the plate, centre it on the plate.
    for(auto* object:d->model->objects)object->ensure_on_bed();
    if(const auto* bed=current.config.option<ConfigOptionPoints>("printable_area");bed&&bed->values.size()>=3&&!d->model->objects.empty()){
        BoundingBoxf area;for(const auto& point:bed->values)area.merge(point);
        const auto build=d->model->bounding_box();
        const bool inside=build.min.x()>=area.min.x()&&build.min.y()>=area.min.y()&&build.max.x()<=area.max.x()&&build.max.y()<=area.max.y();
        if(!inside){
            const Vec2d shift=area.center()-Vec2d(build.center().x(),build.center().y());
            for(auto* object:d->model->objects){for(auto* instance:object->instances)instance->set_offset(instance->get_offset()+Vec3d(shift.x(),shift.y(),0));object->invalidate_bounding_box();}
            d->warnings.push_back({{"message","The model was off the plate, so it was centered on the plate."}});
        }
    }
    if (geometry_only) d->source.clear();
    else for(auto* object:d->model->objects)object->input_file=path;
    d->warnings.push_back({{"message","Imported 3MF model geometry and placement. Settings from the source file were not imported; the current printer, process, and filament settings are retained. Save as a new Bambu Studio project."}});
    reset_single_plate(*d);return d;
}

json paint(const FacetsAnnotation& annotation, std::size_t count) {
    Digest digest;std::size_t painted=0;
    if (!annotation.empty()) for (std::size_t i=0; i<count; ++i) {
        const auto value = annotation.get_triangle_as_string(int(i));
        if (!value.empty()){digest.add(std::to_string(i)+":"+value+";");++painted;}
    }
    return {{"sha256",digest.finish()},{"painted_triangles",painted}};
}

// What a grouping estimate depends on besides its configuration: geometry,
// placement, paint, per-object settings, plate membership and custom G-code.
// Raw buffers keep this cheap next to the slice it saves.
std::string routing_estimate_fingerprint(const Document& d) {
    Digest digest;
    auto bytes = [&](const void* data, std::size_t size) { digest.add(std::string(static_cast<const char*>(data), size)); };
    for (const auto* o : d.model->objects) {
        digest.add(o->name + "\n" + options(o->config.get()).dump() + "\n");
        const auto& profile = o->layer_height_profile.get(); bytes(profile.data(), profile.size() * sizeof(profile[0]));
        for (const auto& range : o->layer_config_ranges)
            digest.add(std::to_string(range.first.first) + "," + std::to_string(range.first.second) + options(range.second.get()).dump());
        for (const auto* i : o->instances) digest.add(matrix(i->get_matrix()).dump() + (i->printable ? "P" : "N"));
        for (const auto* v : o->volumes) {
            digest.add(std::to_string(int(v->type())) + options(v->config.get()).dump() + matrix(v->get_matrix()).dump());
            const auto& its = v->mesh().its;
            bytes(its.vertices.data(), its.vertices.size() * sizeof(its.vertices[0]));
            bytes(its.indices.data(), its.indices.size() * sizeof(its.indices[0]));
            const auto count = v->mesh().facets_count();
            for (const auto* facets : {&v->supported_facets, &v->seam_facets, &v->mmu_segmentation_facets, &v->fuzzy_skin_facets})
                digest.add(paint(*facets, count).dump());
        }
    }
    for (const auto& plate : d.model->plates_custom_gcodes) {
        digest.add("plate" + std::to_string(plate.first) + ":" + std::to_string(int(plate.second.mode)));
        for (const auto& item : plate.second.gcodes)
            digest.add(std::to_string(item.print_z) + "," + std::to_string(int(item.type)) + "," + std::to_string(item.extruder) + item.color + item.extra);
    }
    for (const auto* p : d.plates) digest.add(json(p->objects_and_instances).dump() + std::to_string(p->plate_index));
    return digest.finish();
}

// Semantic archive check ignores transient IDs/cache paths and compares actual
// world-space triangle geometry, config, paint, adaptive layers and plate maps.
const std::array<const char*,7> host_credential_keys={"print_host","print_host_webui","printhost_apikey","printhost_cafile","printhost_user","printhost_password","printhost_port"};
// The same refusal semantics() makes, without building the whole comparison.
void require_no_host_credentials(const DynamicPrintConfig& config) {
    for(const auto* key:host_credential_keys)
        if(const auto* option=config.option(key);option&&option->serialize()!="")
            throw std::runtime_error("Project export omits printer-host credentials; clear unsupported host configuration before saving");
}
void require_exportable(const Document& d) {
    require_no_host_credentials(d.config);
    for(const auto* o:d.model->objects)
        if(!o->cut_connectors.empty())throw std::runtime_error("Pending cut connectors are not supported by project export");
}
json semantics(const Document& d) {
    auto config=options(d.config);
    for(const auto* key:host_credential_keys) {
        if(config.contains(key)&&config.at(key)!="")throw std::runtime_error("Project export omits printer-host credentials; clear unsupported host configuration before saving");
        config.erase(key);
    }
    // This is an archive compatibility copy of extruder_nozzle_stats. The
    // reader restores it to the live key above; do not compare an empty source
    // copy against the exporter's populated compatibility copy.
    config.erase("extruder_nozzle_stats_new");
    json result = {{"opaque_project_rows", d.provenance.value("opaque_project_rows",json::object())}, {"config", config}, {"objects", json::array()}, {"plates", json::array()},
        {"assembly_tree", d.model->get_assembly_tree_json_str()}, {"assembly_steps", d.model->get_assembly_steps_json_str()},
        {"assembly_model", d.model->get_assembly_model_json_str()},{"auxiliaries",d.auxiliaries},{"presets",json::array()},{"custom_gcode",json::array()}};
    if (d.saved_ams_slots) {
        Digest digest;
        digest.add(*d.saved_ams_slots);
        result["ams_slot_map_sha256"] = digest.finish();
    }
    for(const auto* p:d.presets)result["presets"].push_back({{"name",p->name},{"type",int(p->type)},{"config",options(p->config)}});
    for(const auto& plate:d.model->plates_custom_gcodes){json gcodes=json::array();for(const auto& item:plate.second.gcodes)gcodes.push_back({{"z",item.print_z},{"type",int(item.type)},{"extruder",item.extruder},{"color",item.color},{"extra",item.extra}});if(!gcodes.empty())result["custom_gcode"].push_back({{"plate",plate.first},{"mode",int(plate.second.mode)},{"gcodes",gcodes}});}
    for (const auto* o : d.model->objects) {
        auto object_config=options(o->config.get());if(!object_config.contains("extruder"))object_config["extruder"]="1";
        json object = {{"name",o->name}, {"config",object_config}, {"adaptive_layers",o->layer_height_profile.get()},
                       {"printable",o->printable}, {"volumes",json::array()}, {"instances",json::array()}, {"layer_ranges",json::array()},
                       {"brim_points",json::array()}, {"cut_id",{{"id",identifier(o->cut_id.id())},{"checksum",o->cut_id.check_sum()},{"connectors",o->cut_id.connectors_cnt()}}}};
        if(!o->cut_connectors.empty())throw std::runtime_error("Pending cut connectors are not supported by project export");
        for(const auto& p:o->brim_points)object["brim_points"].push_back({{"position",xyz(p.pos)},{"radius",p.head_front_radius},{"volume",p.volume_idx}});
        for (const auto& range : o->layer_config_ranges)
            object["layer_ranges"].push_back({{"range",{range.first.first,range.first.second}}, {"config",options(range.second.get())}});
        for (auto* i : o->instances) {
            json instance = {{"matrix",matrix(i->get_matrix())},{"printable",i->printable}};
            if (i->is_assemble_initialized()) {
                instance["assembly_matrix"] = matrix(i->get_assemble_transformation().get_matrix());
                instance["assembly_offset"] = xyz(i->get_offset_to_assembly());
            }
            object["instances"].push_back(std::move(instance));
        }
        for (const auto* v : o->volumes) {
            json volume = {{"name",v->name}, {"type",int(v->type())}, {"config",options(v->config.get())}, {"triangles",v->mesh().facets_count()},
                           {"support_paint",paint(v->supported_facets,v->mesh().facets_count())},
                           {"seam_paint",paint(v->seam_facets,v->mesh().facets_count())},
                           {"material_paint",paint(v->mmu_segmentation_facets,v->mesh().facets_count())},
                           {"fuzzy_paint",paint(v->fuzzy_skin_facets,v->mesh().facets_count())}};
            // Bambu represents an inherited assignment by omitting the key on reload.
            if (volume["config"].value("extruder", std::string()) == "0") volume["config"].erase("extruder");
            // Rounded 0.0001 mm integers hashed as raw bytes (both sides of a
            // comparison use this same function; no text per coordinate).
            Digest digest;
            const auto& its=v->mesh().its;const Transform3d part=v->get_matrix();
            std::array<long long, 9 * 256> rounded;
            std::size_t used = 0;
            for (const auto& face : its.indices) for (int corner=0;corner<3;++corner){
                const Vec3d p=part*its.vertices[face[corner]].cast<double>();
                for(int k=0;k<3;++k) rounded[used++] = std::llround(p[k]*10000.0);
                if (used == rounded.size()) {
                    digest.add(rounded.data(), sizeof(rounded));
                    used = 0;
                }
            }
            if (used) digest.add(rounded.data(), used * sizeof(long long));
            volume["geometry_sha256_0.0001mm"]=digest.finish();
            if (v->is_assemble_initialized())
                volume["assembly_matrix"] = matrix(v->get_assemble_transformation().get_matrix());
            if (!v->assembly_src_guid().empty()) volume["assembly_source"] = v->assembly_src_guid();
            if(v->is_cut_connector())volume["cut_connector"]={{"type",int(v->cut_info.connector_type)},{"radius",v->cut_info.radius},{"height",v->cut_info.height},
                {"radius_tolerance",v->cut_info.radius_tolerance},{"height_tolerance",v->cut_info.height_tolerance}};
            object["volumes"].push_back(std::move(volume));
        }
        result["objects"].push_back(std::move(object));
    }
    for (const auto* p : d.plates) result["plates"].push_back({{"index",p->plate_index},{"name",p->plate_name},{"locked",p->locked},
        {"objects_and_instances",p->objects_and_instances},{"config",options(p->config)}});
    return result;
}

// The pinned writer always emits root cover-thumbnail relationships, even
// when this native workflow has no newly rendered thumbnail. Remove only those
// optional thumbnail relationships whose targets were not actually written.
// Existing auxiliary cover assets and every other package entry are retained.
void remove_missing_thumbnail_relationships(const fs::path& path) {
    const auto rewritten = fs::path(path.string() + ".relationships");
    if (fs::exists(rewritten)) throw std::runtime_error("Project relationship staging file already exists");
    bool changed = false;
    {
        ModelPackage package(path.string());
        auto tree = parse_model_xml(package.read("_rels/.rels"));
        if (tree.size() != 1 || tree.begin()->first != "Relationships")
            throw std::runtime_error("Exported project has invalid root relationships");
        auto& relationships = tree.begin()->second;
        const std::set<std::string> thumbnail_types = {
            "http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail",
            "http://schemas.bambulab.com/package/2021/cover-thumbnail-middle",
            "http://schemas.bambulab.com/package/2021/cover-thumbnail-small"
        };
        for (auto entry = relationships.begin(); entry != relationships.end();) {
            const auto& attributes = entry->second;
            auto target = xml_attribute(attributes, "Target");
            if (!target.empty() && target.front() == '/') target.erase(0, 1);
            if (entry->first == "Relationship" && thumbnail_types.count(xml_attribute(attributes, "Type")) &&
                xml_attribute(attributes, "TargetMode") != "External" &&
                mz_zip_reader_locate_file(&package.zip, target.c_str(), nullptr, 0) < 0) {
                entry = relationships.erase(entry); changed = true;
            } else ++entry;
        }
        if (!changed) return;
        std::ostringstream xml;
        boost::property_tree::write_xml(xml, tree);
        const auto text = xml.str();
        mz_zip_archive writer{};
        // Source exports use ZIP64; miniz cannot clone their entries into a
        // non-ZIP64 destination. This API owns its FILE and pairs with end(),
        // unlike the upstream CFILE open/close wrappers.
        if (!mz_zip_writer_init_file_v2(&writer, rewritten.string().c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64))
            throw std::runtime_error("Cannot stage project relationships");
        bool writer_open = true;
        try {
            for (mz_uint index = 0; index < mz_zip_reader_get_num_files(&package.zip); ++index) {
                mz_zip_archive_file_stat stat{};
                if (!mz_zip_reader_file_stat(&package.zip, index, &stat)) throw std::runtime_error("Cannot inspect exported project entry");
                const bool root_relationships = std::string(stat.m_filename) == "_rels/.rels";
                const bool copied = root_relationships
                    ? mz_zip_writer_add_mem(&writer, stat.m_filename, text.data(), text.size(), MZ_DEFAULT_COMPRESSION)
                    : mz_zip_writer_add_from_zip_reader(&writer, &package.zip, index);
                if (!copied) throw std::runtime_error("Cannot preserve exported project entry");
            }
            if (!mz_zip_writer_finalize_archive(&writer)) throw std::runtime_error("Cannot finalize project relationships");
            const bool closed = mz_zip_writer_end(&writer); writer_open = false;
            if (!closed) throw std::runtime_error("Cannot close project relationships");
        } catch (...) {
            if (writer_open) mz_zip_writer_end(&writer);
            throw;
        }
    }
    fs::rename(rewritten, path);
}

bool equal_semantics(const json& a, const json& b, const std::string& path, std::string& mismatch) {
    if (a.is_number() && b.is_number()) {
        const double av=a.get<double>(),bv=b.get<double>();
        if (std::abs(av-bv) <= 1e-5*std::max({1.0,std::abs(av),std::abs(bv)})) return true;
    } else if (a.type()==b.type() && (a.is_array() || a.is_object())) {
        if (a.size()!=b.size()) { mismatch=path+" size"; return false; }
        if (a.is_array()) { for (std::size_t i=0;i<a.size();++i) if (!equal_semantics(a[i],b[i],path+"/"+std::to_string(i),mismatch)) return false; }
        else { for (const auto& item:a.items()) if (!b.contains(item.key()) || !equal_semantics(item.value(),b.at(item.key()),path+"/"+item.key(),mismatch)) { if(mismatch.empty())mismatch=path+"/"+item.key(); return false; } }
        return true;
    } else if (a==b) return true;
    mismatch=path; return false;
}

// ---- Plate/object tools helpers --------------------------------------------
std::pair<std::size_t, std::size_t> find_instance(const Model& model, const std::string& oid, const std::string& iid) {
    for (std::size_t o = 0; o < model.objects.size(); ++o)
        if (identifier(model.objects[o]->id()) == oid)
            for (std::size_t i = 0; i < model.objects[o]->instances.size(); ++i)
                if (identifier(model.objects[o]->instances[i]->id()) == iid) return {o, i};
    throw std::runtime_error("Object/instance ID is no longer present; select the model again");
}

std::size_t find_object(const Model& model, const std::string& oid) {
    for (std::size_t o = 0; o < model.objects.size(); ++o)
        if (identifier(model.objects[o]->id()) == oid) return o;
    throw std::runtime_error("Object ID is no longer present; select the model again");
}

// Same membership rules as duplicate: every instance on exactly one plate.
void require_plate_membership(const Document& d, const char* action) {
    std::set<std::pair<int, int>> members;
    std::set<int> indices;
    const auto& model = *d.model;
    for (const auto* plate : d.plates) {
        if (!plate || plate->plate_index < 0 || !indices.insert(plate->plate_index).second)
            throw std::runtime_error(std::string(action) + " needs unambiguous plate identities; repair this project's plates in desktop Studio");
        for (const auto& member : plate->objects_and_instances)
            if (member.first < 0 || std::size_t(member.first) >= model.objects.size() || member.second < 0 ||
                std::size_t(member.second) >= model.objects[member.first]->instances.size() || !members.insert(member).second)
                throw std::runtime_error(std::string(action) + " needs unambiguous object/instance plate membership; repair this project's plates in desktop Studio");
    }
    std::size_t count = 0;
    for (const auto* object : model.objects) count += object->instances.size();
    if (!d.plates.empty() && members.size() != count)
        throw std::runtime_error(std::string(action) + " needs a plate assignment for every instance; repair this project's plate membership in desktop Studio");
}

// Linked assembly/cut data is kept intact by refusing structural edits to it.
void require_structurally_editable(const Model& model, const ModelObject& object, const char* action) {
    if (!model.get_assembly_tree_json_str().empty() || !model.get_assembly_steps_json_str().empty() ||
        !model.get_assembly_model_json_str().empty() || !model.get_assembly_tree_data().empty() ||
        !model.get_assembly_steps_tree_data().empty() || !model.step_import_tree_nodes.empty())
        throw std::runtime_error(std::string(action) + " is not yet available for projects with assembly trees or steps; use desktop Studio");
    if (object.is_cut() || !object.cut_connectors.empty())
        throw std::runtime_error(std::string(action) + " isn't available for a linked cut part. Unlink it first (object ⋯ › Unlink cut parts).");
}

// Standalone view transforms are local to the copied object. A source GUID
// refers to a part outside the copy and would need a relationship remap.
void require_unlinked_assembly_parts(const ModelObject& object, const char* action) {
    if (std::any_of(object.volumes.begin(), object.volumes.end(), [](const auto* volume) {
            return !volume->assembly_src_guid().empty();
        }))
        throw std::runtime_error(std::string(action) + " is not available for parts linked to an assembly.");
}

Vec2d bed_center(const DynamicPrintConfig& config) {
    const auto* bed = config.option<ConfigOptionPoints>("printable_area");
    if (!bed || bed->values.empty()) return Vec2d(128, 128);
    Vec2d center = Vec2d::Zero();
    for (const auto& point : bed->values) center += point;
    return center / double(bed->values.size());
}

// Desktop (ObjectList::load_mesh_object with GLCanvas3D::get_empty_cells) puts a
// new shape on the nearest free cell of a grid that starts at the plate centre
// and steps by the shape's size plus 1 mm. Desktop only checks each cell's
// centre; here the whole footprint must stay clear and on the plate, so shapes
// of different sizes don't overlap either.
Vec2d nearest_empty_cell(const ModelObjectPtrs& objects, const DynamicPrintConfig& config, const Vec2d& plate_origin,
                         const Vec2d& start, const Vec2d& size) {
    BoundingBoxf plate;
    if (const auto* bed = config.option<ConfigOptionPoints>("printable_area"); bed && bed->values.size() >= 3)
        for (const auto& point : bed->values) plate.merge(point + plate_origin);
    else plate = BoundingBoxf(plate_origin, plate_origin + Vec2d(256, 256));
    std::vector<BoundingBoxf> taken;
    for (const auto* object : objects)
        for (std::size_t i = 0; i < object->instances.size(); ++i)
            if (const auto box = object->instance_bounding_box(i); box.defined)
                taken.emplace_back(Vec2d(box.min.x(), box.min.y()), Vec2d(box.max.x(), box.max.y()));
    const Vec2d step = size + Vec2d(1, 1), half = size / 2;
    const double gap = 0.5;
    auto clear = [&](const Vec2d& cell) {
        const Vec2d low = cell - half, high = cell + half;
        if (low.x() < plate.min.x() - 1e-6 || low.y() < plate.min.y() - 1e-6 ||
            high.x() > plate.max.x() + 1e-6 || high.y() > plate.max.y() + 1e-6) return false;
        for (const auto& box : taken)
            if (low.x() < box.max.x() + gap && high.x() > box.min.x() - gap &&
                low.y() < box.max.y() + gap && high.y() > box.min.y() - gap) return false;
        return true;
    };
    std::vector<Vec2d> cells;
    const int reach_x = int(std::ceil(plate.size().x() / step.x())), reach_y = int(std::ceil(plate.size().y() / step.y()));
    for (int i = -reach_x; i <= reach_x; ++i)
        for (int j = -reach_y; j <= reach_y; ++j)
            if (const Vec2d cell = start + Vec2d(i * step.x(), j * step.y()); clear(cell)) cells.push_back(cell);
    if (cells.empty()) {
        // Desktop's fallback when the plate is full: a small offset from the centre.
        const double offset = 0.05 * std::max(plate.size().x(), plate.size().y());
        return start + Vec2d(offset, offset);
    }
    return *std::min_element(cells.begin(), cells.end(), [&](const Vec2d& a, const Vec2d& b) {
        return (a - start).squaredNorm() < (b - start).squaredNorm() - 1e-9; });
}

std::size_t filament_count(const DynamicPrintConfig& config) {
    if (const auto* colours = config.option<ConfigOptionStrings>("filament_colour"); colours && !colours->values.empty())
        return colours->values.size();
    if (const auto* diameters = config.option<ConfigOptionFloats>("filament_diameter"); diameters && !diameters->values.empty())
        return diameters->values.size();
    return 1;
}

// ---- Plates (PartPlateList logic without the GUI) ---------------------------
plates::Grid plate_grid(const DynamicPrintConfig& config, std::size_t count) {
    return plates::grid(config, int(std::max<std::size_t>(1, count)));
}

// A document with objects but no plate records gets desktop's first plate.
void ensure_plate(OwnedPlates& staged, const Model& model) {
    if (!staged.empty()) return;
    auto plate = std::make_unique<PlateData>(); plate->plate_index = 0; plate->plate_name = "Plate 1";
    for (std::size_t o = 0; o < model.objects.size(); ++o)
        for (std::size_t i = 0; i < model.objects[o]->instances.size(); ++i)
            plate->objects_and_instances.emplace_back(int(o), int(i));
    staged.push_back(plate.release());
}

void renumber_plates(OwnedPlates& staged) {
    for (std::size_t i = 0; i < staged.size(); ++i) staged[i]->plate_index = int(i);
}

int plate_of_instance(const OwnedPlates& staged, std::size_t object, std::size_t instance) {
    for (std::size_t p = 0; p < staged.size(); ++p)
        for (const auto& member : staged[p]->objects_and_instances)
            if (std::size_t(member.first) == object && std::size_t(member.second) == instance) return int(p);
    return -1;
}

std::size_t plate_argument(const OwnedPlates& staged, int plate) {
    if (plate < 0 || std::size_t(plate) >= std::max<std::size_t>(1, staged.size()))
        throw std::invalid_argument("Plate " + std::to_string(plate + 1) + " doesn't exist");
    return std::size_t(plate);
}

// Layer markers (desktop IMSlider ticks), on the wire.
CustomGCode::Type marker_type_from_wire(const std::string& wire) {
    if (wire == "pause") return CustomGCode::PausePrint;
    if (wire == "filament_change") return CustomGCode::ToolChange;
    if (wire == "custom") return CustomGCode::Custom;
    if (wire == "template") return CustomGCode::Template;
    throw std::invalid_argument("Unknown marker type");
}
std::string marker_wire_type(CustomGCode::Type type) {
    switch (type) {
    case CustomGCode::PausePrint: return "pause";
    case CustomGCode::ToolChange: return "filament_change";
    case CustomGCode::Custom: return "custom";
    case CustomGCode::Template: return "template";
    case CustomGCode::ColorChange: return "color_change";
    default: return "unknown";
    }
}
json marker_json(const CustomGCode::Item& item) {
    return {{"z", item.print_z}, {"type", marker_wire_type(item.type)},
            {"filament", item.type == CustomGCode::ToolChange ? json(item.extruder) : json(nullptr)},
            {"color", item.color}, {"gcode", item.type == CustomGCode::Custom ? item.extra : std::string()}};
}

void shift_instance(ModelInstance& instance, const Vec2d& delta) {
    if (delta.isZero()) return;
    instance.set_offset(instance.get_offset() + Vec3d(delta.x(), delta.y(), 0));
    instance.get_object()->invalidate_bounding_box();
}

// PartPlate::set_pos_and_size moves a plate's instances with the plate.
// from[k] is the previous world origin of the plate now at position k.
void move_plate_members(Model& model, const OwnedPlates& staged, const std::vector<Vec2d>& from, const plates::Grid& to) {
    for (std::size_t k = 0; k < staged.size(); ++k) {
        const Vec2d delta = plates::origin(to, int(k)) - from[k];
        if (delta.isZero()) continue;
        for (const auto& member : staged[k]->objects_and_instances)
            shift_instance(*model.objects[member.first]->instances[member.second], delta);
    }
}

std::vector<Vec2d> plate_origins(const plates::Grid& grid, std::size_t count) {
    std::vector<Vec2d> result;
    for (std::size_t k = 0; k < count; ++k) result.push_back(plates::origin(grid, int(k)));
    return result;
}

// PartPlate::set_filament_count / on_filament_added (PartPlate.cpp:3942-4014,
// 4198-4237): every plate's own grouping vectors and custom filament orders
// follow the project's material count. Empty vectors inherit and stay empty.
void resize_plate_materials(OwnedPlates& staged, std::size_t old_count, std::size_t new_count) {
    if (old_count == new_count || new_count == 0) return;
    auto order = [&](std::vector<int> ids) {
        std::vector<int> kept;
        for (const int id : ids) if (id >= 1 && std::size_t(id) <= new_count) kept.push_back(id);
        for (std::size_t id = old_count + 1; id <= new_count; ++id) kept.push_back(int(id));
        return kept;
    };
    for (auto* plate : staged) {
        auto& config = plate->config;
        for (const auto& [key, fill] : std::vector<std::pair<const char*, int>>{{"filament_map", 1}, {"filament_volume_map", 0}, {"filament_nozzle_map", 0}})
            if (auto* values = config.option<ConfigOptionInts>(key); values && !values->values.empty()) values->values.resize(new_count, fill);
        if (auto* first = config.option<ConfigOptionInts>("first_layer_print_sequence"); first && first->values != std::vector<int>{0})
            first->values = order(first->values);
        if (auto* other = config.option<ConfigOptionInts>("other_layers_print_sequence")) {
            const auto* count = config.option<ConfigOptionInt>("other_layers_print_sequence_nums");
            auto ranges = plates::decode_other_layers(other->values, count ? count->value : 0);
            std::vector<int> flat;
            for (auto& range : ranges) {
                range.order = order(range.order);
                flat.push_back(range.begin); flat.push_back(range.end); flat.insert(flat.end(), range.order.begin(), range.order.end());
            }
            if (!ranges.empty()) other->values = flat;
        }
    }
}

// A printer change that alters the bed size moves every plate in the grid
// (PartPlateList::update_all_plates_pos_and_size). Single plates never move.
std::unique_ptr<Model> relayout_for_bed(const Document& d, const DynamicPrintConfig& before, const DynamicPrintConfig& after,
                                        const OwnedPlates& staged, fs::path* copied_auxiliary) {
    if (staged.size() < 2 || d.model->objects.empty()) return nullptr;
    const auto old_grid = plate_grid(before, staged.size()), new_grid = plate_grid(after, staged.size());
    bool moved = false;
    for (std::size_t k = 1; k < staged.size(); ++k)
        moved |= !(plates::origin(old_grid, int(k)) - plates::origin(new_grid, int(k))).isZero();
    if (!moved) return nullptr;
    auto model = copy_document_model(d, copied_auxiliary);
    move_plate_members(*model, staged, plate_origins(old_grid, staged.size()), new_grid);
    validate_model(*model);
    return model;
}

std::string enum_name_bed(int value) {
    const auto& names = ConfigOptionEnum<BedType>::get_enum_names();
    return value >= 0 && std::size_t(value) < names.size() ? names[value] : std::string();
}
std::string enum_name_sequence(int value) {
    const auto& names = ConfigOptionEnum<PrintSequence>::get_enum_names();
    return value >= 0 && std::size_t(value) < names.size() ? names[value] : std::string();
}

// Typed view of one plate's overrides (absent key = Same as global / Auto).
json plate_settings_json(const DynamicPrintConfig& plate) {
    json out = json::object();
    if (const auto* bed = plate.option("curr_bed_type")) out["curr_bed_type"] = enum_name_bed(bed->getInt());
    if (const auto* sequence = plate.option("print_sequence")) out["print_sequence"] = enum_name_sequence(sequence->getInt());
    if (const auto* spiral = plate.option("spiral_mode")) out["spiral_mode"] = spiral->getBool();
    if (const auto* first = plate.option<ConfigOptionInts>("first_layer_print_sequence")) out["first_layer_print_sequence"] = first->values;
    if (const auto* other = plate.option<ConfigOptionInts>("other_layers_print_sequence")) {
        const auto* count = plate.option<ConfigOptionInt>("other_layers_print_sequence_nums");
        json rows = json::array();
        for (const auto& range : plates::decode_other_layers(other->values, count ? count->value : 0))
            rows.push_back({{"begin", range.begin}, {"end", range.end}, {"order", range.order}});
        out["other_layers_print_sequence"] = rows;
    }
    return out;
}

json plate_view_json(const Document& d) {
    const auto count = std::max<std::size_t>(1, d.plates.size());
    plates::Grid grid;
    try { grid = plate_grid(d.config, count); } catch (const std::exception&) {}
    const auto active = active_index(d);
    json global = {{"curr_bed_type", d.config.has("curr_bed_type") ? enum_name_bed(d.config.option("curr_bed_type")->getInt()) : ""},
                   {"print_sequence", d.config.has("print_sequence") ? enum_name_sequence(d.config.option("print_sequence")->getInt()) : "by layer"},
                   {"spiral_mode", d.config.has("spiral_mode") && d.config.option("spiral_mode")->getBool()}};
    json view = {{"active", int(active)}, {"count", d.plates.size()}, {"max", plates::max_count}, {"global", global},
                 {"grid", {{"cols", grid.cols}, {"width", grid.width}, {"depth", grid.depth}, {"stride_x", grid.stride_x},
                           {"stride_y", grid.stride_y}, {"bed_min", {grid.bed_min.x(), grid.bed_min.y()}},
                           {"bed_max", {grid.bed_max.x(), grid.bed_max.y()}}}},
                 {"plates", json::array()}};
    for (std::size_t p = 0; p < count; ++p) {
        const PlateData* plate = p < d.plates.size() ? d.plates[p] : nullptr;
        const auto origin = plates::origin(grid, int(p));
        json instances = json::array();
        std::set<int> objects;
        if (plate) for (const auto& member : plate->objects_and_instances) {
            if (member.first < 0 || std::size_t(member.first) >= d.model->objects.size()) continue;
            const auto* object = d.model->objects[member.first];
            if (member.second < 0 || std::size_t(member.second) >= object->instances.size()) continue;
            instances.push_back({{"object_id", identifier(object->id())}, {"instance_id", identifier(object->instances[member.second]->id())}});
            objects.insert(member.first);
        }
        const DynamicPrintConfig empty;
        const auto& config = plate ? plate->config : empty;
        auto settings = plate_settings_json(config);
        json effective = global;
        for (const auto* key : {"curr_bed_type", "print_sequence", "spiral_mode"}) if (settings.contains(key)) effective[key] = settings[key];
        if (effective["print_sequence"] == "by object" && plate && d.config.has("extruder_clearance_max_radius")) {
            const auto settings_for_plate = active_config(d.config, &config);
            arrangement::ArrangeParams params;
            params.is_seq_print = true;
            params.min_obj_distance = scaled(6.);
            params.cleareance_radius = settings_for_plate.option("extruder_clearance_max_radius")->getFloat();
            if (const auto* nozzle = settings_for_plate.option("nozzle_height"))
                params.nozzle_height = nozzle->getFloat();
            arrangement::ArrangePolygons heights;
            for (const auto& member : plate->objects_and_instances) {
                if (member.first < 0 || std::size_t(member.first) >= d.model->objects.size()) continue;
                const auto* object = d.model->objects[member.first];
                if (member.second < 0 || std::size_t(member.second) >= object->instances.size()) continue;
                heights.emplace_back().height = object->instance_convex_hull_bounding_box(member.second).size().z();
            }
            arrangement::update_arrange_params(params, settings_for_plate, heights);
            effective["clone_spacing_mm"] = unscale<double>(params.min_obj_distance);
        }
        const std::string name = plate ? plate->plate_name : std::string();
        view["plates"].push_back({{"index", p}, {"number", p + 1}, {"name", name},
            {"display_name", name.empty() ? "Plate " + std::to_string(p + 1) : name},
            {"locked", plate && plate->locked}, {"virtual", plate == nullptr},
            {"origin_mm", {origin.x(), origin.y()}}, {"size_mm", {grid.width, grid.depth}},
            {"instances", instances}, {"object_count", objects.size()},
            {"settings", settings}, {"has_overrides", plates::has_overrides(config)}, {"effective", effective}});
    }
    return view;
}

// Desktop slices a plate's own Print, whose instances outside the plate are
// marked outside the build volume (PartPlate.cpp:7613-7617) and whose G-code
// is offset by the plate origin (Print::export_gcode set_gcode_offset). The
// equivalent here: a copy holding only this plate's instances, moved into
// plate-local coordinates, with the plate's custom G-code selected.
std::unique_ptr<Model> plate_slice_model(const Document& d, std::size_t plate, const plates::Grid& grid) {
    auto model = std::make_unique<Model>(*d.model);
    std::set<std::pair<int, int>> members;
    if (plate < d.plates.size()) members.insert(d.plates[plate]->objects_and_instances.begin(), d.plates[plate]->objects_and_instances.end());
    else for (std::size_t o = 0; o < d.model->objects.size(); ++o)
        for (std::size_t i = 0; i < d.model->objects[o]->instances.size(); ++i) members.emplace(int(o), int(i));
    for (std::size_t o = model->objects.size(); o-- > 0;) {
        auto* object = model->objects[o];
        for (std::size_t i = object->instances.size(); i-- > 0;)
            if (!members.count({int(o), int(i)})) object->delete_instance(i);
        if (object->instances.empty()) model->delete_object(o);
    }
    const Vec2d shift = -plates::origin(grid, int(plate));
    for (auto* object : model->objects) {
        for (auto* instance : object->instances) shift_instance(*instance, shift);
        object->invalidate_bounding_box();
    }
    model->curr_plate_index = int(plate);
    return model;
}

// Membership must be unambiguous (each instance on at most one plate, valid
// indices). Instances on no plate are allowed: like desktop's unprintable
// plate, they are simply not part of any plate's Print.
void require_unambiguous_membership(const Document& d, const char* action) {
    std::set<std::pair<int, int>> members;
    for (const auto* plate : d.plates)
        for (const auto& member : plate->objects_and_instances)
            if (member.first < 0 || std::size_t(member.first) >= d.model->objects.size() || member.second < 0 ||
                std::size_t(member.second) >= d.model->objects[member.first]->instances.size() || !members.insert(member).second)
                throw std::runtime_error(std::string(action) + " needs unambiguous object/instance plate membership; repair this project's plates in desktop Studio");
}

std::size_t unassigned_instances(const Document& d) {
    std::set<std::pair<int, int>> members;
    for (const auto* plate : d.plates) members.insert(plate->objects_and_instances.begin(), plate->objects_and_instances.end());
    std::size_t count = 0;
    for (std::size_t o = 0; o < d.model->objects.size(); ++o)
        for (std::size_t i = 0; i < d.model->objects[o]->instances.size(); ++i) count += members.count({int(o), int(i)}) ? 0 : 1;
    return count;
}

struct PlacementCheck { std::vector<std::string> partly_outside, fully_outside; };

// Plater::priv::update_print_volume_state with the plate's BuildVolume
// (printable area/height and extruder areas, plate-local). Desktop refuses an
// instance laid over the boundary and leaves fully outside instances out of
// the Print (ModelInstance::is_printable). Non-printable instances never print.
PlacementCheck classify_plate_instances(Model& model, const DynamicPrintConfig& config) {
    const auto* area = config.option<ConfigOptionPoints>("printable_area");
    if (!area || area->values.size() < 3) throw std::runtime_error("The printer's bed shape is missing; choose a printer first");
    const auto* height = config.option("printable_height");
    std::vector<std::vector<Vec2d>> extruder_areas;
    if (const auto* option = config.option<ConfigOptionPointsGroups>("extruder_printable_area")) extruder_areas = option->values;
    std::vector<double> extruder_heights;
    if (const auto* option = config.option<ConfigOptionFloatsNullable>("extruder_printable_height"))
        for (const double value : option->values) extruder_heights.push_back(std::isfinite(value) ? value : (height ? height->getFloat() : 0.));
    BuildVolume volume(area->values, height ? height->getFloat() : 0., extruder_areas, extruder_heights);
    model.update_print_volume_state(volume);
    PlacementCheck result;
    for (std::size_t o = model.objects.size(); o-- > 0;) {
        auto* object = model.objects[o];
        for (std::size_t i = object->instances.size(); i-- > 0;) {
            const auto* instance = object->instances[i];
            if (!object->printable || !instance->printable) continue;
            if (instance->print_volume_state == ModelInstancePVS_Partly_Outside) result.partly_outside.push_back(object->name);
            else if (instance->print_volume_state == ModelInstancePVS_Fully_Outside) {
                result.fully_outside.push_back(object->name); object->delete_instance(i);
            }
        }
        if (object->instances.empty()) model.delete_object(o);
    }
    std::reverse(result.partly_outside.begin(), result.partly_outside.end());
    std::reverse(result.fully_outside.begin(), result.fully_outside.end());
    return result;
}

std::string joined_names(const std::vector<std::string>& names, const char* separator) {
    std::string text;
    for (const auto& name : names) { if (!text.empty()) text += separator; text += name.empty() ? "Untitled object" : name; }
    return text;
}

// GLCanvas3D::_set_warning_notification texts (GLCanvas3D.cpp:13740-13860);
// slicer extruder 0 is the H2C's left nozzle (tool_head_display_names).
std::string extruder_display_name(int extruder, std::size_t count) {
    if (count == 2) return extruder == 0 ? "left nozzle" : "right nozzle";
    return count > 1 ? "nozzle " + std::to_string(extruder + 1) : "nozzle";
}

// PartPlate::is_slice_result_ready_for_print: (error_code & ~(1<<11)) == 0
// and no filament-printable conflict. Bit 11 (printed mass) is only a warning.
template<class Check>
std::vector<std::string> gcode_check_errors(const Check& check, std::size_t extruders) {
    std::vector<std::string> errors;
    const int code = check.error_code & ~(1 << 11);
    if (code & (1 << 2)) errors.push_back("A G-code path goes beyond the boundary of plate.");
    if (code & (1 << 3)) errors.push_back("A G-code path goes beyond the max print height.");
    auto per_extruder = [&](const auto& infos, const char* limit) {
        for (const auto& [extruder, entries] : infos) {
            std::set<int> ids; for (const auto& entry : entries) ids.insert(entry.first + 1);
            std::string filaments;
            for (const int id : ids) { if (!filaments.empty()) filaments += ", "; filaments += std::to_string(id); }
            const auto name = extruder_display_name(extruder, extruders);
            errors.push_back(std::string(ids.size() == 1 ? "Filament " : "Filaments ") + filaments + " is placed in the " + name +
                             ", but the generated G-code path exceeds the printable " + limit + " of the " + name + ".");
        }
    };
    if (code & 1) per_extruder(check.print_area_error_infos, "range");
    if (code & 2) per_extruder(check.print_height_error_infos, "height");
    if (code & (1 << 4)) errors.push_back("A G-code path goes into the clumping detection area.");
    if (code & (1 << 10)) errors.push_back("The filament grouping can't be printed by this printer's nozzles. Review the filament grouping.");
    if (code && errors.empty()) errors.push_back("The sliced G-code failed the printer's placement checks (code " + std::to_string(code) + ").");
    return errors;
}

template<class Check>
json gcode_check_json(const Check& check) {
    auto infos = [](const auto& map) {
        json out = json::array();
        for (const auto& [extruder, entries] : map)
            for (const auto& entry : entries) out.push_back({{"extruder", extruder + 1}, {"filament", entry.first + 1}, {"object_label", entry.second}});
        return out;
    };
    return {{"error_code", check.error_code}, {"print_area_errors", infos(check.print_area_error_infos)},
            {"print_height_errors", infos(check.print_height_error_infos)}};
}

// Which object a G-code label belongs to (labels are given to the plate's instances just before
// slicing), so a refused part can be named and moved by the app.
struct LabelIdentity { std::string object_id, instance_id, name; };

// What the nozzle-range check refused, with numbers: for each (nozzle, filament, part) the box
// around everything printed for that part with that filament: the part itself and its raft, brim
// and supports, as GCodeProcessor::check_multi_extruder_gcode_valid gathers them (flush and custom
// G-code left out). Plate millimetres: the plate's model is sliced at the plate's own origin.
template<class Result>
json print_area_reach(const Result& processed, const std::map<int, LabelIdentity>& labels) {
    std::set<std::pair<int, int>> wanted;
    for (const auto& [extruder, entries] : processed.gcode_check_result.print_area_error_infos)
        for (const auto& entry : entries) wanted.insert(entry);
    json out = json::array();
    if (wanted.empty()) return out;
    const double far = std::numeric_limits<double>::infinity();
    std::map<std::pair<int, int>, std::array<double, 4>> boxes;
    auto add = [&](const std::pair<int, int>& key, double x, double y) {
        if (!std::isfinite(x) || !std::isfinite(y)) return;
        auto& box = boxes.try_emplace(key, std::array<double, 4>{far, far, -far, -far}).first->second;
        box[0] = std::min(box[0], x); box[1] = std::min(box[1], y); box[2] = std::max(box[2], x); box[3] = std::max(box[3], y);
    };
    for (const auto& move : processed.moves) {
        if (move.type != EMoveType::Extrude || move.extrusion_role == ExtrusionRole::erFlush ||
            move.extrusion_role == ExtrusionRole::erCustom) continue;
        const std::pair<int, int> key{int(move.extruder_id), move.object_label_id};
        if (!wanted.count(key)) continue;
        if (move.is_arc_move_with_interpolation_points())
            for (const auto& point : move.interpolation_points) add(key, point.x(), point.y());
        else add(key, move.position.x(), move.position.y());
    }
    for (const auto& [extruder, entries] : processed.gcode_check_result.print_area_error_infos)
        for (const auto& entry : entries) {
            const auto box = boxes.find(entry);
            if (box == boxes.end() || box->second[0] > box->second[2]) continue;
            json item = {{"extruder", extruder + 1}, {"filament", entry.first + 1}, {"object_label", entry.second},
                         {"min", {box->second[0], box->second[1]}}, {"max", {box->second[2], box->second[3]}}};
            if (const auto who = labels.find(entry.second); who != labels.end()) {
                item["object_id"] = who->second.object_id; item["instance_id"] = who->second.instance_id; item["name"] = who->second.name;
            }
            out.push_back(std::move(item));
        }
    return out;
}

// The slot of each plate's prime tower (wipe_tower_x/y index) and per-plate
// custom layer G-code follow the plate when plates are removed or renumbered
// (PartPlateList::delete_plate, PartPlate.cpp:5334-5346). new_index[old] is
// the plate's new position, or SIZE_MAX when the plate was removed.
void remap_plate_slots(DynamicPrintConfig& config, Model& model, const std::vector<std::size_t>& new_index, std::size_t new_count) {
    for (const auto* key : {"wipe_tower_x", "wipe_tower_y"}) {
        auto* values = config.option<ConfigOptionFloats>(key);
        if (!values || values->values.empty()) continue;
        std::vector<double> remapped(new_count, std::numeric_limits<double>::quiet_NaN());
        for (std::size_t old = 0; old < new_index.size() && old < values->values.size(); ++old)
            if (new_index[old] != SIZE_MAX && new_index[old] < new_count) remapped[new_index[old]] = values->values[old];
        // A plate without its own slot read the old slot 0 (ConfigOptionVector::
        // get_at); give it that value explicitly so its tower stays put.
        const double fallback = values->values.front();
        for (auto& value : remapped) if (std::isnan(value)) value = fallback;
        if (remapped.empty()) remapped.push_back(fallback);
        values->values = std::move(remapped);
    }
    std::map<int, CustomGCode::Info> remapped;
    for (auto& [key, info] : model.plates_custom_gcodes)
        if (key >= 0 && std::size_t(key) < new_index.size() && new_index[key] != SIZE_MAX) remapped.emplace(int(new_index[key]), std::move(info));
    model.plates_custom_gcodes = std::move(remapped);
}

bool wipe_tower_required_for_single_filament(const DynamicPrintConfig& config) {
    const auto* timelapse = config.option("timelapse_type");
    const auto* wrapping = config.option("enable_wrapping_detection");
    return (timelapse && timelapse->getInt() == int(tlSmooth)) || (wrapping && wrapping->getBool());
}

// ArrangeJob::prepare_wipe_tower / estimate_wipe_tower_info /
// PartPlate::estimate_wipe_tower_size: the prime tower each target bed will
// get, as a fixed obstacle in plate-local coordinates.
Vec2d estimate_wipe_tower_size(const DynamicPrintConfig& c, int used_filaments, double max_height) {
    if (used_filaments <= 0) return Vec2d::Zero();
    auto number = [&](const char* key, double fallback) { const auto* o = c.option(key); return o ? o->getFloat() : fallback; };
    const double width = number("prime_tower_width", 35);
    std::vector<double> prime = c.has("filament_prime_volume") ? c.option<ConfigOptionFloats>("filament_prime_volume")->values : std::vector<double>{45};
    if (const auto* mode = c.option("prime_volume_mode"); mode && mode->getInt() == int(pvmSaving)) for (auto& v : prime) v = 15;
    const double wipe_volume = prime.empty() ? 45 : *std::max_element(prime.begin(), prime.end());
    const int extruders = c.has("nozzle_diameter") ? int(c.option<ConfigOptionFloats>("nozzle_diameter")->values.size()) : 1;
    const bool smooth = c.has("timelapse_type") && c.option("timelapse_type")->getInt() == int(tlSmooth);
    const bool need = wipe_tower_required_for_single_filament(c);
    const double extra_spacing = number("prime_tower_infill_gap", 100) / 100.;
    const bool rib_wall = !c.has("prime_tower_rib_wall") || c.option("prime_tower_rib_wall")->getBool();
    double rib_width = number("prime_tower_rib_width", 8);
    double change_volume = 0;
    if (const auto* lengths = c.option<ConfigOptionFloats>("filament_change_length"); lengths && !lengths->values.empty()) {
        const auto* diameters = c.option<ConfigOptionFloats>("filament_diameter");
        const double d = diameters && !diameters->values.empty() ? *std::max_element(diameters->values.begin(), diameters->values.end()) : 1.75;
        change_volume = *std::max_element(lengths->values.begin(), lengths->values.end()) * PI * d * d / 4.;
    }
    int depth_count = extruders == 2 ? used_filaments : used_filaments - 1;
    if (used_filaments == 1 && smooth) depth_count = 1;
    double volume = wipe_volume * depth_count;
    if (extruders == 2) volume += change_volume * (used_filaments / 2);
    const double layer_height = number("layer_height", 0.2);
    const float limit = WipeTower::get_limit_depth_by_height(float(max_height));
    if (rib_wall) {
        double depth = std::sqrt(std::max(0., volume) / layer_height * extra_spacing);
        if (need || used_filaments > 1) {
            const double volume_depth = depth;
            depth = std::max(double(limit), depth);
            rib_width = std::min(rib_width, depth / 2);
            depth = rib_width / std::sqrt(2.) + std::max(depth + number("prime_tower_extra_rib_length", 0), volume_depth);
            return Vec2d(depth, depth);
        }
        return Vec2d::Zero();
    }
    double depth = std::max(0., volume) / (layer_height * width) * extra_spacing;
    if (need || depth > EPSILON) depth = std::max(double(limit), depth);
    return depth > EPSILON ? Vec2d(width, depth) : Vec2d::Zero();
}

// PartPlate::get_build_volume(true): the part of the plate every nozzle
// reaches (Print::get_extruder_shared_printable_polygon), plate-local. On an
// H2C the right nozzle can't reach x < 25 and the left one x > 325.
BoundingBoxf shared_nozzle_area(const DynamicPrintConfig& c) {
    BoundingBoxf area;
    if (const auto* bed = c.option<ConfigOptionPoints>("printable_area"); bed && !bed->values.empty()) area = BoundingBoxf(bed->values);
    const auto* nozzles = c.option<ConfigOptionFloats>("nozzle_diameter");
    const auto* reach = c.option<ConfigOptionPointsGroups>("extruder_printable_area");
    if (nozzles && nozzles->values.size() > 1 && reach && !reach->values.empty() && !reach->values.front().empty()) {
        Polygons shared{Polygon::new_scale(reach->values.front())};
        for (std::size_t i = 1; i < reach->values.size(); ++i)
            if (!reach->values[i].empty()) shared = intersection(shared, Polygons{Polygon::new_scale(reach->values[i])});
        if (const auto box = get_extents(shared); box.defined) area = BoundingBoxf(unscaled(box.min), unscaled(box.max));
    }
    return area;
}

struct PrimeTowerPlacement { Vec2d stored, position, size; bool fresh = false; };

BoundingBoxf tower_rotated_bounds(const Vec2d& size, double angle_degrees) {
    const double radians = angle_degrees / degrees;
    const Eigen::Rotation2Dd rotation(radians);
    BoundingBoxf box;
    for (const Vec2d point : {Vec2d(0, 0), Vec2d(size.x(), 0), Vec2d(0, size.y()), size}) box.merge(rotation * point);
    return box;
}

// The same scaled polygon is used for both placement validation and display.
Polygons prime_tower_footprint(const Vec2d& at, const Vec2d& size, double angle, double clearance) {
    const Eigen::Rotation2Dd rotation(angle / degrees);
    std::vector<Vec2d> corners;
    for (const Vec2d p : {Vec2d(0, 0), Vec2d(size.x(), 0), size, Vec2d(0, size.y())}) corners.push_back(at + rotation * p);
    return offset(Polygons{Polygon::new_scale(corners)}, scale_(clearance));
}

// Where the prime tower's front-left corner goes on one plate, the way the
// desktop places it (PartPlateList::set_default_wipe_tower_pos_for_plate and
// wipe_tower_pullback_then_avoid, WipeTowerPlacement.cpp):
//  - a plate that was never placed starts at the machine default (165, 250;
//    i3 printers 0, 250; the A2L's y is 160) and steps off the bed exclusion
//    and clumping-detection areas;
//  - every position, kept or fresh, is pulled back so the whole tower stays
//    WIPE_TOWER_MARGIN inside the area every nozzle can reach.
// libslic3r's own fallback (15, 220) is never a desktop placement, so a plate
// still holding it is treated as never placed.
PrimeTowerPlacement place_prime_tower(const DynamicPrintConfig& c, std::size_t slot, const Vec2d& size, double tallest, const std::string& model_id) {
    PrimeTowerPlacement placement;
    placement.size = size;
    const auto* xs = c.option<ConfigOptionFloats>("wipe_tower_x");
    const auto* ys = c.option<ConfigOptionFloats>("wipe_tower_y");
    placement.stored = Vec2d(xs && !xs->values.empty() ? xs->get_at(slot) : 15., ys && !ys->values.empty() ? ys->get_at(slot) : 220.);
    placement.fresh = std::abs(placement.stored.x() - 15.) < 1e-6 && std::abs(placement.stored.y() - 220.) < 1e-6;
    Vec2d corner = placement.stored;
    if (placement.fresh) {
        const auto* structure = c.option<ConfigOptionEnum<PrinterStructure>>("printer_structure");
        corner = structure && structure->value == psI3 ? Vec2d(0., 250.) : Vec2d(165., 250.);
        if (model_id == "N9") corner.y() = 160.;
    }
    const auto area = shared_nozzle_area(c);
    const double angle = c.has("wipe_tower_rotation_angle") ? c.option("wipe_tower_rotation_angle")->getFloat() : 0;
    const auto footprint = tower_rotated_bounds(size, angle);
    const Vec2d low = area.min + Vec2d(WIPE_TOWER_MARGIN, WIPE_TOWER_MARGIN) - footprint.min;
    const Vec2d high = (area.max - footprint.max - Vec2d(WIPE_TOWER_MARGIN, WIPE_TOWER_MARGIN)).cwiseMax(low);
    corner = corner.cwiseMax(low).cwiseMin(high);
    if (placement.fresh) {
        // The brim grows the footprint by twice its width on every side
        // (wipe_tower_brim_footprint_expand); keep a 1 mm gap from each area.
        double brim = c.has("prime_tower_brim_width") ? c.option("prime_tower_brim_width")->getFloat() : 0.;
        if (brim < 0) brim = WipeTower::get_auto_brim_by_height(float(tallest));
        const double grow = 2 * std::max(0., brim), gap = 1.;
        std::vector<BoundingBoxf> blocked;
        if (const auto* excluded = c.option<ConfigOptionPoints>("bed_exclude_area"); excluded && excluded->values.size() >= 3) blocked.emplace_back(excluded->values);
        const auto* wrapping = c.option<ConfigOptionPoints>("wrapping_exclude_area");
        if (c.has("enable_wrapping_detection") && c.option("enable_wrapping_detection")->getBool() && wrapping && wrapping->values.size() >= 3)
            blocked.emplace_back(wrapping->values);
        for (auto& box : blocked) { box.min -= Vec2d(gap, gap); box.max += Vec2d(gap, gap); }
        auto overlaps = [&](const Vec2d& at, const BoundingBoxf& box) {
            constexpr double tolerance = 1e-3;
            return at.x() + footprint.min.x() - grow < box.max.x() - tolerance && at.x() + footprint.max.x() + grow > box.min.x() + tolerance &&
                   at.y() + footprint.min.y() - grow < box.max.y() - tolerance && at.y() + footprint.max.y() + grow > box.min.y() + tolerance;
        };
        auto clear = [&](const Vec2d& at) { return std::none_of(blocked.begin(), blocked.end(), [&](const auto& box) { return overlaps(at, box); }); };
        // One straight push off an overlapped area, shortest first, that stays
        // in range and clears every area; otherwise the tower stays put.
        for (const auto& box : blocked) {
            if (!overlaps(corner, box)) continue;
            const std::array<Vec2d, 4> moves{Vec2d(box.max.x() + grow - footprint.min.x() - corner.x(), 0), Vec2d(box.min.x() - grow - footprint.max.x() - corner.x(), 0),
                                             Vec2d(0, box.max.y() + grow - footprint.min.y() - corner.y()), Vec2d(0, box.min.y() - grow - footprint.max.y() - corner.y())};
            std::array<int, 4> order{0, 1, 2, 3};
            std::sort(order.begin(), order.end(), [&](int a, int b) { return moves[a].norm() < moves[b].norm(); });
            bool moved = false;
            for (const int k : order) {
                const Vec2d next = corner + moves[k];
                if (next.x() < low.x() - 1e-9 || next.x() > high.x() + 1e-9 || next.y() < low.y() - 1e-9 || next.y() > high.y() + 1e-9) continue;
                if (clear(next)) { corner = next; moved = true; break; }
            }
            if (moved) break;
        }
    }
    placement.position = corner;
    return placement;
}

// Filament references after a filament is removed, as desktop Bambu Studio
// remaps them (Sidebar::delete_filament with no "Merge with" target:
// ObjectList::update_filament_values_for_items_when_delete_filament,
// ModelVolume::update_extruder_count_when_delete_filament and
// Plater::on_filaments_delete). `removed` is 1-based; 0 means nothing was
// removed and only references above `count` (the filaments that remain) are
// clamped the same way, for models imported from a project with more
// filaments. Objects and parts on the removed filament print with filament 1,
// regions painted with it fall back to their part's filament, per-feature
// filament overrides on it are cleared, and later filaments shift down by one.
// Returns the highest filament the model referenced before the remap.
// Desktop Plater::replace_filament_on_model (1-based ids): parts, objects, height ranges and the
// wall / infill feature filaments on `from`, its paint and its tool changes move to `to`.
// Support filaments keep their own checks, as desktop leaves them.
void replace_model_filament(Model& model, int from, int to) {
    static const char* feature_keys[] = {"wall_filament", "sparse_infill_filament", "solid_infill_filament"};
    const auto features = [&](ModelConfig& config) {
        for (const auto* key : feature_keys)
            if (config.has(key) && config.opt_int(key) == from) config.set_key_value(key, new ConfigOptionInt(to));
    };
    for (auto* object : model.objects) {
        const int own = object->config.has("extruder") ? std::max(object->config.opt_int("extruder"), 1) : 1;
        if (own == from) object->config.set_key_value("extruder", new ConfigOptionInt(to));
        features(object->config);
        for (auto* volume : object->volumes) {
            features(volume->config);
            if (volume->config.has("extruder") && volume->config.opt_int("extruder") == from)
                volume->config.set_key_value("extruder", new ConfigOptionInt(to));
            if (!volume->mmu_segmentation_facets.empty())
                volume->mmu_segmentation_facets.replace_state(*volume, EnforcerBlockerType(from), EnforcerBlockerType(to));
        }
        for (auto& range : object->layer_config_ranges) {
            features(range.second);
            if (range.second.has("extruder") && range.second.opt_int("extruder") == from)
                range.second.set_key_value("extruder", new ConfigOptionInt(to));
        }
    }
    for (auto& plate : model.plates_custom_gcodes)
        for (auto& item : plate.second.gcodes)
            if (item.type == CustomGCode::ToolChange && item.extruder == from) item.extruder = to;
}

// Two models with the same parts, every part's points (in object space) within `tolerance` mm.
bool same_geometry_within(const Model& a, const Model& b, double tolerance) {
    if (a.objects.size() != b.objects.size()) return false;
    for (std::size_t i = 0; i < a.objects.size(); ++i) {
        const auto& va = a.objects[i]->volumes; const auto& vb = b.objects[i]->volumes;
        if (va.size() != vb.size()) return false;
        for (std::size_t j = 0; j < va.size(); ++j) {
            const auto& ma = va[j]->mesh().its; const auto& mb = vb[j]->mesh().its;
            if (ma.indices.size() != mb.indices.size()) return false;
            const Transform3d ta = va[j]->get_matrix(), tb = vb[j]->get_matrix();
            for (std::size_t f = 0; f < ma.indices.size(); ++f)
                for (int c = 0; c < 3; ++c) {
                    const Vec3d pa = ta * ma.vertices[ma.indices[f][c]].cast<double>();
                    const Vec3d pb = tb * mb.vertices[mb.indices[f][c]].cast<double>();
                    if ((pa - pb).cwiseAbs().maxCoeff() > tolerance) return false;
                }
        }
    }
    return true;
}

// Bambu's store_stl reports success even when the file could not be opened (it only logs).
// A binary STL is an 80-byte header, a 4-byte count and 50 bytes per triangle: check that it is there.
bool stl_written(const std::string& path, TriangleMesh& mesh) {
    std::error_code ignored; fs::remove(path, ignored);
    if (!store_stl(path.c_str(), &mesh, true)) return false;
    std::error_code error;
    const auto size = fs::file_size(path, error);
    return !error && size == 84 + 50 * std::uintmax_t(mesh.facets_count());
}

// Desktop's Merge with target after the removal (1-based), or 0 for a plain delete.
int merged_target(int removed, int replace) { return replace <= 0 ? 0 : replace > removed ? replace - 1 : replace; }

// `target` (1-based, after the removal) is desktop's Merge with filament;
// 0 is a plain delete: parts go to filament 1, paint and features clear.
int remap_model_filaments(Model& model, int removed, std::size_t count, int target = 0) {
    int highest = 0;
    const auto gone = [&](int id) { return removed > 0 ? id == removed : id > int(count); };
    const auto shifted = [&](int id) { return removed > 0 && id > removed ? id - 1 : id; };
    static const char* feature_keys[] = {"support_filament", "support_interface_filament", "sparse_infill_filament",
                                         "solid_infill_filament", "wall_filament"};
    const auto remap_config = [&](ModelConfig& config, bool part_level) {
        if (config.has("extruder")) {
            const int id = config.opt_int("extruder");
            highest = std::max(highest, id);
            if (id > 0 && gone(id)) config.set_key_value("extruder", new ConfigOptionInt(target > 0 ? target : 1));
            else if (id > 0 && shifted(id) != id) config.set_key_value("extruder", new ConfigOptionInt(shifted(id)));
        }
        for (const auto* key : feature_keys) {
            if (!config.has(key)) continue;
            const int id = config.opt_int(key);
            highest = std::max(highest, id);
            if (id > 0 && gone(id)) { if (target > 0) config.set_key_value(key, new ConfigOptionInt(target)); else config.erase(key); }
            else if (id > 0 && shifted(id) != id) config.set_key_value(key, new ConfigOptionInt(shifted(id)));
        }
        (void)part_level;
    };
    for (auto* object : model.objects) {
        remap_config(object->config, false);
        for (auto& range : object->layer_config_ranges) {
            auto& config = range.second;
            if (!config.has("extruder")) continue;
            const int id = config.opt_int("extruder");
            highest = std::max(highest, id);
            // A height range on the removed filament goes back to the object's.
            if (id > 0 && gone(id)) config.set_key_value("extruder", new ConfigOptionInt(target));
            else if (id > 0 && shifted(id) != id) config.set_key_value("extruder", new ConfigOptionInt(shifted(id)));
        }
        for (auto* volume : object->volumes) {
            remap_config(volume->config, true);
            // The feature filaments of the configs are counted above (feature_keys); here only the part's own.
            for (const int id : volume->get_extruders(GlobalFeatureFilaments{})) highest = std::max(highest, id);
            if (volume->mmu_segmentation_facets.empty()) continue;
            const auto limit = EnforcerBlockerType(std::min<std::size_t>(count, std::size_t(EnforcerBlockerType::ExtruderMax)));
            if (removed > 0)
                volume->mmu_segmentation_facets.set_enforcer_block_type_limit(*volume, limit, EnforcerBlockerType(removed),
                                                                             EnforcerBlockerType(target));
            else
                volume->mmu_segmentation_facets.set_enforcer_block_type_limit(*volume, limit);
        }
    }
    for (auto& plate : model.plates_custom_gcodes) {
        auto& gcodes = plate.second.gcodes;
        gcodes.erase(std::remove_if(gcodes.begin(), gcodes.end(), [&](const CustomGCode::Item& item) {
            return item.type == CustomGCode::ToolChange && item.extruder > 0 && gone(item.extruder) && target == 0;
        }), gcodes.end());
        for (auto& item : gcodes)
            if (item.type == CustomGCode::ToolChange) item.extruder = item.extruder > 0 && gone(item.extruder) ? target : shifted(item.extruder);
    }
    return highest;
}

// Plate filament maps and print sequences without the removed (1-based)
// filament (PartPlate::on_filament_deleted).
void remove_plate_material(OwnedPlates& staged, int removed, std::size_t new_count) {
    const auto order = [&](std::vector<int> ids) {
        std::vector<int> kept;
        for (const int id : ids) if (id != removed) kept.push_back(id > removed ? id - 1 : id);
        return kept;
    };
    for (auto* plate : staged) {
        auto& config = plate->config;
        for (const auto* key : {"filament_map", "filament_volume_map", "filament_nozzle_map"})
            if (auto* values = config.option<ConfigOptionInts>(key); values && std::size_t(removed) <= values->values.size())
                values->values.erase(values->values.begin() + (removed - 1));
        if (auto* first = config.option<ConfigOptionInts>("first_layer_print_sequence"); first && first->values != std::vector<int>{0})
            first->values = order(first->values);
        if (auto* other = config.option<ConfigOptionInts>("other_layers_print_sequence")) {
            const auto* count = config.option<ConfigOptionInt>("other_layers_print_sequence_nums");
            auto ranges = plates::decode_other_layers(other->values, count ? count->value : 0);
            std::vector<int> flat;
            for (auto& range : ranges) {
                range.order = order(range.order);
                flat.push_back(range.begin); flat.push_back(range.end); flat.insert(flat.end(), range.order.begin(), range.order.end());
            }
            if (!ranges.empty()) other->values = flat;
        }
        (void)new_count;
    }
}

bool mixed_tower_slot(const ConfigOptionBools* mixed, int id) {
    return mixed && id > 0 && std::size_t(id) <= mixed->size() && mixed->values[id - 1];
}

// Like PartPlate::get_extruders, reserve tower space for distinct physical
// spools. Only the mixer takes zero-based IDs. Keep authored slots and the
// arrangement polygons intact for nozzle grouping and actual slicing.
bool expand_tower_filaments(const DynamicPrintConfig& config, std::set<int>& used) {
    const auto* mixed = config.option<ConfigOptionBools>("filament_is_mixed");
    const auto count = filament_count(config);
    bool uses_mix = false;
    for (int id : used) {
        if (id < 1 || !PrintPackage::detail::filament_mix_error(config, id - 1, count).empty()) return false;
        uses_mix |= mixed_tower_slot(mixed, id);
    }
    if (!uses_mix) return true;
    const auto* components = config.option<ConfigOptionStrings>("filament_mixed_components");
    if (!components || std::size_t(*used.rbegin()) > count) return false;
    std::vector<unsigned int> slots;
    for (int id : used) slots.push_back(id - 1);
    const auto physical = expand_mixed_filaments(slots, mixed->values, components->values);
    used.clear();
    for (auto index : physical) used.insert(int(index) + 1);
    return true;
}

void include_layer_filaments(const Model& model, std::size_t plate, std::set<int>& used) {
    const auto found = model.plates_custom_gcodes.find(int(plate));
    if (found == model.plates_custom_gcodes.end()) return;
    for (const auto& code : found->second.gcodes)
        if (code.type == CustomGCode::ToolChange && code.extruder > 0) used.insert(code.extruder);
}

// PartPlate::get_extruders(true) and Print::object_extruders also see
// height-range, feature and raft assignments outside the arrangement polygon.
void include_tower_assignments(const ModelObject* object, const DynamicPrintConfig& c, std::set<int>& filaments) {
    for (const auto& range : object->layer_config_ranges)
        for (const auto* key : {"extruder", "wall_filament", "sparse_infill_filament", "solid_infill_filament"})
            if (const auto* value = range.second.option(key); value && value->getInt() > 0) filaments.insert(value->getInt());
    // Match Print::object_extruders for modifiers as well as model parts.
    // An explicit Default (0) keeps the part filament for that feature.
    const auto global_features = GlobalFeatureFilaments::from_full_config(c);
    for (const auto* volume : object->volumes)
        for (int id : volume->get_extruders(global_features)) filaments.insert(id);
    const auto inherited = [&](const char* key) {
        const auto* value = object->config.option(key); return value ? value : c.option(key);
    };
    const auto* support = inherited("enable_support");
    const auto* raft = inherited("raft_layers");
    if ((support && support->getBool()) || (raft && raft->getInt() > 0))
        for (const auto* key : {"support_filament", "support_interface_filament"})
            if (const auto* value = inherited(key); value && value->getInt() > 0) filaments.insert(value->getInt());
}

// Gather authored IDs first. A plate-local layer change may be the only use
// of a virtual slot, or may share a physical spool with the object.
double plate_tower_inputs(const Model& model, const DynamicPrintConfig& c, std::size_t plate, std::set<int>& filaments,
        const std::set<std::pair<int, int>>* members = nullptr, std::size_t* printable_count = nullptr, double* top = nullptr) {
    const auto* mixed = c.option<ConfigOptionBools>("filament_is_mixed");
    const bool include_assignments = members || (mixed && has_any_mixed_filament(mixed->values));
    double tallest = 0;
    for (std::size_t oi = 0; oi < model.objects.size(); ++oi) {
        const auto* object = model.objects[oi];
        for (std::size_t i = 0; i < object->instances.size(); ++i) {
            if (members && (!members->count({int(oi), int(i)}) || !object->printable)) continue;
            if (!object->instances[i]->printable) continue;
            arrangement::ArrangePolygon polygon;
            object->instances[i]->get_arrange_polygon(&polygon, c);
            for (const auto& entry : polygon.extrude_id_filament_types) filaments.insert(entry.first);
            tallest = std::max(tallest, object->instance_convex_hull_bounding_box(i).size().z());
            if (printable_count) ++*printable_count;
            if (top) *top = std::max(*top, object->instance_bounding_box(i).max.z());
            if (include_assignments) include_tower_assignments(object, c, filaments);
        }
    }
    include_layer_filaments(model, plate, filaments);
    return tallest;
}

// A Prepare estimate, never an authored object or a slice. Reuses the native
// arrange/slice estimator and placement, without constructing a Model copy or
// Print. Positions remain plate-local; world position is origin + position.
json prepare_prime_towers(const Document& d, ProfileCatalog& catalog, const std::string& resources) {
    json result = json::array();
    const auto count = std::max<std::size_t>(1, d.plates.size());
    std::optional<plates::Grid> grid;
    try { grid = plate_grid(d.config, count); require_unambiguous_membership(d, "Prime tower preview"); }
    catch (const std::exception&) { grid.reset(); }
    for (std::size_t slot = 0; slot < count; ++slot) {
        json item = {{"plate", slot}, {"visible", false}, {"state", "unavailable"}, {"estimated", true}};
        try {
            if (!grid) throw std::runtime_error("Invalid plate geometry or membership");
            const auto origin = plates::origin(*grid, int(slot));
            item["plate_origin_mm"] = {origin.x(), origin.y()};
            const auto* plate = slot < d.plates.size() ? d.plates[slot] : nullptr;
            auto config = expanded_variant_authoring(d.config) ? imported_working_view(d,resources,nullptr,plate ? &plate->config : nullptr).config : active_config(d.config, plate ? &plate->config : nullptr);
            if (plate) if (const auto* sequence = plate->config.option("print_sequence");
                    sequence && sequence->getInt() == int(PrintSequence::ByDefault) && d.config.has("print_sequence"))
                config.set_key_value("print_sequence", d.config.option("print_sequence")->clone());
            const auto flag = [&](const char* key) { const auto* value = config.option(key); return value && value->getBool(); };
            const auto number = [&](const char* key, double fallback) {
                const auto* value = config.option(key); const double n = value ? value->getFloat() : fallback;
                if (!std::isfinite(n)) throw std::runtime_error("Invalid tower setting");
                return n;
            };
            if (!flag("enable_prime_tower")) { item["state"] = "disabled"; result.push_back(item); continue; }
            std::set<std::pair<int, int>> members;
            if (plate) members.insert(plate->objects_and_instances.begin(), plate->objects_and_instances.end());
            else for (std::size_t o = 0; o < d.model->objects.size(); ++o)
                for (std::size_t i = 0; i < d.model->objects[o]->instances.size(); ++i) members.emplace(int(o), int(i));
            std::set<int> used; std::size_t printable_count = 0; double top = 0;
            const double tallest = plate_tower_inputs(*d.model, config, slot, used, &members, &printable_count, &top);
            item["printable_instances"] = printable_count;
            if (!printable_count) { item["state"] = "empty"; result.push_back(item); continue; }
            const auto* materials = config.option<ConfigOptionStrings>("filament_type");
            if (!materials || used.empty() || *used.begin() < 1 || std::size_t(*used.rbegin()) > materials->values.size())
                throw std::runtime_error("Invalid tower filament references");
            if (!expand_tower_filaments(config, used)) {
                item["state"] = "mixed_filament_unavailable"; result.push_back(item); continue;
            }
            item["filaments"] = std::vector<int>(used.begin(), used.end());
            const bool smooth = config.has("timelapse_type") && config.option("timelapse_type")->getInt() == int(tlSmooth);
            const bool need = smooth || flag("enable_wrapping_detection");
            if (flag("spiral_mode") && !need) { item["state"] = "spiral"; result.push_back(item); continue; }
            if (config.has("print_sequence") && config.option("print_sequence")->getInt() == int(PrintSequence::ByObject) && printable_count != 1) {
                item["state"] = "by_object"; result.push_back(item); continue;
            }
            if (!need && used.size() < 2) { item["state"] = "single_filament"; result.push_back(item); continue; }
            if (number("layer_height", 0.2) <= 0 || number("prime_tower_width", 35) <= 0 ||
                    number("prime_tower_infill_gap", 100) < 0 || !std::isfinite(tallest) || !std::isfinite(top))
                throw std::runtime_error("Invalid tower dimensions");
            const auto size = estimate_wipe_tower_size(config, int(used.size()), tallest);
            if (!size.allFinite() || size.x() <= EPSILON || size.y() <= EPSILON) {
                item["state"] = "not_needed"; result.push_back(item); continue;
            }
            const auto area = shared_nozzle_area(config);
            if (!area.defined || !area.min.allFinite() || !area.max.allFinite()) throw std::runtime_error("Invalid tower area");
            const auto tower = place_prime_tower(config, slot, size, tallest, catalog.printer_model_id(config));
            if (!tower.position.allFinite()) throw std::runtime_error("Invalid tower position");
            double brim = number("prime_tower_brim_width", 0);
            if (brim < 0) brim = WipeTower::get_auto_brim_by_height(float(tallest));
            const double checked_clearance = std::max(double(WIPE_TOWER_MARGIN), 2 * std::max(0., brim));
            json checked_polygon = json::array();
            for (const auto& polygon : prime_tower_footprint(tower.position, size, number("wipe_tower_rotation_angle", 0), checked_clearance)) {
                json points = json::array();
                for (const auto& point : polygon.points) {
                    const auto p = unscaled(point);
                    points.push_back({p.x(), p.y()});
                }
                checked_polygon.push_back(std::move(points));
            }
            item["checked_clearance_mm"] = checked_clearance;
            item["checked_clearance_polygons_mm"] = std::move(checked_polygon);
            item.update({{"visible", true}, {"state", "estimated"}, {"position_mm", {tower.position.x(), tower.position.y(), 0.}},
                {"size_mm", {size.x(), size.y(), std::max(0.1, top)}}, {"rotation_degrees", number("wipe_tower_rotation_angle", 0)},
                {"brim_width_mm", std::max(0., brim)}, {"clearance_growth_mm", 2 * std::max(0., brim)},
                {"stored_position_mm", {tower.stored.x(), tower.stored.y()}}, {"default_placement", tower.fresh}});
        } catch (const std::exception&) {
            item["visible"] = false; item["state"] = "unavailable";
        }
        result.push_back(std::move(item));
    }
    return result;
}
} // namespace

// Only immutable mesh content is cached. Weak ownership prevents this index
// from retaining models or accepting an address reused for a different mesh.
struct SliceMeshDigest { std::weak_ptr<const TriangleMesh> source; std::string digest; };
using SliceMeshDigests=std::map<const TriangleMesh*,SliceMeshDigest>;
class SliceInputDigest {
    Digest digest;
public:
    template<class T> void scalar(const T& value){digest.add(&value,sizeof(value));}
    void text(const std::string& value){const std::uint64_t size=value.size();scalar(size);digest.add(value);}
    void transform(const Transform3d& value){for(int c=0;c<4;++c)for(int r=0;r<4;++r)scalar(value.matrix()(r,c));}
    void config(const DynamicPrintConfig& value){text(options(value).dump());}
    void facets(const FacetsAnnotation& facets){
        const auto& data=facets.get_data();scalar(std::uint64_t(data.first.size()));
        for(const auto& pair:data.first){scalar(pair.first);scalar(pair.second);}
        scalar(std::uint64_t(data.second.size()));std::uint64_t word=0;unsigned bits=0;
        for(bool bit:data.second){word=(word<<1)|std::uint64_t(bit);if(++bits==64){scalar(word);word=0;bits=0;}}
        if(bits)scalar(word);
    }
    std::string finish(){return digest.finish();}
};
std::string slice_mesh_digest(const ModelVolume& volume,SliceMeshDigests& cache){
    const auto source=volume.get_mesh_shared_ptr();auto found=cache.find(source.get());
    if(found!=cache.end()&&found->second.source.lock()==source)return found->second.digest;
    SliceInputDigest hash;hash.text("studio.immutable-mesh/1");const auto& mesh=source->its;
    hash.scalar(std::uint64_t(mesh.vertices.size()));for(const auto& vertex:mesh.vertices)for(int c=0;c<3;++c)hash.scalar(vertex[c]);
    hash.scalar(std::uint64_t(mesh.indices.size()));for(const auto& face:mesh.indices)for(int c=0;c<3;++c)hash.scalar(face[c]);
    auto value=hash.finish();cache[source.get()]={source,value};return value;
}
std::string slice_dependency_id(const Document& document,std::size_t plate,const DynamicPrintConfig& effective,
                                const std::string& machine_context,SliceMeshDigests& meshes){
    require_unambiguous_membership(document,"Retaining a slice");
    const auto count=std::max<std::size_t>(1,document.plates.size());if(plate>=count)throw std::runtime_error("Slice plate no longer exists");
    const auto* record=document.plates.empty()?nullptr:document.plates[plate];
    std::set<std::pair<int,int>> members;
    if(record)members.insert(record->objects_and_instances.begin(),record->objects_and_instances.end());
    else for(std::size_t o=0;o<document.model->objects.size();++o)for(std::size_t i=0;i<document.model->objects[o]->instances.size();++i)members.emplace(int(o),int(i));
    const auto references_plate_name=[](const DynamicPrintConfig& config){
        for(const auto& key:config.keys())if(key.find("gcode")!=std::string::npos){const auto* value=config.option(key);if(value&&(value->type()==coString||value->type()==coStrings)&&value->serialize().find("plate_name")!=std::string::npos)return true;}
        return false;
    };
    bool name_dependent=references_plate_name(effective);
    SliceInputDigest hash;hash.text("studio.plate-slice-input/1");hash.scalar(std::uint64_t(plate));
    auto slice_options=options(effective);
    for(const char* key:{"wipe_tower_x","wipe_tower_y"})if(const auto* values=effective.option<ConfigOptionFloats>(key);values&&!values->values.empty())slice_options[key]=ConfigOptionFloats{values->get_at(plate)}.serialize();
    hash.text(slice_options.dump());
    const auto* mode=effective.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    if(mode&&mode->value==fmmAutoForMatch)hash.text(machine_context);
    hash.scalar(int(document.calib.mode));
    if(document.calib.mode!=CalibMode::Calib_None){hash.scalar(document.calib.start);hash.scalar(document.calib.end);hash.scalar(document.calib.step);hash.scalar(document.calib.extruder_id);hash.scalar(document.calib.has_bowden_extruder);hash.scalar(document.calib.print_numbers);}
    Vec2d origin=Vec2d::Zero();if(!document.plates.empty())origin=plates::origin(plate_grid(document.config,count),int(plate));
    for(std::size_t o=0;o<document.model->objects.size();++o){
        const auto* object=document.model->objects[o];std::vector<std::size_t> instances;
        for(std::size_t i=0;i<object->instances.size();++i)if(members.count({int(o),int(i)}))instances.push_back(i);
        if(instances.empty())continue;
        hash.text("object");hash.text(identifier(object->id()));hash.text(object->name);if(object->name.empty())hash.text(object->input_file);hash.scalar(object->printable);hash.config(object->config.get());name_dependent=name_dependent||references_plate_name(object->config.get());
        const auto& heights=object->layer_height_profile.get();hash.scalar(std::uint64_t(heights.size()));for(const auto value:heights)hash.scalar(value);
        hash.scalar(std::uint64_t(object->layer_config_ranges.size()));for(const auto& range:object->layer_config_ranges){hash.scalar(range.first.first);hash.scalar(range.first.second);hash.config(range.second.get());}
        hash.scalar(std::uint64_t(object->brim_points.size()));for(const auto& point:object->brim_points){for(int c=0;c<3;++c)hash.scalar(point.pos[c]);hash.scalar(point.head_front_radius);hash.scalar(point.volume_idx);}
        hash.scalar(std::uint64_t(instances.size()));for(const auto i:instances){const auto* instance=object->instances[i];auto transform=instance->get_matrix();transform.translation().x()-=origin.x();transform.translation().y()-=origin.y();hash.text(identifier(instance->id()));hash.scalar(instance->printable);hash.transform(transform);}
        hash.scalar(std::uint64_t(object->volumes.size()));for(const auto* volume:object->volumes){hash.text(identifier(volume->id()));hash.text(volume->name);hash.scalar(int(volume->type()));hash.scalar(volume->printable());hash.text(volume->material_id());if(!volume->material_id().empty()){const auto* material=volume->material();if(!material)throw std::runtime_error("Slice volume references a missing material");hash.config(material->config.get());name_dependent=name_dependent||references_plate_name(material->config.get());}hash.config(volume->config.get());name_dependent=name_dependent||references_plate_name(volume->config.get());hash.transform(volume->get_matrix());hash.text(slice_mesh_digest(*volume,meshes));hash.facets(volume->supported_facets);hash.facets(volume->seam_facets);hash.facets(volume->mmu_segmentation_facets);hash.facets(volume->fuzzy_skin_facets);}
    }
    const auto custom=document.model->plates_custom_gcodes.find(int(plate));
    if(custom!=document.model->plates_custom_gcodes.end()){hash.scalar(int(custom->second.mode));hash.scalar(std::uint64_t(custom->second.gcodes.size()));for(const auto& item:custom->second.gcodes){hash.scalar(item.print_z);hash.scalar(int(item.type));hash.scalar(item.extruder);hash.text(item.color);hash.text(item.extra);name_dependent=name_dependent||item.extra.find("plate_name")!=std::string::npos;}}
    // Ordinary plate labels are refreshable metadata. A script reference is
    // an actual G-code dependency (GCode's plate_name placeholder).
    if(name_dependent){hash.text("plate_name_context");hash.text(record?record->plate_name:std::string());}
    for(auto it=meshes.begin();it!=meshes.end();)if(it->second.source.expired())it=meshes.erase(it);else ++it;
    return hash.finish();
}
struct RetainedPlateSlice {
    std::uint64_t document_identity=0,artifact_revision=0;
    std::string token,input_id,report_json;
    fs::path directory;
    std::map<std::string,std::string> files;
    std::optional<PrintPackage::CapturedPlate> capture;
    DynamicPrintConfig effective_config;
};
std::map<std::string,std::string> slice_artifact_hashes(const fs::path& directory,const std::function<void()>& check){
    if(!fs::is_directory(directory)||fs::is_symlink(directory))throw std::runtime_error("Retained slice directory is missing or replaced");
    std::map<std::string,std::string> files;
    for(const auto& entry:fs::directory_iterator(directory)){
        check();if(!entry.is_regular_file()||entry.is_symlink())throw std::runtime_error("Unexpected retained slice artifact type");
        if(files.size()>=32)throw std::runtime_error("Unexpected retained slice artifact count");
        files.emplace(entry.path().filename().string(),PrintPackage::detail::hash_file(entry.path(),check));
    }
    for(const char* required:{"slice.gcode","preview.json","preview-layers.zip","effective-config.json","report.json"})if(!files.count(required))throw std::runtime_error("Incomplete retained slice artifacts");
    return files;
}

struct DocumentImportOptions::Palette {
    std::uint64_t revision;
    DynamicPrintConfig config;
    OwnedPlates plates;
    json provenance;
};

struct DocumentSession::State {
    std::unique_ptr<Document> document;
    struct UndoState {
        std::unique_ptr<Model> model;
        DynamicPrintConfig config;
        OwnedPlates plates;
        json provenance;
        std::uint64_t token;
        fs::path auxiliary_directory;
        int active_plate;
    };
    std::vector<UndoState> undo, redo;
    // Undo history depth. Undo states share unchanged meshes (shared_ptr),
    // so a deeper history mostly costs model bookkeeping, not geometry.
    static constexpr std::size_t undo_depth = 50;
    // An edit group (Engine "batch"): several edits, one undo step, all or nothing.
    bool group_active = false;
    bool group_checkpointed = false;
    std::unique_ptr<UndoState> group_start;
    std::vector<UndoState> group_redo;
    std::atomic<std::uint64_t> revision{0};
    std::uint64_t token=0, next_token=1, saved_token=0;
    std::unique_ptr<State> staged_open;
    std::uint64_t open_token = 0;
    // The simplify step the simplify panel may still replace or drop: valid
    // only while it is the newest undo step (token unchanged since).
    std::uint64_t simplify_token=0;
    std::string simplify_object;
    std::atomic<bool> cancel_requested{false};
    std::atomic<bool> busy{false};
    std::mutex cancellation_mutex;
    // Protected by cancellation_mutex. A package publication and cancellation
    // have one ordered winner; cancellation after commit cannot erase output.
    bool operation_committed = false;
    std::unique_ptr<Print> print;
    std::string resources, work;
    mutable SliceMeshDigests slice_mesh_digests;
    std::map<int,RetainedPlateSlice> retained_slices;
    std::uint64_t retained_sequence=0;
    void replace_document(std::unique_ptr<Document> incoming) noexcept {
        // Called only after replacement validation succeeds. Failed opens and
        // same-document Undo keep their captures; Home/new/open release them.
        retained_slices.clear();slice_mesh_digests.clear();document=std::move(incoming);
    }
    ImportedWorkingView slice_configuration(const DynamicPrintConfig* plate) const {
        DynamicPrintConfig unscoped;
        ImportedWorkingView view;
        if (expanded_variant_authoring(document->config))
            view = imported_working_view(*document, resources, nullptr, plate ? plate : &unscoped);
        else
            view.config = active_configuration(document->config, plate);
        if (reconcile_x2d_process(catalog(), *document, view.config) == ProfileCatalog::X2DProcess::review)
            throw std::runtime_error(x2d_process_review);
        if (auto issue = ProfileCatalog::x2d_ams_issue(view.config); !issue.empty()) throw std::runtime_error(issue);
        const auto* ids = view.config.option<ConfigOptionStrings>("filament_ids");
        if (ids && std::any_of(ids->values.begin(), ids->values.end(), [](const auto& id) { return id.empty(); }))
            catalog().resolve_missing_filament_ids(view.config);
        return view;
    }
    std::string slice_input_id(std::size_t plate) const {
        const auto* scoped=document->plates.empty()?nullptr:&document->plates.at(plate)->config;
        const auto view = slice_configuration(scoped);
        auto config = ProfileCatalog::prepare_slice_config(view.config);
        config.apply(view.slice_variants);
        return slice_dependency_id(*document,plate,config,machine_filaments_key,slice_mesh_digests);
    }
    void add_slice_input_ids(json& view) const {
        for(auto& plate:view.at("plates"))try{plate["slice_input_id"]=slice_input_id(plate.at("index").get<std::size_t>());}catch(const std::exception& error){plate["slice_input_id"]=nullptr;plate["slice_input_error"]=error.what();}
    }

    // The Engine's catalog when shared (one load of the bundled presets);
    // otherwise loaded lazily the first time a lookup needs it.
    ProfileCatalog* shared_catalog = nullptr;
    mutable std::unique_ptr<ProfileCatalog> routing_catalog;
    // Measure tool caches, keyed by (object, volume) index and dropped when the
    // revision changes: ray meshes, desktop Measuring, and picked features.
    std::uint64_t measure_revision = UINT64_MAX;
    std::map<std::pair<std::size_t, std::size_t>, std::shared_ptr<const AABBMesh>> measure_rays;
    std::map<std::pair<std::size_t, std::size_t>, std::shared_ptr<const Measure::Measuring>> measuring;
    std::map<int, Measure::SurfaceFeature> measure_features;
    // What each picked feature is on: object, instance and volume index.
    std::map<int, std::array<std::size_t, 3>> measure_owners;
    int measure_next = 1;
    std::unique_ptr<Studio::paint::Session> paint;
    // Desktop's clipboard: copied objects, kept across projects until the next Copy.
    std::unique_ptr<Model> clipboard;
    ProfileCatalog& catalog() const {
        if (shared_catalog) return *shared_catalog;
        if (!routing_catalog) routing_catalog = std::make_unique<ProfileCatalog>((fs::path(resources) / "profiles").string());
        return *routing_catalog;
    }
    // Simplified display meshes by (source mesh, triangle target), from the
    // last snapshot that sent meshes. Holding the source keeps its address
    // unique while the app may still be showing it.
    struct DisplayMesh {
        std::shared_ptr<const TriangleMesh> source;
        std::shared_ptr<const indexed_triangle_set> reduced;
        bool proxy;
    };
    std::map<std::pair<const TriangleMesh*, std::size_t>, DisplayMesh> display_cache;
    std::vector<std::shared_ptr<const TriangleMesh>> shown_meshes;
    // Exact local and per-instance volume bounds in the last snapshot. Retaining
    // the immutable mesh prevents pointer reuse while its cached bounds exist.
    struct LocalBounds { std::shared_ptr<const TriangleMesh> mesh; Eigen::Matrix4d matrix; BoundingBoxf3 bounds; };
    std::map<std::pair<std::string, std::string>, LocalBounds> local_bounds_cache;
    // Metadata only, recomputed once after an edit. Repeated mesh:false reads
    // do not traverse model hulls or copy models/configurations for each plate.
    std::uint64_t prepare_towers_revision = UINT64_MAX;
    json prepare_towers = json::array();
    // Nozzle grouping editor: Convenience Mode's printer material context
    // (session only), the staged plate routing a private estimate slices
    // with, and estimates by model + effective configuration + context.
    std::vector<std::vector<DynamicPrintConfig>> machine_filaments;
    std::string machine_filaments_key;
    // Availability is not a document edit. Keep the last observed identity
    // separately so a brief disconnect cannot erase a completed preview.
    std::string last_machine_filaments_key;
    const DynamicPrintConfig* routing_override = nullptr;
    std::map<std::string, json> routing_estimates;
    std::uint64_t routing_estimate_runs = 0;
    DynamicPrintConfig active_configuration(const DynamicPrintConfig& global, const DynamicPrintConfig* plate) const {
        if (expanded_variant_authoring(global)) { DynamicPrintConfig unscoped; return imported_working_view(*document, resources, &global, plate ? plate : &unscoped).config; }
        auto effective = active_config(global, plate);
        const bool scoped = plate && (plate->has("filament_map_mode") || plate->has("filament_map") || plate->has("filament_volume_map"));
        if (scoped) {
            // A valid global identity table is the base. Never repair malformed
            // imported global identities by silently replacing them with presets.
            ProfileCatalog::validate_cardinalities(global, global.option<ConfigOptionStrings>("filament_type")->size());
            effective = catalog().resolve_routing_config(effective);
        }
        return effective;
    }
    UndoState capture(bool include_model = true) const {
        fs::path copied_auxiliary;
        auto model = include_model ? copy_document_model(*document, &copied_auxiliary) : nullptr;
        return {std::move(model), document->config, document->plates, document->provenance, token, std::move(copied_auxiliary), document->active_plate};
    }
    void checkpoint(bool include_model = true) {
        if (group_active) {
            // Only the group's first edit records a step; later ones join it.
            if (!group_checkpointed) { undo.push_back(capture()); group_checkpointed = true; }
            redo.clear();
            return;
        }
        undo.push_back(capture(include_model));
        if (undo.size()>undo_depth) undo.erase(undo.begin());
        redo.clear();
    }
    void restore(UndoState& snapshot) noexcept {
        if (snapshot.model) {
            document->model.swap(snapshot.model);
            document->auxiliary_directory.swap(snapshot.auxiliary_directory);
        }
        document->imported_working.reset();
        document->config.swap(snapshot.config);
        document->plates.swap(snapshot.plates);
        document->provenance.swap(snapshot.provenance);
        token = snapshot.token;
        document->active_plate = snapshot.active_plate;
        revision.fetch_add(1);
    }
    void changed() { token=next_token++; revision.fetch_add(1); }
    void commit_open(State& candidate) noexcept {
        replace_document(std::move(candidate.document));
        undo.clear(); redo.clear(); changed();
        saved_token = candidate.saved_token;
        display_cache.swap(candidate.display_cache);
        shown_meshes.swap(candidate.shown_meshes);
        local_bounds_cache.swap(candidate.local_bounds_cache);
        slice_mesh_digests.swap(candidate.slice_mesh_digests);
        prepare_towers.swap(candidate.prepare_towers);
        prepare_towers_revision = candidate.prepare_towers_revision;
    }
};

DocumentSession::DocumentSession() : state_(std::make_unique<State>()) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (OPENSSL_init_crypto(OPENSSL_INIT_NO_LOAD_CONFIG,nullptr)!=1) throw std::runtime_error("Crypto initialization failed");
    state_->replace_document(std::make_unique<Document>());
}
DocumentSession::~DocumentSession() = default;
void DocumentSession::configure_paths(const std::string& resources, const std::string& work) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!fs::is_directory(resources) || work.empty()) throw std::runtime_error("Resource and writable work directories are required");
    fs::create_directories(fs::path(work)/"data"); fs::create_directories(fs::path(work)/"temporary");
    state_->resources=fs::canonical(resources).string(); state_->work=fs::canonical(work).string();
    set_resources_dir(state_->resources); set_data_dir((fs::path(state_->work)/"data").string());
    set_temporary_dir((fs::path(state_->work)/"temporary").string()); set_logging_level(1);
}
void DocumentSession::share_profile_catalog(ProfileCatalog* catalog) noexcept {
    std::lock_guard<std::mutex> lock(core_mutex);
    state_->shared_catalog = catalog;
    if (catalog) state_->routing_catalog.reset();
}
std::uint64_t DocumentSession::revision() const noexcept { return state_->revision.load(); }

namespace {
// ---- Model files (desktop Plater::priv::load_files) -------------------------
// Formats are told apart by the file name's ending, ignoring case, as desktop's
// iends_with does: ".gcode.3mf", ".zip.amf" and ".amf.xml" have two parts.
std::string lower_file_name(const std::string& path) {
    auto name = fs::path(path).filename().string();
    std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return char(std::tolower(c)); });
    return name;
}
bool ends_with(const std::string& name, const std::string& suffix) {
    return name.size() >= suffix.size() && name.compare(name.size() - suffix.size(), suffix.size(), suffix) == 0;
}
bool any_suffix(const std::string& name, std::initializer_list<const char*> suffixes) {
    return std::any_of(suffixes.begin(), suffixes.end(), [&](const char* suffix) { return ends_with(name, suffix); });
}
const char* const unsupported_model_file = "Studio opens 3MF, STL, STEP, OBJ, AMF, SVG, glTF, FBX, USD, PLY and Alembic files.";
const char* const sliced_package_file = "This is a sliced print file. Open it with Open G-code… to see its print.";
bool is_step_file(const std::string& name) { return any_suffix(name, {".stp", ".step"}); }
bool is_amf_file(const std::string& name) { return any_suffix(name, {".amf", ".xml"}); }
// Desktop's TextureImportDialog runs for these (model.texture_mesh).
bool is_colored_model_file(const std::string& name) { return any_suffix(name, {".obj", ".gltf", ".glb", ".fbx"}); }
bool is_mesh_model_file(const std::string& name) {
    return is_step_file(name) || is_amf_file(name) || is_colored_model_file(name) ||
           any_suffix(name, {".stl", ".oltp", ".usd", ".usda", ".usdc", ".usdz", ".abc", ".ply"});
}

// The drawing in its own frame: centred, `width_mm` wide, extruded along +Z,
// pushed like text so raised shapes fuse and engraved ones reach past the surface.
TriangleMesh svg_mesh(const ExPolygons& shapes, double width_mm, double depth_mm, bool raised, double* scale_out) {
    const BoundingBox box = get_extents(shapes);
    const double width_units = double(box.size().x());
    if (width_units <= 0) throw std::runtime_error("This SVG has no width");
    const double scale = width_mm / width_units;
    if (scale_out) *scale_out = scale;
    Transform3d scaling = Transform3d::Identity();
    scaling.scale(scale);
    Emboss::ProjectTransform projection(std::make_unique<Emboss::ProjectZ>(depth_mm / scale), scaling);
    TriangleMesh mesh(Emboss::polygons2model(shapes, projection));
    if (mesh.facets_count() == 0) throw std::runtime_error("This SVG has no filled shapes. Convert its strokes to paths first.");
    const Vec3d middle = mesh.bounding_box().center();
    mesh.translate(-float(middle.x()), -float(middle.y()), float(raised ? -std::min(0.2, 0.25 * depth_mm) : 0.05 - depth_mm));
    return mesh;
}

// Desktop's SVG gizmo (GLGizmoSVG select_shape): NanoSVG in millimetres at
// 96 DPI, curves to lines at 0.1 mm, the filled shapes united.
struct SvgDrawing {
    std::string content;
    std::shared_ptr<NSVGimage> image;
    ExPolygonsWithIds with_ids;
    ExPolygons shapes;
};
SvgDrawing read_svg_drawing(const std::string& path) {
    SvgDrawing drawing;
    {
        std::ifstream file(path, std::ios::binary);
        if (!file) throw std::runtime_error("This SVG couldn't be read");
        drawing.content.assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
    }
    if (drawing.content.empty() || drawing.content.size() > 32u * 1024 * 1024) throw std::runtime_error("This SVG couldn't be read");
    std::string parsed = drawing.content;
    drawing.image.reset(nsvgParse(parsed.data(), "mm", 96.f), [](NSVGimage* p) { if (p) nsvgDelete(p); });
    if (!drawing.image) throw std::runtime_error("This SVG couldn't be read");
    NSVGLineParams params((0.1 * 0.1) / SCALING_FACTOR / SCALING_FACTOR);
    drawing.with_ids = create_shape_with_ids(*drawing.image, params);
    for (const auto& shape : drawing.with_ids) append(drawing.shapes, shape.expoly);
    drawing.shapes = union_ex(drawing.shapes);
    if (drawing.shapes.empty()) throw std::runtime_error("This SVG has no filled shapes. Convert its strokes to paths first.");
    return drawing;
}
// Desktop's EmbossShape: the drawing itself travels with the part (and the 3MF).
EmbossShape svg_emboss_shape(SvgDrawing&& drawing, double scale, double depth_mm, const std::string& label) {
    EmbossShape kept;
    kept.shapes_with_ids = std::move(drawing.with_ids);
    kept.final_shape = HealedExPolygons{drawing.shapes, true};
    kept.scale = scale;
    kept.projection.depth = depth_mm;
    kept.projection.use_surface = false;
    EmbossShape::SvgFile file;
    file.path = label;
    file.image = drawing.image;
    file.file_data = std::make_shared<std::string>(std::move(drawing.content));
    kept.svg_file = std::move(file);
    return kept;
}

// A model file as its loader left it, before desktop's load_files steps.
struct LoadedModel {
    Model model;
    bool inches = false;     // AMF <amf unit="inch"> (read_from_file's is_xxx)
    bool extruders = false;  // the file may name filaments (AMF; the pinned reader keeps only names today)
    bool step = false;
    bool svg = false;
    json warnings = json::array();
};
using ImportCanceled = std::function<bool()>;
using ImportReport = std::function<void(int percent, const std::string& message)>;

// Desktop Plater::load_svg / emboss_svg / CreateObjectJob for an SVG picked on
// its own: one raised part, 10 mm deep (GLGizmoSVG select_shape), at the
// drawing's natural size with its width kept to 1-300 mm, named after the file.
LoadedModel load_svg_object(const std::string& path) {
    LoadedModel loaded;
    loaded.svg = true;
    SvgDrawing drawing = read_svg_drawing(path);
    const double natural = get_extents(drawing.shapes).size().x() * SCALING_FACTOR;
    const double width_mm = std::clamp(natural, 1.0, 300.0);
    constexpr double depth_mm = 10.0;
    double scale = 1;
    TriangleMesh mesh = svg_mesh(drawing.shapes, width_mm, depth_mm, true, &scale);
    std::string label = fs::path(path).stem().string().substr(0, 60);
    for (auto& c : label) if (static_cast<unsigned char>(c) < 32 || c == 127) c = ' ';
    if (label.empty()) label = "SVG";
    auto* object = loaded.model.add_object();
    object->name = label;
    object->input_file = path;
    auto* volume = object->add_volume(std::move(mesh), ModelVolumeType::MODEL_PART, false);
    volume->name = label;
    volume->emboss_shape = svg_emboss_shape(std::move(drawing), scale, depth_mm, label);
    volume->config.set_key_value("extruder", new ConfigOptionInt(1));
    volume->ensure_part_guid(true);
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    object->add_instance();
    object->invalidate_bounding_box();
    return loaded;
}

std::string valid_utf8(const std::string& text) {
    return json::parse(json(text).dump(-1, ' ', false, json::error_handler_t::replace)).get<std::string>();
}
std::string file_stem(const std::string& path) {
    auto stem = fs::path(path).stem().string();
    return stem.empty() ? fs::path(path).filename().string() : stem;
}

// USD/USDA/USDC/USDZ, Alembic and PLY (desktop: Model::read_from_file's
// __APPLE__ branch). ModelIO exports a binary STL with zero normals; admesh
// takes a binary STL for ASCII when bytes 84-211 are all below 128 (small
// positive coordinates), so facet 0's normal X is written as -0.0 (byte 87 =
// 0x80), which forces binary and isn't used once the mesh is indexed.
void load_modelio_file(const std::string& path, Model& model) {
#if defined(__APPLE__)
    const std::string temporary = make_temp_stl_with_modelio(path);
    if (temporary.empty()) throw std::runtime_error("This file couldn't be read. Export it as STL or 3MF and try again.");
    struct Remove { std::string path; ~Remove() { delete_temp_file(path); } } remove{temporary};
    {
        std::fstream stl(temporary, std::ios::in | std::ios::out | std::ios::binary);
        std::uint32_t facets = 0;
        const auto size = fs::file_size(temporary);
        // Only a binary STL: an 80-byte header, a facet count, 50 bytes a facet.
        if (stl && size >= 134 && stl.seekg(80) && stl.read(reinterpret_cast<char*>(&facets), 4) && size == 84 + 50ULL * facets) {
            const char negative_zero[4] = {0, 0, 0, char(0x80)};
            stl.seekp(84);
            stl.write(negative_zero, 4);
        }
    }
    const std::string stem = file_stem(path);
    if (!load_stl(temporary.c_str(), &model, stem.c_str()) || model.objects.empty())
        throw std::runtime_error("Loading of a model file failed.");
    for (auto* object : model.objects) {
        object->name = stem;
        for (auto* volume : object->volumes) {
            volume->name = stem;
            volume->source.input_file = path;
        }
    }
    model.add_default_instances();
#else
    (void)path; (void)model;
    throw std::runtime_error(unsupported_model_file);
#endif
}

// Desktop Model::read_from_file / read_from_step for every mesh format.
// Throws CanceledException when `canceled` turns true (read_from_step returns
// an empty model then, and an STL cancel is a generic failure).
LoadedModel load_model_file(const std::string& path, const DocumentImportOptions& options,
                            const ImportCanceled& canceled, const ImportReport& report) {
    if (!fs::is_regular_file(path)) throw std::runtime_error("Import file is missing");
    if (fs::file_size(path) > 512ULL * 1024 * 1024) throw std::runtime_error("Import file exceeds 512 MiB limit");
    const auto name = lower_file_name(path);
    const auto stop = [&] { return canceled && canceled(); };
    const auto say = [&](int percent, const char* message) { if (report) report(percent, message); };
    LoadedModel loaded;
    if (any_suffix(name, {".stl", ".oltp"})) {
        // Desktop load_stl; .oltp has a 256-byte header (Model::read_from_file).
        bool stopped = false;
        ImportstlProgressFn progress = [&](int current, int total, bool& cancel, std::string&, std::string&, std::string&, std::string&, std::string&) {
            if (total > 0) say(70 * current / total, "Reading the model…");
            cancel = stopped = stop();
        };
        try {
            loaded.model = Model::read_from_file(path, nullptr, nullptr, LoadStrategy::AddDefaultInstances, nullptr, nullptr, nullptr,
                                                 nullptr, nullptr, progress);
        } catch (...) { if (stopped) throw CanceledException(); throw; }
    } else if (is_amf_file(name)) {
        // Desktop load_amf (plain XML or a zip with an .amf inside). Its
        // settings are never applied; only geometry and filaments come in.
        // load_amf only takes names ending ".amf", so .amf.xml/.xml load
        // from a temporary .amf copy.
        say(5, "Reading the model…");
        std::string source = path;
        struct Remove { fs::path path; ~Remove() { std::error_code ignored; if (!path.empty()) fs::remove(path, ignored); } } remove;
        if (!ends_with(name, ".amf")) {
            static std::atomic<std::uint64_t> sequence{0};
            remove.path = fs::path(temporary_dir()) / ("import-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) +
                                                        "-" + std::to_string(sequence.fetch_add(1)) + ".amf");
            fs::copy_file(path, remove.path);
            source = remove.path.string();
        }
        DynamicPrintConfig scratch;
        ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
        loaded.model = Model::read_from_file(source, &scratch, &substitutions, LoadStrategy::AddDefaultInstances, nullptr, nullptr, &loaded.inches);
        for (auto* object : loaded.model.objects)
            for (auto* volume : object->volumes) if (volume->source.input_file == source) volume->source.input_file = path;
        loaded.extruders = true;
    } else if (is_step_file(name)) {
        // Desktop Plater::priv::load_files for STEP: read, mesh at the chosen
        // detail (StepMeshDialog), warn about open shells and non-UTF-8 names.
        // The UTF-8 callback stays null: a non-null one fails such files.
        loaded.step = true;
        if (!StepPreProcessor::isUtf8File(path.c_str()))
            loaded.warnings.push_back("Some part names in this STEP file couldn't be read, so they were numbered instead.");
        static const int step_percent[] = {5, 30, 60, 100};
        say(0, "Reading the STEP file\u2026");
        std::vector<std::string> open_shells;
        loaded.model = Model::read_from_step(path, LoadStrategy::AddDefaultInstances | LoadStrategy::LoadModel,
            [&](int stage, int current, int total, bool& cancel) {
                stage = std::clamp(stage, 0, LOAD_STEP_STAGE_NUM - 1);
                const int span = step_percent[stage + 1] - step_percent[stage];
                const int percent = step_percent[stage] + (total > 0 ? std::clamp(current, 0, total) * span / total : 0);
                say(percent * 70 / 100, stage == LOAD_STEP_STAGE_READ_FILE ? "Reading the STEP file…" : "Meshing the STEP file…");
                cancel = stop();
            },
            nullptr,
            [&](Step&, double& linear, double& angle, bool& split) {
                linear = options.step_linear; angle = options.step_angle; split = options.step_split;
                return stop() ? -1 : 1;
            },
            options.step_linear, options.step_angle, options.step_split,
            [&](const std::vector<std::string>& names) { open_shells = names; });
        if (stop()) throw CanceledException();
        if (!open_shells.empty()) {
            std::string list;
            for (std::size_t i = 0; i < open_shells.size() && i < 5; ++i) list += (i ? ", " : "") + open_shells[i];
            if (open_shells.size() > 5) list += ", …";
            loaded.warnings.push_back("Some shells in this STEP file aren't closed and may print badly: " + list + ".");
        }
        std::size_t triangles = 0;
        for (const auto* object : loaded.model.objects)
            for (const auto* volume : object->volumes) triangles += volume->mesh().its.indices.size();
        if (triangles > max_source_triangles)
            throw std::runtime_error("This STEP file makes too many triangles at this detail. Choose Standard or Draft detail.");
    } else if (any_suffix(name, {".usd", ".usda", ".usdc", ".usdz", ".abc", ".ply"})) {
        // Desktop's Apple branch of Model::read_from_file: ModelIO writes a
        // temporary binary STL. Loaded here so the object takes the file's
        // name (not the temporary one) and so admesh reads it as binary.
        say(5, "Reading the model…");
        load_modelio_file(path, loaded.model);
    } else if (is_mesh_model_file(name)) {
        // OBJ (+MTL, vertex colours, PNG texture) and glTF/GLB/FBX (Assimp).
        say(5, "Reading the model…");
        loaded.model = Model::read_from_file(path);
    } else {
        throw std::runtime_error(unsupported_model_file);
    }
    if (stop()) throw CanceledException();
    const auto file_name = fs::path(path).filename().string();
    for (auto* object : loaded.model.objects) {
        object->input_file = path;
        if (object->name.empty()) object->name = file_name;
        // Names from the file (STEP, AMF, OBJ groups) must be valid UTF-8 for
        // every later snapshot; anything else becomes U+FFFD.
        object->name = valid_utf8(object->name);
        for (auto* volume : object->volumes) volume->name = valid_utf8(volume->name);
        if (object->instances.empty()) object->add_instance();
    }
    return loaded;
}

// Desktop load_files' first steps for a model file: objects without volume
// go, then units (Plater.cpp: AMF in inches, else meters, else inches).
// Returns "inch", "meter" or "" for the unit converted.
std::string prepare_loaded_model(LoadedModel& loaded) {
    auto& model = loaded.model;
    if (const int removed = model.removed_objects_with_zero_volume(); removed > 0) {
        if (model.objects.empty()) { model.texture_mesh.reset(); throw std::runtime_error("The volume of the object is zero"); }
        loaded.warnings.push_back(removed == 1 ? std::string("One object had no volume and was left out.")
                                               : std::to_string(removed) + " objects had no volume and were left out.");
    }
    if (loaded.svg) return "";
    if (loaded.inches) { model.convert_from_imperial_units(false); return "inch"; }
    if (model.looks_like_saved_in_meters()) { model.convert_from_meters(true); return "meter"; }
    if (model.looks_like_imperial_units()) { model.convert_from_imperial_units(true); return "inch"; }
    return "";
}

// Desktop's assembly merge for STEP (ObjectList::merge): the bodies become the
// parts of one object named after the file, each where it was.
void merge_into_one_object(Model& model, const std::string& name) {
    const auto count = model.objects.size();
    auto* merged = model.add_object();
    merged->name = name;
    merged->input_file = model.objects.front()->input_file;
    for (std::size_t i = 0; i < count; ++i) {
        const auto* object = model.objects[i];
        const Transform3d placement = object->instances.empty() ? Transform3d::Identity() : object->instances.front()->get_matrix();
        for (const auto* volume : object->volumes) {
            auto* part = merged->add_volume(*volume);
            part->set_transformation(Geometry::Transformation(placement * volume->get_matrix()));
            if (part->name.empty()) part->name = object->name;
        }
    }
    merged->add_instance();
    for (std::size_t i = count; i-- > 0;) model.delete_object(i);
    merged->sort_volumes(true);
    for (auto* volume : merged->volumes) if (volume->is_model_part()) volume->ensure_part_guid();
    merged->invalidate_bounding_box();
}

// Desktop has_importable_texture (Plater.cpp): colours or a texture to read.
bool has_importable_colors(const Model& model) {
    if (!model.texture_mesh) return false;
    const auto& mesh = *model.texture_mesh;
    return !mesh.vertices.empty() && !mesh.indices.empty() &&
           (!mesh.precomputed_face_colors.empty() ||
            std::any_of(mesh.textures.begin(), mesh.textures.end(), [](const TextureImage& image) { return !image.data.empty(); }));
}
// Desktop TextureImportDialog unique_face_color_count.
std::size_t distinct_face_colors(const TexturedMesh& mesh) {
    std::set<std::array<std::size_t, 3>> colors(mesh.precomputed_face_colors.begin(), mesh.precomputed_face_colors.end());
    return colors.size();
}
// TextureImportDialog's Color Count: 4, or the file's own colours when fewer.
std::size_t color_target(const TexturedMesh& mesh, std::size_t count) {
    if (count > 0) return count;
    const auto distinct = distinct_face_colors(mesh);
    return distinct > 0 ? std::min<std::size_t>(distinct, 4) : 4;
}
std::string hex_color(const std::array<std::size_t, 3>& rgb) {
    std::ostringstream out;
    out << '#' << std::uppercase << std::hex << std::setfill('0');
    for (const auto channel : rgb) out << std::setw(2) << std::min<std::size_t>(channel, 255);
    return out.str();
}
// The palette the app chose filaments for, against the one just computed
// (empty = not given).
bool same_palette(const PaintedMesh& painted, const std::vector<std::string>& palette) {
    if (palette.empty()) return true;
    if (palette.size() != painted.cluster_colors.size()) return false;
    for (std::size_t i = 0; i < palette.size(); ++i) {
        auto given = palette[i];
        std::transform(given.begin(), given.end(), given.begin(), [](unsigned char c) { return char(std::toupper(c)); });
        if (given != hex_color(painted.cluster_colors[i])) return false;
    }
    return true;
}
// Desktop TextureImportDialog's compute: face colours (OBJ vertex colours or
// MTL Kd) or a sampled texture, reduced to `target` colour clusters. A file
// with one colour has one cluster and needs no painting.
bool compute_painting(const TexturedMesh& mesh, std::size_t target, PaintedMesh& painted, const ImportCanceled& canceled,
                      const ImportReport& report) {
    if (!mesh.precomputed_face_colors.empty() && distinct_face_colors(mesh) == 1) {
        painted.cluster_colors = {mesh.precomputed_face_colors.front()};
        return true;
    }
    TexturePaintingSettings settings;
    settings.target_colors_num = target;
    settings.smooth_weight = 0.5;  // m_param_smooth 5 / 10
    const PaintProgressCallback progress = [&](int percent, const char*) {
        if (report) report(70 + std::clamp(percent, 0, 100) / 5, "Reading the model's colors…");
    };
    const PaintCancelCallback cancel = [&] { return canceled && canceled(); };
    // CGAL repair and subdivision need desktop's 4 MB worker stack; the
    // engine's own queue thread has 512 KB.
    bool ok = false;
    std::exception_ptr failure;
    auto worker = Slic3r::create_thread([&] {
        try {
            ok = mesh.precomputed_face_colors.empty() ? texture_to_painting(mesh, painted, settings, progress, cancel)
                                                      : face_colors_to_painting(mesh, painted, settings, progress, cancel);
        } catch (...) { failure = std::current_exception(); }
    });
    worker.join();
    if (failure) std::rethrow_exception(failure);
    if (canceled && canceled()) throw CanceledException();
    return ok && !painted.cluster_colors.empty();
}
// OpenCV here has no JPEG decoder: a file whose only colours are JPEG
// textures comes in with one colour, and the app says why.
bool only_unreadable_jpeg_textures(const Model& model) {
    if (!model.texture_mesh || !model.texture_mesh->precomputed_face_colors.empty()) return false;
    bool any = false;
    for (const auto& image : model.texture_mesh->textures) {
        if (image.data.empty()) continue;
        const bool jpeg = image.data.size() >= 3 && image.data[0] == 0xFF && image.data[1] == 0xD8 && image.data[2] == 0xFF;
        if (!jpeg) return false;
        std::vector<unsigned char> pixels; int width = 0, height = 0;
        if (decode_texture_to_pixels(image, pixels, width, height)) return false;
        any = true;
    }
    return any;
}
const char* const jpeg_texture_warning = "Its JPEG textures can't be read, so it was added in one color.";

// Desktop handle_textured_mesh_import: each object's first part takes the
// painted mesh, a filament per cluster; the object and part print with the
// lowest filament used. Returns how many filaments the paint uses.
std::size_t apply_painting(Model& model, const PaintedMesh& painted, const std::vector<int>& filaments) {
    std::set<int> used;
    if (painted.face_colors.empty()) {
        // One colour: no paint, just its filament.
        used.insert(filaments.front());
    } else {
        std::vector<FilamentMatch> matches;
        std::map<std::array<std::size_t, 3>, int> by_color;
        for (std::size_t i = 0; i < painted.cluster_colors.size(); ++i) {
            FilamentMatch match;
            match.cluster_index = int(i);
            match.filament_index = filaments[i] - 1;
            match.cluster_color = painted.cluster_colors[i];
            matches.push_back(match);
            by_color[painted.cluster_colors[i]] = filaments[i];
        }
        for (const auto& color : painted.face_colors)
            if (const auto found = by_color.find(color); found != by_color.end()) used.insert(found->second);
        if (used.empty()) used.insert(filaments.front());
        for (auto* object : model.objects) {
            const auto part = std::find_if(object->volumes.begin(), object->volumes.end(), [](const ModelVolume* v) { return v->is_model_part(); });
            if (part != object->volumes.end()) apply_painted_mesh_to_volume(painted, matches, **part);
        }
    }
    const int base = *used.begin();
    for (auto* object : model.objects) {
        object->config.set_key_value("extruder", new ConfigOptionInt(base));
        const auto part = std::find_if(object->volumes.begin(), object->volumes.end(), [](const ModelVolume* v) { return v->is_model_part(); });
        if (part != object->volumes.end()) (*part)->config.set_key_value("extruder", new ConfigOptionInt(base));
        object->invalidate_bounding_box();
    }
    return used.size();
}

// One object: centred on the plate and on the bed (Plater::load_files for
// fresh geometry). Several (AMF, split STEP): each keeps its place in the
// file and rests on the bed, and the group is centred on the plate.
void place_imported_model(Model& model, const Vec2d& center) {
    if (model.objects.size() == 1) {
        auto* o = model.objects.front();
        // Keep the float mesh intact and center its volume transforms before
        // placement; moving every offset into the instance alone can change
        // the slicer's local coordinate frame after 3MF reopen.
        o->center_around_origin(false);
        o->invalidate_bounding_box();
        o->ensure_on_bed(); const auto box=o->bounding_box();
        for(auto* i:o->instances) i->set_offset(i->get_offset()+Vec3d(center.x()-box.center().x(),center.y()-box.center().y(),0));
        o->invalidate_bounding_box();
        return;
    }
    for (auto* o : model.objects) {
        const Vec3d before = o->origin_translation;
        o->center_around_origin(false);
        const Vec3d shift = o->origin_translation - before;
        for (auto* i : o->instances) i->set_offset(i->get_offset() - i->get_transformation().get_matrix_no_offset() * shift);
        o->invalidate_bounding_box();
        o->ensure_on_bed();
        o->invalidate_bounding_box();
    }
    model.center_instances_around_point(center);
    for (auto* o : model.objects) o->invalidate_bounding_box();
}
} // namespace

std::string DocumentSession::linked_plate_choices(const std::string& path) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!fs::is_regular_file(path) || fs::file_size(path) > 512ULL * 1024 * 1024)
        throw std::runtime_error("Import file is missing or exceeds 512 MiB");
    if (!ends_with(lower_file_name(path), ".3mf") || ends_with(lower_file_name(path), ".gcode.3mf"))
        return "[]";
    LinkedPlateProject archive(path);
    if (!archive.read()) return "[]";
    (void)inspect_package(path);
    return archive.choices().dump();
}

std::string DocumentSession::import_file(const std::string& path, bool replace, const DocumentImportOptions& options,
                                         DocumentProgressCallback progress, bool include_snapshot,
                                         const OpenPresentation* presentation) {
    json filament_remap;
    json imported = {{"warnings", json::array()}, {"objects", 0}};
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        CNumericLocalesSetter locale;
        if (replace) state_->staged_open.reset();
        if (!fs::is_regular_file(path)) throw std::runtime_error("Import file is missing");
        if (fs::file_size(path)>512ULL*1024*1024) throw std::runtime_error("Import file exceeds 512 MiB limit");
        const std::string name=lower_file_name(path);
        if (!std::isfinite(options.step_linear) || options.step_linear < 0.001 || options.step_linear > 0.1 ||
            !std::isfinite(options.step_angle) || options.step_angle < 0.01 || options.step_angle > 1.0)
            throw std::invalid_argument("STEP detail must be 0.001-0.1 mm and 0.01-1 radians");
        if (options.color_count != 0 && (options.color_count < 2 || options.color_count > 16))
            throw std::invalid_argument("Choose 2 to 16 colors");
        const auto canceled = [this] { return state_->cancel_requested.load(); };
        const auto check_cancel = [&] { if (canceled()) throw CanceledException(); };
        const auto report = [&](int percent, const std::string& message) {
            if (progress) progress({std::clamp(percent, 0, 100), message, revision()});
        };
        if (options.source_plate && (!replace || !ends_with(name, ".3mf")))
            throw std::invalid_argument("Open a Bambu project to choose one of its plates");
        if ((options.geometry_only || options.validate_append) &&
            (!ends_with(name, ".3mf") || options.source_plate || (options.validate_append && (replace || options.geometry_only))))
            throw std::invalid_argument("Choose an entire 3MF model to import geometry.");
        const auto* palette = options.append_palette.get();
        if (palette) {
            if (replace || options.validate_append || options.geometry_only || !ends_with(name, ".3mf") || palette->revision != revision())
                throw std::invalid_argument("A filament expansion needs the unchanged destination and a complete 3MF append.");
            report(5, "Preparing the added filaments…");
            check_cancel();
        }
        std::unique_ptr<Document> incoming;
        // Adds `incoming`'s objects to the active plate of the current project
        // as one ordinary undoable edit, never a project open.
        const auto append_incoming = [&] {
            auto& document = *state_->document;
            validate_combined_triangle_budget(*document.model, *incoming->model);
            fs::path staged_auxiliary;
            auto staged_model = copy_document_model(document, &staged_auxiliary);
            OwnedPlates staged_plates(palette ? palette->plates : document.plates);
            if (staged_plates.empty()) {
                auto plate = std::make_unique<PlateData>();
                plate->plate_index = 0; plate->plate_name = "Plate 1";
                staged_plates.push_back(plate.get()); plate.release();
            }
            auto* plate = staged_plates[std::min(active_index(document), staged_plates.size() - 1)];
            for (const auto* object : incoming->model->objects) {
                auto* added = staged_model->add_object(*object);
                // Upstream add_object supplies a default extruder when
                // absent. Retain the imported object's exact configuration.
                added->config.assign_config(object->config);
                const auto object_index = staged_model->objects.size() - 1;
                if (object_index > std::size_t(std::numeric_limits<int>::max()) ||
                    added->instances.size() > std::size_t(std::numeric_limits<int>::max()))
                    throw std::runtime_error("Imported model has too many objects or instances");
                for (std::size_t instance = 0; instance < added->instances.size(); ++instance)
                    plate->objects_and_instances.emplace_back(int(object_index), int(instance));
            }
            invalidate_plate_artifacts(*plate);
            validate_model(*staged_model);
            // A cancel that arrives before this point leaves the project as it was.
            check_cancel();
            // Every fallible preparation precedes this checkpoint. Keep
            // project source/config/presets/provenance and auxiliary identity.
            state_->checkpoint();
            document.model.swap(staged_model);
            document.auxiliary_directory.swap(staged_auxiliary);
            document.plates.swap(staged_plates);
            if (palette) {
                document.config.swap(incoming->config);
                document.provenance.swap(incoming->provenance);
                document.imported_working.reset();
            }
            state_->changed();
            incoming.reset();
        };
        // The active plate's centre in world coordinates (desktop: the current plate).
        const auto plate_center = [&](const DynamicPrintConfig& config) {
            const auto* bed=config.option<ConfigOptionPoints>("printable_area");
            Vec2d center(100,100);
            if (bed && !bed->values.empty()) { center=Vec2d::Zero(); for(const auto& p:bed->values)center+=p; center/=double(bed->values.size()); }
            if (!replace && state_->document->plates.size() > 1)
                center += plates::origin(plate_grid(config, state_->document->plates.size()), int(active_index(*state_->document)));
            return center;
        };
        // A sliced print is shown, not edited (desktop opens it preview-only).
        if (ends_with(name, ".gcode.3mf")) throw std::runtime_error(sliced_package_file);
        if (ends_with(name, ".gcode")) throw std::runtime_error("Open G-code files with Open G-code…");
        if (ends_with(name, ".3mf")) {
            if (state_->work.empty()) throw std::runtime_error("Configure sandbox paths before opening 3MF");
            if (options.geometry_only) {
                check_cancel();
                imported["geometry_only"] = true;
                imported["warnings"].push_back("Recovered geometry only. Review all solid parts and the current print settings, then slice again.");
            }
            if (replace) {
                if (options.source_plate == 0)
                    incoming=read_3mf(path,*state_->document,check_cancel,presentation && presentation->include_mesh,options.geometry_only);
                else {
                    report(5, "Preparing the selected plate…");
                    LinkedPlateProject archive(path);
                    if (!archive.read())
                        throw std::runtime_error("This project has no supported individual plates. Save the plate as its own project in Bambu Studio.");
                    (void)inspect_package(path);
                    static std::atomic<std::uint64_t> sequence{0};
                    const auto nonce = std::chrono::steady_clock::now().time_since_epoch().count();
                    const auto workspace = fs::path(state_->work) / ("open-plate-" + std::to_string(nonce) + "-" +
                                                                     std::to_string(sequence.fetch_add(1)));
                    if (!fs::create_directory(workspace)) throw std::runtime_error("Could not stage the selected plate");
                    struct Cleanup {
                        fs::path directory;
                        ~Cleanup() { std::error_code ignored; fs::remove_all(directory, ignored); }
                    } cleanup{workspace};
                    const auto target = workspace / fs::path(path).filename();
                    archive.write(options.source_plate, target, check_cancel);
                    check_cancel();
                    report(30, "Opening the selected plate…");
                    incoming = read_3mf(target.string(), *state_->document, check_cancel);
                    check_cancel();
                    const auto position = archive.selected_position;
                    if (incoming->plates.size() != archive.plates.size() ||
                        incoming->plates.at(position)->objects_and_instances.size() != archive.plates.at(options.source_plate).objects.size())
                        throw std::runtime_error("Could not preserve all objects on the selected plate");
                    const auto origin = plates::origin(plate_grid(incoming->config, incoming->plates.size()), position);
                    auto* selected = incoming->plates.at(position);
                    for (const auto& member : selected->objects_and_instances)
                        shift_instance(*incoming->model->objects.at(member.first)->instances.at(member.second), -origin);
                    std::vector<std::size_t> mapping(incoming->plates.size(), SIZE_MAX);
                    mapping[position] = 0;
                    remap_plate_slots(incoming->config, *incoming->model, mapping, 1);
                    for (auto* plate : incoming->plates) if (plate != selected) delete plate;
                    incoming->plates.assign(1, selected);
                    selected->plate_index = 0;
                    if (selected->plate_name.empty()) selected->plate_name = "Plate " + std::to_string(options.source_plate);
                    invalidate_plate_artifacts(*selected);
                    incoming->source = path;
                    incoming->provenance["source_plate"] = options.source_plate;
                    imported["source_plate"] = options.source_plate;
                }
                // Only for projects from another Bambu Studio build: a project in
                // this engine's own format with routing it can't represent must
                // still be reviewed by the owner, never silently replaced.
                const auto* names = incoming->config.option<ConfigOptionStrings>("filament_settings_id");
                const auto* limits = incoming->config.option<ConfigOptionStrings>(ams_drying_limits_key);
                if (names && names->size() && limits && limits->size() % names->size() != 0) {
                    const auto widths = state_->catalog().filament_device_widths(names->values);
                    if (detail::device_row_offsets(widths, ams_drying_limits_key, names->size(), limits->size()).empty())
                        incoming->warnings.push_back({{"message", "Some AMS drying limits are missing. Editable copies keep the saved values."}});
                }
                if(expanded_variant_authoring(incoming->config)) {
                    // Validate a transient no-edit view before admitting the raw
                    // authoring document. Never conform its variant rows away.
                    try {
                        (void)imported_working_view(*incoming,state_->resources);
                    } catch (const std::exception& error) {
                        throw ImportSettingsError(std::string("3MF print setup: ") + error.what());
                    }
                }
                // Any other project from another Bambu Studio build keeps the
                // earlier rule: vectors that do not fit this engine take the
                // selected presets' layout, and the project's values win where
                // they fit. Without this an ordinary desktop project (one row per
                // filament) opens with an incomplete print setup.
                else if (incoming->project_loaded && incoming->foreign_settings) conform_project_config(*incoming, state_->catalog());
                if (incoming->project_loaded) {
                    const auto result = reconcile_x2d_process(state_->catalog(), *incoming, incoming->config);
                    if (result == ProfileCatalog::X2DProcess::corrected) {
                        incoming->imported_working.reset();
                        incoming->warnings.push_back({{"message", "Updated the stock process compatibility from H2C to X2D. Slice again before saving a print file."}});
                    } else if (result == ProfileCatalog::X2DProcess::review)
                        incoming->warnings.push_back({{"message", x2d_process_review}});
                    if (auto issue = ProfileCatalog::x2d_ams_issue(incoming->config); !issue.empty())
                        incoming->warnings.push_back({{"message", issue}});
                }
                imported["objects"] = incoming->model->objects.size();
            }
            else {
                // Desktop "Import geometry only" (LoadType::LoadGeometry): the
                // file's models join this project; its settings are not loaded.
                validate_append_destination(*state_->document);
                auto source=read_3mf(path,*state_->document,check_cancel,false,options.geometry_only);
                if (options.validate_append) {
                    validate_combined_triangle_budget(*state_->document->model, *source->model);
                    check_cancel();
                    return json{{"import", {{"validated_project", source->project_loaded}}}}.dump();
                }
                // A multi-plate project's objects sit in its plate grid: bring
                // each plate's objects to plate-local positions first.
                if (source->plates.size() > 1) {
                    const auto grid = plate_grid(source->config, source->plates.size());
                    for (std::size_t k = 1; k < source->plates.size(); ++k) {
                        const auto origin = plates::origin(grid, int(k));
                        for (const auto& member : source->plates[k]->objects_and_instances) {
                            if (member.first < 0 || std::size_t(member.first) >= source->model->objects.size()) continue;
                            auto& instances = source->model->objects[member.first]->instances;
                            if (member.second < 0 || std::size_t(member.second) >= instances.size()) continue;
                            instances[member.second]->set_offset(instances[member.second]->get_offset() - Vec3d(origin.x(), origin.y(), 0));
                        }
                    }
                }
                if (palette && !source->project_loaded)
                    throw std::invalid_argument("The added project no longer contains filament settings.");
                incoming = std::make_unique<Document>();
                incoming->config = palette ? palette->config : state_->document->config;
                incoming->provenance = palette ? palette->provenance : state_->document->provenance;
                incoming->model.swap(source->model);
                source.reset();
                // Filaments this project doesn't have print with filament 1
                // (as after desktop deletes them); the app says so.
                const auto available = filament_count(incoming->config);
                const int used = remap_model_filaments(*incoming->model, 0, available);
                if (used > int(available)) filament_remap = {{"used", used}, {"available", available}};
                for (auto* object : incoming->model->objects) { object->ensure_on_bed(); object->invalidate_bounding_box(); }
                // Desktop centers a 3MF's instances as one group (Plater
                // load_files: center_instances_around_point(bed centre)).
                incoming->model->center_instances_around_point(plate_center(incoming->config));
                for (auto* object : incoming->model->objects) {
                    if (!options.geometry_only) object->input_file = path;
                    object->invalidate_bounding_box();
                }
                incoming->source=path;
                imported["objects"] = incoming->model->objects.size();
                append_incoming();
            }
        } else if (ends_with(name, ".svg") || is_mesh_model_file(name)) {
            if (!replace) validate_append_destination(*state_->document);
            const auto available = filament_count(state_->document->config);
            for (const int filament : options.color_filaments)
                if (filament < 1 || filament > int(std::min<std::size_t>(available, std::size_t(EnforcerBlockerType::ExtruderMax))))
                    throw std::invalid_argument("Choose a project filament for each color");
            incoming=std::make_unique<Document>(); incoming->config=state_->document->config; incoming->provenance=state_->document->provenance;
            auto loaded = ends_with(name, ".svg") ? load_svg_object(path) : load_model_file(path, options, canceled, report);
            check_cancel();
            // Desktop load_files, in its order: zero volume, units, STEP
            // assembly merge, colours.
            const auto units = prepare_loaded_model(loaded);
            auto& model = loaded.model;
            if (!units.empty()) imported["units_converted"] = units;
            if (loaded.step && !options.step_split && model.objects.size() > 1)
                merge_into_one_object(model, file_stem(path));
            const bool unreadable_jpeg = only_unreadable_jpeg_textures(model);
            if (unreadable_jpeg) loaded.warnings.push_back(jpeg_texture_warning);
            if (!options.color_filaments.empty() && !unreadable_jpeg) {
                if (!has_importable_colors(model)) loaded.warnings.push_back("This file has no colors, so it was added in one color.");
                else {
                    report(70, "Reading the model's colors…");
                    PaintedMesh painted;
                    if (!compute_painting(*model.texture_mesh, color_target(*model.texture_mesh, options.color_count), painted, canceled, report))
                        loaded.warnings.push_back("The model's colors couldn't be read, so it was added in one color.");
                    else if (painted.cluster_colors.size() != options.color_filaments.size() || !same_palette(painted, options.color_palette))
                        throw std::invalid_argument("The file's colors changed. Choose its colors again.");
                    else imported["colors_applied"] = apply_painting(model, painted, options.color_filaments);
                }
            }
            // Painting is done: textures are neither kept nor copied into undo states.
            model.texture_mesh.reset();
            check_cancel();
            report(90, "Placing the model…");
            canonicalize_new_single_volume_origins(model);
            validate_model(model);
            // Filaments a file names that this project doesn't have print with
            // filament 1, as for a 3MF; the app says so.
            if (loaded.extruders) {
                const int used = remap_model_filaments(model, 0, available);
                if (used > int(available)) filament_remap = {{"used", used}, {"available", available}};
            }
            // Geometry files have no build-plate placement. Center them in the
            // selected printable polygon and place their lowest point on Z=0.
            // Appended geometry lands on the active plate (desktop: current plate).
            place_imported_model(model, plate_center(incoming->config));
            for (const auto& warning : loaded.warnings) imported["warnings"].push_back(warning);
            imported["objects"] = model.objects.size();
            incoming->model = std::make_unique<Model>(std::move(model));
            incoming->source=path;
            check_cancel();
            if (!replace) append_incoming();
            else reset_single_plate(*incoming);
        } else throw std::runtime_error(unsupported_model_file);
        if (incoming) {
            check_cancel();
            // Geometry-only replacement retains the selected plate's setup.
            // A Bambu project supplies its own authored plate configuration.
            if (!incoming->project_loaded && incoming->plates.size() == 1 && !state_->document->plates.empty())
                incoming->plates.front()->config = state_->document->plates[active_index(*state_->document)]->config;
            const bool loaded_project = ends_with(name, ".3mf") && incoming->project_loaded;
            if (presentation) {
                // Use isolated presentation caches and the prospective revision. A
                // snapshot/encoding error leaves the current document, retained
                // slices, display keys and both history stacks exactly as they were.
                auto candidate = std::make_unique<State>();
                candidate->document = std::move(incoming);
                candidate->resources = state_->resources;
                candidate->shared_catalog = &state_->catalog();
                candidate->machine_filaments_key = state_->machine_filaments_key;
                candidate->revision = revision() + 1;
                candidate->token = state_->next_token;
                candidate->saved_token = loaded_project ? candidate->token : state_->saved_token;
                auto view = snapshot_value(*candidate, presentation->include_mesh, document_display_triangle_budget, {},
                                           presentation->known_colour_paint, presentation->binary_mesh, check_cancel);
                json result = {{"document", std::move(view)}, {"import", std::move(imported)}};
                if (!filament_remap.is_null()) result["import"]["filament_remap"] = std::move(filament_remap);
                if (presentation->defer_commit) result["open_token"] = ++state_->open_token;
                auto encoded = presentation->encode(std::move(result));
                check_cancel();
                if (presentation->defer_commit) state_->staged_open = std::move(candidate);
                else state_->commit_open(*candidate);
                return encoded;
            }
            state_->replace_document(std::move(incoming));
            state_->undo.clear(); state_->redo.clear(); state_->changed();
            if (loaded_project) state_->saved_token = state_->token;
        }
    }
    try {
        auto result = include_snapshot ? json::parse(snapshot_json(false)) : json::object();
        if (!filament_remap.is_null()) result["filament_remap"] = filament_remap;
        result["import"] = imported;
        return result.dump(-1, ' ', false, json::error_handler_t::replace);
    } catch(const std::exception& e){
        return json{{"revision",revision()},{"document_refresh_required",true},{"snapshot_error",e.what()},{"import",imported}}
            .dump(-1, ' ', false, json::error_handler_t::replace);
    }
}

void DocumentSession::commit_open(std::uint64_t token) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!state_->staged_open || token != state_->open_token || state_->staged_open->revision != revision() + 1)
        throw std::runtime_error("The project changed before the file could open. Choose the file again.");
    auto candidate = std::move(state_->staged_open);
    state_->commit_open(*candidate);
}

void DocumentSession::discard_open() {
    std::lock_guard<std::mutex> lock(core_mutex);
    state_->staged_open.reset();
}

std::string DocumentSession::import_colors(const std::string& path, std::size_t count) {
    std::lock_guard<std::mutex> lock(core_mutex);
    CNumericLocalesSetter locale;
    if (count != 0 && (count < 2 || count > 16)) throw std::invalid_argument("Choose 2 to 16 colors");
    json palette = json::array();
    std::size_t target = 0;
    if (is_colored_model_file(lower_file_name(path))) {
        // The same steps import_file takes before painting, so the clusters
        // come back in the order its color_filaments follow.
        const auto canceled = [this] { return state_->cancel_requested.load(); };
        auto loaded = load_model_file(path, {}, canceled, {});
        prepare_loaded_model(loaded);
        if (has_importable_colors(loaded.model)) {
            target = color_target(*loaded.model.texture_mesh, count);
            PaintedMesh painted;
            if (compute_painting(*loaded.model.texture_mesh, target, painted, canceled, {}))
                for (const auto& color : painted.cluster_colors) palette.push_back(hex_color(color));
        }
    }
    return json{{"palette", palette}, {"count", palette.empty() ? 0 : target}}.dump();
}

void DocumentSession::apply_config(const DynamicPrintConfig& config,const std::string& provenance) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto metadata=json::parse(provenance);
    for(const char* key:{"opaque_project_rows","producer_version","unrecognized_setting_keys","nonopaque_known_changes"})
        if(state_->document->provenance.contains(key))metadata[key]=state_->document->provenance.at(key);
    DynamicPrintConfig candidate; candidate.apply(FullPrintConfig::defaults()); candidate.apply(config);
    const auto* scripts=candidate.option<ConfigOptionStrings>("post_process");
    if(scripts && !scripts->values.empty())throw std::runtime_error("External post-processing is unsupported");
    // The first profile composition establishes the initial usable workspace,
    // not an undoable edit back to unconfigured defaults. All later changes,
    // including settings on an empty plate, remain in the core history.
    if (state_->revision.load() != 0 || !state_->document->model->objects.empty()) state_->checkpoint();
    state_->document->config=std::move(candidate); state_->document->provenance=metadata; state_->changed();
}

void DocumentSession::apply_profile_edit(const DynamicPrintConfig& config, const std::string& provenance,
                                        const DynamicPrintConfig* routing, bool repair_invalid_routing, std::uint64_t expected_revision,
                                        bool apply_filament_colors, int removed_filament, int replace_filament, int edit_single_color,
                                        const std::vector<int>& synced_color_indices, std::pair<int, int> replace_on_model,
                                        DocumentImportOptions* stage_append) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (expected_revision != UINT64_MAX && expected_revision != revision()) throw std::runtime_error("The project changed before this print setup could apply; reopen it to review current assignments");
    if (repair_invalid_routing) {
        bool invalid = false;
        try { ProfileCatalog::validate_cardinalities(state_->document->config, state_->document->config.option<ConfigOptionStrings>("filament_type")->size()); }
        catch (const std::exception&) { invalid = true; }
        if (!invalid) throw std::runtime_error("Global routing is already valid; repair was not applied. Reopen print setup to review current assignments");
    }
    auto metadata = json::parse(provenance);
    for(const char* key:{"opaque_project_rows","producer_version","unrecognized_setting_keys","nonopaque_known_changes"})
        if(state_->document->provenance.contains(key))metadata[key]=state_->document->provenance.at(key);
    // A single swatch edits the open project directly. Recomposing its presets
    // can expand unrelated settings from an older 3MF into today's layout.
    DynamicPrintConfig candidate = edit_single_color ? state_->document->config : config;
    if (!edit_single_color && expanded_variant_authoring(state_->document->config)) {
        if(!metadata.contains("selection"))throw std::runtime_error("Print setup edit is missing its selected parent identities; project preserved");
        auto selection = metadata.at("selection");
        selection.erase("overrides");
        auto& catalog = state_->catalog();
        Document proposed;
        proposed.config.apply(catalog.compose(selection, false).config);
        proposed.source = state_->document->source;
        proposed.provenance = state_->document->provenance;
        proposed.provenance["producer_version"] = SEMVER.to_string();
        if (expanded_variant_authoring(proposed.config)) {
            // The resolved catalog config can represent untouched defaults with
            // different row counts. Only carry the edits the caller actually made.
            const auto baseline = catalog.compose(selection).config;
            auto edited = imported_working_view(proposed, state_->resources).config;
            for (const auto& key : config.keys()) {
                const auto* supplied = config.option(key);
                const auto* default_value = baseline.option(key);
                if (!default_value || supplied->type() != default_value->type() || *supplied != *default_value)
                    edited.set_key_value(key, supplied->clone());
            }
            candidate = merge_imported_working_edits(proposed, state_->resources, edited);
        } else {
            candidate = std::move(proposed.config);
        }
    }
    if (!edit_single_color)
        retain_unchanged_profile_values(state_->document->config, candidate, removed_filament, state_->catalog(),
                                        metadata.value("selection", json()));
    // An explicitly reviewed AMS color update must not be overwritten by
    // unchanged-preset retention. Commit it with profiles in the same undo
    // checkpoint, after validation and before changing the document.
    if (apply_filament_colors) {
        const auto* colors = config.option<ConfigOptionStrings>("filament_colour");
        const auto* materials = candidate.option<ConfigOptionStrings>("filament_settings_id");
        if (!colors || !materials || colors->size() != materials->size())
            throw std::runtime_error("Synced filament colors must cover every project material; project unchanged");
        if (edit_single_color) {
            const auto& previous = state_->document->config;
            const auto* old_colors = previous.option<ConfigOptionStrings>("filament_colour");
            const std::size_t index = std::size_t(edit_single_color - 1);
            if (!old_colors || old_colors->size() != colors->size() || index >= colors->size() || routing || removed_filament)
                throw std::invalid_argument("The project filament changed. Choose its color again.");
            for (const auto* key : {"printer_settings_id", "print_settings_id", "filament_settings_id"}) {
                const auto* before = previous.option(key); const auto* after = config.option(key);
                if (!before || !after || *before != *after)
                    throw std::invalid_argument("The print setup changed. Choose the project color again.");
            }
            for (std::size_t i = 0; i < colors->size(); ++i)
                if (i != index && old_colors->values[i] != colors->values[i])
                    throw std::invalid_argument("A project color edit must not change another filament.");
            const auto valid_color = [](const std::string& value) {
                if ((value.size() != 7 && value.size() != 9) || value[0] != '#') return false;
                if (!std::all_of(value.begin()+1,value.end(),[](char c){ return std::isxdigit(static_cast<unsigned char>(c)); })) return false;
                return value.size() == 7 || (std::toupper(static_cast<unsigned char>(value[7])) == 'F' &&
                                              std::toupper(static_cast<unsigned char>(value[8])) == 'F');
            };
            if (!valid_color(colors->values[index])) throw std::invalid_argument("Choose an opaque project filament color.");
            const auto* stored_multi = previous.option<ConfigOptionStrings>("filament_multi_colour");
            const auto* stored_types = previous.option<ConfigOptionStrings>("filament_colour_type");
            std::vector<std::string> multi = stored_multi ? stored_multi->values : std::vector<std::string>();
            std::vector<std::string> types = stored_types ? stored_types->values : std::vector<std::string>();
            if (multi.size() <= index) multi.resize(index + 1);
            if (types.size() <= index) types.resize(index + 1, "1");
            // An explicit choice replaces the selected slot's complete colour
            // representation, as desktop does; all other slots remain untouched.
            multi[index] = colors->values[index]; types[index] = "1";
            candidate.set_key_value("filament_multi_colour", new ConfigOptionStrings(std::move(multi)));
            candidate.set_key_value("filament_colour_type", new ConfigOptionStrings(std::move(types)));
        }
        if (!synced_color_indices.empty()) {
            const auto& previous = state_->document->config;
            const auto* old_colors = previous.option<ConfigOptionStrings>("filament_colour");
            const auto* old_multi = previous.option<ConfigOptionStrings>("filament_multi_colour");
            const auto* old_types = previous.option<ConfigOptionStrings>("filament_colour_type");
            if (!old_colors || colors->size() < old_colors->size())
                throw std::invalid_argument("AMS color update cannot remove project filaments");
            std::set<std::size_t> selected;
            for (int one_based : synced_color_indices) {
                if (one_based < 1 || std::size_t(one_based) > colors->size() || !selected.insert(std::size_t(one_based - 1)).second)
                    throw std::invalid_argument("AMS color slot is invalid");
            }
            for (std::size_t i = 0; i < colors->size(); ++i) {
                if (!selected.count(i) && (i >= old_colors->size() || colors->values[i] != old_colors->values[i]))
                    throw std::invalid_argument("AMS color update changed an unselected filament");
            }
            auto* composed_multi = candidate.option<ConfigOptionStrings>("filament_multi_colour");
            auto* composed_types = candidate.option<ConfigOptionStrings>("filament_colour_type");
            std::vector<std::string> multi = composed_multi ? composed_multi->values : std::vector<std::string>();
            std::vector<std::string> types = composed_types ? composed_types->values : std::vector<std::string>();
            auto canonical_rgb = [](const std::string& v) -> std::string {
                if ((v.size() != 7 && v.size() != 9) || v[0] != '#' ||
                    !std::all_of(v.begin()+1, v.end(), [](char c){ return std::isxdigit(static_cast<unsigned char>(c)); }) ||
                    (v.size() == 9 && (std::toupper(static_cast<unsigned char>(v[7])) != 'F' || std::toupper(static_cast<unsigned char>(v[8])) != 'F'))) return {};
                std::string rgb = v.substr(0,7);
                std::transform(rgb.begin(), rgb.end(), rgb.begin(), [](unsigned char c){ return char(std::toupper(c)); });
                return rgb;
            };
            for (const auto i : selected) {
                const auto next = canonical_rgb(colors->values[i]);
                // Preserve original non-singleton and unknown metadata even
                // when the selected slot also changes its slicing preset.
                if (old_multi && i < old_multi->size()) {
                    if (multi.size() <= i) multi.resize(i + 1);
                    multi[i] = old_multi->values[i];
                }
                if (old_types && i < old_types->size()) {
                    if (types.size() <= i) types.resize(i + 1, "1");
                    types[i] = old_types->values[i];
                }
                if (next.empty()) throw std::invalid_argument("AMS color must be a valid opaque RGB color");
                // A single reported swatch does not prove a spool's multicolour
                // data. Preserve genuine/unknown old representations. Update
                // only a proven old singleton matching its previous swatch.
                if (i >= old_colors->size()) {
                    // A new slot has no prior user metadata. If its composed
                    // preset supplies a singleton, align that singleton with
                    // the explicitly selected representative swatch. Keep
                    // empty, unknown, and multicolour preset data intact.
                    if (i < multi.size() && i < types.size() && !canonical_rgb(multi[i]).empty() &&
                        (types[i] == "0" || types[i] == "1")) {
                        multi[i] = next; types[i] = "1";
                    }
                    continue;
                }
                if (!old_multi || i >= old_multi->size() || !old_types || i >= old_types->size()) continue;
                const auto old = canonical_rgb(old_colors->values[i]);
                if (old.empty() || canonical_rgb(old_multi->values[i]) != old ||
                    (old_types->values[i] != "0" && old_types->values[i] != "1")) continue;
                if (multi.size() <= i) multi.resize(i + 1);
                if (types.size() <= i) types.resize(i + 1, "1");
                multi[i] = next; types[i] = "1";
            }
            candidate.set_key_value("filament_multi_colour", new ConfigOptionStrings(std::move(multi)));
            candidate.set_key_value("filament_colour_type", new ConfigOptionStrings(std::move(types)));
        }
        candidate.set_key_value("filament_colour", colors->clone());
    }
    auto staged = OwnedPlates(state_->document->plates);
    const auto active = active_index(*state_->document);
    const auto* old_materials = state_->document->config.option<ConfigOptionStrings>("filament_type");
    const auto* new_materials = candidate.option<ConfigOptionStrings>("filament_type");
    const std::size_t old_count = old_materials ? old_materials->size() : 0, new_count = new_materials ? new_materials->size() : 0;
    if (removed_filament != 0) {
        // Desktop Sidebar::delete_filament: exactly one filament leaves.
        if (removed_filament < 1 || std::size_t(removed_filament) > old_count || new_count + 1 != old_count || new_count == 0)
            throw std::runtime_error("Removing a filament must remove exactly one existing filament and keep at least one; project unchanged");
        if (replace_filament < 0 || std::size_t(replace_filament) > old_count || replace_filament == removed_filament)
            throw std::runtime_error("Merge with another existing filament; project unchanged");
        remove_plate_material(staged, removed_filament, new_count);
        // A global support filament on it becomes Default (0), or follows a
        // Merge with target; later ones shift.
        for (const auto* key : {"support_filament", "support_interface_filament"}) {
            auto* option = candidate.option<ConfigOptionInt>(key);
            if (!option) continue;
            if (option->value == removed_filament) option->value = merged_target(removed_filament, replace_filament);
            else if (option->value > removed_filament) option->value -= 1;
        }
    } else resize_plate_materials(staged, old_count, new_count);
    if (routing) {
        if (staged.empty()) staged = editable_plates(*state_->document);
        stage_plate_routing(candidate, staged[active]->config, *routing);
    }
    if (reconcile_x2d_process(state_->catalog(), *state_->document, candidate) == ProfileCatalog::X2DProcess::review)
        throw std::runtime_error(x2d_process_review);
    // Profile changes do not clear unrelated plate overrides. Check every
    // plate's result before either half of the transaction commits.
    for (std::size_t p = 0; p < std::max<std::size_t>(1, staged.size()); ++p) {
        const DynamicPrintConfig* plate = staged.empty() ? nullptr : &staged[p]->config;
        const auto prefix = staged.size() > 1 ? "Plate " + std::to_string(p + 1) + ": " : std::string();
        auto effective = state_->active_configuration(candidate, plate);
        const auto* materials = effective.option<ConfigOptionStrings>("filament_type");
        if (!materials) throw std::runtime_error("Material configuration is missing");
        try { ProfileCatalog::validate_cardinalities(effective, materials->size()); }
        catch (const std::exception& error) { throw std::runtime_error(prefix + error.what()); }
        if (!validate_effective(effective, plate).empty())
            throw std::runtime_error(prefix + "Profile change conflicts with this plate's overrides; project unchanged");
    }
    // Plate images and slice data described the previous setup.
    for (auto* plate : staged) invalidate_plate_artifacts(*plate);
    // A different bed size moves every plate (and its objects) in the grid,
    // as PartPlateList::update_all_plates_pos_and_size does.
    fs::path staged_auxiliary;
    auto staged_model = relayout_for_bed(*state_->document, state_->document->config, candidate, staged, &staged_auxiliary);
    // Objects, parts, paint and tool changes on the removed filament move to
    // filament 1 in the same undo step (desktop on_filaments_delete).
    if (removed_filament != 0 && !state_->document->model->objects.empty()) {
        if (!staged_model) staged_model = copy_document_model(*state_->document, &staged_auxiliary);
        remap_model_filaments(*staged_model, removed_filament, new_count, merged_target(removed_filament, replace_filament));
        validate_model(*staged_model);
    }
    // Color Matching's "Replace the target color on models with the mixed result": what printed
    // with the target filament prints with the new mix, in the same undo step.
    if (replace_on_model.first > 0) {
        const auto [from, to] = replace_on_model;
        if (removed_filament != 0 || new_count <= old_count || from > int(old_count) || to <= int(old_count) || to > int(new_count))
            throw std::runtime_error("Only a newly added filament can take another's place on the model; project unchanged");
        if (!state_->document->model->objects.empty()) {
            if (!staged_model) staged_model = copy_document_model(*state_->document, &staged_auxiliary);
            replace_model_filament(*staged_model, from, to);
            validate_model(*staged_model);
        }
    }
    if (stage_append) {
        // Stage the exact same validated profile/routing edit as the sidebar.
        // No history, cache or revision change until append_incoming succeeds.
        if (staged_model || removed_filament || edit_single_color || replace_on_model.first || !synced_color_indices.empty() ||
            new_count <= old_count || new_count > 32 || expected_revision != revision() ||
            candidate.opt_string("printer_settings_id") != state_->document->config.opt_string("printer_settings_id"))
            throw std::invalid_argument("Adding filaments cannot replace the current printer or change the model.");
        stage_append->append_palette = std::make_shared<DocumentImportOptions::Palette>(
            DocumentImportOptions::Palette{revision(), std::move(candidate), std::move(staged), std::move(metadata)});
        return;
    }
    // Only explicit single-slot colour edits may use a config-only undo.
    // All other profile edits retain a full model/auxiliary checkpoint.
    const auto& previous = state_->document->config;
    const auto old_keys = previous.keys(), new_keys = candidate.keys();
    const bool color_only = edit_single_color > 0 && apply_filament_colors && !staged_model && !routing &&
        removed_filament == 0 && old_keys.size() == new_keys.size() &&
        std::all_of(old_keys.begin(), old_keys.end(), [&](const auto& key) {
            const auto* before = previous.option(key); const auto* after = candidate.option(key);
            return before && after && (key == "filament_colour" || key == "filament_multi_colour" ||
                                       key == "filament_colour_type" || *before == *after);
        });
    state_->checkpoint(!color_only);
    if (staged_model) {
        state_->document->model.swap(staged_model);
        state_->document->auxiliary_directory.swap(staged_auxiliary);
    }
    state_->document->config = std::move(candidate); state_->document->plates.swap(staged);
    if (!edit_single_color) state_->document->provenance = std::move(metadata);
    state_->changed();
}

void DocumentSession::apply_active_plate_routing(const DynamicPrintConfig& routing, std::uint64_t expected_revision,
                                                  bool edit_global_nozzle_groups, std::optional<X2DUSBAMS> usb_ams) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (expected_revision != UINT64_MAX && expected_revision != revision()) throw std::runtime_error("The project changed before routing could apply; reopen print setup");
    for (const auto* key : {"printer_settings_id", "print_settings_id", "filament_settings_id", "nozzle_diameter", "nozzle_volume_type"}) {
        const auto* current = state_->document->config.option(key);
        const auto* requested = routing.option(key);
        if (!current || !requested || *current != *requested)
            throw std::runtime_error(std::string("Routing edit changed print setup identity: ") + key + "; apply the print setup first");
    }
    if (ProfileCatalog::nozzle_inventory(state_->document->config) != ProfileCatalog::nozzle_inventory(routing))
        throw std::runtime_error("Routing edit changed the configured nozzle inventory; apply the print setup first");
    auto staged = editable_plates(*state_->document);
    const auto active = active_index(*state_->document);
    DynamicPrintConfig candidate = state_->document->config;
    bool ams_changed = false;
    if (usb_ams) {
        const auto* switcher = candidate.option<ConfigOptionBool>("has_filament_switcher");
        const auto* dynamic = candidate.option<ConfigOptionBool>("enable_filament_dynamic_map");
        if (state_->catalog().printer_model_id(candidate) != "N6" ||
            (switcher && switcher->value) || (dynamic && dynamic->value))
            throw std::runtime_error("USB AMS setup requires an X2D with AMS units connected directly to its hotends");
        const auto valid_counts = [](const std::array<int, 2>& units, int limit) {
            return units[0] >= 0 && units[0] <= limit && units[1] >= 0 && units[1] <= limit - units[0];
        };
        if (!valid_counts(usb_ams->single_slot, 8) || !valid_counts(usb_ams->four_slot, 4))
            throw std::runtime_error("The X2D supports up to four 4-slot AMS units and eight AMS HT units");
        std::vector<std::string> counts;
        for (std::size_t side = 0; side < 2; ++side)
            counts.push_back("1#" + std::to_string(usb_ams->single_slot[side]) + "|4#" + std::to_string(usb_ams->four_slot[side]));
        const auto* current = candidate.option<ConfigOptionStrings>("extruder_ams_count");
        ams_changed = !current || current->values != counts;
        if (ams_changed) candidate.set_key_value("extruder_ams_count", new ConfigOptionStrings(std::move(counts)));
    }
    const auto* old_groups = candidate.option<ConfigOptionInts>("filament_nozzle_map");
    const auto* new_groups = routing.option<ConfigOptionInts>("filament_nozzle_map");
    const bool groups_changed = old_groups && new_groups && old_groups->values != new_groups->values;
    if (edit_global_nozzle_groups) {
        const auto* mode = routing.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
        if (!mode || mode->value != fmmNozzleManual || !new_groups)
            throw std::runtime_error("Logical nozzle-group editing requires Custom nozzles; project unchanged");
        if (groups_changed) {
            for (std::size_t p = 0; p < staged.size(); ++p) {
                if (p == active) continue;
                const auto effective = active_config(candidate, &staged[p]->config);
                if (effective.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")->value == fmmNozzleManual)
                    throw std::runtime_error("Plate " + std::to_string(p + 1) +
                        " already uses Custom nozzles. Nozzle-group IDs are shared by the project; keep its groups or change that plate to Custom first");
            }
            candidate.set_key_value("filament_nozzle_map", new_groups->clone());
            // Imported project-wide Manual routing must also remain valid.
            ProfileCatalog::validate_cardinalities(state_->active_configuration(candidate, nullptr), candidate.option<ConfigOptionStrings>("filament_type")->size());
        }
    }
    stage_plate_routing(candidate, staged[active]->config, routing);
    for (std::size_t p = 0; p < staged.size(); ++p) {
        if (!ams_changed && !groups_changed && p != active) continue;
        auto effective = state_->active_configuration(candidate, &staged[p]->config);
        try {
            ProfileCatalog::validate_cardinalities(effective, effective.option<ConfigOptionStrings>("filament_type")->size());
            if (!validate_effective(effective, &staged[p]->config).empty()) throw std::runtime_error("Routing failed validation");
        } catch (const std::exception& error) {
            throw std::runtime_error("Plate " + std::to_string(p + 1) + ": " + error.what() + "; project unchanged");
        }
    }
    if (!ams_changed && !groups_changed && !state_->document->plates.empty() && options(staged[active]->config) == options(state_->document->plates[active]->config)) return;
    for (std::size_t p = 0; p < staged.size(); ++p) if (ams_changed || groups_changed || p == active) invalidate_plate_artifacts(*staged[p]);
    state_->checkpoint(); state_->document->config = std::move(candidate); state_->document->plates.swap(staged); state_->changed();
}

// What the app is shown. Empty printer-host fields and the archive's
// compatibility copy of the nozzle statistics read differently in a freshly
// composed project and in the same project reopened, while meaning the same
// thing; semantics() ignores exactly these keys for that reason. Present one
// stable form so a save and reopen never looks like a settings change.
static json presented(json result) {
    for (const auto* key : host_credential_keys)
        if (const auto found = result.find(key); found != result.end() && *found == "") result.erase(found);
    result.erase("extruder_nozzle_stats_new");
    return result;
}
static json presented_options(const DynamicPrintConfig& config) { return presented(options(config)); }

std::string DocumentSession::routing_json() const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& document = *state_->document;
    json result{{"scope", "active_plate"}, {"editable", true}, {"plate_count", document.plates.size()},
                {"global", json::object()}, {"plate_overrides", json::object()}};
    const auto global = options(document.config);
    result["global_requires_repair"] = false;
    try { ProfileCatalog::validate_cardinalities(state_->active_configuration(document.config, nullptr), document.config.option<ConfigOptionStrings>("filament_type")->size()); }
    catch (const std::exception& error) { result["global_requires_repair"] = true; result["global_issue"] = error.what(); result["issue"] = error.what(); }
    for (const auto& key : routing_keys) if (global.contains(key)) result["global"][key] = global.at(key);
    const auto active = active_index(document);
    const auto* plate = document.plates.empty() ? nullptr : &document.plates[active]->config;
    if (plate) result["plate_overrides"] = options(*plate);
    try { result["effective_config"] = presented_options(state_->active_configuration(document.config, plate)); }
    catch (const std::exception& error) {
        result["effective_config"] = presented_options(active_config(document.config, plate));
        result["issue"] = error.what();
    }
    result["plate_index"] = document.plates.empty() ? 0 : document.plates[active]->plate_index;
    result["machine_context"] = !state_->machine_filaments.empty();
    if (document.project_loaded) {
        try {
            const auto vendor = state_->catalog().printer_vendor_id(document.config);
            if (vendor != "BBL") result["offline_printer_preset"] = document.config.opt_string("printer_settings_id");
        } catch (const std::exception&) { /* No qualified offline printer identity. */ }
    }
    return result.dump();
}

std::string DocumentSession::estimate_routing(const DynamicPrintConfig& routing, unsigned workers, DocumentProgressCallback progress) {
    DynamicPrintConfig staged_plate;
    std::string key;
    std::size_t plate_index = 0;
    json result{{"cached", false}};
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        const auto& d = *state_->document;
        for (const auto* name : {"printer_settings_id", "print_settings_id", "filament_settings_id", "nozzle_diameter", "nozzle_volume_type"}) {
            const auto* current = d.config.option(name);
            const auto* requested = routing.option(name);
            if (!current || !requested || *current != *requested)
                throw std::runtime_error(std::string("The estimate's print setup differs from the project: ") + name);
        }
        if (ProfileCatalog::nozzle_inventory(d.config) != ProfileCatalog::nozzle_inventory(routing))
            throw std::runtime_error("The estimate's nozzle setup differs from the project");
        plate_index = active_index(d);
        result["plate"] = plate_index;
        if (!d.plates.empty()) staged_plate = d.plates[plate_index]->config;
        try {
            stage_plate_routing(d.config, staged_plate, routing, true);
            auto view = state_->slice_configuration(&staged_plate);
            view.config.apply(view.slice_variants);
            Digest digest; digest.add(routing_estimate_fingerprint(d)); digest.add(options(view.config).dump());
            digest.add("|" + std::to_string(plate_index) + "|" + state_->machine_filaments_key); key = digest.finish();
        } catch (const std::exception& error) {
            result["available"] = false; result["reason"] = error.what();
            return result.dump();
        }
        if (const auto found = state_->routing_estimates.find(key); found != state_->routing_estimates.end()) {
            auto cached = found->second; cached["cached"] = true;
            return cached.dump();
        }
    }
    const fs::path directory = fs::path(state_->work) / "routing-estimates" / std::to_string(++state_->routing_estimate_runs);
    std::error_code ignored;
    fs::remove_all(directory, ignored);
    DocumentSliceResult sliced;
    {
        struct Override { State* state; ~Override() { state->routing_override = nullptr; } } reset{state_.get()};
        state_->routing_override = &staged_plate;
        sliced = slice(directory.string(), workers, std::move(progress), 1, std::nullopt, -1);
    }
    fs::remove_all(directory, ignored);
    if (sliced.canceled) { result["available"] = false; result["canceled"] = true; return result.dump(); }
    if (!sliced.success) {
        result["available"] = false; result["reason"] = sliced.error;
    } else {
        const auto report = json::parse(sliced.report_json);
        const auto& stats = report.at("grouping_stats");
        result["available"] = true;
        result["seconds"] = report.at("estimated_seconds");
        result["flush_g"] = stats.at("current").at("flush_g");
        result["flush_changes"] = stats.at("current").at("flush_changes");
        result["filament_changes"] = stats.at("current").at("filament_changes");
        result["best"] = stats.at("best");
        // The side each used material actually printed on (auto modes choose it).
        json sides = json::array();
        const auto count = routing.option<ConfigOptionStrings>("filament_type")->size();
        for (std::size_t i = 0; i < count; ++i) sides.push_back(0);
        for (const auto& row : report.at("routing").at("completed")) {
            const auto material = row.at("material").get<std::size_t>();
            if (material >= 1 && material <= count && !row.at("nozzles").empty())
                sides[material - 1] = row.at("nozzles")[0].at("logical_extruder");
        }
        result["sides"] = std::move(sides);
    }
    if (state_->routing_estimates.size() >= 32) state_->routing_estimates.clear();
    state_->routing_estimates[key] = result;
    return result.dump();
}

bool DocumentSession::set_machine_filaments(const std::string& text) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto value = json::parse(text);
    if (!value.is_array() || value.size() > 2) throw std::invalid_argument("Printer filaments must be one list per nozzle");
    std::vector<std::vector<DynamicPrintConfig>> parsed(2);
    bool any = false;
    auto text_field = [](const json& item, const char* name, std::size_t limit, bool required) {
        if (!item.contains(name)) { if (required) throw std::invalid_argument(std::string("Printer filament is missing ") + name); return std::string(); }
        const auto& field = item.at(name);
        if (!field.is_string() || field.get<std::string>().size() > limit || (required && field.get<std::string>().empty()))
            throw std::invalid_argument(std::string("Printer filament has an invalid ") + name);
        return field.get<std::string>();
    };
    for (std::size_t extruder = 0; extruder < value.size(); ++extruder) {
        const auto& spools = value[extruder];
        if (!spools.is_array() || spools.size() > 32) throw std::invalid_argument("Printer filaments must be a list of at most 32 spools");
        for (const auto& item : spools) {
            if (!item.is_object()) throw std::invalid_argument("Printer filament must be an object");
            const auto color = text_field(item, "color", 9, true);
            if ((color.size() != 7 && color.size() != 9) || color[0] != '#' ||
                !std::all_of(color.begin() + 1, color.end(), [](char c) { return std::isxdigit(static_cast<unsigned char>(c)) != 0; }))
                throw std::invalid_argument("Printer filament color must be #RRGGBB");
            DynamicPrintConfig spool;
            spool.set_key_value("filament_type", new ConfigOptionStrings{text_field(item, "type", 32, true)});
            spool.set_key_value("filament_colour", new ConfigOptionStrings{color});
            spool.set_key_value("tray_name", new ConfigOptionStrings{text_field(item, "tray", 16, true)});
            if (const auto id = text_field(item, "filament_id", 32, false); !id.empty())
                spool.set_key_value("filament_id", new ConfigOptionStrings{id});
            if (item.contains("support") && !item.at("support").is_boolean()) throw std::invalid_argument("Printer filament support flag must be true or false");
            spool.set_key_value("filament_is_support", new ConfigOptionBools{item.value("support", false)});
            parsed[extruder].push_back(std::move(spool));
            any = true;
        }
    }
    const auto key = any ? value.dump() : std::string();
    if (key == state_->machine_filaments_key) return false;
    if (any) state_->machine_filaments = std::move(parsed); else state_->machine_filaments.clear();
    state_->machine_filaments_key = key;
    if (any && key != state_->last_machine_filaments_key) {
        state_->last_machine_filaments_key = key;
        state_->revision.fetch_add(1);
    }
    return true;
}

void DocumentSession::edit_expanded_material_settings_json(std::size_t material,int plate,std::uint64_t expected_revision,const std::string& view_token,const std::string& text) {
    std::lock_guard<std::mutex> lock(core_mutex);auto& document=*state_->document;
    const auto refuse=[](bool ok,const char* message){if(!ok)throw std::runtime_error(message);};
    refuse(expanded_variant_authoring(document.config),"Fenced material edits require expanded authoring");
    refuse(!state_->group_active,"Fenced material edits cannot join an unqualified edit group");
    refuse(expected_revision!=UINT64_MAX&&expected_revision==state_->revision.load(),"Material edit revision is stale or absent");
    refuse(plate>=0&&std::size_t(plate)==active_index(document),"Material edit plate is stale or absent");
    const auto current=imported_working_view(document,state_->resources);
    refuse(!view_token.empty()&&view_token==current.key,"Material edit view token is stale or absent");
    const auto* materials=current.config.option<ConfigOptionStrings>("filament_type");
    refuse(materials&&material<materials->size(),"Material edit index is out of range");
    // The API accepts one value for one material's currently selected exact
    // variant. It never accepts a caller-supplied raw row or a four-row vector.
    const auto overrides=json::parse(text);refuse(overrides.is_object()&&!overrides.empty(),"Material edit values must be nonempty option mappings");
    const auto row=current.status.at("selected_raw_rows").at(material).get<std::size_t>();
    const auto* raw_ids=document.config.option<ConfigOptionInts>("filament_self_index");
    const auto* raw_variants=document.config.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto* selected_variants=current.config.option<ConfigOptionStrings>("filament_extruder_variant");
    refuse(raw_ids&&raw_variants&&selected_variants&&row<raw_ids->size()&&row<raw_variants->size()&&raw_ids->values[row]==int(material+1)&&raw_variants->values[row]==selected_variants->values[material],"Material edit has no exact unique current source identity");
    auto candidate=document.config;auto working=current.config;json working_overrides=json::object();std::vector<std::string> changed_keys;
    for(const auto& item:overrides.items()){
        refuse(filament_options_with_variant.count(item.key())&&item.key()!="filament_extruder_variant"&&item.key()!="filament_self_index"&&item.value().is_string(),"Material edit key is not a supported variant value");
        const auto* raw=candidate.option(item.key());const auto* selected=working.option(item.key());
        refuse(raw&&selected&&raw->is_vector()&&selected->is_vector()&&raw->type()==selected->type()&&static_cast<const ConfigOptionVectorBase*>(raw)->size()==raw_ids->size()&&static_cast<const ConfigOptionVectorBase*>(selected)->size()==materials->size(),"Material edit option has an unqualified row extent");
        std::unique_ptr<ConfigOption> value(raw->clone());static_cast<ConfigOptionVectorBase*>(value.get())->resize(1);
        refuse(value->deserialize(item.value().get<std::string>())&&static_cast<const ConfigOptionVectorBase*>(value.get())->size()==1,"Material edit requires exactly one serialized value");
        std::unique_ptr<ConfigOption> resolved(selected->clone());static_cast<ConfigOptionVectorBase*>(resolved.get())->set_at(value.get(),material,0);working_overrides[item.key()]=resolved->serialize();
        std::unique_ptr<ConfigOption> authored(raw->clone());static_cast<ConfigOptionVectorBase*>(authored.get())->set_at(value.get(),row,0);candidate.set_key_value(item.key(),authored.release());changed_keys.push_back(item.key());
    }
    // Reuse all existing override/range, extent and configuration validation.
    ProfileCatalog::apply_overrides(working,working_overrides);ProfileCatalog::validate_cardinalities(working,materials->size());
    refuse(working.validate(true).empty(),"Edited material configuration failed validation");
    // The desktop importer reuses base preset values for keys absent from this
    // explicit dirty-key row. Mark only this material's intentionally edited keys.
    auto* dirty=candidate.option<ConfigOptionStrings>("different_settings_to_system");
    refuse(dirty&&dirty->size()==materials->size()+2,"Material edit has no exact producer modified-key table");
    std::vector<std::string> dirty_keys;refuse(unescape_strings_cstyle(dirty->values[material+1],dirty_keys),"Material edit modified-key row is malformed");
    for(const auto& key:changed_keys)if(std::find(dirty_keys.begin(),dirty_keys.end(),key)==dirty_keys.end())dirty_keys.push_back(key);
    dirty->values[material+1]=escape_strings_cstyle(dirty_keys);
    auto validated=std::make_unique<ImportedWorkingView>(imported_working_view(document,state_->resources,&candidate));
    for(const auto& key:changed_keys){const auto* a=working.option(key);const auto* b=validated->config.option(key);refuse(a&&b&&a->type()==b->type()&&*a==*b,"Edited material did not survive exact preset resolution");}
    // Allocate and capture before changing state. This narrow config-only history
    // path preserves authoring data without copying unrelated geometry.
    auto snapshot=state_->capture(false);state_->undo.push_back(std::move(snapshot));
    if(state_->undo.size()>State::undo_depth)state_->undo.erase(state_->undo.begin());state_->redo.clear();
    document.config.swap(candidate);document.imported_working.swap(validated);state_->changed();
}

void DocumentSession::set_config_json(const std::string& text) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const bool expanded=expanded_variant_authoring(state_->document->config);
    auto candidate=expanded ? imported_working_view(*state_->document,state_->resources).config : state_->document->config;
    ProfileCatalog::apply_overrides(candidate,json::parse(text));
    const auto* materials=candidate.option<ConfigOptionStrings>("filament_type");
    if(!materials||materials->values.empty())throw std::runtime_error("Material configuration is missing");
    ProfileCatalog::validate_cardinalities(candidate,materials->values.size());
    // The engine's own reason, in its words (for example "grid doesn't work at 100% density").
    if(const auto errors=candidate.validate(true);!errors.empty())throw std::runtime_error(errors.begin()->second);
    const auto* scripts=candidate.option<ConfigOptionStrings>("post_process");
    if(scripts && !scripts->values.empty())throw std::runtime_error("External post-processing is unsupported");
    if(expanded)candidate=merge_imported_working_edits(*state_->document,state_->resources,candidate);
    // Editing the printable area moves the plate grid; objects move with their
    // plates in the same undo step (as apply_profile_edit does).
    auto staged=OwnedPlates(state_->document->plates);
    fs::path staged_auxiliary;
    auto staged_model=relayout_for_bed(*state_->document,state_->document->config,candidate,staged,&staged_auxiliary);
    for(auto* plate:staged)invalidate_plate_artifacts(*plate);
    // A config-only step leaves geometry and its owned auxiliary files intact.
    // Groups always take a full checkpoint: a later grouped edit may change geometry.
    state_->checkpoint(bool(staged_model));
    if(staged_model){state_->document->model.swap(staged_model);state_->document->auxiliary_directory.swap(staged_auxiliary);}
    state_->document->config=std::move(candidate);state_->document->plates.swap(staged);state_->changed();
}
bool DocumentSession::expanded_authoring_read_only() const { std::lock_guard<std::mutex> lock(core_mutex);return false; }
std::string DocumentSession::presentation_config_json() const {
    std::lock_guard<std::mutex> lock(core_mutex);const auto& document=*state_->document;
    if(!expanded_variant_authoring(document.config))return json{{"config",presented_options(document.config)}}.dump();
    const auto& view=imported_working_view(document,state_->resources);auto status=view.status;status["revision"]=state_->revision.load();status["plate"]=active_index(document);return json{{"config",presented_options(view.config)},{"configuration_view",status}}.dump();
}
std::string DocumentSession::config_json() const { std::lock_guard<std::mutex> lock(core_mutex); return options(state_->document->config).dump(); }
std::string DocumentSession::setting_rules_json(bool relations) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& document = *state_->document;
    // The desktop asks its device table whether the printer has clumping
    // detection (resources/printers/<type>.json, "support_wrapping_detection").
    bool wrapping = false;
    try {
        const auto type = state_->catalog().printer_model_id(document.config);
        std::ifstream file(fs::path(state_->resources) / "printers" / (type + ".json"));
        if (!type.empty() && file) {
            const auto table = json::parse(file);
            for (const auto& [version, entry] : table.items())
                if (entry.is_object() && entry.contains("support_wrapping_detection") && entry["support_wrapping_detection"].is_boolean())
                    wrapping = entry["support_wrapping_detection"].get<bool>();
        }
    } catch (const std::exception&) { wrapping = false; }
    try {
        return Studio::setting_rules(document.config, 0, true, wrapping, relations).dump();
    } catch (const std::exception& error) {
        return json{{"available", false}, {"hidden", json::array()}, {"disabled", json::array()}, {"controls", json::object()},
                    {"error", error.what()}}.dump();
    }
}
DynamicPrintConfig DocumentSession::config_copy() const { std::lock_guard<std::mutex> lock(core_mutex); return state_->document->config; }

namespace {
// preset_identity_keys(): PresetDiff.hpp.
// Serialized exactly as config_json does (enums through their definition).
std::string serialize_option(const DynamicPrintConfig& config, const std::string& key, const ConfigOption& option) {
    const auto* definition = config.def()->get(key);
    if (definition && (option.type() == coEnum || option.type() == coEnums)) {
        std::unique_ptr<ConfigOption> bound(definition->create_default_option());
        bound->set(&option);
        return bound->serialize();
    }
    return option.serialize();
}
// One element of a vector option, serialized as a one-element vector.
std::string serialize_element(const DynamicPrintConfig& config, const std::string& key, const ConfigOptionVectorBase& vector, std::size_t index) {
    std::unique_ptr<ConfigOption> one(vector.clone());
    auto* values = static_cast<ConfigOptionVectorBase*>(one.get());
    values->set_at(&vector, 0, index);
    values->resize(1);
    return serialize_option(config, key, *one);
}
// Whole-option differences of one preset scope: [{key, value, preset_value}].
json scope_diff(const DynamicPrintConfig& document, const DynamicPrintConfig& preset, const std::vector<std::string>& keys,
                std::set<std::string>& seen) {
    json rows = json::array();
    for (const auto& key : keys) {
        // A key listed by two scopes belongs to the first one.
        if (preset_identity_keys().count(key) || !seen.insert(key).second) continue;
        const auto* current = document.option(key); const auto* original = preset.option(key);
        if (!current || !original || current->type() != original->type() || *current == *original) continue;
        rows.push_back({{"key", key}, {"value", serialize_option(document, key, *current)},
                        {"preset_value", serialize_option(preset, key, *original)}});
    }
    return rows;
}
} // namespace

std::string DocumentSession::preset_edits(const DynamicPrintConfig& presets, const DynamicPrintConfig& proposed) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& document = state_->document->config;
    const auto& ignored = preset_identity_keys();
    json edits = json::array();
    DynamicPrintConfig kept;
    // Process: every applied value that differs from the current process
    // preset is lost when another process preset is chosen.
    const auto* process_now = document.option<ConfigOptionString>("print_settings_id");
    const auto* process_next = proposed.option<ConfigOptionString>("print_settings_id");
    if (process_now && process_next && process_now->value != process_next->value) {
        for (const auto& key : Preset::print_options()) {
            if (ignored.count(key)) continue;
            const auto* current = document.option(key); const auto* preset = presets.option(key); const auto* next = proposed.option(key);
            if (!current || !preset || !next || current->type() != preset->type() || *current == *preset) continue;
            edits.push_back({{"key", key}, {"scope", "process"}, {"yours", current->serialize()}, {"preset", next->serialize()}});
            if (current->type() != next->type()) continue;
            if (current->is_vector() && static_cast<const ConfigOptionVectorBase*>(current)->size() !=
                                        static_cast<const ConfigOptionVectorBase*>(next)->size()) continue;
            kept.set_key_value(key, current->clone());
        }
    }
    // Filaments: per project filament, only where that filament's preset changes.
    auto names = [](const DynamicPrintConfig& config) {
        const auto* option = config.option<ConfigOptionStrings>("filament_settings_id");
        return option ? option->values : std::vector<std::string>{};
    };
    const auto now_names = names(document), preset_names = names(presets), next_names = names(proposed);
    const auto shared = std::min({now_names.size(), preset_names.size(), next_names.size()});
    for (const auto& key : Preset::filament_options()) {
        if (ignored.count(key)) continue;
        const auto* current_option = document.option(key); const auto* preset_option = presets.option(key); const auto* next_option = proposed.option(key);
        if (!current_option || !preset_option || !next_option || current_option->type() != preset_option->type() ||
            current_option->type() != next_option->type()) continue;
        const auto* current = dynamic_cast<const ConfigOptionVectorBase*>(current_option);
        const auto* preset = dynamic_cast<const ConfigOptionVectorBase*>(preset_option);
        const auto* next = dynamic_cast<const ConfigOptionVectorBase*>(next_option);
        // Only vectors with one value per project filament.
        if (!current || !preset || !next || current->size() != now_names.size() || preset->size() != preset_names.size() ||
            next->size() != next_names.size()) continue;
        const auto now_values = current->vserialize(), preset_values = preset->vserialize(), next_values = next->vserialize();
        std::unique_ptr<ConfigOption> merged;
        for (std::size_t i = 0; i < shared; ++i) {
            if (now_names[i] == next_names[i] || now_values[i] == preset_values[i]) continue;
            edits.push_back({{"key", key}, {"scope", "filament"}, {"filament", i}, {"yours", now_values[i]}, {"preset", next_values[i]}});
            if (!merged) merged.reset(next_option->clone());
            static_cast<ConfigOptionVectorBase*>(merged.get())->set_at(current_option, i, i);
        }
        if (merged) kept.set_key_value(key, merged.release());
    }
    return json{{"edits", std::move(edits)}, {"keep", options(kept)}}.dump();
}

std::string DocumentSession::preset_modified(const DynamicPrintConfig& presets) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& document = state_->document->config;
    auto name = [](const DynamicPrintConfig& config, const char* key) {
        const auto* option = config.option<ConfigOptionString>(key);
        return option ? option->value : std::string();
    };
    std::set<std::string> reported;
    json reset_values = json::object();
    auto whole = [&](const char* id_key, const std::vector<std::string>& keys) {
        auto rows = scope_diff(document, presets, keys, reported);
        for (const auto& row : rows) reset_values[row.at("key").get<std::string>()] = row.at("preset_value");
        return json{{"preset", name(document, id_key)}, {"keys", std::move(rows)}};
    };
    json result = {{"process", whole("print_settings_id", Preset::print_options())},
                   {"printer", whole("printer_settings_id", Preset::printer_options())},
                   {"filaments", json::array()}};
    // Filaments: element i of every per-material vector (one value per
    // project filament) against filament i's preset. Each row also carries
    // the whole option with only that element reset, ready for `settings`.
    const auto* document_names = document.option<ConfigOptionStrings>("filament_settings_id");
    const auto* preset_names = presets.option<ConfigOptionStrings>("filament_settings_id");
    const std::size_t count = document_names && preset_names ? std::min(document_names->values.size(), preset_names->values.size()) : 0;
    std::vector<json> rows(count, json::array());
    for (const auto& key : Preset::filament_options()) {
        if (preset_identity_keys().count(key) || !reported.insert(key).second) continue;
        const auto* current_option = document.option(key); const auto* preset_option = presets.option(key);
        if (!current_option || !preset_option || current_option->type() != preset_option->type()) continue;
        const auto* current = dynamic_cast<const ConfigOptionVectorBase*>(current_option);
        const auto* preset = dynamic_cast<const ConfigOptionVectorBase*>(preset_option);
        if (!current || !preset || current->size() != count || preset->size() != count) continue;
        std::unique_ptr<ConfigOption> all;
        for (std::size_t i = 0; i < count; ++i) {
            const auto value = serialize_element(document, key, *current, i);
            const auto preset_value = serialize_element(presets, key, *preset, i);
            if (value == preset_value) continue;
            std::unique_ptr<ConfigOption> one(current_option->clone());
            static_cast<ConfigOptionVectorBase*>(one.get())->set_at(preset_option, i, i);
            if (!all) all.reset(current_option->clone());
            static_cast<ConfigOptionVectorBase*>(all.get())->set_at(preset_option, i, i);
            rows[i].push_back({{"key", key}, {"value", value}, {"preset_value", preset_value},
                               {"reset_value", serialize_option(document, key, *one)}});
        }
        if (all) reset_values[key] = serialize_option(document, key, *all);
    }
    for (std::size_t i = 0; i < count; ++i)
        result["filaments"].push_back({{"index", i}, {"preset", document_names->values[i]}, {"keys", std::move(rows[i])}});
    // The whole option that restores every reported difference of a key
    // (process/printer: the preset value; filament: all modified elements).
    result["reset_values"] = std::move(reset_values);
    result["revision"] = revision();
    return result.dump();
}

// Layer marker helpers (set_custom_gcode and friends, snapshot_json).
namespace {
int marker_plate(const Document& d, int plate) {
    if (plate < 0) return d.plates.empty() ? 0 : int(active_index(d));
    if (std::size_t(plate) >= std::max<std::size_t>(1, d.plates.size()))
        throw std::invalid_argument("Plate " + std::to_string(plate + 1) + " doesn't exist");
    return plate;
}
std::size_t marker_filament_count(const DynamicPrintConfig& config) {
    const auto* ids = config.option<ConfigOptionStrings>("filament_settings_id");
    return ids ? std::max<std::size_t>(1, ids->values.size()) : 1;
}
// Filaments the plate's model parts print with (painted ones included),
// support-only filaments left out (desktop PartPlate / GUI_Preview).
std::set<int> marker_plate_filaments(const Document& d, int plate) {
    std::set<int> used;
    const auto* support = d.config.option<ConfigOptionBools>("filament_is_support");
    // 2.9.1 "different filaments for different features": the global wall and infill filaments count as used.
    const auto global_features = GlobalFeatureFilaments::from_full_config(d.config);
    auto add_object = [&](const ModelObject* object) {
        for (const ModelVolume* volume : object->volumes)
            if (volume->is_model_part())
                for (int extruder : volume->get_extruders(global_features))
                    if (extruder > 0 && !(support && std::size_t(extruder - 1) < support->values.size() && support->values[extruder - 1]))
                        used.insert(extruder);
    };
    if (d.plates.empty()) { for (const ModelObject* object : d.model->objects) add_object(object); return used; }
    for (const auto& member : d.plates[std::size_t(plate)]->objects_and_instances)
        if (std::size_t(member.first) < d.model->objects.size()) add_object(d.model->objects[std::size_t(member.first)]);
    return used;
}
std::optional<std::string> marker_block_reason(const Document& d, int plate, CustomGCode::Type type) {
    const auto config = active_config(d.config, d.plates.empty() ? nullptr : &d.plates[std::size_t(plate)]->config);
    if (config.has("print_sequence") && config.option("print_sequence")->getInt() == int(PrintSequence::ByObject))
        return std::string("Layer markers aren't available when printing one object at a time");
    if (type == CustomGCode::ToolChange) {
        if (const auto* spiral = config.option<ConfigOptionBool>("spiral_mode"); spiral && spiral->value)
            return std::string("Filament changes aren't available in spiral vase mode");
        if (marker_plate_filaments(d, plate).size() > 1)
            return std::string("Filament change works when every object on this plate prints with one filament");
    }
    if (type == CustomGCode::Template) {
        const auto* gcode = config.option<ConfigOptionString>("template_custom_gcode");
        if (!gcode || gcode->value.empty()) return std::string("The printer profile has no template G-code");
    }
    return std::nullopt;
}
json marker_plate_json(const Document& d, int plate) {
    json items = json::array();
    int mode = int(CustomGCode::Undef);
    if (const auto found = d.model->plates_custom_gcodes.find(plate); found != d.model->plates_custom_gcodes.end()) {
        mode = int(found->second.mode);
        for (const auto& item : found->second.gcodes) items.push_back(marker_json(item));
    }
    return {{"plate", plate}, {"mode", mode}, {"items", items}};
}

// Colour paint on the canvas outside paint mode (desktop draws painted
// facets in their filament colours). The token identifies what is painted;
// it is empty when nothing is.
std::string colour_paint_token(const Model& model) {
    Fingerprint print; bool painted = false;
    for (const auto* o : model.objects)
        for (const auto* v : o->volumes) {
            if (!v->is_model_part() || !v->is_mm_painted()) continue;
            painted = true;
            print.value(o->id().id); print.value(v->id().id); print.value(v->mesh_ptr()); print.matrix(v->get_matrix());
            const auto& data = v->mmu_segmentation_facets.get_data();
            print.value(data.first.size());
            for (const auto& split : data.first) { print.value(split.first); print.value(split.second); }
            print.value(data.second.size());
            std::uint64_t word = 0; std::size_t bits = 0;
            for (const bool bit : data.second) {
                word = (word << 1) | std::uint64_t(bit);
                if (++bits == 64) { print.value(word); word = 0; bits = 0; }
            }
            print.value(word);
        }
    return painted ? print.hex() : std::string();
}

// The painted triangles per object in object coordinates (micrometre
// precision), grouped by filament. Instances place them with their own
// matrices, so moving or cloning sends nothing again. Over `limit`
// triangles nothing is sent and `omitted` says so.
json colour_paint_json(const Model& model, std::size_t limit, bool& omitted) {
    json out = json::array(); std::size_t total = 0; omitted = false;
    for (const auto* o : model.objects) {
        std::vector<std::vector<double>> by_state(std::size_t(EnforcerBlockerType::ExtruderMax) + 1);
        for (const auto* v : o->volumes) {
            if (!v->is_model_part() || !v->is_mm_painted() || v->mesh().its.indices.empty()) continue;
            TriangleSelector selector(v->mesh());
            selector.deserialize(v->mmu_segmentation_facets.get_data(), false);
            std::vector<indexed_triangle_set> sets;
            selector.get_facets(sets);
            const Transform3d matrix = v->get_matrix();
            for (std::size_t state = 1; state < sets.size() && state < by_state.size(); ++state) {
                total += sets[state].indices.size();
                if (total > limit) { omitted = true; return json::array(); }
                auto& values = by_state[state];
                for (const auto& face : sets[state].indices)
                    for (int corner = 0; corner < 3; ++corner) {
                        const Vec3d p = matrix * sets[state].vertices[std::size_t(face[corner])].cast<double>();
                        for (const double x : {p.x(), p.y(), p.z()}) values.push_back(std::round(x * 1000.) / 1000.);
                    }
            }
        }
        json groups = json::array();
        for (std::size_t state = 1; state < by_state.size(); ++state)
            if (!by_state[state].empty()) groups.push_back({{"state", state}, {"vertices", std::move(by_state[state])}});
        if (!groups.empty()) out.push_back({{"object_id", identifier(o->id())}, {"groups", std::move(groups)}});
    }
    return out;
}
} // namespace

std::string DocumentSession::snapshot_json(bool include_mesh,std::size_t max_triangles,const std::string& unless_geometry,
                                           const std::string* known_colour_paint,bool binary_mesh) const {
    return snapshot_value(include_mesh,max_triangles,unless_geometry,known_colour_paint,binary_mesh).dump();
}

nlohmann::json DocumentSession::snapshot_value(bool include_mesh,std::size_t max_triangles,const std::string& unless_geometry,
                                              const std::string* known_colour_paint,bool binary_mesh) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    return snapshot_value(*state_, include_mesh, max_triangles, unless_geometry, known_colour_paint, binary_mesh,
                          [this] { if (state_->cancel_requested.load()) throw CanceledException(); });
}

namespace {
// If a constrained collapse cannot meet its budget, keep the volume selectable
// with a closed display proxy. Reuse its hull where it fits; the last resort is
// a twelve-triangle local box transformed just like the original volume.
indexed_triangle_set display_proxy(const ModelVolume& volume, std::size_t target) {
    const auto& hull = volume.get_convex_hull().its;
    if (!hull.indices.empty() && hull.indices.size() <= target) return hull;
    const auto box = volume.mesh().bounding_box();
    const Vec3f lo = box.min.cast<float>();
    const Vec3f hi = box.max.cast<float>();
    indexed_triangle_set proxy;
    proxy.vertices = {{lo.x(), lo.y(), lo.z()}, {hi.x(), lo.y(), lo.z()},
                      {hi.x(), hi.y(), lo.z()}, {lo.x(), hi.y(), lo.z()},
                      {lo.x(), lo.y(), hi.z()}, {hi.x(), lo.y(), hi.z()},
                      {hi.x(), hi.y(), hi.z()}, {lo.x(), hi.y(), hi.z()}};
    proxy.indices = {{0, 2, 1}, {0, 3, 2}, {4, 5, 6}, {4, 6, 7},
                     {0, 1, 5}, {0, 5, 4}, {1, 2, 6}, {1, 6, 5},
                     {2, 3, 7}, {2, 7, 6}, {3, 0, 4}, {3, 4, 7}};
    return proxy;
}
} // namespace

nlohmann::json DocumentSession::snapshot_value(State& state, bool include_mesh, std::size_t max_triangles,
                                               const std::string& unless_geometry, const std::string* known_colour_paint,
                                               bool binary_mesh, const std::function<void()>& check_cancel) {
    const auto& d=*state.document;
    json out={{"schema_version",1},{"revision",state.revision.load()},{"dirty",state.token!=state.saved_token},
              {"source",d.source},{"project_loaded",d.project_loaded},{"profile",d.provenance},{"warnings",d.warnings},
              {"can_undo",!state.undo.empty()},{"can_redo",!state.redo.empty()},{"undo_depth",state.undo.size()},
              {"custom_gcode",[&]{json plates=json::array();for(const auto& entry:d.model->plates_custom_gcodes)if(!entry.second.gcodes.empty())plates.push_back(marker_plate_json(d,entry.first));return plates;}()},
              {"objects",json::array()},
              {"plates",json::array()},{"meshes",json::array()},{"coordinate_system","millimeters_right_handed_Z_up"}};
    std::size_t total=0, emitted=0, minimum=0;
    if(expanded_variant_authoring(d.config))out["configuration_view"]=imported_working_view(d,state.resources).status;
    max_triangles=std::clamp<std::size_t>(max_triangles,1,200000);
    // Display geometry identity: everything the meshes array encodes except
    // the part colours (those travel in objects[].volumes[].extruder).
    Fingerprint geometry;geometry.value(max_triangles);
    for(const auto* o:d.model->objects) {
        geometry.value(o->id().id);geometry.value(o->instances.size());geometry.value(o->volumes.size());
        for(const auto* v:o->volumes) {
            total+=v->mesh().facets_count()*o->instances.size();
            minimum+=minimum_display_triangles(v->mesh().facets_count())*o->instances.size();
            geometry.value(v->id().id);geometry.value(int(v->type()));geometry.value(v->mesh_ptr());
            geometry.value(v->mesh().its.indices.size());geometry.value(v->mesh().its.vertices.size());geometry.matrix(v->get_matrix());
        }
        for(const auto* i:o->instances){geometry.value(i->id().id);geometry.matrix(i->get_matrix());}
    }
    const auto token=geometry.hex();
    // The app already shows exactly this geometry: nothing to send.
    if(include_mesh && !unless_geometry.empty() && unless_geometry==token)include_mesh=false;
    if(include_mesh && total>max_triangles && minimum>max_triangles)
        throw std::runtime_error(display_part_limit_message);
    // A large multi-plate project may exhaust a reasonable interactive wait
    // in edge collapse long before reaching the output triangle budget. All
    // volumes share one interactive deadline. Each collapse also checks the
    // live cancellation flag, including before committing a prepared open.
    const auto reduction_time = std::chrono::seconds(total > 1000000 ? 6 : 10);
    const auto reduction_deadline = std::chrono::steady_clock::now() + reduction_time;
    struct DisplayReductionDeadline {};
    const auto check_reduction_time = [&] {
        check_cancel();
        if (std::chrono::steady_clock::now() >= reduction_deadline) throw DisplayReductionDeadline{};
    };
    decltype(state.display_cache) next_cache;
    std::vector<std::shared_ptr<const TriangleMesh>> shown;
    std::map<std::pair<std::string, std::string>, State::LocalBounds> next_local_bounds;
    const auto exact_bounds = [&](const ModelVolume* v, const Transform3d& transform, const std::string& instance_id) {
        const auto key = std::make_pair(identifier(v->id()), instance_id);
        const auto mesh = v->get_mesh_shared_ptr();
        const auto cached = state.local_bounds_cache.find(key);
        const auto result = cached != state.local_bounds_cache.end() && cached->second.mesh == mesh &&
            (cached->second.matrix.array() == transform.matrix().array()).all()
            ? cached->second.bounds : mesh->transformed_bounding_box(transform);
        next_local_bounds.emplace(key, State::LocalBounds{mesh, transform.matrix(), result});
        return result;
    };
    for(const auto* o:d.model->objects) {
        json object={{"id",identifier(o->id())},{"name",o->name},{"printable",o->printable},{"bounds",bounds(o->bounding_box())},{"config",options(o->config.get())},
                     {"adaptive_layers",o->layer_height_profile.get()},{"instances",json::array()},{"volumes",json::array()},{"layer_ranges",json::array()},
                     {"cut_linked",o->is_cut()||!o->cut_connectors.empty()}};
        // Desktop's Height range modifiers, lowest first.
        for(const auto& range:o->layer_config_ranges)
            object["layer_ranges"].push_back({{"range",{range.first.first,range.first.second}},{"config",options(range.second.get())}});
        // Desktop's brim ears, on the plate under the first copy.
        object["brim_ears"]=json::array();
        if(!o->instances.empty())
            for(const auto& ear:o->brim_points){
                Vec3d local = ear.pos.cast<double>();
                if (ear.volume_idx >= 0) {
                    if (std::size_t(ear.volume_idx) >= o->volumes.size()) continue;
                    local = o->volumes[ear.volume_idx]->get_matrix() * local;
                }
                const Vec3d at=o->instances[0]->get_matrix()*local;
                object["brim_ears"].push_back({{"position",{at.x(),at.y()}},{"radius",ear.head_front_radius}});
            }
        for(const auto* i:o->instances) {
            BoundingBoxf3 instance_bounds;
            const auto instance_id = identifier(i->id());
            for (const auto* v : o->volumes) {
                if (v->is_model_part())
                    instance_bounds.merge(exact_bounds(v, i->get_transformation().get_matrix(false) * v->get_matrix(), instance_id));
            }
            object["instances"].push_back({{"id",instance_id},{"offset_mm",xyz(i->get_offset())},
                {"rotation_degrees",xyz(i->get_rotation()*degrees)},{"scale",xyz(i->get_scaling_factor())},{"mirror",xyz(i->get_mirror())},{"linear",[&]{const auto l=i->get_matrix().linear();json m=json::array();
                    for(int r=0;r<3;++r)for(int c=0;c<3;++c)m.push_back(l(r,c));return m;}()},{"printable",i->printable},{"bounds",bounds(instance_bounds)}});
        }
        for(const auto* v:o->volumes) {
            const auto local_bounds = exact_bounds(v, v->get_matrix(), "");
            object["volumes"].push_back({{"id",identifier(v->id())},{"name",v->name},{"type",int(v->type())}, {"extruder",v->extruder_id()},
                {"triangle_count",v->mesh().facets_count()},{"config",options(v->config.get())},{"support_painted",v->is_fdm_support_painted()},
                {"seam_painted",v->is_seam_painted()},{"material_painted",v->is_mm_painted()},{"fuzzy_painted",!v->fuzzy_skin_facets.empty()},
                {"part_guid",v->part_guid()},{"assembly_src_guid",v->assembly_src_guid()},
                {"offset_mm",xyz(v->get_offset())},{"rotation_degrees",xyz(v->get_rotation()*degrees)},{"scale",xyz(v->get_scaling_factor())},
                {"mirror",xyz(v->get_mirror())},{"local_bounds",bounds(local_bounds)},
                {"source_file",v->source.input_file},
                {"units",v->source.is_converted_from_inches?"inch":v->source.is_converted_from_meters?"meter":""},{"override_count",[&]{int n=0;for(const auto& key:v->config.keys())if(key!="extruder")++n;return n;}()}});
            // Desktop's object-list warning (ObjectList::get_mesh_errors_info):
            // what is still wrong with the mesh and how much import repaired.
            if(const auto& stats=v->mesh().stats();stats.has_any_issue()||stats.repaired()){
                const auto& fixed=stats.repaired_errors;
                object["volumes"].back()["mesh_issues"]={{"open_edges",stats.open_edges},{"non_manifold_edges",stats.non_manifold_edges},
                    {"non_manifold_vertices",stats.non_manifold_vertices},{"reversed_faces",stats.has_reversed_faces},
                    {"repaired",fixed.edges_fixed+fixed.degenerate_facets+fixed.facets_removed+fixed.facets_reversed+fixed.backwards_edges}};
            }
            // Desktop's text info: what the letters say, so they can be edited.
            if(const auto& info=v->get_text_info();!info.m_text.empty())
                object["volumes"].back()["text"]={{"text",info.m_text},{"font",info.m_font_name},{"size_mm",info.m_font_size},
                    {"depth_mm",info.m_thickness},{"rotation_deg",info.m_rotate_angle},{"char_gap_mm",info.m_text_gap},
                    {"surface",info.m_surface_type==TextInfo::SURFACE}};
            // Desktop's EmbossShape for an SVG part: its name and size, so it can be edited.
            if(v->emboss_shape&&!v->emboss_shape->final_shape.expolygons.empty()){
                const auto extent=get_extents(v->emboss_shape->final_shape.expolygons).size();
                object["volumes"].back()["svg"]={{"name",v->emboss_shape->svg_file?v->emboss_shape->svg_file->path:std::string()},
                    {"width_mm",double(extent.x())*v->emboss_shape->scale},{"depth_mm",v->emboss_shape->projection.depth}};
            }
            if(!include_mesh)continue;
            // Reduce a COPY with the upstream geometric simplifier. Taking
            // every nth source triangle leaves holes and is not a valid LOD.
            // Allocate complete meshes fairly across all parts/instances;
            // never truncate a surface or silently omit the last object.
            // Targets round down to ~5% steps so small budget shifts (another
            // part added or removed) reuse the cached simplification.
            const auto* display=&v->mesh().its;std::size_t used_target=0;
            bool proxy = false;
            shown.push_back(v->get_mesh_shared_ptr());
            if(total>max_triangles && !o->instances.empty()) {
                const auto source_count=display->indices.size();
                const auto floor=std::min<std::size_t>(12,source_count);
                auto target=floor+static_cast<std::size_t>(
                    static_cast<long double>(source_count-floor)*(max_triangles-minimum)/(total-minimum));
                if(target>64) {
                    auto step=static_cast<std::size_t>(std::pow(1.05,std::floor(std::log(double(target))/std::log(1.05))));
                    while(step>target)--step;
                    target=std::max(floor,step);
                }
                if(source_count>target) {
                    const auto key=std::make_pair(v->mesh_ptr(),target);
                    State::DisplayMesh entry;
                    if (const auto found = state.display_cache.find(key); found != state.display_cache.end()) entry = found->second;
                    else if (const auto again = next_cache.find(key); again != next_cache.end()) entry = again->second;
                    else {
                        auto copy = std::make_shared<indexed_triangle_set>();
                        try {
                            check_reduction_time();
                            *copy = *display;
                            its_quadric_edge_collapse(*copy, static_cast<std::uint32_t>(target), nullptr, check_reduction_time);
                        } catch (const DisplayReductionDeadline&) {
                            copy->indices.clear();
                        }
                        const bool use_proxy = copy->indices.empty() || copy->indices.size() > target;
                        if (use_proxy) *copy = display_proxy(*v, target);
                        entry = {v->get_mesh_shared_ptr(), std::move(copy), use_proxy};
                    }
                    display = entry.reduced.get(); used_target = target; proxy = entry.proxy;
                    next_cache[key] = std::move(entry);
                }
            }
            for(const auto* i:o->instances) {
                const auto transform=i->get_matrix()*v->get_matrix(); const auto& its=*display;
                Fingerprint key;key.value(v->mesh_ptr());key.value(its.indices.size());key.value(used_target);key.value(proxy);key.value(int(v->type()));key.matrix(transform);
                json mesh={{"object_id",identifier(o->id())},{"instance_id",identifier(i->id())},{"volume_id",identifier(v->id())},
                           {"extruder",v->extruder_id()},{"type",int(v->type())},{"source_triangle_count",v->mesh().facets_count()},
                           {"display_key",key.hex()}};
                if (proxy) mesh["display_proxy"] = true;
                std::vector<unsigned char> raw;
                json* vertices = nullptr;
                if (binary_mesh) {
                    if (its.indices.size() > max_triangles) throw std::runtime_error("Display mesh exceeds its triangle budget.");
                    raw.reserve(its.indices.size()*18*sizeof(float));
                } else {
                    mesh["vertices"] = json::array();
                    vertices = &mesh["vertices"];
                    vertices->get_ref<json::array_t&>().reserve(its.indices.size()*18);
                }
                std::size_t triangles = 0;
                for(std::size_t f=0;f<its.indices.size();++f) {
                    Vec3d p[3]; for(int c=0;c<3;++c)p[c]=transform*its.vertices[its.indices[f][c]].cast<double>();
                    Vec3d n=(p[1]-p[0]).cross(p[2]-p[0]); if(n.norm()<1e-12)continue; n.normalize();
                    for(int c=0;c<3;++c) for(double x:{p[c].x(),p[c].y(),p[c].z(),n.x(),n.y(),n.z()}) {
                        if (binary_mesh) {
                            static_assert(sizeof(float)==4 && std::numeric_limits<float>::is_iec559, "Float32 display format required");
                            const float value=static_cast<float>(x); std::uint32_t bits;
                            std::memcpy(&bits,&value,sizeof(bits));
                            for(int byte=0;byte<4;++byte)raw.push_back(static_cast<unsigned char>((bits>>(byte*8))&0xff));
                        } else vertices->push_back(x);
                    }
                    ++emitted; ++triangles;
                }
                mesh["display_triangle_count"]=triangles;
                if (binary_mesh) {
                    const auto count=raw.size()/sizeof(float);
                    const auto encodedSize=4*((raw.size()+2)/3);
                    std::string encoded(encodedSize+1,'\0');
                    if (!raw.empty()) {
                        const int written=EVP_EncodeBlock(reinterpret_cast<unsigned char*>(encoded.data()),raw.data(),static_cast<int>(raw.size()));
                        if (written < 0 || static_cast<std::size_t>(written)!=encodedSize) throw std::runtime_error("Display mesh encoding failed.");
                    }
                    encoded.resize(encodedSize);
                    mesh["vertices_f32le_base64"]=std::move(encoded);
                    mesh["vertex_float_count"]=count;
                }
                out["meshes"].push_back(std::move(mesh));
            }
        }
        out["objects"].push_back(std::move(object));
    }
    state.local_bounds_cache.swap(next_local_bounds);
    if(include_mesh){state.display_cache.swap(next_cache);state.shown_meshes.swap(shown);}
    for(const auto* p:d.plates)out["plates"].push_back({{"index",p->plate_index},{"name",p->plate_name},{"locked",p->locked},
        {"objects_and_instances",p->objects_and_instances},{"config",options(p->config)}});
    out["plate_view"]=plate_view_json(d);state.add_slice_input_ids(out["plate_view"]);
    out["retained_slice_count"]=state.retained_slices.size();
    if (state.prepare_towers_revision != state.revision.load()) {
        state.prepare_towers = prepare_prime_towers(d, state.catalog(), state.resources);
        state.prepare_towers_revision = state.revision.load();
    }
    out["prepare_prime_towers"] = state.prepare_towers;
    const auto paint_token=colour_paint_token(*d.model);
    out["colour_paint_token"]=paint_token;
    if(known_colour_paint && *known_colour_paint!=paint_token) {
        bool omitted=false;
        out["colour_paint"]=colour_paint_json(*d.model,300000,omitted);
        if(omitted)out["colour_paint_omitted"]=true;
    }
    out["geometry_token"]=token;out["mesh_included"]=include_mesh;
    out["source_triangle_count"]=total;out["display_triangle_count"]=emitted;out["display_mesh_sampled"]=include_mesh && emitted<total;
    return out;
}

void DocumentSession::transform(const std::string& oid,const std::string& iid,const std::array<double,3>& pos,const std::array<double,3>& rot,const std::array<double,3>& scale,bool settle_on_bed) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for(int k=0;k<3;++k)if(!std::isfinite(pos[k])||!std::isfinite(rot[k])||!std::isfinite(scale[k])||scale[k]<=0||scale[k]>1000)
        throw std::runtime_error("Transform requires finite position/rotation and positive scale no greater than 1000");
    auto& d=*state_->document;
    for(std::size_t oi=0;oi<d.model->objects.size();++oi){auto* o=d.model->objects[oi];if(identifier(o->id())!=oid)continue;
        for(std::size_t ii=0;ii<o->instances.size();++ii){auto* i=o->instances[ii];if(identifier(i->id())!=iid)continue;
        // Transformation::set_scaling_factor rebuilds rotation x positive scale and
        // would drop a mirror (Geometry.cpp); keep the instance's mirror signs.
        const Vec3d mirror=i->get_mirror();
        // A pure translation must not reconstruct the linear basis. Even a
        // round-trip through Euler angles changes rotated/scaled matrices by
        // small amounts, invalidating the exact recovery checkpoint identity.
        const Vec3d current_rotation=i->get_rotation()*degrees, current_scale=i->get_scaling_factor();
        bool translation_only=true;
        for(int k=0;k<3;++k)
            if(rot[k]!=current_rotation[k] || scale[k]!=current_scale[k]) { translation_only=false; break; }
        bool was_on_bed = false;
        if (settle_on_bed) {
            const auto previous_bounds = o->instance_bounding_box(ii);
            was_on_bed = previous_bounds.defined && previous_bounds.min.z() >= SINKING_Z_THRESHOLD;
        }
        state_->checkpoint(); i->set_offset(Vec3d(pos[0],pos[1],pos[2]));
        if(!translation_only) {
            i->set_rotation(Vec3d(rot[0],rot[1],rot[2])/degrees);
            i->set_scaling_factor(Vec3d(scale[0],scale[1],scale[2]));i->set_mirror(mirror);
        }
        o->invalidate_bounding_box();
        if (settle_on_bed) {
            // GLCanvas3D::do_rotate/do_scale: an on-bed instance stays on the
            // bed; a deliberately sunk one remains sunk while still below the
            // desktop threshold. Exact model-part bounds match the snapshot.
            const auto transformed_bounds = o->instance_bounding_box(ii);
            if (transformed_bounds.defined) {
                const double min_z = transformed_bounds.min.z();
                if (std::isfinite(min_z) && (was_on_bed || min_z > SINKING_Z_THRESHOLD) && min_z != 0.0)
                    o->translate_instance(ii, Vec3d(0.0, 0.0, -min_z));
            }
        }
        // Desktop assigns instances to the plate they sit on
        // (PartPlateList::reload_all_objects). Dropping an object onto another
        // plate's bed moves its membership there; off every bed it stays put.
        if(d.plates.size()>1){
            const int current=plate_of_instance(d.plates,oi,ii);
            const auto center=o->instance_bounding_box(ii).center();
            try{
                const auto grid=plate_grid(d.config,d.plates.size());
                for(std::size_t p=0;p<d.plates.size();++p)if(int(p)!=current&&plates::contains(grid,int(p),Vec2d(center.x(),center.y()))){
                    if(current>=0){auto& from=d.plates[current]->objects_and_instances;
                        from.erase(std::remove(from.begin(),from.end(),std::make_pair(int(oi),int(ii))),from.end());invalidate_plate_artifacts(*d.plates[current]);}
                    d.plates[p]->objects_and_instances.emplace_back(int(oi),int(ii));invalidate_plate_artifacts(*d.plates[p]);
                    break;
                }
            }catch(const std::exception&){}
        }
        // Its plate's cached images and slice data no longer match.
        if(const int plate=d.plates.empty()?-1:plate_of_instance(d.plates,oi,ii);plate>=0)invalidate_plate_artifacts(*d.plates[plate]);
        state_->changed();return;
    }}
    throw std::runtime_error("Object/instance ID is no longer present");
}

// Desktop Lay on face (GLGizmoFlatten + Selection::flattening_rotate, then a
// drop to the bed): the instance turns about its origin so the chosen face of
// its model parts' convex hull points down, then rests on the plate. The full
// matrix is multiplied, so a mirror is kept. Other instances are not re-tilted.
namespace {
nlohmann::json measure_point(const Vec3d& p) { return nlohmann::json::array({p.x(), p.y(), p.z()}); }

nlohmann::json measure_feature_wire(const Measure::SurfaceFeature& feature) {
    using Type = Measure::SurfaceFeatureType;
    switch (feature.get_type()) {
    case Type::Point: return {{"type", "point"}, {"point", measure_point(feature.get_point())}};
    case Type::Edge: {
        const auto [start, end] = feature.get_edge();
        return {{"type", "edge"}, {"start", measure_point(start)}, {"end", measure_point(end)}, {"length", (end - start).norm()}};
    }
    case Type::Circle: {
        const auto [center, radius, normal] = feature.get_circle();
        return {{"type", "circle"}, {"center", measure_point(center)}, {"radius", radius}, {"normal", measure_point(normal)}};
    }
    case Type::Plane: {
        const auto [index, normal, point] = feature.get_plane();
        return {{"type", "plane"}, {"normal", measure_point(normal)}, {"point", measure_point(point)}};
    }
    default: return {{"type", "none"}};
    }
}
} // namespace

std::string DocumentSession::measure_pick(const std::array<double, 3>& origin_in, const std::array<double, 3>& direction_in,
                                          const std::string& mode) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (mode != "feature" && mode != "plane" && mode != "point") throw std::invalid_argument("Measure mode must be feature, plane or point");
    const Vec3d origin(origin_in[0], origin_in[1], origin_in[2]);
    Vec3d direction(direction_in[0], direction_in[1], direction_in[2]);
    if (!origin.allFinite() || !direction.allFinite() || direction.norm() < 1e-12)
        throw std::invalid_argument("Measure needs a ray with finite numbers");
    direction.normalize();
    auto& s = *state_;
    const auto& d = *s.document;
    if (s.measure_revision != revision()) {
        s.measure_rays.clear(); s.measuring.clear(); s.measure_features.clear(); s.measure_owners.clear();
        s.measure_revision = revision();
    }
    struct Hit { double t = std::numeric_limits<double>::infinity(); std::size_t object = 0, instance = 0, volume = 0;
                 int face = -1; Vec3d mesh_point = Vec3d::Zero(), world_point = Vec3d::Zero(); Transform3d world = Transform3d::Identity(); } best;
    for (std::size_t oi = 0; oi < d.model->objects.size(); ++oi) {
        const auto* object = d.model->objects[oi];
        for (std::size_t vi = 0; vi < object->volumes.size(); ++vi) {
            const auto* volume = object->volumes[vi];
            if (!volume->is_model_part() || volume->mesh().its.indices.empty()) continue;
            auto& ray_mesh = s.measure_rays[{oi, vi}];
            if (!ray_mesh) ray_mesh = std::make_shared<const AABBMesh>(volume->mesh().its);
            for (std::size_t ii = 0; ii < object->instances.size(); ++ii) {
                const Transform3d world = object->instances[ii]->get_matrix() * volume->get_matrix();
                const Transform3d inverse = world.inverse();
                const Vec3d local_origin = inverse * origin;
                const Vec3d local_direction = (inverse.linear() * direction).normalized();
                if (!local_origin.allFinite() || !local_direction.allFinite()) continue;
                const auto hit = ray_mesh->query_ray_hit(local_origin, local_direction);
                if (!hit.is_valid() || hit.face() < 0 || !std::isfinite(hit.distance())) continue;
                const Vec3d mesh_point = hit.position();
                const Vec3d world_point = world * mesh_point;
                const double t = (world_point - origin).dot(direction);
                if (t > 0 && t < best.t) best = {t, oi, ii, vi, hit.face(), mesh_point, world_point, world};
            }
        }
    }
    if (!std::isfinite(best.t)) return nlohmann::json{{"hit", false}}.dump();
    std::optional<Measure::SurfaceFeature> feature;
    if (mode == "point") feature = Measure::SurfaceFeature(best.world_point);
    else {
        auto& measuring = s.measuring[{best.object, best.volume}];
        if (!measuring) measuring = std::make_shared<const Measure::Measuring>(d.model->objects[best.object]->volumes[best.volume]->mesh().its);
        feature = measuring->get_feature(std::size_t(best.face), best.mesh_point, best.world, mode == "plane");
    }
    if (!feature) return nlohmann::json{{"hit", false}}.dump();
    const int id = s.measure_next++;
    s.measure_features.emplace(id, *feature);
    s.measure_owners[id] = {best.object, best.instance, best.volume};
    while (s.measure_features.size() > 8) {
        s.measure_owners.erase(s.measure_features.begin()->first);
        s.measure_features.erase(s.measure_features.begin());
    }
    const auto* object = d.model->objects[best.object];
    return nlohmann::json{{"hit", true}, {"id", id}, {"object_id", identifier(object->id())},
                          {"instance_id", identifier(object->instances[best.instance]->id())},
                          {"feature", measure_feature_wire(*feature)}, {"hit_point", measure_point(best.world_point)}}.dump();
}

namespace { void require_unlocked_plates(const Document& d, std::size_t object_index, const char* action); }

std::string DocumentSession::measure_assemble(int first, int second, const std::string& action, double distance_mm) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (action != "parallel" && action != "center" && action != "distance" && action != "point" && action != "flip" && action != "rotate")
        throw std::invalid_argument("Assemble by parallel, center, distance, point, flip or rotate");
    if (!std::isfinite(distance_mm) || std::abs(distance_mm) > 10000) throw std::invalid_argument("The distance must be a number of millimeters");
    auto& s = *state_;
    auto& d = *s.document;
    auto take = [&](int id) {
        const auto found = s.measure_features.find(id);
        const auto owner = s.measure_owners.find(id);
        if (s.measure_revision != revision() || found == s.measure_features.end() || owner == s.measure_owners.end())
            throw std::invalid_argument("The project changed; pick the features again");
        return std::make_pair(found->second, owner->second);
    };
    const auto [feature1, owner1] = take(first);
    const auto [feature2, owner2] = take(second);
    if (owner1 == owner2) throw std::invalid_argument("Pick the second feature on another part or object");
    using Type = Measure::SurfaceFeatureType;
    // The plane (normal, point) or point a feature stands for.
    auto point_of = [](const Measure::SurfaceFeature& f) -> Vec3d {
        switch (f.get_type()) {
        case Type::Point: return f.get_point();
        case Type::Circle: return std::get<0>(f.get_circle());
        case Type::Plane: return std::get<2>(f.get_plane());
        case Type::Edge: { const auto [a, b] = f.get_edge(); return 0.5 * (a + b); }
        default: throw std::invalid_argument("That feature has no point");
        }
    };
    const bool planes = feature1.get_type() == Type::Plane && feature2.get_type() == Type::Plane;
    if ((action == "parallel" || action == "center" || action == "distance") && !planes) throw std::invalid_argument("Pick two faces for this");
    if ((action == "flip" || action == "rotate") && feature2.get_type() != Type::Plane) throw std::invalid_argument("Pick a face as feature 2");
    auto* object = d.model->objects[owner2[0]];
    const bool same_object = owner1[0] == owner2[0];
    require_structurally_editable(*d.model, *object, "Assemble");
    require_unlocked_plates(d, owner2[0], "assembling");
    auto& instance = *object->instances[owner2[1]];
    auto* volume = object->volumes[owner2[2]];
    // Desktop: the second feature's part moves within its object; another object moves as a whole.
    const Transform3d instance_matrix = instance.get_matrix();
    Transform3d world_change = Transform3d::Identity();
    Vec3d pt2 = point_of(feature2);
    if (planes && (action == "parallel" || action == "center")) {
        const Vec3d normal1 = std::get<1>(feature1.get_plane()).normalized(), normal2 = std::get<1>(feature2.get_plane()).normalized();
        if (normal1.dot(normal2) > -1 + 1e-6) {
            Vec3d axis; double angle; Matrix3d rotation;
            Geometry::rotation_from_two_vectors(normal2, -normal1, axis, angle, &rotation);
            // About the moving thing's own origin, as desktop's rotate does.
            const Vec3d pivot = same_object ? Vec3d(instance_matrix * volume->get_offset()) : instance.get_offset();
            world_change = Geometry::translation_transform(pivot) * Transform3d(rotation) * Geometry::translation_transform(-pivot);
        }
    }
    if (action == "flip" || action == "rotate") {
        // Desktop's Flip by Face 2 (half a turn about a line in the face) and
        // Rotate around center (about the face's normal), through its centre.
        const auto [index2, normal2, center2] = feature2.get_plane();
        (void)index2;
        const Vec3d axis = action == "flip" ? Vec3d((Measure::get_one_point_in_plane(center2, normal2) - center2).normalized())
                                            : Vec3d(normal2.normalized());
        if (!axis.allFinite() || axis.norm() < 0.5) throw std::runtime_error("That face can't be turned");
        const double angle = action == "flip" ? PI : distance_mm * PI / 180;
        world_change = Geometry::translation_transform(center2) * Transform3d(Eigen::AngleAxisd(angle, axis)) *
                       Geometry::translation_transform(-center2);
    }
    pt2 = world_change * pt2;
    if (action == "center" || action == "point") {
        world_change = Geometry::translation_transform(point_of(feature1) - pt2) * world_change;
    } else if (action == "distance") {
        const Vec3d normal1 = std::get<1>(feature1.get_plane()).normalized(), pt1 = std::get<2>(feature1.get_plane());
        const Vec3d projected = pt2 - normal1 * normal1.dot(pt2 - pt1);
        world_change = Geometry::translation_transform(projected + normal1 * distance_mm - pt2) * world_change;
    }
    if (world_change.isApprox(Transform3d::Identity())) return json{{"changed", false}}.dump();
    state_->checkpoint();
    if (same_object) {
        // New part placement in the object: instance⁻¹ · change · instance · part.
        volume->set_transformation(Geometry::Transformation(instance_matrix.inverse() * world_change * instance_matrix * volume->get_matrix()));
        object->invalidate_bounding_box();
        object->ensure_on_bed();
    } else {
        instance.set_transformation(Geometry::Transformation(world_change * instance_matrix));
        object->invalidate_bounding_box();
        // Desktop keeps objects on the bed; only parts can be lifted.
        object->ensure_on_bed();
    }
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"changed", true}, {"object_id", identifier(object->id())},
                {"moved", same_object ? identifier(volume->id()) : identifier(instance.id())}, {"part", same_object}}.dump();
}

std::string DocumentSession::measure_between(int first, int second, bool first_center, bool second_center) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& s = *state_;
    auto take = [&](int id, bool center) {
        const auto found = s.measure_features.find(id);
        if (s.measure_revision != revision() || found == s.measure_features.end())
            throw std::invalid_argument("The project changed; pick the features again");
        const auto& feature = found->second;
        if (center && feature.get_type() == Measure::SurfaceFeatureType::Edge) {
            const auto [start, end] = feature.get_edge();
            return Measure::SurfaceFeature(Vec3d(0.5 * (start + end)));
        }
        if (center && feature.get_type() == Measure::SurfaceFeatureType::Circle)
            return Measure::SurfaceFeature(std::get<0>(feature.get_circle()));
        return feature;
    };
    const auto a = take(first, first_center), b = take(second, second_center);
    const auto result = Measure::get_measurement(a, b);
    nlohmann::json out = nlohmann::json::object();
    if (result.angle) out["angle_deg"] = result.angle->angle * 180.0 / M_PI;
    // Desktop: "Perpendicular distance" plus "Direct distance" when they differ, else "Distance".
    const bool direct = result.distance_strict.has_value() &&
        (!result.distance_infinite.has_value() || std::abs(result.distance_strict->dist - result.distance_infinite->dist) > EPSILON);
    if (result.distance_infinite) {
        out["distance"] = result.distance_infinite->dist;
        out["from"] = measure_point(result.distance_infinite->from);
        out["to"] = measure_point(result.distance_infinite->to);
    }
    out["perpendicular"] = direct && result.distance_infinite.has_value();
    if (direct) {
        out["direct_distance"] = result.distance_strict->dist;
        if (!result.distance_infinite) { out["from"] = measure_point(result.distance_strict->from); out["to"] = measure_point(result.distance_strict->to); }
    }
    if (result.distance_xyz && result.distance_xyz->norm() > EPSILON) out["xyz"] = measure_point(*result.distance_xyz);
    return out.dump();
}

std::string DocumentSession::lay_on_face(const std::string& oid, const std::string& iid,
                                         const std::array<double, 3>& normal_world, double snap_degrees) {
    std::lock_guard<std::mutex> lock(core_mutex);
    Vec3d wanted(normal_world[0], normal_world[1], normal_world[2]);
    if (!wanted.allFinite() || wanted.norm() < 1e-9)
        throw std::invalid_argument("Lay on face needs a direction with three finite numbers");
    if (!std::isfinite(snap_degrees) || snap_degrees < 0 || snap_degrees > 10)
        throw std::invalid_argument("Snap must be between 0 and 10 degrees");
    wanted.normalize();
    auto& d = *state_->document;
    const auto [oi, ii] = find_instance(*d.model, oid, iid);
    auto* object = d.model->objects[oi];
    auto* instance = object->instances[ii];
    const Transform3d old_matrix = instance->get_matrix();

    // World hull: each part's hull through its volume matrix, merged, re-hulled,
    // then the full instance matrix (desktop flatten gizmo).
    TriangleMesh parts;
    for (const ModelVolume* volume : object->volumes) {
        if (!volume->is_model_part()) continue;
        TriangleMesh hull = volume->get_convex_hull();
        hull.transform(volume->get_matrix());
        parts.merge(hull);
    }
    if (parts.its.indices.size() < 4) throw std::runtime_error("This object has no solid parts to lay on a face");
    TriangleMesh hull = parts.convex_hull_3d();
    hull.transform(old_matrix);
    const auto& vertices = hull.its.vertices;
    if (hull.its.indices.size() < 4) throw std::runtime_error("This object has no solid parts to lay on a face");
    Vec3d centroid = Vec3d::Zero();
    for (const auto& v : vertices) centroid += v.cast<double>();
    centroid /= double(vertices.size());

    Vec3d normal = wanted;
    bool snapped = false;
    double angle = 0;
    if (snap_degrees > 0) {
        double best = -2;
        for (const auto& face : hull.its.indices) {
            const Vec3d a = vertices[face[0]].cast<double>(), b = vertices[face[1]].cast<double>(), c = vertices[face[2]].cast<double>();
            Vec3d n = (b - a).cross(c - a);
            if (n.norm() < 1e-12) continue;
            n.normalize();
            if (n.dot((a + b + c) / 3.0 - centroid) < 0) n = -n;   // outward, also under a mirror
            const double cosine = n.dot(wanted);
            if (cosine > best) { best = cosine; normal = n; }
        }
        angle = std::acos(std::clamp(best, -1.0, 1.0)) * 180.0 / PI;
        if (best < -1 || angle > snap_degrees) throw std::runtime_error("That face no longer matches the model. Tap it again.");
        snapped = true;
    }

    // Shortest turn taking the face normal to -Z (a half turn about X when it points up).
    const Vec3d down(0, 0, -1);
    Matrix3d turn = normal.dot(down) < -1 + 1e-9
        ? Matrix3d(Eigen::AngleAxisd(PI, Vec3d::UnitX()))
        : Matrix3d(Eigen::Quaterniond::FromTwoVectors(normal, down));
    Transform3d new_matrix = Transform3d::Identity();
    new_matrix.linear() = turn * old_matrix.linear();
    new_matrix.translation() = old_matrix.translation();
    const Vec3d origin = old_matrix.translation();
    double lowest = std::numeric_limits<double>::max();
    for (const auto& v : vertices) lowest = std::min(lowest, (origin + turn * (v.cast<double>() - origin)).z());
    new_matrix.translation().z() -= lowest;

    const bool unchanged = (new_matrix.matrix() - old_matrix.matrix()).cwiseAbs().maxCoeff() < 1e-9 && std::abs(lowest) < 1e-4;
    json result = {{"changed", !unchanged}, {"snapped", snapped}, {"angle_degrees", angle}, {"synced", 0}};
    if (unchanged) return result.dump();
    state_->checkpoint();
    instance->set_transformation(Geometry::Transformation(new_matrix));
    object->invalidate_bounding_box();
    if (const int plate = d.plates.empty() ? -1 : plate_of_instance(d.plates, oi, ii); plate >= 0)
        invalidate_plate_artifacts(*d.plates[plate]);
    state_->changed();
    return result.dump();
}

// Layer markers: pause, filament change, custom G-code and template at a
// layer's print_z, per plate (desktop IMSlider add_code / delete_tick).
std::string DocumentSession::set_custom_gcode(int plate, double z, const std::string& type, int filament,
                                              const std::string& gcode, bool replace) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const int index = marker_plate(d, plate);
    if (!std::isfinite(z) || z <= 0 || z > 10000) throw std::invalid_argument("Layer height must be a positive number");
    const auto kind = marker_type_from_wire(type);
    if (const auto reason = marker_block_reason(d, index, kind)) throw std::runtime_error(*reason);
    const auto count = marker_filament_count(d.config);
    std::string text;
    if (kind == CustomGCode::ToolChange && (filament < 1 || std::size_t(filament) > count))
        throw std::invalid_argument("Choose one of the project's filaments");
    if (kind == CustomGCode::Custom) {
        text = gcode;
        while (!text.empty() && std::isspace(static_cast<unsigned char>(text.back()))) text.pop_back();
        if (text.empty() || text.find_first_not_of(" \t\r\n") == std::string::npos) throw std::invalid_argument("Custom G-code is empty");
        if (text.size() > 65536) throw std::invalid_argument("Custom G-code is too long (64 KB maximum)");
        if (text.find('\0') != std::string::npos) throw std::invalid_argument("Custom G-code can't contain a NUL character");
    }
    const auto stored = d.model->plates_custom_gcodes.find(index);
    auto info = stored == d.model->plates_custom_gcodes.end() ? CustomGCode::Info{} : stored->second;
    auto existing = std::find_if(info.gcodes.begin(), info.gcodes.end(), [&](const CustomGCode::Item& item) { return std::abs(item.print_z - z) < 1e-4; });
    std::string color;
    if (kind == CustomGCode::ToolChange)
        if (const auto* colours = d.config.option<ConfigOptionStrings>("filament_colour"); colours && std::size_t(filament) <= colours->values.size())
            color = colours->values[std::size_t(filament - 1)];
    if (existing != info.gcodes.end()) {
        const bool switch_filament = kind == CustomGCode::ToolChange && existing->type == CustomGCode::ToolChange;
        const bool edit_text = kind == CustomGCode::Custom && existing->type == CustomGCode::Custom && replace;
        if (!switch_filament && !edit_text)
            throw std::runtime_error("Layer already has a " + marker_wire_type(existing->type) + " marker. Delete it first.");
        if (switch_filament) { existing->extruder = filament; existing->color = color; }
        else existing->extra = text;
    } else {
        int extruder = filament;
        if (kind != CustomGCode::ToolChange) {
            const auto used = marker_plate_filaments(d, index);
            extruder = used.size() == 1 ? *used.begin() : 1;
        }
        info.gcodes.push_back({z, kind, extruder, color, kind == CustomGCode::Custom ? text : std::string()});
        std::sort(info.gcodes.begin(), info.gcodes.end());
    }
    info.mode = count == 1 ? CustomGCode::SingleExtruder : CustomGCode::MultiAsSingle;
    state_->checkpoint();
    d.model->plates_custom_gcodes.insert_or_assign(index, std::move(info));
    if (!d.plates.empty()) invalidate_plate_artifacts(*d.plates[std::size_t(index)]);
    state_->changed();
    return marker_plate_json(d, index).dump();
}

bool DocumentSession::delete_custom_gcode(int plate, double z, const std::string& type) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const int index = marker_plate(d, plate);
    const auto found = d.model->plates_custom_gcodes.find(index);
    if (found == d.model->plates_custom_gcodes.end()) return false;
    const std::optional<CustomGCode::Type> kind = type.empty() ? std::nullopt : std::optional(marker_type_from_wire(type));
    auto& gcodes = found->second.gcodes;
    const auto match = [&](const CustomGCode::Item& item) { return std::abs(item.print_z - z) < 1e-4 && (!kind || item.type == *kind); };
    if (std::none_of(gcodes.begin(), gcodes.end(), match)) return false;
    state_->checkpoint();
    auto& live = d.model->plates_custom_gcodes[index].gcodes;
    live.erase(std::remove_if(live.begin(), live.end(), match), live.end());
    if (live.empty()) d.model->plates_custom_gcodes.erase(index);
    if (!d.plates.empty()) invalidate_plate_artifacts(*d.plates[std::size_t(index)]);
    state_->changed();
    return true;
}

bool DocumentSession::clear_custom_gcode(int plate, std::optional<double> above_z) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const int index = marker_plate(d, plate);
    const auto found = d.model->plates_custom_gcodes.find(index);
    if (found == d.model->plates_custom_gcodes.end()) return false;
    const auto match = [&](const CustomGCode::Item& item) { return !above_z || item.print_z > *above_z + 1e-4; };
    if (std::none_of(found->second.gcodes.begin(), found->second.gcodes.end(), match)) return false;
    state_->checkpoint();
    auto& live = d.model->plates_custom_gcodes[index].gcodes;
    live.erase(std::remove_if(live.begin(), live.end(), match), live.end());
    if (live.empty()) d.model->plates_custom_gcodes.erase(index);
    if (!d.plates.empty()) invalidate_plate_artifacts(*d.plates[std::size_t(index)]);
    state_->changed();
    return true;
}

std::string DocumentSession::custom_gcode_json() const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& d = *state_->document;
    json plates = json::array();
    const std::size_t count = std::max<std::size_t>(1, d.plates.size());
    for (std::size_t p = 0; p < count; ++p) {
        auto row = marker_plate_json(d, int(p));
        const auto any = marker_block_reason(d, int(p), CustomGCode::PausePrint);
        const auto change = marker_block_reason(d, int(p), CustomGCode::ToolChange);
        row["blocked"] = {{"any", any ? json(*any) : json(nullptr)}, {"filament_change", change ? json(*change) : json(nullptr)}};
        json filaments = json::array();
        for (int filament : marker_plate_filaments(d, int(p))) filaments.push_back(filament);
        row["plate_filaments"] = filaments;
        plates.push_back(std::move(row));
    }
    return json{{"plates", plates}}.dump();
}

namespace {
// One nozzle's auto-calculated flushing volumes from each filament to each
// other one, row-major (libslic3r FlushVolCalculator with Bambu's data files).
// The minimum per filament is desktop's get_min_flush_volumes: the nozzle's
// volume, less a long retraction on cut when the printer and the filament use
// one. `support` applies the WipingDialog's support-filament rules; desktop's
// flow dynamics calibration (CalibUtils) computes its matrix without them.
std::vector<int> suggested_flush_volumes(const DynamicPrintConfig& config, std::size_t nozzle, const std::vector<std::string>& ids,
                                         const std::vector<std::string>& colours, const std::vector<bool>* support,
                                         std::vector<int>* minimum_out) {
    const std::size_t filaments = colours.size();
    const auto* volume = config.option<ConfigOptionFloatsNullable>("nozzle_volume");
    const double nozzle_volume = volume && nozzle < volume->size() ? volume->get_at(nozzle) : 0.0;
    const int level = config.has("enable_long_retraction_when_cut") ? config.option("enable_long_retraction_when_cut")->getInt() : 0;
    const auto* machine_on = config.option<ConfigOptionBoolsNullable>("long_retractions_when_cut");
    const bool machine_active = machine_on && nozzle < machine_on->size() && machine_on->get_at(nozzle);
    const auto* machine_length = config.option<ConfigOptionFloatsNullable>("retraction_distances_when_cut");
    const auto* filament_on = config.option<ConfigOptionBoolsNullable>("filament_long_retractions_when_cut");
    const auto* filament_length = config.option<ConfigOptionFloatsNullable>("filament_retraction_distances_when_cut");
    std::vector<int> minimum(filaments);
    for (std::size_t f = 0; f < filaments; ++f) {
        double retract = level && machine_active && machine_length && nozzle < machine_length->size() ? machine_length->get_at(nozzle) : 0.0;
        const bool filament_active = filament_on && f < filament_on->size() && filament_on->get_at(f);
        if (!filament_active) retract = 0;
        else if (level == 2 && filament_length && f < filament_length->size() && !std::isnan(filament_length->get_at(f)))
            retract = filament_length->get_at(f);
        minimum[f] = int(nozzle_volume - PI * 1.75 * 1.75 / 4 * retract);
    }
    const auto* datasets = config.option<ConfigOptionIntsNullable>("nozzle_flush_dataset");
    const int dataset = datasets && datasets->size() ? datasets->get_at(std::min(nozzle, datasets->size() - 1)) : 0;
    const auto supports = [&](std::size_t f) { return support && f < support->size() && (*support)[f]; };
    std::vector<int> suggested;
    for (std::size_t from = 0; from < filaments; ++from) for (std::size_t to = 0; to < filaments; ++to) {
        int value = 0;
        if (from != to) {
            if (supports(to)) value = g_flush_volume_to_support;
            else {
                const auto rgb = [&](const std::string& text) {
                    unsigned int r = 255, g = 255, b = 255;
                    if (text.size() >= 7 && text[0] == '#') std::sscanf(text.c_str() + 1, "%02x%02x%02x", &r, &g, &b);
                    return std::array<unsigned char, 3>{(unsigned char)r, (unsigned char)g, (unsigned char)b};
                };
                const auto a = rgb(colours[from]), b = rgb(colours[to]);
                FlushVolCalculator calculator(minimum[from], g_max_flush_volume, dataset);
                value = calculator.calc_flush_vol(from < ids.size() ? ids[from] : std::string(), to < ids.size() ? ids[to] : std::string(),
                                                  255, a[0], a[1], a[2], 255, b[0], b[1], b[2]);
                if (supports(from)) value = std::max(g_min_flush_volume_from_support, value);
            }
        }
        suggested.push_back(value);
    }
    if (minimum_out) *minimum_out = std::move(minimum);
    return suggested;
}
} // namespace

// The flushing-volume table (desktop WipingDialog): the project's matrix and
// multipliers per nozzle, plus the auto-calculated values from the filaments'
// colours and IDs (libslic3r FlushVolCalculator with Bambu's data files).
std::string DocumentSession::flush_matrix_json() const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& document = *state_->document;
    const auto config = expanded_variant_authoring(document.config)
        ? imported_working_view(document, state_->resources).config
        : active_config(document.config, document.plates.empty() ? nullptr : &document.plates[active_index(document)]->config);
    const auto* colours = config.option<ConfigOptionStrings>("filament_colour");
    const std::size_t filaments = colours ? colours->values.size() : 0;
    const auto* diameters = config.option<ConfigOptionFloats>("nozzle_diameter");
    const std::size_t nozzles = std::max<std::size_t>(1, diameters ? diameters->values.size() : 1);
    const auto strings = [&](const char* key) {
        std::vector<std::string> values(filaments);
        if (const auto* option = config.option<ConfigOptionStrings>(key))
            for (std::size_t i = 0; i < filaments && i < option->values.size(); ++i) values[i] = option->values[i];
        return values;
    };
    const auto ids = strings("filament_ids"), types = strings("filament_type");
    std::vector<bool> support(filaments, false);
    if (const auto* option = config.option<ConfigOptionBools>("filament_is_support"))
        for (std::size_t i = 0; i < filaments && i < option->values.size(); ++i) support[i] = option->values[i];
    std::vector<double> stored, multipliers;
    if (const auto* option = config.option<ConfigOptionFloats>("flush_volumes_matrix")) stored = option->values;
    const auto* mode = config.option<ConfigOptionEnum<PrimeVolumeMode>>("prime_volume_mode");
    const auto multiplier_key = mode && mode->value == pvmFast ? "flush_multiplier_fast" : "flush_multiplier";
    if (const auto* option = config.option<ConfigOptionFloats>(multiplier_key)) multipliers = option->values;
    multipliers.resize(nozzles, multipliers.empty() ? 1.0 : multipliers.back());
    const std::size_t plane = filaments * filaments;
    json matrices = json::array(), automatic = json::array(), minimums = json::array();
    for (std::size_t nozzle = 0; nozzle < nozzles; ++nozzle) {
        json values = json::array();
        for (std::size_t cell = 0; cell < plane; ++cell)
            values.push_back(nozzle * plane + cell < stored.size() ? stored[nozzle * plane + cell] : 0.0);
        matrices.push_back(values);
        std::vector<int> minimum;
        automatic.push_back(suggested_flush_volumes(config, nozzle, ids, colours ? colours->values : std::vector<std::string>(), &support, &minimum));
        minimums.push_back(minimum);
    }
    json labels = json::array();
    for (std::size_t nozzle = 0; nozzle < nozzles; ++nozzle)
        labels.push_back(nozzles == 2 ? (nozzle == 0 ? "Left nozzle" : "Right nozzle") : nozzles == 1 ? "Nozzle" : "Nozzle " + std::to_string(nozzle + 1));
    return json{{"nozzles", nozzles}, {"nozzle_labels", labels}, {"filaments", filaments},
                {"colors", colours ? colours->values : std::vector<std::string>{}}, {"types", types}, {"support", support},
                {"matrices", matrices}, {"multipliers", multipliers}, {"auto", automatic}, {"min_volumes", minimums},
                {"multiplier_key", multiplier_key},
                // The larger manual ceiling also requires a live firmware
                // capability check in the editor. Auto remains at 900.
                {"max_volume", g_max_flush_volume}, {"manual_max_volume", 2000}}.dump();
}

std::string DocumentSession::duplicate(const std::string& oid, const std::string& iid,
                                       const std::array<double, 3>& translation) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for (double value : translation)
        if (!std::isfinite(value)) throw std::invalid_argument("Duplicate translation must contain finite millimeter values");
    auto& d = *state_->document;
    const auto& model = *d.model;
    std::size_t object_index = model.objects.size(), instance_index = 0;
    for (std::size_t o = 0; o < model.objects.size(); ++o)
        if (identifier(model.objects[o]->id()) == oid)
            for (std::size_t i = 0; i < model.objects[o]->instances.size(); ++i)
                if (identifier(model.objects[o]->instances[i]->id()) == iid) { object_index = o; instance_index = i; }
    if (object_index == model.objects.size()) throw std::runtime_error("Object/instance ID is no longer present; select the model again");
    const auto* source_object = model.objects[object_index];
    const auto* source_instance = source_object->instances[instance_index];
    require_structurally_editable(model, *source_object, "Duplicate");
    require_unlinked_assembly_parts(*source_object, "Duplicate");
    if (!model.materials.empty())
        throw std::runtime_error("Duplicate is not yet available for legacy material records; this project needs desktop Studio for faithful editing");

    std::set<std::pair<int, int>> members;
    std::set<int> plate_indices;
    std::size_t target_plate = d.plates.size();
    for (std::size_t p = 0; p < d.plates.size(); ++p) {
        const auto* plate = d.plates[p];
        if (!plate || plate->plate_index < 0 || !plate_indices.insert(plate->plate_index).second)
            throw std::runtime_error("Duplicate needs unambiguous plate identities; repair this project's plates in desktop Studio");
        for (const auto& member : plate->objects_and_instances) {
            if (member.first < 0 || std::size_t(member.first) >= model.objects.size() || member.second < 0 ||
                std::size_t(member.second) >= model.objects[member.first]->instances.size() || !members.insert(member).second)
                throw std::runtime_error("Duplicate needs unambiguous object/instance plate membership; repair this project's plates in desktop Studio");
            if (std::size_t(member.first) == object_index && std::size_t(member.second) == instance_index) target_plate = p;
        }
    }
    std::size_t instance_count = 0;
    for (const auto* object : model.objects) instance_count += object->instances.size();
    if (members.size() != instance_count || target_plate == d.plates.size())
        throw std::runtime_error("Duplicate needs a plate assignment for every instance; repair this project's plate membership in desktop Studio");
    if (d.plates[target_plate]->locked)
        throw std::runtime_error("The selected plate is locked; unlock it in desktop Studio before duplicating a model");
    const Vec3d offset = source_instance->get_offset() + Vec3d(translation[0], translation[1], translation[2]);
    if (!offset.allFinite()) throw std::invalid_argument("Duplicate translation overflows the selected instance's position");

    // Stage all allocation, clone, metadata and validation work. The original
    // Model and plate membership remain untouched until the no-throw swaps.
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto* duplicated = staged_model->add_object(*staged_model->objects[object_index]);
    // add_object supplies a default extruder if absent. Preserve the exact
    // source config instead; assign_config retains the new config identity.
    duplicated->config.assign_config(source_object->config);
    for (std::size_t i = duplicated->instances.size(); i-- > 0;)
        if (i != instance_index) duplicated->delete_instance(i);
    auto* duplicated_instance = duplicated->instances.front();
    duplicated_instance->loaded_id = 0;
    duplicated_instance->use_loaded_id_for_label = false;
    // Keep the authored standalone assembly view independent from the
    // duplicate's new print-bed position. Model::add_object cloned both.
    duplicated_instance->set_offset(offset);
    for (auto* volume : duplicated->volumes) {
        if (volume->is_model_part()) volume->ensure_part_guid(true);
    }
    duplicated->invalidate_bounding_box();
    const auto box = duplicated->bounding_box();
    if (!box.min.allFinite() || !box.max.allFinite()) throw std::invalid_argument("Duplicate translation produces non-finite model bounds");
    auto* plate = staged_plates[target_plate];
    plate->objects_and_instances.emplace_back(int(staged_model->objects.size() - 1), 0);
    invalidate_plate_artifacts(*plate); // Imported indices, images and slice data are no longer current.
    validate_model(*staged_model);
    const auto result = json{{"object_id", identifier(duplicated->id())}, {"instance_id", identifier(duplicated_instance->id())},
                             {"source_object_id", oid}, {"source_instance_id", iid}}.dump();
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return result;
}

std::string DocumentSession::delete_instance(const std::string& oid, const std::string& iid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    const auto* source = d.model->objects[object_index];
    require_structurally_editable(*d.model, *source, "Delete");
    require_plate_membership(d, "Delete");
    // The last object can go too (desktop's Delete all); Undo brings it back.
    const bool whole_object = source->instances.size() == 1;
    for (const auto* plate : d.plates)
        for (const auto& member : plate->objects_and_instances)
            if (std::size_t(member.first) == object_index && std::size_t(member.second) == instance_index && plate->locked)
                throw std::runtime_error("The object's plate is locked; unlock it in desktop Studio before deleting");

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    if (whole_object) staged_model->delete_object(object_index);
    else staged_model->objects[object_index]->delete_instance(instance_index);
    for (auto* plate : staged_plates) {
        std::vector<std::pair<int, int>> kept;
        bool touched = false;
        for (auto member : plate->objects_and_instances) {
            if (std::size_t(member.first) == object_index && (whole_object || std::size_t(member.second) == instance_index)) {
                touched = true; continue;
            }
            if (whole_object && std::size_t(member.first) > object_index) { --member.first; touched = true; }
            if (!whole_object && std::size_t(member.first) == object_index && std::size_t(member.second) > instance_index) {
                --member.second; touched = true;
            }
            kept.push_back(member);
        }
        plate->objects_and_instances = std::move(kept);
        if (touched) invalidate_plate_artifacts(*plate);
    }
    // An empty project is fine after a delete (desktop's Delete all).
    if (!staged_model->objects.empty()) validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"deleted_object", whole_object}}.dump();
}

std::string DocumentSession::reorder_object(const std::string& oid, int to) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto from = find_object(*d.model, oid);
    const auto count = d.model->objects.size();
    if (to < 0 || std::size_t(to) >= count) throw std::invalid_argument("Choose a position in the object list");
    if (std::size_t(to) == from) return json{{"moved", false}, {"from", from}, {"to", to}}.dump();
    require_plate_membership(d, "Changing the print order");
    require_unlocked_plates(d, from, "changing its print order");

    // ObjectList::OnDrop "Object order changed": the object steps through its
    // neighbours to the new position; every other object keeps its relative order.
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto& objects = staged_model->objects;
    auto* moved = objects[from];
    objects.erase(objects.begin() + std::ptrdiff_t(from));
    objects.insert(objects.begin() + to, moved);
    const auto low = std::min(from, std::size_t(to)), high = std::max(from, std::size_t(to));
    const auto new_index = [&](std::size_t old) -> std::size_t {
        if (old == from) return std::size_t(to);
        if (old < low || old > high) return old;
        return from < std::size_t(to) ? old - 1 : old + 1;
    };
    for (auto* plate : staged_plates) {
        bool touched = false;
        for (auto& member : plate->objects_and_instances) {
            const auto next = new_index(std::size_t(member.first));
            if (next != std::size_t(member.first)) { member.first = int(next); touched = true; }
        }
        // Object positions are part of what a plate was sliced and packaged from.
        if (touched) invalidate_plate_artifacts(*plate);
    }
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"moved", true}, {"from", from}, {"to", to}}.dump();
}

std::string DocumentSession::add_primitive(const std::string& kind, double size) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(size) || size < 1 || size > 300) throw std::invalid_argument("Shape size must be between 1 and 300 mm");
    auto& d = *state_->document;
    validate_append_destination(d);
    indexed_triangle_set mesh;
    std::string name;
    if (kind == "cube") { mesh = its_make_cube(size, size, size); name = "Cube"; }
    else if (kind == "cylinder") { mesh = its_make_cylinder(size / 2, size, 2 * PI / 120); name = "Cylinder"; }
    else if (kind == "sphere") { mesh = its_make_sphere(size / 2, 2 * PI / 120); name = "Sphere"; }
    else if (kind == "cone") { mesh = its_make_cone(size / 2, size, 2 * PI / 120); name = "Cone"; }
    else throw std::invalid_argument("Unknown shape: " + kind);

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto* object = staged_model->add_object();
    object->name = name;
    auto* volume = object->add_volume(TriangleMesh(std::move(mesh)));
    volume->name = name;
    volume->ensure_part_guid(true);
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    auto* instance = object->add_instance();
    object->center_around_origin(false);
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    const auto box = object->bounding_box();
    // Desktop adds primitives at the centre of the current plate, or the
    // nearest free spot to it.
    const auto destination = active_index(d);
    Vec2d origin = Vec2d::Zero();
    if (d.plates.size() > 1) origin = plates::origin(plate_grid(d.config, d.plates.size()), int(destination));
    const ModelObjectPtrs others(staged_model->objects.begin(), staged_model->objects.end() - 1);
    const Vec2d center = nearest_empty_cell(others, d.config, origin, bed_center(d.config) + origin,
                                            Vec2d(box.size().x(), box.size().y()));
    instance->set_offset(instance->get_offset() + Vec3d(center.x() - box.center().x(), center.y() - box.center().y(), 0));
    object->invalidate_bounding_box();
    if (staged_plates.empty()) {
        auto plate = std::make_unique<PlateData>(); plate->plate_index = 0; plate->plate_name = "Plate 1";
        staged_plates.push_back(plate.get()); plate.release();
    }
    auto* target = staged_plates[std::min(destination, staged_plates.size() - 1)];
    target->objects_and_instances.emplace_back(int(staged_model->objects.size() - 1), 0);
    invalidate_plate_artifacts(*target);
    validate_model(*staged_model);
    const auto result = json{{"object_id", identifier(object->id())}, {"instance_id", identifier(instance->id())}}.dump();
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return result;
}

std::string DocumentSession::arrange(double spacing, int plate, bool rotate, bool multi_material, bool align_y,
                                     bool adaptive_plate_packing) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(spacing) || spacing < 0 || spacing > 100) throw std::invalid_argument("Arrange spacing must be between 0 and 100 mm");
    if (plate < -2) throw std::invalid_argument("Choose a plate to arrange");
    auto& d = *state_->document;
    require_plate_membership(d, "Arrange");
    const auto* area = d.config.option<ConfigOptionPoints>("printable_area");
    if (!area || area->values.size() < 3) throw std::runtime_error("The printer's bed shape is missing; choose a printer first");

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    ensure_plate(staged_plates, *staged_model);
    const auto old_count = staged_plates.size();
    const auto old_grid = plate_grid(d.config, old_count);
    struct Item { std::size_t object, instance, plate; };
    std::vector<Item> members;
    std::vector<std::size_t> targets; // plates whose instances are arranged
    json skipped = json::array();
    if (plate == -2) {
        // Arrange-all skips locked plates and, like ArrangeJob prepare_all,
        // plates whose own print sequence differs from the global one.
        const auto global_sequence = d.config.has("print_sequence") ? d.config.option("print_sequence")->getInt() : 0;
        for (std::size_t p = 0; p < old_count; ++p) {
            if (staged_plates[p]->locked) continue;
            if (const auto* own = staged_plates[p]->config.option("print_sequence"); own && own->getInt() != global_sequence) {
                skipped.push_back(p + 1); continue;
            }
            targets.push_back(p);
        }
        if (targets.empty()) throw std::runtime_error("All plates are locked or use their own print sequence. Arrange those plates individually.");
    } else {
        const auto index = plate == -1 ? std::min(active_index(d), old_count - 1) : plate_argument(staged_plates, plate);
        // GUI/Jobs/ArrangeJob.cpp:205-209
        if (staged_plates[index]->locked) throw std::runtime_error("This plate is locked. We can not do auto-arrange on this plate.");
        targets.push_back(index);
    }
    for (const auto p : targets)
        for (const auto& member : staged_plates[p]->objects_and_instances) members.push_back({std::size_t(member.first), std::size_t(member.second), p});
    if (members.empty()) return json{{"arranged", 0}, {"skipped_plates", skipped}}.dump();
    const auto has_plate_commands = [&](std::size_t p) {
        const auto found = staged_model->plates_custom_gcodes.find(int(p));
        return found != staged_model->plates_custom_gcodes.end() && !found->second.gcodes.empty();
    };

    // A plate's overrides and commands belong to its print context. When
    // contexts differ, arrange each source plate with its own settings.
    bool keep_source_plates = false;
    if (plate == -2 && targets.size() > 1) {
        const auto& first_config = staged_plates[targets.front()]->config;
        keep_source_plates = std::any_of(targets.begin(), targets.end(), [&](std::size_t p) {
            return staged_plates[p]->config != first_config || has_plate_commands(p);
        });
        const auto settings = active_config(d.config, &first_config);
        if (!keep_source_plates && settings.opt_bool("enable_prime_tower")) {
            // Print::validate requires matching layer grids when a prime
            // tower is needed. Keep distinct source groups, including ones
            // with an authored variable layer profile, before packing.
            std::optional<std::array<double, 3>> first_grid;
            std::optional<std::size_t> first_plate;
            bool custom_layers = false;
            bool different_grid = false;
            bool multiple_source_plates = false;
            for (const auto& member : members) {
                const auto* object = staged_model->objects[member.object];
                if (!object->printable || !object->instances[member.instance]->printable) continue;
                if (!first_plate) first_plate = member.plate;
                multiple_source_plates |= *first_plate != member.plate;
                custom_layers |= object->has_custom_layering();
                const auto effective = [&](const char* key) {
                    const auto* value = object->config.option(key);
                    if (!value) value = settings.option(key);
                    if (!value) return 0.;
                    return value->type() == coInt ? double(value->getInt()) : value->getFloat();
                };
                const std::array<double, 3> grid{effective("layer_height"), effective("initial_layer_print_height"), effective("raft_layers")};
                if (!first_grid) first_grid = grid;
                for (std::size_t i = 0; i < grid.size(); ++i)
                    different_grid |= std::abs(grid[i] - (*first_grid)[i]) > EPSILON;
            }
            keep_source_plates = multiple_source_plates && (different_grid || custom_layers);
        }
    }

    struct Placement {
        ModelInstance* instance;
        std::size_t plate;
        Vec2crd translation;
        double rotation;
    };
    std::vector<Placement> placements;
    std::vector<std::pair<std::size_t, arrangement::ArrangePolygon>> arranged_towers;
    auto from = plate_origins(old_grid, old_count);
    std::optional<double> adaptive_spacing;
    auto arrange_group = [&](const std::vector<std::size_t>& targets, const std::vector<Item>& members) {
        if (members.empty()) return;
        // The plate's effective sequence decides by-object clearance spacing
        // (ArrangeJob init_arrange_params uses the plate's real print sequence).
        const auto settings = active_config(d.config, &staged_plates[targets.front()]->config);
        ModelInstancePtrs instances;
        arrangement::ArrangePolygons items;
        for (const auto& member : members) {
            auto* object = staged_model->objects[member.object];
            auto* instance = object->instances[member.instance];
            auto polygon = get_instance_arrange_poly(instance, settings);
            if (polygon.poly.contour.size() < 3)
                throw std::runtime_error("Arrange needs a printable footprint for \"" + object->name + "\".");
            // get_instance_arrange_poly: height decides by-object clearance spacing.
            polygon.height = object->instance_convex_hull_bounding_box(member.instance).size().z();
            polygon.name = object->name;
            // Arrange in plate-local coordinates; the result is placed back on a plate.
            const auto origin = plates::origin(old_grid, int(member.plate));
            polygon.translation -= Vec2crd(scaled(origin.x()), scaled(origin.y()));
            polygon.bed_idx = 0;
            items.push_back(std::move(polygon)); instances.push_back(instance);
        }
        // The desktop ArrangeJob's setup: skirt/brim-aware bed shrink and per-item
        // spacing inflation, then nesting on the shrunk plate.
        // init_arrange_params (GUI/Jobs/ArrangeJob.cpp:1195-1234): printer
        // clearances, and a plate whose own print sequence differs from the
        // global one arranges with automatic distance.
        arrangement::ArrangeParams params;
        params.progressind = [](unsigned, std::string) {};
        params.stopcondition = [this] { return state_->cancel_requested.load(); };
        const auto float_option = [&](const char* key, float fallback) {
            const auto* option = settings.option(key); return option ? float(option->getFloat()) : fallback;
        };
        params.clearance_height_to_rod = float_option("extruder_clearance_height_to_rod", 0);
        params.clearance_height_to_lid = float_option("extruder_clearance_height_to_lid", 0);
        params.cleareance_radius = float_option("extruder_clearance_max_radius", 0);
        params.printable_height = float_option("printable_height", 256);
        params.nozzle_height = float_option("nozzle_height", 0);
        if (const auto* center = settings.option<ConfigOptionPoint>("best_object_pos")) params.align_center = center->value;
        const int global_sequence = d.config.has("print_sequence") ? d.config.option("print_sequence")->getInt() : int(PrintSequence::ByLayer);
        const int arranged_sequence = settings.has("print_sequence") ? settings.option("print_sequence")->getInt() : global_sequence;
        params.is_seq_print = arranged_sequence == int(PrintSequence::ByObject);
        params.min_obj_distance = arranged_sequence != global_sequence ? 0 : scaled(spacing);
        if (params.is_seq_print) { params.bed_shrink_x = BED_SHRINK_SEQ_PRINT; params.bed_shrink_y = BED_SHRINK_SEQ_PRINT; }
        // Desktop "Auto rotate for arrangement" (ArrangeDialog enable_rotation).
        params.allow_rotations = rotate;
        // Desktop "Allow multiple materials on same plate" spreads objects over
        // plates, so it only applies to arrange-all; one plate keeps its objects.
        params.allow_multi_materials_on_same_plate = plate != -2 || multi_material;
        // Desktop "Align to Y axis" is off while auto rotate is on (GLCanvas3D arrange menu).
        params.align_to_y_axis = align_y && !rotate;
        params.parallel = false;
        arrangement::update_arrange_params(params, settings, items);
        const auto inflate_for_printing = [&](arrangement::ArrangePolygons& polygons, arrangement::ArrangeParams& arrangement_params) {
            arrangement::update_selected_items_inflation(polygons, settings, arrangement_params);
            // The requested gap is a minimum. The ordinary desktop nesting API
            // replaces support clearance with half that gap when it is explicit.
            for (auto& polygon : polygons) {
                const double expansion = polygon.has_tree_support ? polygon.brim_width / 2. : polygon.brim_width;
                polygon.inflation = std::max(polygon.inflation, scaled<coord_t>(expansion));
            }
        };
        // Keep the ordinary skirt/bed clearance for a single supported item if
        // the conservative inter-object support envelopes cannot share a bed.
        const auto single_params = params;
        const Points single_bed = arrangement::get_shrink_bedpts(settings, single_params);
        inflate_for_printing(items, params);
        const Points bed = arrangement::get_shrink_bedpts(settings, params);
        // ArrangeJob::prepare_wipe_tower: each target bed's prime tower (at the
        // slot the slicer will use) is a fixed obstacle, unless printing by object.
        arrangement::ArrangePolygons towers;
        const auto* mixed = settings.option<ConfigOptionBools>("filament_is_mixed");
        const bool has_mixes = mixed && has_any_mixed_filament(mixed->values);
        if (settings.has("enable_prime_tower") && settings.option("enable_prime_tower")->getBool() && !params.is_seq_print) {
            std::set<int> filaments;
            double tallest = 0;
            for (std::size_t i = 0; i < items.size(); ++i) {
                for (const auto& entry : items[i].extrude_id_filament_types) filaments.insert(entry.first);
                if (has_mixes) include_tower_assignments(staged_model->objects[members[i].object], settings, filaments);
                tallest = std::max(tallest, items[i].height);
            }
            for (const auto slot : targets) include_layer_filaments(*staged_model, slot, filaments);
            if (!expand_tower_filaments(settings, filaments)) throw std::runtime_error("Invalid mixed filament for prime tower");
            const auto size = estimate_wipe_tower_size(settings, int(filaments.size()), tallest);
            const auto model_id = state_->catalog().printer_model_id(settings);
            if (size.x() > EPSILON && size.y() > EPSILON) {
                const auto* brim_option = settings.option("prime_tower_brim_width");
                double brim = brim_option ? brim_option->getFloat() : 0;
                if (brim < 0) brim = WipeTower::get_auto_brim_by_height(float(tallest));
                // wipe_tower_nest_footprint: the wall box grown twice by the brim.
                const double grow = 2 * std::max(0., brim);
                const Polygon footprint({{scaled(-grow), scaled(-grow)}, {scaled(size.x() + grow), scaled(-grow)},
                                         {scaled(size.x() + grow), scaled(size.y() + grow)}, {scaled(-grow), scaled(size.y() + grow)}});
                for (int bin = 0; bin < plates::max_count; ++bin) {
                    const std::size_t slot = std::size_t(bin) < targets.size() ? targets[bin] : staged_plates.size() + std::size_t(bin) - targets.size();
                    arrangement::ArrangePolygon tower;
                    tower.poly.contour = footprint;
                    const auto at = place_prime_tower(settings, slot, size, tallest, model_id).position;
                    tower.translation = Vec2crd(scaled(at.x()), scaled(at.y()));
                    tower.bed_idx = bin; tower.is_virt_object = true; tower.is_wipe_tower = true; tower.name = "WipeTower";
                    towers.push_back(std::move(tower));
                }
            }
        }
        arrangement::ArrangePolygons excluded;
        const auto add_exclusion = [&](const Pointfs& points) {
            if (points.size() < 3) return;
            arrangement::ArrangePolygon obstacle;
            obstacle.poly.contour = Polygon::new_scale(points);
            obstacle.poly.contour.make_counter_clockwise();
            obstacle.is_virt_object = true;
            obstacle.height = 1;
            obstacle.name = "Printer exclusion";
            for (int bin = 0; bin < plates::max_count; ++bin) {
                obstacle.bed_idx = bin;
                excluded.push_back(obstacle);
            }
        };
        if (const auto* zones = settings.option<ConfigOptionPoints>("bed_exclude_area")) {
            const auto& points = zones->values;
            for (std::size_t i = 0; i + 4 <= points.size(); i += 4)
                add_exclusion(Pointfs(points.begin() + i, points.begin() + i + 4));
        }
        if (settings.has("enable_wrapping_detection") && settings.opt_bool("enable_wrapping_detection"))
            if (const auto* area = settings.option<ConfigOptionPoints>("wrapping_exclude_area"))
                add_exclusion(area->values);
        arrangement::update_unselected_items_inflation(excluded, settings, params);
        auto obstacles = excluded;
        obstacles.insert(obstacles.end(), towers.begin(), towers.end());
        const bool try_adaptive_packing = adaptive_plate_packing && plate != -2 && !align_y &&
            !params.is_seq_print && arranged_sequence == global_sequence;
        const auto original_items = try_adaptive_packing ? items : arrangement::ArrangePolygons{};
        const auto fits_one_plate = [](const arrangement::ArrangePolygons& placed) {
            return std::all_of(placed.begin(), placed.end(), [](const auto& item) { return item.bed_idx == 0; });
        };
        arrangement::arrange(items, obstacles, bed, params);
        if (state_->cancel_requested.load()) throw CanceledException();
        if (try_adaptive_packing && !fits_one_plate(items)) {
            // Retry with the supported tighter gaps only in automatic mode.
            // Every attempt starts with the same footprints and fixed obstacles.
            const std::array<double, 3> gaps{spacing, 4., 2.};
            for (std::size_t i = 0; i < gaps.size(); ++i) {
                const double gap = gaps[i];
                if ((i && gap >= spacing) || (!i && rotate)) continue;
                auto candidates = original_items;
                auto retry = params;
                retry.allow_rotations = true;
                retry.min_obj_distance = scaled(gap);
                inflate_for_printing(candidates, retry);
                arrangement::arrange(candidates, obstacles, bed, retry);
                if (state_->cancel_requested.load()) throw CanceledException();
                if (fits_one_plate(candidates)) {
                    items = std::move(candidates);
                    adaptive_spacing = gap;
                    break;
                }
            }
        }
        const int tower_bins = std::accumulate(items.begin(), items.end(), 0, [](int count, const auto& item) {
            return std::max(count, item.bed_idx + 1);
        });
        if (plate == -2 && !towers.empty() && !wipe_tower_required_for_single_filament(settings)) {
            // Desktop's ArrangeJob retries single-filament items squeezed out by
            // the prime-tower reservation, grouping them on separate fresh beds.
            std::map<int, std::vector<std::size_t>> by_filament;
            for (std::size_t i = 0; i < items.size(); ++i) {
                const auto& item = items[i];
                if (item.bed_idx < 0 && item.extrude_id_filament_types.size() == 1) {
                    const int id = item.extrude_id_filament_types.begin()->first;
                    if (has_mixes) {
                        std::set<int> used{id};
                        include_tower_assignments(staged_model->objects[members[i].object], settings, used);
                        include_layer_filaments(*staged_model, members[i].plate, used);
                        if (used.size() != 1 || mixed_tower_slot(mixed, id)) continue;
                    }
                    by_filament[id].push_back(i);
                }
            }
            int first_free_bin = tower_bins;
            for (const auto& entry : by_filament) {
                const auto& indices = entry.second;
                arrangement::ArrangePolygons group;
                group.reserve(indices.size());
                for (const auto index : indices) {
                    group.push_back(items[index]);
                    group.back().bed_idx = 0;
                }
                arrangement::arrange(group, excluded, bed, params);
                if (state_->cancel_requested.load()) throw CanceledException();
                int next_free_bin = first_free_bin;
                for (std::size_t i = 0; i < indices.size(); ++i) {
                    auto& result = group[i];
                    if (result.bed_idx < 0) continue;
                    result.bed_idx += first_free_bin;
                    next_free_bin = std::max(next_free_bin, result.bed_idx + 1);
                    items[indices[i]] = std::move(result);
                }
                first_free_bin = next_free_bin;
            }
        }
        if (plate == -2 || members.size() == 1) {
            int next_bin = 0;
            for (const auto& item : items) next_bin = std::max(next_bin, item.bed_idx + 1);
            for (auto& item : items) {
                if (item.bed_idx >= 0 || item.brim_width <= 0 || next_bin >= plates::max_count) continue;
                // There is no other part's support or brim on a dedicated bed.
                // Keep the requested spacing, edge/skirt margin, tower and every
                // printer exclusion at the destination's actual plate index.
                arrangement::ArrangePolygons single{item}, fixed;
                single.front().bed_idx = 0;
                single.front().inflation = single_params.min_obj_distance / 2;
                for (auto obstacle : obstacles) if (obstacle.bed_idx == next_bin) {
                    obstacle.bed_idx = 0;
                    fixed.push_back(std::move(obstacle));
                }
                arrangement::arrange(single, fixed, single_bed, single_params);
                if (state_->cancel_requested.load()) throw CanceledException();
                if (single.front().bed_idx == 0) {
                    item = std::move(single.front());
                    item.bed_idx = next_bin++;
                }
            }
        }
        int bins = 0;
        for (std::size_t i = 0; i < items.size(); ++i) {
            if (items[i].bed_idx < 0) {
                const std::string name = "\"" + staged_model->objects[members[i].object]->name + "\"";
                if (!towers.empty()) {
                    // Diagnose the same footprint on the same bed in isolation.
                    // This probe never commits a layout or clears the tower.
                    arrangement::ArrangePolygons probe{items[i]};
                    probe.front().bed_idx = 0;
                    arrangement::arrange(probe, excluded, bed, params);
                    if (state_->cancel_requested.load()) throw CanceledException();
                    if (probe.front().bed_idx == 0)
                        throw std::runtime_error(name + " fits on the bed but cannot be arranged with the current prime tower. Check the tower position and plate clearance. The layout is unchanged.");
                }
                throw std::runtime_error(name + " cannot fit with the selected arrangement clearance. Try Rotate to fit or a smaller gap. The layout is unchanged.");
            }
            bins = std::max(bins, items[i].bed_idx + 1);
        }
        if (plate != -2 && bins > 1)
            throw std::runtime_error("Arrange couldn’t place every object on plate " + std::to_string(targets.front() + 1) +
                                     " with these settings. Try Rotate to fit and a smaller gap, or use Arrange All.");
        // Bins map to the arranged plates in order, then to new plates
        // (PartPlate.cpp:6382-6429), never beyond the desktop's 36 plates.
        std::vector<std::size_t> slot_plate(targets.begin(), targets.end());
        if (bins > int(targets.size()) && std::any_of(targets.begin(), targets.end(), has_plate_commands))
            throw std::runtime_error("This plate's custom G-code needs its own layout. Arrange it with a smaller gap or move some objects first.");
        while (int(slot_plate.size()) < bins) {
            if (staged_plates.size() >= std::size_t(plates::max_count))
                throw std::runtime_error("The objects need more than 36 plates. Remove or scale some objects; the layout is unchanged.");
            auto added = std::make_unique<PlateData>();
            added->plate_index = int(staged_plates.size());
            added->config = staged_plates[targets.front()]->config;
            slot_plate.push_back(staged_plates.size()); from.push_back(Vec2d::Zero());
            staged_plates.push_back(added.release());
        }
        for (const auto p : targets) { staged_plates[p]->objects_and_instances.clear(); invalidate_plate_artifacts(*staged_plates[p]); }
        for (std::size_t i = 0; i < items.size(); ++i) {
            const auto p = slot_plate[std::size_t(items[i].bed_idx)];
            staged_plates[p]->objects_and_instances.emplace_back(int(members[i].object), int(members[i].instance));
            placements.push_back({instances[i], p, items[i].translation, items[i].rotation});
        }
        for (int bin = 0; bin < tower_bins && std::size_t(bin) < towers.size(); ++bin)
            arranged_towers.emplace_back(slot_plate[std::size_t(bin)], std::move(towers[std::size_t(bin)]));
    };
    if (keep_source_plates) {
        for (const auto p : targets) {
            std::vector<Item> plate_members;
            std::copy_if(members.begin(), members.end(), std::back_inserter(plate_members),
                         [p](const auto& member) { return member.plate == p; });
            arrange_group({p}, plate_members);
        }
    } else {
        arrange_group(targets, members);
    }
    // Recycle empty unlocked plates except the first (PartPlate.cpp:7203-7285).
    // A single-plate arrange never removes the user's other plates.
    std::vector<std::size_t> kept;
    for (std::size_t p = 0; p < staged_plates.size(); ++p)
        if (plate != -2 || p == 0 || staged_plates[p]->locked || !staged_plates[p]->objects_and_instances.empty() ||
            (keep_source_plates && (!staged_plates[p]->config.keys().empty() || has_plate_commands(p)))) kept.push_back(p);
    std::vector<std::size_t> new_index(staged_plates.size(), SIZE_MAX);
    OwnedPlates final_plates; std::vector<Vec2d> final_from;
    // Reserve first: the ownership transfer below must not throw midway.
    final_plates.reserve(kept.size()); final_from.reserve(kept.size());
    for (const auto p : kept) { new_index[p] = final_plates.size(); final_plates.push_back(staged_plates[p]); final_from.push_back(from[p]); }
    for (std::size_t p = 0; p < staged_plates.size(); ++p) if (new_index[p] == SIZE_MAX) delete staged_plates[p];
    staged_plates.clear(); // ownership moved to final_plates
    renumber_plates(final_plates);
    DynamicPrintConfig staged_config = d.config;
    remap_plate_slots(staged_config, *staged_model, new_index, final_plates.size());
    const auto final_grid = plate_grid(d.config, final_plates.size());
    // Plates that were not arranged move with the grid; arranged instances
    // take their plate-local result on their (possibly new) plate.
    std::vector<bool> arranged(final_plates.size(), false);
    for (const auto& placement : placements) arranged[new_index[placement.plate]] = true;
    for (const auto p : targets) if (new_index[p] != SIZE_MAX) arranged[new_index[p]] = true;
    for (std::size_t k = 0; k < final_plates.size(); ++k) if (!arranged[k]) {
        const Vec2d delta = plates::origin(final_grid, int(k)) - final_from[k];
        for (const auto& member : final_plates[k]->objects_and_instances)
            shift_instance(*staged_model->objects[member.first]->instances[member.second], delta);
    }
    for (const auto& placement : placements) {
        const auto origin = plates::origin(final_grid, int(new_index[placement.plate]));
        placement.instance->apply_arrange_result((placement.translation + Vec2crd(scaled(origin.x()), scaled(origin.y()))).cast<double>(), placement.rotation);
    }
    for (auto* object : staged_model->objects) object->invalidate_bounding_box();
    validate_model(*staged_model);
    const int previous_active = int(active_index(d));
    if (state_->cancel_requested.load()) throw CanceledException();
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.config = std::move(staged_config);
    d.plates.swap(final_plates);
    d.active_plate = std::size_t(previous_active) < new_index.size() && new_index[previous_active] != SIZE_MAX ? int(new_index[previous_active]) : 0;
    state_->changed();
    // The prime tower each arranged plate kept clear, plate-local.
    json tower_report = json::array();
    for (const auto& [slot, tower] : arranged_towers)
        if (const auto p = new_index[slot]; p != SIZE_MAX) {
            const auto box = get_extents(tower.poly.contour);
            const Vec2d at = unscaled(tower.translation);
            tower_report.push_back({{"plate", p}, {"x", at.x()}, {"y", at.y()},
                                    {"footprint", {at.x() + unscaled(box.min.x()), at.y() + unscaled(box.min.y()), at.x() + unscaled(box.max.x()), at.y() + unscaled(box.max.y())}}});
        }
    json result{{"arranged", placements.size()}, {"plates", d.plates.size()}, {"skipped_plates", skipped}, {"prime_towers", tower_report}};
    if (adaptive_spacing) result["adaptive_packing"] = {{"spacing_mm", *adaptive_spacing}};
    return result.dump();
}

void DocumentSession::orient(const std::string& oid, const std::string& iid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    auto* object = staged_model->objects[object_index];
    auto* instance = object->instances[instance_index];
    const Vec3d before = object->instance_bounding_box(*instance).center();
    orientation::orient(instance);
    object->invalidate_bounding_box();
    const Vec3d after = object->instance_bounding_box(*instance).center();
    instance->set_offset(instance->get_offset() + Vec3d(before.x() - after.x(), before.y() - after.y(), 0));
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

void DocumentSession::mirror(const std::string& oid, const std::string& iid, int axis) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (axis < 0 || axis > 2) throw std::invalid_argument("Mirror axis must be X, Y or Z");
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    auto* object = staged_model->objects[object_index];
    auto* instance = object->instances[instance_index];
    instance->set_mirror(Axis(axis), -instance->get_mirror(Axis(axis)));
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

void DocumentSession::set_object_filament(const std::string& oid, int filament) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    if (filament < 1 || std::size_t(filament) > filament_count(d.config))
        throw std::invalid_argument("Choose one of the project's filaments");
    auto* object = d.model->objects[find_object(*d.model, oid)];
    state_->checkpoint();
    object->config.set_key_value("extruder", new ConfigOptionInt(filament));
    // A part that names its own filament follows the object's new one, as the
    // desktop object list does when the whole object is assigned.
    for (auto* volume : object->volumes)
        if (volume->is_model_part() && volume->config.has("extruder"))
            volume->config.set_key_value("extruder", new ConfigOptionInt(filament));
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

namespace {
// Desktop's per-object settings (object list "Add settings"): process keys
// that PrintObjectConfig or PrintRegionConfig read. The filament has its own
// menu and the modifier-only keys apply to modifiers, never to objects.
const std::set<std::string>& object_setting_keys() {
    static const std::set<std::string> keys = [] {
        std::set<std::string> scoped;
        for (const auto& key : PrintObjectConfig().keys()) scoped.insert(key);
        for (const auto& key : PrintRegionConfig().keys()) scoped.insert(key);
        std::set<std::string> allowed;
        for (const auto& key : Preset::print_options()) if (scoped.count(key)) allowed.insert(key);
        for (const auto* key : {"extruder", "periodic_modifier", "periodic_modifier_skip_layers", "periodic_modifier_apply_layers",
                                "modifier_ignore_infill"}) allowed.erase(key);
        return allowed;
    }();
    return keys;
}
std::string millimeters(double value) { std::ostringstream text; text << std::setprecision(3) << value; return text.str(); }
// One value of a per-nozzle float option (plain or nullable), or `fallback`.
double nozzle_value(const DynamicPrintConfig& config, const char* key, std::size_t nozzle, double fallback) {
    std::vector<double> values;
    if (const auto* plain = config.option<ConfigOptionFloats>(key)) values = plain->values;
    else if (const auto* nullable = config.option<ConfigOptionFloatsNullable>(key)) values = nullable->values;
    if (values.empty()) return fallback;
    const double value = values[std::min(nozzle, values.size() - 1)];
    return std::isfinite(value) ? value : fallback;
}
} // namespace

namespace { const std::set<std::string>& part_setting_keys(bool modifier); }
std::string DocumentSession::model_setting_scopes_json() {
    const auto& keys = object_setting_keys();
    const auto& part = part_setting_keys(false);
    const auto& modifier = part_setting_keys(true);
    return json{{"object", std::vector<std::string>(keys.begin(), keys.end())},
                {"part", std::vector<std::string>(part.begin(), part.end())},
                {"modifier", std::vector<std::string>(modifier.begin(), modifier.end())}}.dump();
}

namespace {
ModelVolumeType volume_type_named(const std::string& type) {
    if (type == "part") return ModelVolumeType::MODEL_PART;
    if (type == "negative") return ModelVolumeType::NEGATIVE_VOLUME;
    if (type == "modifier") return ModelVolumeType::PARAMETER_MODIFIER;
    if (type == "support_blocker") return ModelVolumeType::SUPPORT_BLOCKER;
    if (type == "support_enforcer") return ModelVolumeType::SUPPORT_ENFORCER;
    throw std::invalid_argument("Unknown part type: " + type);
}

std::size_t find_volume(const ModelObject& object, const std::string& vid) {
    for (std::size_t v = 0; v < object.volumes.size(); ++v)
        if (identifier(object.volumes[v]->id()) == vid) return v;
    throw std::runtime_error("Part ID is no longer present; select it again");
}

void require_unlocked_plates(const Document& d, std::size_t object_index, const char* action) {
    for (const auto* plate : d.plates)
        for (const auto& member : plate->objects_and_instances)
            if (std::size_t(member.first) == object_index && plate->locked)
                throw std::runtime_error(std::string("The object's plate is locked; unlock it before ") + action);
}

// Spec §4.9: what a part and a modifier may override.
const std::set<std::string>& part_setting_keys(bool modifier) {
    static const auto make = [](bool with_modifier) {
        std::set<std::string> region;
        for (const auto& key : PrintRegionConfig().keys()) region.insert(key);
        std::set<std::string> allowed;
        for (const auto& key : Preset::print_options()) if (region.count(key)) allowed.insert(key);
        allowed.erase("extruder");
        for (const auto* key : {"periodic_modifier", "periodic_modifier_skip_layers", "periodic_modifier_apply_layers",
                                "modifier_ignore_infill"}) {
            if (with_modifier) allowed.insert(key); else allowed.erase(key);
        }
        return allowed;
    };
    static const auto part = make(false), mod = make(true);
    return modifier ? mod : part;
}
} // namespace

std::string DocumentSession::model_settings(const std::string& request_json) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto request = json::parse(request_json);
    if (!request.is_object()) throw std::invalid_argument("Object settings must be an object");
    auto& d = *state_->document;
    const auto& targets = request.at("targets");
    if (!targets.is_array() || targets.empty() || targets.size() > 64) throw std::invalid_argument("Choose 1 to 64 objects");
    const json set = request.contains("set") ? request.at("set") : json::object();
    const json erase = request.contains("erase") ? request.at("erase") : json::array();
    const auto& reset_value = request.contains("reset") ? request.at("reset") : json(false);
    if (!set.is_object()) throw std::invalid_argument("set must map setting keys to serialized values");
    if (!erase.is_array() || !std::all_of(erase.begin(), erase.end(), [](const json& key) { return key.is_string(); }))
        throw std::invalid_argument("erase must list setting keys");
    if (!reset_value.is_boolean()) throw std::invalid_argument("reset must be true or false");
    const bool reset = reset_value.get<bool>();
    if (set.empty() && erase.empty() && !reset) throw std::invalid_argument("Choose a setting to change");
    for (const auto& key : erase)
        if (key.get<std::string>() == "extruder") throw std::invalid_argument("Use the filament menu to change an object's filament");
    // Validate every value against the project config first (unknown keys,
    // structural keys, numeric limits), exactly as a Global edit would.
    std::map<std::string, std::unique_ptr<ConfigOption>> parsed;
    for (auto it = set.begin(); it != set.end(); ++it) {
        const auto& key = it.key();
        if (key == "extruder") throw std::invalid_argument("Use the filament menu to change an object's filament");
        // Modifier-only keys are absent from the object set but are valid on
        // modifier volumes. Every target is checked independently below.
        if (!object_setting_keys().count(key) && !part_setting_keys(true).count(key))
            throw std::invalid_argument(key + " can't be changed per object; change it in Global.");
        auto copy = d.config;
        ProfileCatalog::apply_overrides(copy, json{{key, it.value()}});
        std::unique_ptr<ConfigOption> value(copy.option(key)->clone());
        if (const auto* vector = dynamic_cast<const ConfigOptionVectorBase*>(value.get())) {
            const auto* global = dynamic_cast<const ConfigOptionVectorBase*>(d.config.option(key));
            if (global && vector->size() != global->size()) throw std::invalid_argument(key + " needs one value per nozzle");
            bool all_nil = vector->size() > 0;
            for (std::size_t i = 0; i < vector->size() && all_nil; ++i) all_nil = vector->is_nil(i);
            if (all_nil) value.reset(); // "nil" everywhere means follow Global: erase.
        }
        parsed.emplace(key, std::move(value));
    }
    // Objects, parts and modifiers, each staged before any change.
    std::vector<std::pair<ModelConfig*, DynamicPrintConfig>> staged;
    std::set<const void*> seen;
    for (const auto& target : targets) {
        if (!target.is_object() || !target.contains("object_id") || !target.at("object_id").is_string())
            throw std::invalid_argument("Each target needs an object_id");
        const auto index = find_object(*d.model, target.at("object_id").get<std::string>());
        auto* object = d.model->objects[index];
        // A height range (desktop's Height range modifier): layer height and
        // the settings a part can have.
        ModelConfig* range_config = nullptr;
        if (target.contains("range")) {
            const auto& value = target.at("range");
            if (!value.is_array() || value.size() != 2 || !value[0].is_number() || !value[1].is_number())
                throw std::invalid_argument("A height range target needs its start and end");
            const auto found = object->layer_config_ranges.find({value[0].get<double>(), value[1].get<double>()});
            if (found == object->layer_config_ranges.end()) throw std::invalid_argument("That height range is gone");
            range_config = &found->second;
            const auto& allowed = part_setting_keys(false);
            for (const auto& [key, parsed_value] : parsed)
                if (key != "layer_height" && !allowed.count(key))
                    throw std::invalid_argument(key + " can't be changed per height range; change it in Global.");
        }
        ModelVolume* volume = nullptr;
        if (target.contains("volume_id")) {
            if (!target.at("volume_id").is_string()) throw std::invalid_argument("A part target needs a volume_id");
            volume = object->volumes[find_volume(*object, target.at("volume_id").get<std::string>())];
            const bool modifier = volume->is_modifier();
            if (!volume->is_model_part() && !modifier) throw std::invalid_argument("This part type has no settings.");
            const auto& allowed = part_setting_keys(modifier);
            for (const auto& [key, value] : parsed)
                if (!allowed.count(key)) throw std::invalid_argument(key + " can't be changed per " + (modifier ? "modifier" : "part") + "; change it in Global.");
        }
        if (!range_config && !volume) {
            for (const auto& [key, value] : parsed)
                if (!object_setting_keys().count(key))
                    throw std::invalid_argument(key + " can't be changed per object; change it in Global.");
        }
        ModelConfig& owner = range_config ? *range_config : volume ? static_cast<ModelConfig&>(volume->config)
                                                                   : static_cast<ModelConfig&>(object->config);
        if (!seen.insert(&owner).second) continue;
        DynamicPrintConfig next = owner.get();
        if (reset) for (const auto& key : next.keys()) if (key != "extruder") next.erase(key);
        for (const auto& key : erase) next.erase(key.get<std::string>());
        for (const auto& [key, value] : parsed) {
            if (!value) { next.erase(key); continue; }
            if (key == "layer_height") {
                // Desktop ObjectList::update_layer_height limits for the nozzle
                // that prints the object's filament (GUI_ObjectList.cpp:4919-4936).
                const double height = static_cast<const ConfigOptionFloat*>(value.get())->value;
                const int filament = std::max(1, next.has("extruder") ? next.opt_int("extruder") : 1);
                std::size_t nozzle = 0;
                if (const auto* map = d.config.option<ConfigOptionInts>("filament_map"); map && std::size_t(filament) <= map->values.size())
                    nozzle = std::size_t(std::max(1, map->values[filament - 1]) - 1);
                const double low = nozzle_value(d.config, "min_layer_height", nozzle, 0.04);
                double high = nozzle_value(d.config, "max_layer_height", nozzle, 0);
                if (high <= 0) high = 0.75 * nozzle_value(d.config, "nozzle_diameter", nozzle, 0.4);
                if (!(height >= low - 1e-9 && height <= high + 1e-9))
                    throw std::invalid_argument("Layer height must be between " + millimeters(low) + " and " + millimeters(high) + " mm for this nozzle");
            }
            next.set_key_value(key, value->clone());
        }
        // TabPrintLayer::notify_changed/update_custom_dirty (Tab.cpp:4390–4420)
        // restores this mandatory key after reset instead of leaving a range
        // without its own layer height. Clone the effective parent value.
        if (range_config && !next.has("layer_height")) {
            const auto* parent = object->config.has("layer_height") ? object->config.option("layer_height") : d.config.option("layer_height");
            if (!parent) throw std::invalid_argument("The height range has no parent layer height");
            next.set_key_value("layer_height", parent->clone());
        }
        DynamicPrintConfig effective = d.config;
        if (volume || range_config) effective.apply(object->config.get(), true);
        effective.apply(next, true);
        const auto errors = effective.validate(true);
        if (!errors.empty()) throw std::invalid_argument("Edited settings failed validation: " + errors.begin()->second);
        staged.emplace_back(&owner, std::move(next));
    }
    json set_keys = json::array(), erased_keys = json::array();
    for (const auto& [key, value] : parsed) (value ? set_keys : erased_keys).push_back(key);
    for (const auto& key : erase) erased_keys.push_back(key);
    const bool changed = std::any_of(staged.begin(), staged.end(), [](const auto& entry) { return !(entry.first->get() == entry.second); });
    json result = {{"model_settings", {{"targets", staged.size()}, {"set", set_keys}, {"erased", erased_keys}, {"reset", reset}}},
                   {"changed", changed}};
    if (!changed) return result.dump();
    state_->checkpoint();
    for (auto& [owner, config] : staged) owner->assign_config(std::move(config));
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return result.dump();
}

void DocumentSession::set_printable(const std::string& oid, const std::string& iid, bool printable) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    state_->checkpoint();
    d.model->objects[object_index]->instances[instance_index]->printable = printable;
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

void DocumentSession::rename(const std::string& oid, const std::string& name) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (name.empty() || name.size() > 255 ||
        std::any_of(name.begin(), name.end(), [](unsigned char c) { return c < 32 || c == 127; }))
        throw std::invalid_argument("Names need 1 to 255 printable characters");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, oid)];
    state_->checkpoint();
    object->name = name;
    state_->changed();
}

void DocumentSession::adaptive_layers(const std::string& oid, double quality, bool reset) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(quality) || quality < 0 || quality > 1) throw std::invalid_argument("Adaptive quality must be between 0 and 1");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, oid)];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    std::vector<double> profile;
    if (!reset) {
        const float max_z = float(object->instance_bounding_box(0).size().z());
        const auto params = PrintObject::slicing_parameters(d.config, *object, max_z);
        // Desktop: adaptive at the chosen quality, then the default smoothing.
        profile = smooth_height_profile(layer_height_profile_adaptive(params, *object, float(quality)), params,
                                        HeightProfileSmoothingParams());
        if (profile.empty()) throw std::runtime_error("Adaptive layer heights could not be computed for this object");
    }
    state_->checkpoint();
    if (reset) object->layer_height_profile.clear();
    else object->layer_height_profile.set(profile);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

namespace {
struct LayerHeightContext { SlicingParameters params; std::vector<coordf_t> profile; bool reset = false; double height = 0; };

LayerHeightContext layer_height_context(const Document& d, const ModelObject& object) {
    if (object.instances.empty()) throw std::runtime_error("The object has no instances");
    LayerHeightContext context;
    context.height = object.instance_bounding_box(0).size().z();
    context.params = PrintObject::slicing_parameters(d.config, object, float(context.height));
    context.profile = object.layer_height_profile.get();
    PrintObject::update_layer_height_profile(object, context.params, context.profile, context.reset);
    return context;
}

nlohmann::json layer_height_json(const LayerHeightContext& context) {
    const auto layers = generate_object_layers(context.params, context.profile, false);
    return {{"profile", context.profile}, {"min", context.params.min_layer_height}, {"max", context.params.max_layer_height},
            {"base", context.params.layer_height}, {"first_layer", context.params.first_object_layer_height},
            {"height", context.params.object_print_z_height()}, {"layers", layers.size() / 2}, {"nozzle_reset", context.reset}};
}
} // namespace

std::string DocumentSession::layer_height_profile(const std::string& oid) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& d = *state_->document;
    return layer_height_json(layer_height_context(d, *d.model->objects[find_object(*d.model, oid)])).dump();
}

std::string DocumentSession::layer_height_stroke(const std::string& oid, const std::vector<LayerHeightSample>& samples,
                                                 double band_mm, bool commit) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(band_mm) || band_mm < 1.5 - 1e-9 || band_mm > 10 + 1e-9) throw std::invalid_argument("Band width must be 1.5 to 10 mm");
    if (samples.size() > 4000) throw std::invalid_argument("That stroke is too long; lift and continue");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, oid)];
    auto context = layer_height_context(d, *object);
    for (const auto& sample : samples) {
        if (!std::isfinite(sample.z_mm) || !std::isfinite(sample.strength) || sample.strength <= 0 || sample.strength > 0.05 ||
            sample.action < 0 || sample.action > 3)
            throw std::invalid_argument("A brush sample needs a height, an action 0-3 and a strength up to 0.05");
        const double z = std::clamp(sample.z_mm, 0.0, context.params.object_print_z_height());
        adjust_layer_height_profile(context.params, context.profile, z, sample.strength, band_mm, LayerHeightEditActionType(sample.action));
    }
    if (commit && !samples.empty()) {
        state_->checkpoint();
        object->layer_height_profile.set(context.profile);
        for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
        state_->changed();
    }
    return layer_height_json(context).dump();
}

std::string DocumentSession::layer_height_smooth(const std::string& oid, int radius, bool keep_min) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (radius < 1 || radius > 10) throw std::invalid_argument("Smoothing radius must be 1 to 10");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, oid)];
    auto context = layer_height_context(d, *object);
    context.profile = smooth_height_profile(context.profile, context.params, HeightProfileSmoothingParams(unsigned(radius), keep_min));
    if (context.profile.empty()) throw std::runtime_error("The layer heights could not be smoothed");
    state_->checkpoint();
    object->layer_height_profile.set(context.profile);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return layer_height_json(context).dump();
}

namespace {
// Desktop's PartSelection: the object cut into parts by the plane, each solid
// part split into the pieces that hold together, each piece above the plane
// (selected) or below by its first vertex off the plane.
struct CutPieces { Model model; std::vector<Cut::Part> parts; };
std::unique_ptr<CutPieces> cut_into_pieces(const ModelObject& source, std::size_t instance_index, const Transform3d& cut_matrix,
                                           const Vec3d& center, const Vec3d& normal, const std::function<bool()>& canceled) {
    auto pieces = std::make_unique<CutPieces>();
    {
        Cut cut(&source, int(instance_index), cut_matrix);
        cut.set_progress(nullptr, canceled);
        const auto& results = cut.perform_with_plane();
        if (cut.was_canceled()) throw CanceledException();
        if (results.empty()) throw std::runtime_error("The cut plane doesn't cross the object. Move it into the object.");
        pieces->model.add_object(*results.front());
    }
    auto* object = pieces->model.objects.front();
    for (int id = int(object->volumes.size()) - 1; id >= 0; --id)
        if (object->volumes[id]->is_model_part() && object->volumes[id]->is_splittable()) object->volumes[id]->split(1);
    const Transform3d instance = object->instances[instance_index]->get_matrix();
    for (const auto* volume : object->volumes) {
        Cut::Part part{false, !volume->is_model_part()};
        const Transform3d inverse = (instance * volume->get_matrix()).inverse();
        const Vec3f at = (inverse * center).cast<float>();
        const Vec3f across = (inverse.linear().inverse().transpose() * normal).cast<float>();
        for (const auto& vertex : volume->mesh().its.vertices) {
            const float side = (vertex - at).dot(across);
            if (std::abs(side) > 0.01f) { part.selected = side > 0; break; }
        }
        pieces->parts.push_back(part);
    }
    return pieces;
}
} // namespace

std::string DocumentSession::cut_pieces(const std::string& oid, const std::string& iid, const std::array<double, 3>& center_world,
                                        const std::array<double, 3>& rotation_degrees) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for (double value : center_world)
        if (!std::isfinite(value)) throw std::invalid_argument("The cut plane needs a finite position");
    for (double value : rotation_degrees)
        if (!std::isfinite(value) || std::abs(value) > 360) throw std::invalid_argument("Cut rotation must be -360 to 360 degrees");
    const auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    const auto* source = d.model->objects[object_index];
    const Vec3d center(center_world[0], center_world[1], center_world[2]);
    const Transform3d rotation = Geometry::rotation_transform(Vec3d(rotation_degrees[0], rotation_degrees[1], rotation_degrees[2]) * (PI / 180.));
    const Vec3d normal = (rotation.linear() * Vec3d::UnitZ()).normalized();
    const Transform3d cut_matrix = Geometry::translation_transform(center - source->instances[instance_index]->get_offset()) * rotation;
    const auto pieces = cut_into_pieces(*source, instance_index, cut_matrix, center, normal, [this] { return state_->cancel_requested.load(); });
    const auto* object = pieces->model.objects.front();
    const Transform3d instance = object->instances[instance_index]->get_matrix();
    // Triangles to draw and pick: pieces up to 30 000 triangles, 90 000 in all.
    std::size_t drawn = 0;
    json out = json::array();
    for (std::size_t i = 0; i < object->volumes.size(); ++i) {
        const auto* volume = object->volumes[i];
        const Transform3d matrix = instance * volume->get_matrix();
        const auto& its = volume->mesh().its;
        BoundingBoxf3 box;
        for (const auto& vertex : its.vertices) box.merge(matrix * vertex.cast<double>());
        json piece = {{"upper", pieces->parts[i].selected}, {"modifier", pieces->parts[i].is_modifier},
                      {"triangles", its.indices.size()}, {"volume_mm3", std::abs(its_volume(its) * matrix.linear().determinant())},
                      {"min", {box.min.x(), box.min.y(), box.min.z()}}, {"max", {box.max.x(), box.max.y(), box.max.z()}}};
        json vertices = json::array();
        if (its.indices.size() <= 30000 && drawn + its.indices.size() <= 90000) {
            drawn += its.indices.size();
            for (const auto& face : its.indices)
                for (int corner = 0; corner < 3; ++corner) {
                    const Vec3d point = matrix * its.vertices[face[corner]].cast<double>();
                    for (int axis = 0; axis < 3; ++axis) vertices.push_back(std::round(point[axis] * 1000.0) / 1000.0);
                }
        }
        piece["vertices"] = std::move(vertices);
        out.push_back(std::move(piece));
    }
    return json{{"pieces", out}}.dump();
}

std::string DocumentSession::cut(const std::string& oid, const std::string& iid, const std::array<double, 3>& center_world,
                                 const std::array<double, 3>& rotation_degrees, const CutOptions& options) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for (double value : center_world)
        if (!std::isfinite(value)) throw std::invalid_argument("The cut plane needs a finite position");
    for (double value : rotation_degrees)
        if (!std::isfinite(value) || std::abs(value) > 360) throw std::invalid_argument("Cut rotation must be -360 to 360 degrees");
    if (!options.keep_upper && !options.keep_lower) throw std::invalid_argument("Keep at least one part after the cut");
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    const auto* source = d.model->objects[object_index];
    require_structurally_editable(*d.model, *source, "Cut");
    require_plate_membership(d, "Cut");
    if (!d.model->materials.empty())
        throw std::runtime_error("Cut is not yet available for legacy material records; this project needs desktop Studio for faithful editing");
    for (const auto* plate : d.plates)
        for (const auto& member : plate->objects_and_instances)
            if (std::size_t(member.first) == object_index && plate->locked)
                throw std::runtime_error("The object's plate is locked; unlock it before cutting");

    // Desktop's cut matrix: the plane centre relative to the instance, then the plane's rotation.
    const Vec3d center(center_world[0], center_world[1], center_world[2]);
    const Transform3d rotation = Geometry::rotation_transform(Vec3d(rotation_degrees[0], rotation_degrees[1], rotation_degrees[2]) * (PI / 180.));
    const Vec3d normal = (rotation.linear() * Vec3d::UnitZ()).normalized();
    // The plane must pass through the object's solid parts, or one side is empty.
    const Transform3d instance_matrix = source->instances[instance_index]->get_matrix();
    bool above = false, below = false;
    for (const auto* volume : source->volumes) {
        if (!volume->is_model_part()) continue;
        const Transform3d matrix = instance_matrix * volume->get_matrix();
        for (const auto& vertex : volume->mesh().its.vertices) {
            const double side = normal.dot(matrix * vertex.cast<double>() - center);
            above |= side > 1e-4; below |= side < -1e-4;
            if (above && below) break;
        }
        if (above && below) break;
    }
    if (!above || !below) throw std::runtime_error("The cut plane doesn't cross the object. Move it into the object.");
    const Transform3d cut_matrix = Geometry::translation_transform(center - source->instances[instance_index]->get_offset()) * rotation;
    const bool has_connectors = !options.connectors.empty();
    if (has_connectors && options.cut_to_parts) throw std::invalid_argument("Connectors join two separate parts. Turn off Cut to parts.");
    std::optional<Groove> groove;
    if (options.dovetail) {
        if (has_connectors) throw std::invalid_argument("A dovetail cut has no connectors");
        if (options.cut_to_parts) throw std::invalid_argument("A dovetail cut makes two objects. Turn off Cut to parts.");
        // Desktop's starting groove (GLGizmoAdvancedCut): depth from the object's size, width four times it.
        const auto size = source->instance_bounding_box(instance_index).size();
        Groove made;
        made.depth = options.groove_depth_mm > 0 ? float(options.groove_depth_mm) : std::max(1.f, 0.5f * float((size.x() + size.y() + size.z()) / 30.));
        made.width = options.groove_width_mm > 0 ? float(options.groove_width_mm) : 4.f * made.depth;
        if (!std::isfinite(made.depth) || made.depth < 0.1f || made.depth > 100.f) throw std::invalid_argument("The groove's depth must be 0.1 to 100 mm");
        if (!std::isfinite(made.width) || made.width < 0.1f || made.width > 300.f) throw std::invalid_argument("The groove's width must be 0.1 to 300 mm");
        if (!std::isfinite(options.flap_angle_deg) || options.flap_angle_deg < 30 || options.flap_angle_deg > 120)
            throw std::invalid_argument("The flap angle must be 30 to 120°");
        if (!std::isfinite(options.groove_angle_deg) || options.groove_angle_deg < 0 || options.groove_angle_deg > 15)
            throw std::invalid_argument("The groove angle must be 0 to 15°");
        made.flaps_angle = float(options.flap_angle_deg * PI / 180.);
        made.angle = float(options.groove_angle_deg * PI / 180.);
        for (const double value : {options.groove_depth_tolerance, options.groove_width_tolerance})
            if (!std::isfinite(value) || value < 0 || value > 2) throw std::invalid_argument("Groove tolerances must be 0 to 2 mm");
        made.depth_tolerance = float(options.groove_depth_tolerance);
        made.width_tolerance = float(options.groove_width_tolerance);
        made.depth_init = made.depth; made.width_init = made.width;
        made.flaps_angle_init = made.flaps_angle; made.angle_init = made.angle;
        groove = made;
    }
    if (options.connectors.size() > 64) throw std::invalid_argument("Place at most 64 connectors");
    // Each connector must sit on the cut face: inside the object's solid parts.
    std::vector<std::unique_ptr<AABBMesh>> solids;
    std::vector<Transform3d> solid_matrices;
    if (has_connectors)
        for (const auto* volume : source->volumes)
            if (volume->is_model_part()) {
                solids.push_back(std::make_unique<AABBMesh>(volume->mesh().its));
                solid_matrices.push_back(instance_matrix * volume->get_matrix());
            }
    auto inside_solid = [&](const Vec3d& point) {
        for (std::size_t i = 0; i < solids.size(); ++i) {
            const Transform3d inverse = solid_matrices[i].inverse();
            const Vec3d origin = inverse * point, direction = (inverse.linear() * normal).normalized();
            std::size_t crossings = 0;
            for (const auto& hit : solids[i]->query_ray_hits(origin, direction)) if (hit.is_valid() && hit.distance() > 1e-6) ++crossings;
            if (crossings % 2 == 1) return true;
        }
        return false;
    };

    auto orientation = [](CutOrientation value, ModelObjectCutAttribute place, ModelObjectCutAttribute flip) {
        return only_if(value == CutOrientation::place_on_cut, place) | only_if(value == CutOrientation::flip, flip);
    };
    // Desktop: "Cut to parts" keeps both sides, upright, as parts of one object.
    // A first cut without connectors leaves no link between the results.
    const ModelObjectCutAttributes attributes =
        only_if(options.keep_upper || options.cut_to_parts, ModelObjectCutAttribute::KeepUpper) |
        only_if(options.keep_lower || options.cut_to_parts, ModelObjectCutAttribute::KeepLower) |
        only_if(options.cut_to_parts, ModelObjectCutAttribute::CutToParts) |
        (options.cut_to_parts ? ModelObjectCutAttributes() :
            orientation(options.upper, ModelObjectCutAttribute::PlaceOnCutUpper, ModelObjectCutAttribute::FlipUpper) |
            orientation(options.lower, ModelObjectCutAttribute::PlaceOnCutLower, ModelObjectCutAttribute::FlipLower)) |
        only_if(source->cut_id.id().invalid(), ModelObjectCutAttribute::InvalidateCutInfo);

    // Desktop's part selection: pieces moved to the other side cut by
    // contour, from the pieces the plane makes (cut_pieces' order).
    std::unique_ptr<CutPieces> pieces;
    if (!options.piece_sides.empty()) {
        pieces = cut_into_pieces(*source, instance_index, cut_matrix, center, normal, [this] { return state_->cancel_requested.load(); });
        if (pieces->parts.size() != options.piece_sides.size()) throw std::runtime_error("The pieces changed. Check which side each piece is on again.");
        bool moved = false;
        for (std::size_t i = 0; i < pieces->parts.size(); ++i)
            if (!pieces->parts[i].is_modifier && pieces->parts[i].selected != options.piece_sides[i]) moved = true;
        if (!moved) {
            pieces.reset();
        } else {
            if (groove) throw std::invalid_argument("A dovetail cut keeps the pieces where the plane puts them");
            if (options.cut_to_parts) throw std::invalid_argument("Moving pieces makes two objects. Turn off Cut to parts.");
            bool upper = false, lower = false;
            for (std::size_t i = 0; i < pieces->parts.size(); ++i) {
                if (pieces->parts[i].is_modifier) continue;
                pieces->parts[i].selected = options.piece_sides[i];
                (options.piece_sides[i] ? upper : lower) = true;
            }
            if (!upper || !lower) throw std::runtime_error("Every piece is on one side. Leave at least one piece on each side.");
        }
    }

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    int dowels = 0;
    auto cut_attributes = attributes;
    // The object the cut works on: the pieces when some moved side.
    ModelObject* cut_object = pieces ? pieces->model.objects.front() : staged_model->objects[object_index];
    if (has_connectors) {
        // Desktop (GLGizmoAdvancedCut::apply_connectors_in_model): connectors
        // become volumes of the object before the cut; both sides are kept.
        auto* staged_object = cut_object;
        const Vec3d offset = source->instances[instance_index]->get_offset();
        for (const auto& spec : options.connectors) {
            Vec3d point(spec.position[0], spec.position[1], spec.position[2]);
            if (!point.allFinite()) throw std::invalid_argument("A connector needs a finite position");
            point -= normal * normal.dot(point - center);
            if (!inside_solid(point)) throw std::runtime_error("Place connectors on the cut face, inside the object.");
            CutConnectorAttributes kind;
            if (spec.type == "plug") kind.type = CutConnectorType::Plug;
            else if (spec.type == "dowel") kind.type = CutConnectorType::Dowel;
            else if (spec.type == "snap") kind.type = CutConnectorType::Snap;
            else if (spec.type == "thread") kind.type = CutConnectorType::Thread;
            else throw std::invalid_argument("A connector is a plug, dowel, snap or thread");
            if (spec.shape == "circle") kind.shape = CutConnectorShape::Circle;
            else if (spec.shape == "square") kind.shape = CutConnectorShape::Square;
            else if (spec.shape == "hexagon") kind.shape = CutConnectorShape::Hexagon;
            else if (spec.shape == "triangle") kind.shape = CutConnectorShape::Triangle;
            else throw std::invalid_argument("A connector's shape is a circle, square, hexagon or triangle");
            if (spec.style == "prism") kind.style = CutConnectorStyle::Prizm;
            else if (spec.style == "frustum") kind.style = CutConnectorStyle::Frustum;
            else throw std::invalid_argument("A connector is a prism or a frustum");
            for (const double value : {spec.size_mm, spec.depth_mm})
                if (!std::isfinite(value) || value < 0.5 || value > 100) throw std::invalid_argument("Connector size and depth must be 0.5 to 100 mm");
            // Desktop's tolerance sliders run 0 to 2 mm.
            for (const double value : {spec.size_tolerance, spec.depth_tolerance})
                if (!std::isfinite(value) || value < 0 || value > 2) throw std::invalid_argument("Connector tolerances must be 0 to 2 mm");
            // Desktop: Gap 10-50 %, Bulge 5 % up to the gap.
            if (kind.type == CutConnectorType::Snap &&
                (!std::isfinite(spec.snap_gap) || spec.snap_gap < 0.1 || spec.snap_gap > 0.5 ||
                 !std::isfinite(spec.snap_bulge) || spec.snap_bulge < 0.05 || spec.snap_bulge > spec.snap_gap + 1e-9))
                throw std::invalid_argument("A snap's gap must be 10-50 % and its bulge 5 % up to the gap");
            // Desktop: dowels are prisms; snaps and threads are round.
            if (kind.type == CutConnectorType::Dowel) kind.style = CutConnectorStyle::Prizm;
            if (kind.type == CutConnectorType::Snap || kind.type == CutConnectorType::Thread) {
                kind.style = CutConnectorStyle::Prizm;
                kind.shape = CutConnectorShape::Circle;
            }
            CutConnector connector(point - offset, rotation, float(spec.size_mm / 2), float(spec.depth_mm),
                                   float(spec.size_tolerance), float(spec.depth_tolerance), kind);
            if (kind.type == CutConnectorType::Dowel) {
                if (kind.style == CutConnectorStyle::Prizm) connector.height *= 2;
                ++dowels;
            } else {
                connector.pos += normal * 0.5 * double(connector.height);
            }
            staged_object->cut_connectors.push_back(connector);
            // CutConnector's copy drops its snap shape; set it on the stored one.
            staged_object->cut_connectors.back().paras = CutConnectorParas{float(spec.snap_gap), float(spec.snap_bulge)};
        }
        staged_object->apply_cut_connectors("Connector");
        cut_attributes = ModelObjectCutAttribute::KeepUpper | ModelObjectCutAttribute::KeepLower |
            orientation(options.upper, ModelObjectCutAttribute::PlaceOnCutUpper, ModelObjectCutAttribute::FlipUpper) |
            orientation(options.lower, ModelObjectCutAttribute::PlaceOnCutLower, ModelObjectCutAttribute::FlipLower) |
            only_if(dowels > 0, ModelObjectCutAttribute::CreateDowels);
        // Desktop's update_object_cut_id: the parts remember they belong together.
        auto& cut_id = staged_object->cut_id;
        if (cut_id.id().invalid()) cut_id.init();
        cut_id.increase_check_sum(std::size_t(1 + dowels));
    }
    Cut cutter(cut_object, int(instance_index), cut_matrix, cut_attributes);
    cutter.set_offset_for_two_part = true;
    cutter.set_progress(nullptr, [this] { return state_->cancel_requested.load(); });
    const ModelObjectPtrs& results = pieces ? cutter.perform_by_contour(pieces->parts, dowels)
                                     : groove ? cutter.perform_with_groove(*groove, rotation) : cutter.perform_with_plane();
    if (cutter.was_canceled()) throw CanceledException();
    if (results.empty()) throw std::runtime_error("The cut left nothing to keep. Move the plane or keep the other part.");

    // Which plate each copy of the object was on, by instance.
    std::vector<std::size_t> instance_plates(source->instances.size(), staged_plates.size());
    for (std::size_t p = 0; p < staged_plates.size(); ++p)
        for (const auto& member : staged_plates[p]->objects_and_instances)
            if (std::size_t(member.first) == object_index) instance_plates[std::size_t(member.second)] = p;
    staged_model->delete_object(object_index);
    for (auto* plate : staged_plates) {
        std::vector<std::pair<int, int>> kept;
        bool touched = false;
        for (auto member : plate->objects_and_instances) {
            if (std::size_t(member.first) == object_index) { touched = true; continue; }
            if (std::size_t(member.first) > object_index) { --member.first; touched = true; }
            kept.push_back(member);
        }
        plate->objects_and_instances = std::move(kept);
        if (touched) invalidate_plate_artifacts(*plate);
    }
    json added = json::array();
    for (const auto* result : results) {
        // As desktop loads cut results: a copy, parts sorted, resting on the bed.
        auto* object = staged_model->add_object(*result);
        canonicalize_new_single_volume_origin(*object);
        object->sort_volumes(true);
        for (auto* volume : object->volumes)
            if (volume->is_model_part()) volume->ensure_part_guid(true);
        object->invalidate_bounding_box();
        object->ensure_on_bed();
        const int index = int(staged_model->objects.size() - 1);
        for (std::size_t i = 0; i < object->instances.size(); ++i) {
            const std::size_t plate = i < instance_plates.size() ? instance_plates[i] : staged_plates.size();
            if (plate < staged_plates.size()) staged_plates[plate]->objects_and_instances.emplace_back(index, int(i));
        }
        added.push_back({{"object_id", identifier(object->id())}, {"instance_id", identifier(object->instances.front()->id())},
                         {"name", object->name}});
    }
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"objects", added}}.dump();
}

namespace {
// The display preview from a processed G-code (slice output or a G-code file):
// desktop's toolpaths joined where straight, travel in the room left, option
// markers, and the per-tool and per-role counts.
// Headerless multi-tool files must initialize the viewer's nozzle groups too.
// Otherwise the pinned upstream processor can dereference a null group on T1.
// These generic defaults are viewer-only; source metadata stays explicit below.
void prepare_standalone_viewer(GCodeProcessor& processor, const std::string& file, const std::function<void()>& cancel) {
    std::size_t maximum_tool = 0, lines = 0;
    GCodeReader reader;
    reader.parse_file(file, [&](GCodeReader&, const GCodeReader::GCodeLine& line) {
        if ((++lines & 4095) == 0) cancel();
        const auto command = line.cmd(); long tool = -1;
        if (command.size() > 1 && command.front() == 'T') {
            const std::string token(command.substr(1)); char* end = nullptr;
            tool = std::strtol(token.c_str(), &end, 10);
            if (end != token.c_str() + token.size()) tool = -1;
        } else if (command == "M1020") {
            float value = 0;
            if (line.has_value('S', value)) {
                if (!std::isfinite(value) || value < -1 || value > 1100 || std::floor(value) != value)
                    throw std::runtime_error("Invalid filament selection in this G-code");
                tool = long(value);
            }
        }
        if (tool >= 0 && tool <= 254) maximum_tool = std::max(maximum_tool, std::size_t(tool));
    });
    DynamicPrintConfig embedded;
    try { embedded.load_from_gcode_file(file, ForwardCompatibilitySubstitutionRule::EnableSilent); } catch (...) {}
    const auto* diameters = embedded.option<ConfigOptionFloats>("filament_diameter");
    if (diameters && !diameters->values.empty() && maximum_tool >= diameters->values.size())
        throw std::runtime_error("This G-code selects a filament missing from its saved setup. Export it again from the slicer.");
    // Embedded profiles must construct their own H2C/Vortek nozzle groups.
    // Pre-initializing generic groups would prevent upstream from rebuilding
    // them when its real saved configuration is applied.
    if (diameters && !diameters->values.empty()) {
        processor.init_filament_maps_when_import_only_gcode();
        return;
    }
    DynamicPrintConfig defaults; defaults.apply(FullPrintConfig::defaults());
    const auto count = maximum_tool + 1;
    defaults.set_key_value("filament_diameter", new ConfigOptionFloats(count, 1.75));
    defaults.set_key_value("filament_map", new ConfigOptionInts(count, 1));
    defaults.set_key_value("filament_colour", new ConfigOptionStrings(count, "#808080"));
    defaults.set_key_value("filament_type", new ConfigOptionStrings(count, "PLA"));
    PrintConfig viewer_config; viewer_config.apply(defaults, true);
    processor.apply_config(viewer_config);
    processor.init_filament_maps_when_import_only_gcode();
}

struct PreviewBuild { json preview; std::set<int> tools; json roles; json tool_roles; std::size_t source_segments = 0; };
// `arena`: the slice's workers, when there are any; the detailed layer archive is then prepared on them.
PreviewBuild build_preview(const GCodeProcessorResult& processed, std::size_t max_segments, std::uint64_t revision,
                           const std::function<void()>& check_cancel, const fs::path& detail_path, bool binary_overview = false, std::size_t binary_segment_limit = 2000000,
                           tbb::task_arena* arena = nullptr, const json* routing = nullptr) {
        // Keep the existing segment/marker ABIs. Object spans are indexed by
        // the original processor move, before sorting, sampling or arc expansion.
        // Cap auxiliary data independently so unusual input can still be viewed.
        slice_statistics_detail::PreviewExtrusionTimes extrusion_times;
        struct ObjectSpan { std::size_t first, last; int label; };
        std::vector<ObjectSpan> objects;
        bool object_limit = false;
        int previous_object = -1;
        std::set<float> layer_z;
        std::size_t extrusion_segments = 0, travel_segments = 0, marker_count = 0;
        std::optional<float> previous_extrusion_z;
        for (std::size_t i = 1; i < processed.moves.size(); ++i) {
            if ((i & 1023) == 0) check_cancel();
            const auto& move = processed.moves[i];
            if (!move.position.allFinite()) throw std::runtime_error("Non-finite preview move");
            extrusion_times.include(move);
            if (move.type == EMoveType::Extrude) {
                if (move.object_label_id >= 0 && !object_limit) {
                    if (move.object_label_id == previous_object) objects.back().last = i;
                    else if (objects.size() < 65536) objects.push_back({i, i, move.object_label_id});
                    else object_limit = true;
                }
                previous_object = move.object_label_id;
                const float z = move.print_z > 0 ? move.print_z : move.position.z();
                if (z != previous_extrusion_z) {
                    layer_z.insert(z);
                    previous_extrusion_z = z;
                }
                extrusion_segments += (move.is_arc_move_with_interpolation_points() ? move.interpolation_points.size() : 0) + 1;
            } else if (move.type == EMoveType::Travel || move.type == EMoveType::Wipe) {
                travel_segments += (move.is_arc_move_with_interpolation_points() ? move.interpolation_points.size() : 0) + 1;
            } else if (move.type >= EMoveType::Retract && move.type <= EMoveType::Custom_GCode) {
                ++marker_count;
            }
        }
        const std::size_t source_segments = extrusion_segments + travel_segments;
        if(layer_z.empty())throw std::runtime_error("Export contains no extrusion layers");
        max_segments=std::clamp<std::size_t>(max_segments,1,200000);
        std::vector<float> heights(layer_z.begin(),layer_z.end());
        // Display preview. Unlike a uniform stride, this never leaves gaps in
        // printed paths (the desktop LegacyRenderer draws every move):
        // contiguous pieces of one path that stay within a small tolerance of
        // a straight line are joined first; a coarser tolerance is used only
        // when a plate still exceeds the budget; travel fills what remains.
        // Desktop's colour schemes (GCodeRenderer EViewType): Speed, Fan Speed,
        // Temperature, Flow (mm³/s), Layer Time and AUX Fan Speed, per move.
        // gcode_line: the G-code file's line (1-based) of the move it ends on, for desktop's G-code window.
        struct PreviewPiece { Vec3f a,b; std::size_t layer; int tool,role,type; float width,height,speed,fan,temperature,flow,layer_time,aux_fan; unsigned gcode_line; std::size_t source_move; };
        std::vector<PreviewPiece> extrusion, travel;
        extrusion.reserve(extrusion_segments);
        travel.reserve(travel_segments);
        // ExtrusionRole is a byte. Count moves with integers and serialize the
        // small report once, after the millions of move vertices are scanned.
        std::map<int, std::array<std::size_t, 256>> roles_by_tool;
        // Desktop's option markers (Retract … Custom G-code): x, y, z, layer, move type.
        struct PreviewMarker { Vec3f at; std::size_t layer; int type; std::size_t source_move; unsigned gcode_line; };
        std::vector<PreviewMarker> markers;
        markers.reserve(marker_count);
        float previous_z = heights.front();
        std::size_t previous_layer = 0;
        const auto layer_for = [&](float z) {
            if (z != previous_z) {
                const auto found = std::lower_bound(heights.begin(), heights.end(), z - 0.0001f);
                previous_layer = std::min<std::size_t>(found - heights.begin(), heights.size() - 1);
                previous_z = z;
            }
            return previous_layer;
        };
        for(std::size_t i=1;i<processed.moves.size();++i){if((i&1023)==0)check_cancel();const auto& m=processed.moves[i];
            if(m.type>=EMoveType::Retract&&m.type<=EMoveType::Custom_GCode){
                const float mz=m.print_z>0?m.print_z:m.position.z();
                markers.push_back({m.position,layer_for(mz),int(m.type),i,m.gcode_id});
                continue;}
            // Wipes draw like travel (desktop's Wipe option).
            if(m.type!=EMoveType::Extrude&&m.type!=EMoveType::Travel&&m.type!=EMoveType::Wipe)continue;
            if (m.type == EMoveType::Extrude) ++roles_by_tool[m.extruder_id][static_cast<std::uint8_t>(m.extrusion_role)];
            const float z=m.print_z>0?m.print_z:m.position.z();const auto layer=layer_for(z);
            Vec3f previous=processed.moves[i-1].position;auto& into=m.type==EMoveType::Extrude?extrusion:travel;
            auto segment=[&](const Vec3f& end){into.push_back({previous,end,layer,int(m.extruder_id),int(m.extrusion_role),int(m.type),m.width,m.height,
                m.feedrate,m.fan_speed,m.temperature,m.feedrate*m.mm3_per_mm,m.layer_duration,m.additional_fan_speed,m.gcode_id,i});previous=end;};
            // GCodeProcessor retains its last arc's interpolation vector on
            // later straight moves. Match upstream LegacyRenderer: only arc
            // path types consume that vector; a G1 is exactly prev -> current.
            if(m.is_arc_move_with_interpolation_points())for(const auto& p:m.interpolation_points)segment(p);
            segment(m.position);
        }
        std::set<int> tools;
        json roles = json::object(), tool_roles = json::object();
        std::array<std::size_t, 256> role_totals{};
        for (const auto& [tool, counts] : roles_by_tool) {
            tools.insert(tool);
            auto& serialized = tool_roles[std::to_string(tool)] = json::object();
            for (std::size_t role = 0; role < counts.size(); ++role) if (counts[role] != 0) {
                serialized[std::to_string(role)] = counts[role];
                role_totals[role] += counts[role];
            }
        }
        for (std::size_t role = 0; role < role_totals.size(); ++role)
            if (role_totals[role] != 0) roles[std::to_string(role)] = role_totals[role];

        json move_info = {{"schema_version", 1}, {"filaments", json::array()}, {"objects", json::array()}};
        for (int slot : tools) {
            json row = {{"slot", slot}};
            extrusion_times.append(row, slot, processed.print_statistics);
            // The move's extruder_id is a *filament* index. Only the verified
            // completed routing can identify a nozzle. A material that changes
            // groups has no unique answer on this processor. Standalone G-code
            // also has no verified routing (its viewer constructs defaults).
            if (routing) {
                for (const auto& route : routing->at("completed")) {
                    if (route.at("material") != slot + 1 || route.at("nozzles").size() != 1) continue;
                    const auto& nozzle = route.at("nozzles").front();
                    row["extruder"] = nozzle.at("logical_extruder");
                    row["group"] = nozzle.at("nozzle_group");
                }
            }
            move_info["filaments"].push_back(std::move(row));
        }
        if (!object_limit) {
            for (const auto& span : objects)
                move_info["objects"].push_back({span.first, span.last, span.label});
        }
        // Keep lossless layer data on disk. The iPad loads only the chosen
        // layer/section; the overview remains capped at 200k display segments.
        // ZIP compression avoids inflating a small G-code into hundreds of MB
        // of JSON. Each member is bounded, independently checksummed and keeps
        // source order, arc subdivisions, seams and material-change markers.
        // Complete binary output can reuse the detail archive's stable
        // layer/source order without allocating and sorting it again.
        std::vector<std::vector<const PreviewPiece*>> sorted_layer_pieces;
        if (!detail_path.empty()) {
            if (heights.size() > 60000) throw std::runtime_error("Too many layers for detailed preview");
            std::vector<std::vector<const PreviewPiece*>> layer_pieces(heights.size());
            std::vector<std::vector<const PreviewMarker*>> layer_markers(heights.size());
            std::size_t grouped = 0;
            for (const auto& p : extrusion) { if ((++grouped & 4095) == 0) check_cancel(); layer_pieces[p.layer].push_back(&p); }
            std::vector<std::size_t> extrusion_ends;
            extrusion_ends.reserve(layer_pieces.size());
            for (const auto& pieces : layer_pieces) extrusion_ends.push_back(pieces.size());
            for (const auto& p : travel) { if ((++grouped & 4095) == 0) check_cancel(); layer_pieces[p.layer].push_back(&p); }
            for (const auto& m : markers) { if ((++grouped & 4095) == 0) check_cancel(); layer_markers[m.layer].push_back(&m); }
            mz_zip_archive zip{};
            if (fs::exists(detail_path) || !mz_zip_writer_init_file_v2(&zip, detail_path.string().c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64))
                throw std::runtime_error("Cannot create detailed preview");
            bool zip_open = true;
            try {
                json manifest = {{"schema_version",1},{"revision",revision},{"layer_z",heights},{"layers",json::array()}};
                std::size_t members = 0;
                constexpr std::size_t segment_limit = 100000, marker_limit = 50000;
                // A section ready for the archive: compressed exactly as mz_zip_writer_add_mem(MZ_BEST_SPEED)
                // compresses it (same compressor, same settings), so the archive holds the same bytes
                // whether its layers were prepared one after another or side by side.
                struct Section { std::string name; std::size_t segments = 0, markers = 0, size = 0; std::uint32_t crc = 0; std::vector<unsigned char> packed; };
                struct Collect { std::vector<unsigned char>* out; };
                // One layer: sorted, written out and compressed. It reads and orders only that layer's own lists.
                const auto prepare = [&](std::size_t layer) {
                    check_cancel(); auto& pieces = layer_pieces[layer]; const auto& marks = layer_markers[layer];
                    std::size_t comparisons = 0;
                    // Both lists were built in source order, including each
                    // arc's subdivisions. A stable merge restores that order.
                    std::inplace_merge(pieces.begin(), pieces.begin() + extrusion_ends[layer], pieces.end(),
                        [&](auto a, auto b) { if ((++comparisons & 4095) == 0) check_cancel(); return a->source_move < b->source_move; });
                    const auto parts = std::max<std::size_t>({1,(pieces.size()+segment_limit-1)/segment_limit,(marks.size()+marker_limit-1)/marker_limit});
                    std::vector<Section> sections; sections.reserve(parts);
                    for (std::size_t part = 0; part < parts; ++part) {
                        check_cancel();
                        const auto start = std::min(part*segment_limit,pieces.size()), end = std::min(start+segment_limit,pieces.size());
                        const auto mstart = std::min(part*marker_limit,marks.size()), mend = std::min(mstart+marker_limit,marks.size());
                        std::vector<unsigned char> bytes; bytes.reserve(32+(end-start)*160+(mend-mstart)*56);
                        auto integer=[&](std::uint64_t value,unsigned size){for(unsigned i=0;i<size;++i)bytes.push_back(static_cast<unsigned char>(value>>(i*8)));};
                        auto number=[&](double value){std::uint64_t bits;static_assert(sizeof(bits)==sizeof(value));std::memcpy(&bits,&value,sizeof(bits));integer(bits,8);};
                        for (const char c : std::string("STLPVW01")) bytes.push_back(c);
                        integer(revision,8);integer(layer,4);integer(end-start,4);integer(mend-mstart,4);integer(heights.size(),4);
                        for (std::size_t i=start;i<end;++i) { if((i&1023)==0)check_cancel();const auto& p=*pieces[i];
                            for(double v : {double(p.a.x()),double(p.a.y()),double(p.a.z()),double(p.b.x()),double(p.b.y()),double(p.b.z()),
                                double(p.layer),double(p.tool),double(p.role),double(p.type),double(p.width),double(p.height),double(p.speed),double(p.fan),
                                double(p.temperature),double(p.flow),double(p.layer_time),double(p.aux_fan),double(p.gcode_line),double(p.source_move)}) number(v);
                        }
                        for (std::size_t i=mstart;i<mend;++i) {const auto& m=*marks[i];
                            for(double v : {double(m.at.x()),double(m.at.y()),double(m.at.z()),double(m.layer),double(m.type),double(m.source_move),double(m.gcode_line)})number(v);
                        }
                        Section section; section.name="layers/"+std::to_string(layer)+"/"+std::to_string(part)+".bin";
                        section.segments=end-start; section.markers=mend-mstart; section.size=bytes.size();
                        section.crc=std::uint32_t(mz_crc32(MZ_CRC32_INIT,bytes.data(),bytes.size()));
                        section.packed.reserve(bytes.size()/6+1024);
                        Collect collect{&section.packed};
                        // A section always holds its 32-byte header, so it is never one of the three-byte members miniz stores as they are.
                        if(!tdefl_compress_mem_to_output(bytes.data(),bytes.size(),[](const void* data,int length,void* user){
                                auto& out=*static_cast<Collect*>(user)->out; const auto* from=static_cast<const unsigned char*>(data); out.insert(out.end(),from,from+length); return MZ_TRUE; },
                            &collect,int(tdefl_create_comp_flags_from_zip_params(MZ_BEST_SPEED,-15,MZ_DEFAULT_STRATEGY))))
                            throw std::runtime_error("Cannot save detailed preview section");
                        sections.push_back(std::move(section));
                    }
                    return sections;
                };
                // Always in layer order, on one thread at a time.
                const auto store = [&](std::vector<Section>& sections) {
                    if ((members += sections.size()) > 60000) throw std::runtime_error("Too many detailed preview sections");
                    json part_counts = json::array();
                    for (auto& section : sections) {
                        check_cancel();
                        if(!mz_zip_writer_add_mem_ex(&zip,section.name.c_str(),section.packed.data(),section.packed.size(),nullptr,0,
                                mz_uint(MZ_BEST_SPEED)|MZ_ZIP_FLAG_COMPRESSED_DATA,section.size,section.crc))throw std::runtime_error("Cannot save detailed preview section");
                        part_counts.push_back({{"segments",section.segments},{"markers",section.markers}});
                    }
                    manifest["layers"].push_back(part_counts);
                };
                if (arena) {
                    // Layers are prepared on the slice's own workers, a bounded number at a time, and stored in order.
                    arena->execute([&] {
                        std::size_t next = 0;
                        tbb::parallel_pipeline(std::size_t(std::max(1, arena->max_concurrency())),
                            tbb::make_filter<void, std::size_t>(tbb::filter_mode::serial_in_order, [&](tbb::flow_control& control) -> std::size_t {
                                if (next >= heights.size()) { control.stop(); return 0; }
                                return next++; }) &
                            tbb::make_filter<std::size_t, std::vector<Section>>(tbb::filter_mode::parallel, [&](std::size_t layer) { return prepare(layer); }) &
                            tbb::make_filter<std::vector<Section>, void>(tbb::filter_mode::serial_in_order, [&](std::vector<Section> sections) { store(sections); }));
                    });
                } else {
                    for (std::size_t layer = 0; layer < heights.size(); ++layer) { auto sections = prepare(layer); store(sections); }
                }
                manifest["move_info"] = move_info;
                auto text = manifest.dump();
                if (text.size() > 4 * 1024 * 1024) {
                    // Preserve the existing manifest bound and geometry even
                    // when optional display data would exceed that limit.
                    manifest.erase("move_info");
                    move_info = nullptr;
                    text = manifest.dump();
                }
                if(text.size()>4*1024*1024 || !mz_zip_writer_add_mem(&zip,"manifest.json",text.data(),text.size(),MZ_BEST_SPEED) || !mz_zip_writer_finalize_archive(&zip))
                    throw std::runtime_error("Cannot finish detailed preview");
                const bool ended=mz_zip_writer_end(&zip);zip_open=false;
                if(!ended)throw std::runtime_error("Cannot close detailed preview");
            } catch (...) {
                if(zip_open)mz_zip_writer_end(&zip);
                std::error_code ignored;fs::remove(detail_path,ignored);throw;
            }
            // Retain the buckets only for complete binary output. Legacy
            // and over-cap paths release them at the original boundary.
            if (binary_overview && source_segments <= std::min<std::size_t>(binary_segment_limit, 2000000) && markers.size() <= 250000)
                sorted_layer_pieces = std::move(layer_pieces);
        }
        // The opt-in binary form writes every source segment, in the same
        // layer/source order as the lossless layer archive. Never publish an
        // incomplete file or overwrite an existing artifact.
        binary_segment_limit = std::min<std::size_t>(binary_segment_limit, 2000000);
        if (binary_overview && source_segments <= binary_segment_limit && markers.size() <= 250000) {
            const fs::path final = detail_path.parent_path() / "preview-overview.bin";
            const fs::path partial = detail_path.parent_path() / "preview-overview.bin.partial";
            if (fs::exists(final) || fs::exists(partial)) throw std::runtime_error("Preview overview already exists");
            const int fd = ::open(partial.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
            if (fd < 0) throw std::runtime_error("Cannot create binary preview");
            FILE* stream = ::fdopen(fd, "wb");
            if (!stream) { ::close(fd); std::error_code ignored; fs::remove(partial, ignored); throw std::runtime_error("Cannot open binary preview"); }
            struct Cleanup { FILE* file; fs::path partial, final; bool published=false, keep=false; ~Cleanup(){ if(file) std::fclose(file); std::error_code ignored; fs::remove(partial, ignored); if(published && !keep) fs::remove(final, ignored); } } cleanup{stream, partial, final};
            Digest digest;
            std::vector<unsigned char> buffer; buffer.reserve(65536);
            auto flush = [&] { if (!buffer.empty()) { check_cancel(); if (std::fwrite(buffer.data(), 1, buffer.size(), stream) != buffer.size()) throw std::runtime_error("Cannot write binary preview"); digest.add(buffer.data(), buffer.size()); buffer.clear(); } };
            auto integer = [&](std::uint64_t value, unsigned size) { for (unsigned i=0;i<size;++i) buffer.push_back(static_cast<unsigned char>(value >> (8*i))); };
            auto number = [&](double value) { if (!std::isfinite(value)) throw std::runtime_error("Non-finite preview value"); std::uint64_t bits; std::memcpy(&bits,&value,8); integer(bits,8); };
            for (const char c : std::string("STOVW001")) buffer.push_back(c);
            integer(revision,8); integer(heights.size(),4); integer(source_segments,4); integer(markers.size(),4); integer(20,4);
            std::size_t written_segments=0;
            auto append_piece = [&](const PreviewPiece& p) {
                if ((written_segments++&1023)==0) check_cancel();
                for (double v : {double(p.a.x()),double(p.a.y()),double(p.a.z()),double(p.b.x()),double(p.b.y()),double(p.b.z()),
                    double(p.layer),double(p.tool),double(p.role),double(p.type),double(p.width),double(p.height),double(p.speed),double(p.fan),
                    double(p.temperature),double(p.flow),double(p.layer_time),double(p.aux_fan),double(p.gcode_line),double(p.source_move)}) number(v);
                if(buffer.size()>=65536) flush();
            };
            if (!sorted_layer_pieces.empty()) {
                // Ascending layer order followed by the stable merge keeps
                // the same chronology as the detailed preview, including arcs.
                for (const auto& pieces : sorted_layer_pieces)
                    for (const auto* piece : pieces) append_piece(*piece);
            } else {
                // Calls without a detail archive retain the original ordering.
                std::vector<const PreviewPiece*> ordered; ordered.reserve(source_segments);
                for (const auto& p : extrusion) ordered.push_back(&p);
                for (const auto& p : travel) ordered.push_back(&p);
                std::size_t comparisons=0;
                std::stable_sort(ordered.begin(), ordered.end(), [&](auto a,auto b){if((++comparisons&4095)==0)check_cancel();return a->layer!=b->layer?a->layer<b->layer:a->source_move<b->source_move;});
                for (const auto* piece : ordered) append_piece(*piece);
            }
            std::size_t marker_comparisons=0;
            std::stable_sort(markers.begin(), markers.end(), [&](const auto& a,const auto& b){if((++marker_comparisons&4095)==0)check_cancel();return a.layer!=b.layer?a.layer<b.layer:a.source_move<b.source_move;});
            for (std::size_t i=0;i<markers.size();++i) { if((i&1023)==0) check_cancel();const auto& m=markers[i];
                for(double v : {double(m.at.x()),double(m.at.y()),double(m.at.z()),double(m.layer),double(m.type),double(m.source_move),double(m.gcode_line)}) number(v);
                if(buffer.size()>=65536) flush();
            }
            flush(); check_cancel();
            if (std::fflush(stream) != 0) throw std::runtime_error("Cannot flush binary preview");
            const bool closed = std::fclose(stream) == 0; cleanup.file = nullptr;
            if (!closed) throw std::runtime_error("Cannot close binary preview");
            const auto hash=digest.finish(); check_cancel();
            if (::renameatx_np(AT_FDCWD, partial.c_str(), AT_FDCWD, final.c_str(), RENAME_EXCL) != 0)
                throw std::runtime_error("Cannot publish binary preview");
            cleanup.published = true;
            const std::uint64_t byte_count=32+std::uint64_t(source_segments)*160+std::uint64_t(markers.size())*56;
            json preview={{"schema_version",1},{"revision",revision},{"layer_z",heights},{"segments",json::array()},{"markers",json::array()},
                {"segment_schema",{"x0","y0","z0","x1","y1","z1","layer","tool","role","type","width","height","speed","fan","temperature","flow","layer_time","aux_fan","gcode_line","source_move"}},
                {"marker_schema",{"x","y","z","layer","type","source_move","gcode_line"}},
                {"source_segment_count",source_segments},{"extrusion_segment_count",extrusion.size()}, {"display_only_sampling",false},{"sampling_stride",1},{"travel_sampled",false},
                {"binary_overview",{{"schema_version",1},{"file","preview-overview.bin"},{"sha256",hash},{"segments",source_segments},{"markers",markers.size()},{"bytes",byte_count},{"complete",true}}}};
            cleanup.keep = true;
            if (!move_info.is_null()) preview["move_info"] = std::move(move_info);
            return {std::move(preview),std::move(tools),std::move(roles),std::move(tool_roles),source_segments};
        }
        // Joins runs whose every interior point lies within `tolerance` mm of
        // the run's chord, keeping layer, tool, role, width and height.
        auto simplify=[&](const std::vector<PreviewPiece>& pieces,float tolerance){
            std::vector<PreviewPiece> out;out.reserve(pieces.size());std::vector<Vec3f> interior;
            for(std::size_t i=0;i<pieces.size();++i){if((i&4095)==0)check_cancel();const auto& p=pieces[i];
                if(!out.empty()){auto& run=out.back();
                    // Joined runs keep one colour in every scheme: speed and flow within 1 %.
                    auto close=[](float a,float b){return std::abs(a-b)<=0.01f*std::max(std::abs(a),std::abs(b))+1e-6f;};
                    // Never merge across an intervening travel, retract or marker.
                    // Arc pieces can share a move index; consecutive moves may join.
                    const bool continuous=p.source_move==run.source_move||p.source_move==run.source_move+1;
                    const bool joins=continuous&&processed.moves[p.source_move].object_label_id==processed.moves[run.source_move].object_label_id&&
                        run.b.isApprox(p.a,1e-5f)&&run.layer==p.layer&&run.tool==p.tool&&run.role==p.role&&
                        std::abs(run.width-p.width)<=0.005f&&std::abs(run.height-p.height)<=0.0005f&&close(run.speed,p.speed)&&
                        close(run.flow,p.flow)&&std::abs(run.fan-p.fan)<0.5f&&std::abs(run.aux_fan-p.aux_fan)<0.5f&&std::abs(run.temperature-p.temperature)<0.5f&&interior.size()<64;
                    if(joins){const Vec3f chord=p.b-run.a;const float length=chord.norm();bool straight=length>1e-6f;
                        if(straight){interior.push_back(p.a);for(const auto& q:interior)if((q-run.a).cross(chord).norm()/length>tolerance){straight=false;break;}
                            if(!straight)interior.pop_back();}
                        if(straight){run.b=p.b;run.gcode_line=p.gcode_line;run.source_move=p.source_move;continue;}}}
                interior.clear();out.push_back(p);}
            return out;};
        if (binary_overview) {
            // The capped overview takes only extrusion runs. Count each
            // layer's rows and place them in their existing source order.
            std::vector<std::size_t> layer_offsets(heights.size() + 1);
            for (std::size_t i = 0; i < extrusion.size(); ++i) {
                if ((i & 4095) == 0) check_cancel();
                ++layer_offsets[extrusion[i].layer + 1];
            }
            for (std::size_t i = 1; i < layer_offsets.size(); ++i) layer_offsets[i] += layer_offsets[i - 1];
            std::vector<const PreviewPiece*> ordered(extrusion.size());
            for (std::size_t i = 0; i < extrusion.size(); ++i) {
                if ((i & 4095) == 0) check_cancel();
                const auto& piece = extrusion[i];
                ordered[layer_offsets[piece.layer]++] = &piece;
            }
            json preview={{"schema_version",1},{"revision",revision},{"layer_z",heights},{"segments",json::array()},{"markers",json::array()},
                {"segment_schema",{"x0","y0","z0","x1","y1","z1","layer","tool","role","type","width","height","speed","fan","temperature","flow","layer_time","aux_fan","gcode_line","source_move"}},
                {"marker_schema",{"x","y","z","layer","type","source_move","gcode_line"}},
                {"source_segment_count",source_segments},{"extrusion_segment_count",extrusion.size()},{"display_only_sampling",true},{"sampling_stride",1},{"travel_sampled",true},
                {"overview_contiguous_prefix",false},
                {"binary_overview",{{"schema_version",1},{"complete",false},{"reason",source_segments>binary_segment_limit?"segment_limit":"marker_limit"}}}};
            auto append_run=[&](std::size_t begin,std::size_t end) {
                for(std::size_t i=begin;i<end;++i) {if((i&1023)==0)check_cancel();const auto& p=*ordered[i];
                    preview["segments"].push_back({p.a.x(),p.a.y(),p.a.z(),p.b.x(),p.b.y(),p.b.z(),p.layer,p.tool,p.role,p.type,p.width,p.height,p.speed,p.fan,p.temperature,p.flow,p.layer_time,p.aux_fan,p.gcode_line,p.source_move});}
            };
            struct Run { std::size_t begin, end; int priority; };
            std::vector<std::vector<Run>> layer_runs(heights.size());
            for(std::size_t begin=0;begin<ordered.size();) {
                check_cancel(); std::size_t end=begin+1;
                while(end<ordered.size()) {
                    if((end&4095)==0)check_cancel();const auto& a=*ordered[end-1];const auto& b=*ordered[end];
                    // A removed travel or wipe still splits an extrusion run
                    // because its original move index leaves a gap.
                    if(a.layer!=b.layer||a.tool!=b.tool||a.role!=b.role||
                       b.source_move>a.source_move+1||!a.b.isApprox(b.a,1e-5f)) break;
                    ++end;
                }
                const auto* p=ordered[begin];
                const int priority = p->role == int(erExternalPerimeter) ? 0 : 1;
                layer_runs[p->layer].push_back({begin,end,priority});
                begin=end;
            }
            std::vector<std::size_t> active;
            for(std::size_t layer=0;layer<layer_runs.size();++layer)
                if (!layer_runs[layer].empty()) active.push_back(layer);
            // If the budget is smaller than the layer count, spread the
            // representable layers evenly over the full height.
            const std::size_t slots=std::min(max_segments,active.size());
            std::vector<std::size_t> selected_layers;
            if(slots==1) selected_layers.push_back(active.front());
            else for(std::size_t i=0;i<slots;++i) selected_layers.push_back(active[i*(active.size()-1)/(slots-1)]);
            std::vector<std::size_t> selected; selected.reserve(max_segments);
            std::size_t partial_runs=0, partial_segments=0;
            for(std::size_t n=0;n<selected_layers.size();++n) {
                check_cancel();const auto layer=selected_layers[n];
                const std::size_t quota=max_segments/slots+(n<max_segments%slots?1:0);
                auto& runs=layer_runs[layer];
                std::size_t run_comparisons=0;
                std::stable_sort(runs.begin(),runs.end(),[&](const auto& a,const auto& b){if((++run_comparisons&4095)==0)check_cancel();return a.priority<b.priority;});
                std::size_t used=0; bool has_extrusion=false;
                for(const auto& run:runs) {
                    check_cancel();
                    const auto length=run.end-run.begin;
                    if(length<=quota-used) {for(auto i=run.begin;i<run.end;++i)selected.push_back(i);used+=length;has_extrusion=true;}
                }
                // Only when no complete extrusion fits, retain a contiguous
                // prefix of one extrusion and explicitly mark it partial.
                if(!has_extrusion && quota>used) {
                    auto run = runs.begin();
                    if(run!=runs.end()) {
                        const auto count=std::min(quota-used,run->end-run->begin);
                        for(auto i=run->begin;i<run->begin+count;++i)selected.push_back(i);
                        if(count<run->end-run->begin){++partial_runs;partial_segments+=count;}
                    }
                }
            }
            std::sort(selected.begin(),selected.end());
            for(auto i:selected)append_run(i,i+1);
            const bool single_prefix=partial_runs==1 && selected.size()==partial_segments;
            preview["overview_contiguous_prefix"] = single_prefix;
            preview["overview_prefix_segments"] = single_prefix ? partial_segments : 0;
            preview["overview_partial_run_count"] = partial_runs;
            preview["overview_partial_segments"] = partial_segments;
            preview["overview_represented_layers"] = selected_layers.size();
            // A marker belongs only to a retained adjacent source move on its
            // layer at that segment's actual endpoint. Never draw unrelated
            // higher-layer seams or markers detached from their path.
            using DrawnEndpoint = std::tuple<std::size_t,std::size_t,float,float,float>;
            std::set<DrawnEndpoint> drawn;
            for(auto i:selected) {
                const auto* p=ordered[i];
                for(const auto& point:{p->a,p->b}) drawn.emplace(p->layer,p->source_move,point.x(),point.y(),point.z());
            }
            std::size_t marker_comparisons=0;
            std::stable_sort(markers.begin(),markers.end(),[&](const auto& a,const auto& b){if((++marker_comparisons&4095)==0)check_cancel();return a.layer!=b.layer?a.layer<b.layer:a.source_move<b.source_move;});
            for(std::size_t i=0;i<markers.size() && preview["markers"].size()<100000;++i) {
                if((i&1023)==0)check_cancel();const auto& m=markers[i];bool attached=false;
                for(int delta=-1;delta<=1 && !attached;++delta) {
                    if(delta<0 && m.source_move==0)continue;
                    const auto source=delta<0?m.source_move-1:m.source_move+std::size_t(delta);
                    attached=drawn.count(DrawnEndpoint{m.layer,source,m.at.x(),m.at.y(),m.at.z()})!=0;
                }
                if(attached) preview["markers"].push_back({m.at.x(),m.at.y(),m.at.z(),m.layer,m.type,m.source_move,m.gcode_line});
            }
            if (!move_info.is_null()) preview["move_info"] = std::move(move_info);
            return {std::move(preview),std::move(tools),std::move(roles),std::move(tool_roles),source_segments};
        }
        std::vector<PreviewPiece> shown=simplify(extrusion,0.002f);bool reduced=false;
        for(const float tolerance:{0.02f,0.05f,0.1f})if(shown.size()>max_segments){shown=simplify(extrusion,tolerance);reduced=true;}
        std::size_t stride=1;
        if(shown.size()>max_segments){stride=(shown.size()+max_segments-1)/max_segments;std::vector<PreviewPiece> kept;kept.reserve(max_segments);
            for(std::size_t i=0;i<shown.size()&&kept.size()<max_segments;i+=stride)kept.push_back(shown[i]);shown.swap(kept);reduced=true;}
        const std::size_t room=max_segments-shown.size();const std::size_t travel_stride=travel.empty()||room==0?1:std::max<std::size_t>(1,(travel.size()+room-1)/room);
        if(room>0)for(std::size_t i=0;i<travel.size()&&shown.size()<max_segments;i+=travel_stride)shown.push_back(travel[i]);
        // Budgeting is geometry-only. Restore each layer's actual move order
        // before export; stable ties preserve a move's arc interpolation order.
        std::stable_sort(shown.begin(),shown.end(),[](const PreviewPiece& a,const PreviewPiece& b){
            return a.layer!=b.layer?a.layer<b.layer:a.source_move<b.source_move;});
        json preview={{"schema_version",1},{"revision",revision},{"layer_z",heights},{"segments",json::array()},
                      {"segment_schema",{"x0","y0","z0","x1","y1","z1","layer","tool","role","type","width","height",
                                         "speed","fan","temperature","flow","layer_time","aux_fan","gcode_line","source_move"}},
                      {"source_segment_count",source_segments},{"display_only_sampling",reduced},{"sampling_stride",stride},
                      {"extrusion_segment_count",extrusion.size()},{"travel_sampled",room==0?!travel.empty():travel_stride>1}};
        auto& rows=preview["segments"];
        // At most 100 000 markers, evenly picked when there are more.
        const std::size_t marker_stride=markers.size()>100000?(markers.size()+99999)/100000:1;
        preview["marker_schema"]={"x","y","z","layer","type","source_move","gcode_line"};
        preview["markers"]=json::array();
        for(std::size_t i=0;i<markers.size();i+=marker_stride){const auto& k=markers[i];
            preview["markers"].push_back({k.at.x(),k.at.y(),k.at.z(),k.layer,k.type,k.source_move,k.gcode_line});}
        for(const auto& p:shown)rows.push_back({p.a.x(),p.a.y(),p.a.z(),p.b.x(),p.b.y(),p.b.z(),p.layer,p.tool,p.role,p.type,p.width,p.height,
                                                 p.speed,p.fan,p.temperature,p.flow,p.layer_time,p.aux_fan,p.gcode_line,p.source_move});
        if (!move_info.is_null()) preview["move_info"] = std::move(move_info);
        return {std::move(preview), std::move(tools), std::move(roles), std::move(tool_roles), source_segments};
}
} // namespace

std::string DocumentSession::gcode_preview(const std::string& path, const std::string& output_directory, int plate, bool binary_overview, std::size_t binary_segment_limit, std::size_t max_preview_segments) {
    fs::path file(path);
    const fs::path directory(output_directory);
    const auto name = lower_file_name(path);
    if (plate < 0) throw std::invalid_argument("Plate must be 1 or more");
    json sliced_plates;
    if (ends_with(name, ".3mf")) {
        // Desktop's sliced 3MF (PartPlateList::load_gcode_files): each plate's
        // Metadata/plate_N.gcode; the first sliced plate unless one is chosen.
        if (!fs::is_regular_file(file)) throw std::runtime_error("The 3MF file is missing.");
        const auto package = inspect_package(path, false);
        std::map<int, std::string> gcodes;
        for (const auto& part : package.at("parts")) {
            const auto entry = part.get<std::string>();
            static const std::string prefix = "Metadata/plate_", suffix = ".gcode";
            if (entry.size() <= prefix.size() + suffix.size() || entry.rfind(prefix, 0) != 0 || !ends_with(entry, suffix)) continue;
            const auto digits = entry.substr(prefix.size(), entry.size() - prefix.size() - suffix.size());
            if (digits.empty() || digits.size() > 3 || !std::all_of(digits.begin(), digits.end(), [](unsigned char c) { return std::isdigit(c); })) continue;
            if (const int number = std::stoi(digits); number > 0) gcodes.emplace(number, entry);
        }
        if (gcodes.empty()) throw std::runtime_error("This 3MF has no sliced plate. Open it as a project instead.");
        const int chosen = plate > 0 ? plate : gcodes.begin()->first;
        const auto found = gcodes.find(chosen);
        if (found == gcodes.end()) throw std::runtime_error("Plate " + std::to_string(chosen) + " of this 3MF isn't sliced.");
        sliced_plates = json::array();
        for (const auto& entry : gcodes) sliced_plates.push_back(entry.first);
        fs::create_directories(directory);
        if (fs::exists(directory / "preview.json")) throw std::runtime_error("A G-code preview already exists there");
        file = directory / ("plate_" + std::to_string(chosen) + ".gcode");
        if (fs::exists(file)) throw std::runtime_error("A G-code preview already exists there");
        mz_zip_archive zip{};
        if (!open_zip_reader(&zip, path)) throw std::runtime_error("Malformed or unreadable 3MF ZIP");
        struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&zip};
        const int index = mz_zip_reader_locate_file(&zip, found->second.c_str(), nullptr, MZ_ZIP_FLAG_CASE_SENSITIVE);
        mz_zip_archive_file_stat stat{};
        if (index < 0 || !mz_zip_reader_file_stat(&zip, mz_uint(index), &stat)) throw std::runtime_error("The 3MF's G-code couldn't be read.");
        if (stat.m_is_encrypted || !stat.m_is_supported) throw std::runtime_error("The 3MF's G-code couldn't be read.");
        if (stat.m_uncomp_size > std::uint64_t(1) << 31) throw std::runtime_error("The G-code file is too large to show.");
        struct Sink { std::ofstream out; const std::atomic<bool>* cancel; bool canceled = false; } sink{std::ofstream(file, std::ios::binary | std::ios::trunc), &state_->cancel_requested};
        if (!sink.out) throw std::runtime_error("Cannot create " + file.string());
        const bool extracted = mz_zip_reader_extract_to_callback(&zip, mz_uint(index), [](void* opaque, mz_uint64, const void* data, size_t size) -> size_t {
            auto* to = static_cast<Sink*>(opaque);
            if (to->cancel->load()) { to->canceled = true; return 0; }
            to->out.write(static_cast<const char*>(data), std::streamsize(size));
            return to->out ? size : 0;
        }, &sink, 0);
        sink.out.close();
        if (sink.canceled) { std::error_code ignored; fs::remove(file, ignored); throw CanceledException(); }
        if (!extracted || !sink.out) { std::error_code ignored; fs::remove(file, ignored); throw std::runtime_error("The 3MF's G-code couldn't be read."); }
        plate = chosen;
    } else if (!ends_with(name, ".gcode")) throw std::runtime_error("Choose a .gcode file.");
    if (!fs::is_regular_file(file)) throw std::runtime_error("The G-code file is missing.");
    if (fs::file_size(file) > std::uintmax_t(1) << 31) throw std::runtime_error("The G-code file is too large to show.");
    fs::create_directories(directory);
    const auto preview_path = directory / "preview.json";
    if (fs::exists(preview_path)) throw std::runtime_error("A G-code preview already exists there");
    const auto revision = this->revision();
    set_resources_dir(state_->resources);
    CNumericLocalesSetter locale;
    GCodeProcessor processor;
    auto cancel = [this] { if (state_->cancel_requested.load()) throw CanceledException(); };
    prepare_standalone_viewer(processor, file.string(), cancel);
    processor.process_file(file.string(), cancel);
    const auto& processed = processor.get_result();
    auto built = build_preview(processed, max_preview_segments, revision, [this] { if (state_->cancel_requested.load()) throw CanceledException(); }, directory / "preview-layers.zip", binary_overview, binary_segment_limit);
    struct OverviewCleanup {
        fs::path path, preview; bool keep = false;
        ~OverviewCleanup() { if (!keep) { std::error_code ignored; if (!path.empty()) fs::remove(path, ignored); fs::remove(preview, ignored); } }
    } overview_cleanup{binary_overview && built.preview["binary_overview"].value("complete", false) ? directory / "preview-overview.bin" : fs::path{}, preview_path};
    write_file(preview_path, built.preview.dump());
    json warnings = json::array();
    for (const auto& warning : processed.warnings) if (warnings.size() < 256) warnings.push_back({{"message", warning.msg}, {"level", warning.level}});
    // Parse only explicitly stored metadata, without FullPrintConfig defaults.
    // The processor's defaults (including colors) are not source-file facts.
    DynamicPrintConfig source_metadata;
    try { source_metadata.load_from_gcode_file(file.string(), ForwardCompatibilitySubstitutionRule::EnableSilent); }
    catch (const Slic3r::RuntimeError&) { source_metadata.clear(); }
    if (state_->cancel_requested.load()) throw CanceledException();
    const auto* source_colors = source_metadata.option<ConfigOptionStrings>("filament_colour");
    const auto* source_names = source_metadata.option<ConfigOptionStrings>("filament_settings_id");
    const auto* source_printer = source_metadata.option<ConfigOptionString>("printer_settings_id");
    json result{{"preview_path", preview_path.string()}, {"revision", revision}, {"estimated_seconds", processed.print_statistics.modes[0].time},
                {"layers", built.preview["layer_z"].size()}, {"tools", built.tools}, {"move_count", processed.moves.size()},
                // Source-file metadata only. Empty preset IDs remain unknown;
                // never substitute the currently open project's names/colors.
                {"filament_count", processed.filaments_count},
                {"filament_colors", source_colors ? json(source_colors->values) : json::array()},
                {"filament_names", source_names ? json(source_names->values) : json::array()},
                {"printer_profile_name", source_printer ? source_printer->value : std::string()},
                {"warnings", warnings}};
    if (!sliced_plates.is_null()) { result["plates"] = sliced_plates; result["plate"] = plate; result["gcode_path"] = file.string(); }
    const auto encoded = result.dump(); overview_cleanup.keep = true;
    return encoded;
}

std::string DocumentSession::export_toolpaths_obj(const std::string& gcode_path, const std::string& obj_path, const std::string& options_text) const {
    const fs::path file(gcode_path), out(obj_path);
    auto lower_extension = [](const fs::path& path) {
        auto ext = path.extension().string();
        std::transform(ext.begin(), ext.end(), ext.begin(), [](unsigned char c) { return char(std::tolower(c)); });
        return ext;
    };
    if (lower_extension(file) != ".gcode") throw std::runtime_error("Choose a .gcode file.");
    if (!fs::is_regular_file(file)) throw std::runtime_error("The G-code file is missing.");
    if (lower_extension(out) != ".obj") throw std::invalid_argument("The toolpaths file must end in .obj");
    if (!out.has_parent_path() || !fs::is_directory(out.parent_path())) throw std::invalid_argument("The toolpaths folder is missing");
    const json options = options_text.empty() ? json::object() : json::parse(options_text);
    const int first_layer = options.value("first_layer", 0), last_layer = options.value("last_layer", std::numeric_limits<int>::max());
    const unsigned last_line = options.value("last_line", 0u);
    std::set<int> hidden_roles, hidden_tools;
    for (const auto& role : options.value("hidden_roles", json::array())) hidden_roles.insert(role.get<int>());
    for (const auto& tool : options.value("hidden_tools", json::array())) hidden_tools.insert(tool.get<int>());
    const json color = options.value("color", json::object());
    const std::string mode = color.value("mode", std::string("material")), value = color.value("value", std::string());
    if (mode != "material" && mode != "feature" && mode != "object" && mode != "range") throw std::invalid_argument("Unknown toolpath color scheme");
    std::vector<Vec3f> palette;
    for (const auto& rgb : color.value("palette", json::array())) {
        if (!rgb.is_array() || rgb.size() < 3) throw std::invalid_argument("A palette color needs red, green and blue");
        palette.emplace_back(std::clamp(rgb[0].get<float>(), 0.f, 1.f), std::clamp(rgb[1].get<float>(), 0.f, 1.f), std::clamp(rgb[2].get<float>(), 0.f, 1.f));
    }
    if (palette.empty()) palette.emplace_back(0.6f, 0.6f, 0.6f);
    std::map<int, std::size_t> object_colors;
    if (mode == "object") {
        const auto labels = color.value("object_labels", std::vector<int>{});
        if (labels.size() + 1 != palette.size() || labels.size() > 64) throw std::invalid_argument("Invalid object color palette");
        for (std::size_t i = 0; i < labels.size(); ++i) object_colors.emplace(labels[i], i);
    }
    const json range = color.value("range", json::array({0.0, 0.0}));
    const float low = range.size() == 2 ? range[0].get<float>() : 0.f, high = range.size() == 2 ? range[1].get<float>() : 0.f;
    static const std::map<std::string, int> range_values{{"height",0},{"width",1},{"speed",2},{"fan",3},{"temperature",4},{"flow",5},{"layer_time",6},{"aux_fan",7}};
    const auto range_value = range_values.find(value);
    if (mode == "range" && range_value == range_values.end()) throw std::invalid_argument("Unknown toolpath color value");

    set_resources_dir(state_->resources);
    CNumericLocalesSetter locale;
    GCodeProcessor processor;
    auto check_cancel = [this] { if (state_->cancel_requested.load()) throw CanceledException(); };
    prepare_standalone_viewer(processor, file.string(), check_cancel);
    processor.process_file(file.string(), check_cancel);
    const auto& processed = processor.get_result();
    // Preview's layer numbering (build_preview): the extrusion heights, lowest first.
    std::set<float> layer_z;
    for (std::size_t i = 1; i < processed.moves.size(); ++i) {
        const auto& m = processed.moves[i];
        if (m.type == EMoveType::Extrude) layer_z.insert(m.print_z > 0 ? m.print_z : m.position.z());
    }
    if (layer_z.empty()) throw std::runtime_error("The G-code has no extrusions to export.");
    const std::vector<float> heights(layer_z.begin(), layer_z.end());

    // Desktop's solid toolpath (add_vertices_as_solid): a diamond section with
    // the nozzle path on its top corner. Colours are 8-bit keys, one material each.
    struct Bead { Vec3f a, b; float width, height; std::uint32_t key; };
    constexpr std::size_t max_beads = 4000000;
    std::vector<Bead> beads;
    auto key_of = [](const Vec3f& rgb) {
        auto byte = [](float v) { return std::uint32_t(std::lround(std::clamp(v, 0.f, 1.f) * 255.f)); };
        return byte(rgb.x()) << 16 | byte(rgb.y()) << 8 | byte(rgb.z());
    };
    for (std::size_t i = 1; i < processed.moves.size(); ++i) {
        if ((i & 4095) == 0) check_cancel();
        const auto& m = processed.moves[i];
        if (m.type != EMoveType::Extrude || !(m.width > 0) || !(m.height > 0)) continue;
        const float z = m.print_z > 0 ? m.print_z : m.position.z();
        const int layer = int(std::min<std::size_t>(std::lower_bound(heights.begin(), heights.end(), z - 0.0001f) - heights.begin(), heights.size() - 1));
        if (layer < first_layer || layer > last_layer) continue;
        if (layer == last_layer && last_line > 0 && m.gcode_id > last_line) continue;
        const int role = int(m.extrusion_role), tool = int(m.extruder_id);
        if (hidden_roles.count(role) || hidden_tools.count(tool)) continue;
        Vec3f rgb;
        if (mode == "material") rgb = palette[tool >= 0 && std::size_t(tool) < palette.size() - 1 ? std::size_t(tool) : palette.size() - 1];
        else if (mode == "feature") rgb = palette[std::size_t(std::abs(role)) % palette.size()];
        else if (mode == "object") {
            const auto it = object_colors.find(m.object_label_id);
            rgb = it == object_colors.end() ? palette.back() : palette[it->second];
        }
        else {
            const float values[] = {m.height, m.width, m.feedrate, m.fan_speed, m.temperature, m.feedrate * m.mm3_per_mm, m.layer_duration, std::max(m.additional_fan_speed, 0.f)};
            const float span = high - low;
            const float t = span > 1e-6f ? std::clamp((values[range_value->second] - low) / span, 0.f, 1.f) * float(palette.size() - 1) : 0.f;
            const std::size_t below = std::min<std::size_t>(std::size_t(t), palette.size() - 1), above = std::min(below + 1, palette.size() - 1);
            rgb = palette[below] + (palette[above] - palette[below]) * (t - float(below));
        }
        const auto key = key_of(rgb);
        Vec3f previous = processed.moves[i - 1].position;
        auto add = [&](const Vec3f& end) {
            if ((end - previous).squaredNorm() > 1e-10f) {
                if (beads.size() >= max_beads)
                    throw std::runtime_error("Too many toolpaths to export as OBJ. Show fewer layers or line types, then try again.");
                beads.push_back({previous, end, m.width, m.height, key});
            }
            previous = end;
        };
        // Arc moves follow their interpolation points, as Preview draws them.
        if (m.is_arc_move_with_interpolation_points()) for (const auto& p : m.interpolation_points) add(p);
        add(m.position);
    }
    if (beads.empty()) throw std::runtime_error("No toolpaths are shown. Show some layers or line types, then try again.");

    std::vector<std::uint32_t> keys;
    keys.reserve(beads.size());
    for (const auto& bead : beads) keys.push_back(bead.key);
    std::sort(keys.begin(), keys.end());
    keys.erase(std::unique(keys.begin(), keys.end()), keys.end());

    fs::path mtl_path = out;
    mtl_path.replace_extension(".mtl");
    auto open = [](const fs::path& path) {
        FILE* fp = std::fopen(path.string().c_str(), "wb");
        if (fp == nullptr) throw std::runtime_error("Couldn't write " + path.filename().string());
        return std::unique_ptr<FILE, int (*)(FILE*)>(fp, &std::fclose);
    };
    {
        auto mtl = open(mtl_path);
        std::fprintf(mtl.get(), "# G-Code Toolpaths Materials\n# Generated by Studio for iPad\n");
        for (std::size_t k = 0; k < keys.size(); ++k)
            std::fprintf(mtl.get(), "\nnewmtl material_%zu\nKa 1 1 1\nKd %.4g %.4g %.4g\nKs 0 0 0\n", k + 1,
                         double(keys[k] >> 16 & 0xFF) / 255.0, double(keys[k] >> 8 & 0xFF) / 255.0, double(keys[k] & 0xFF) / 255.0);
        if (std::ferror(mtl.get())) throw std::runtime_error("Couldn't write " + mtl_path.filename().string());
    }
    auto obj = open(out);
    FILE* fp = obj.get();
    std::vector<char> buffer(1 << 20);
    std::setvbuf(fp, buffer.data(), _IOFBF, buffer.size());
    std::fprintf(fp, "# G-Code Toolpaths\n# Generated by Studio for iPad\n\nmtllib ./%s\n", mtl_path.filename().string().c_str());
    // Each bead: four section corners (up, right, down, left) at its start,
    // then at its end, and the four corner normals.
    auto frame = [](const Bead& bead, Vec3f& right, Vec3f& up) {
        const Vec3f dir = (bead.b - bead.a).normalized();
        right = Vec3f(dir.y(), -dir.x(), 0.f);
        if (right.squaredNorm() > 1e-12f) right.normalize(); else right = Vec3f(1.f, 0.f, 0.f);
        up = right.cross(dir).normalized();
    };
    std::fprintf(fp, "\n# vertices\n");
    for (std::size_t k = 0; k < beads.size(); ++k) {
        if ((k & 65535) == 0) check_cancel();
        const auto& bead = beads[k];
        Vec3f right, up;
        frame(bead, right, up);
        const Vec3f d_up = 0.5f * bead.height * up, d_right = 0.5f * bead.width * right;
        for (const Vec3f& center : {Vec3f(bead.a - d_up), Vec3f(bead.b - d_up)})
            for (const Vec3f& corner : {Vec3f(center + d_up), Vec3f(center + d_right), Vec3f(center - d_up), Vec3f(center - d_right)})
                std::fprintf(fp, "v %.4f %.4f %.4f\n", double(corner.x()), double(corner.y()), double(corner.z()));
    }
    std::fprintf(fp, "\n# normals\n");
    for (const auto& bead : beads) {
        Vec3f right, up;
        frame(bead, right, up);
        for (const Vec3f& n : {up, right, Vec3f(-up), Vec3f(-right)})
            std::fprintf(fp, "vn %.4f %.4f %.4f\n", double(n.x()), double(n.y()), double(n.z()));
    }
    // A path's start and end get a cap; joined beads share the joint.
    auto joined = [&](std::size_t k) {
        const auto &a = beads[k], &b = beads[k + 1];
        return a.b.isApprox(b.a, 1e-5f) && std::abs(a.width - b.width) < 1e-4f && std::abs(a.height - b.height) < 1e-4f;
    };
    std::vector<std::vector<std::uint32_t>> by_material(keys.size());
    for (std::size_t k = 0; k < beads.size(); ++k)
        by_material[std::lower_bound(keys.begin(), keys.end(), beads[k].key) - keys.begin()].push_back(std::uint32_t(k));
    std::size_t triangles = 0;
    for (std::size_t material = 0; material < keys.size(); ++material) {
        std::fprintf(fp, "\nusemtl material_%zu\n# triangles material %zu\n", material + 1, material + 1);
        for (const auto k : by_material[material]) {
            const std::size_t v = std::size_t(k) * 8 + 1, n = std::size_t(k) * 4 + 1;
            auto face = [&](std::size_t a, std::size_t b, std::size_t c) {
                // Start corners are 0-3, end corners 4-7; corner normals repeat.
                std::fprintf(fp, "f %zu//%zu %zu//%zu %zu//%zu\n", v + a, n + a % 4, v + b, n + b % 4, v + c, n + c % 4);
                ++triangles;
            };
            for (std::size_t c = 0; c < 4; ++c) {
                const std::size_t next = (c + 1) % 4;
                face(c, next, 4 + next);
                face(c, 4 + next, 4 + c);
            }
            if (k == 0 || !joined(k - 1)) { face(0, 2, 1); face(0, 3, 2); }
            if (k + 1 == beads.size() || !joined(k)) { face(4, 5, 6); face(4, 6, 7); }
        }
    }
    if (std::ferror(fp)) throw std::runtime_error("Couldn't write " + out.filename().string());
    obj.reset();
    return json{{"path", out.string()}, {"mtl_path", mtl_path.string()}, {"beads", beads.size()}, {"vertices", beads.size() * 8},
                {"triangles", triangles}, {"materials", keys.size()}, {"layers", heights.size()}}.dump();
}

std::string DocumentSession::cut_section(const std::string& oid, const std::string& iid, const std::array<double, 3>& center_world,
                                         const std::array<double, 3>& rotation_degrees) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for (double value : center_world)
        if (!std::isfinite(value)) throw std::invalid_argument("The cut plane needs a finite position");
    for (double value : rotation_degrees)
        if (!std::isfinite(value) || std::abs(value) > 360) throw std::invalid_argument("Cut rotation must be -360 to 360 degrees");
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    const auto* object = d.model->objects[object_index];
    const Vec3d center(center_world[0], center_world[1], center_world[2]);
    const Transform3d rotation = Geometry::rotation_transform(Vec3d(rotation_degrees[0], rotation_degrees[1], rotation_degrees[2]) * (PI / 180.));
    // World to the plane's own frame, where the plane is z = 0 (desktop's clipper).
    const Transform3d to_plane = rotation.inverse() * Geometry::translation_transform(-center);
    const Transform3d instance_matrix = object->instances[instance_index]->get_matrix();
    ExPolygons section;
    for (const auto* volume : object->volumes) {
        if (!volume->is_model_part()) continue;
        MeshSlicingParamsEx params;
        params.trafo = to_plane * instance_matrix * volume->get_matrix();
        auto layers = slice_mesh_ex(volume->mesh().its, std::vector<float>{0.f}, params);
        if (!layers.empty()) append(section, std::move(layers.front()));
    }
    section = union_ex(section);
    // A fine mesh gives thousands of points; 0.02 mm is far below a finger.
    std::size_t count = 0;
    for (const auto& island : section) {
        count += island.contour.size();
        for (const auto& hole : island.holes) count += hole.size();
    }
    if (count > 4000) section = expolygons_simplify(section, scaled(0.02 * double(count) / 4000.));
    auto points = [](const Polygon& polygon) {
        json out = json::array();
        for (const auto& point : polygon.points) out.push_back({unscale<double>(point.x()), unscale<double>(point.y())});
        return out;
    };
    json polygons = json::array();
    for (const auto& island : section) {
        if (island.contour.size() < 3) continue;
        json holes = json::array();
        for (const auto& hole : island.holes) if (hole.size() >= 3) holes.push_back(points(hole));
        polygons.push_back({{"outline", points(island.contour)}, {"holes", holes}});
    }
    return json{{"polygons", polygons}}.dump();
}

std::string DocumentSession::add_volume(const std::string& oid, const std::string& iid, const std::string& type, const std::string& shape,
                                        double size_mm, const std::string& placement, const std::string& name, const std::string& path) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto volume_type = volume_type_named(type);
    if (!std::isfinite(size_mm) || (size_mm > 0 && (size_mm < 1 || size_mm > 300))) throw std::invalid_argument("A part's size must be 1 to 300 mm");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    std::size_t instance_index = 0;
    if (!iid.empty()) instance_index = find_instance(*d.model, oid, iid).second;
    require_structurally_editable(*d.model, *object, "Adding a part");
    require_unlocked_plates(d, object_index, "adding a part");
    double side = size_mm;
    if (side <= 0) {
        // Desktop: a tenth of the bed's larger side (GLCanvas3D::get_size_proportional_to_max_bed_size).
        side = 25.6;
        if (const auto* bed = d.config.option<ConfigOptionPoints>("printable_area"); bed && !bed->values.empty()) {
            const BoundingBoxf area(bed->values);
            side = 0.1 * std::max(area.size().x(), area.size().y());
        }
        side = std::clamp(side, 1.0, 300.0);
    }
    indexed_triangle_set mesh;
    std::string title;
    if (shape == "file") {
        // Desktop's Load… (ObjectList::load_from_files): the file's models
        // merged into one mesh, named after the file.
        // Desktop loads parts with import_file's loaders (Plater.cpp), STEP at
        // the default detail, geometry only and without unit guessing.
        const fs::path file(path);
        const auto file_name = lower_file_name(path);
        Model loaded;
        if (ends_with(file_name, ".gcode.3mf") || ends_with(file_name, ".gcode") || ends_with(file_name, ".svg")) {
            throw std::runtime_error("Choose a 3MF, STL, STEP, OBJ, AMF, glTF, FBX, USD, PLY or Alembic file.");
        } else if (ends_with(file_name, ".3mf")) {
            auto source = read_3mf(path, d);
            loaded = std::move(*source->model);
        } else if (is_mesh_model_file(file_name)) {
            loaded = std::move(load_model_file(path, {}, [this] { return state_->cancel_requested.load(); }, {}).model);
            loaded.texture_mesh.reset();
        } else {
            throw std::runtime_error("Choose a 3MF, STL, STEP, OBJ, AMF, glTF, FBX, USD, PLY or Alembic file.");
        }
        for (auto* each : loaded.objects) if (each->instances.empty()) each->add_instance();
        validate_model(loaded);
        validate_combined_triangle_budget(*d.model, loaded);
        mesh = loaded.mesh().its;
        if (mesh.indices.empty()) throw std::runtime_error("The file has no geometry.");
        title = file.stem().string();
    }
    else if (shape == "cube") { mesh = its_make_cube(side, side, side); title = "Cube"; }
    else if (shape == "cylinder") { mesh = its_make_cylinder(0.5 * side, side); title = "Cylinder"; }
    else if (shape == "hex_prism") { mesh = its_make_cylinder(0.5 * side, side, PI / 3); title = "Hexagonal prism"; }
    else if (shape == "sphere") { mesh = its_make_sphere(0.5 * side, PI / 18); title = "Sphere"; }
    else if (shape == "cone") { mesh = its_make_cone(0.5 * side, side); title = "Cone"; }
    else throw std::invalid_argument("Unknown shape: " + shape);
    const bool beside = placement.empty() ? volume_type == ModelVolumeType::MODEL_PART : placement == "beside";
    if (!placement.empty() && placement != "beside" && placement != "center") throw std::invalid_argument("Placement must be beside or center");
    std::string label = name;
    if (label.empty() && shape == "file") label = fs::path(path).filename().string();
    if (label.empty()) {
        const char* noun = volume_type == ModelVolumeType::MODEL_PART ? "part" : volume_type == ModelVolumeType::NEGATIVE_VOLUME ? "hole"
                         : volume_type == ModelVolumeType::PARAMETER_MODIFIER ? "modifier" : volume_type == ModelVolumeType::SUPPORT_BLOCKER ? "blocker" : "enforcer";
        label = title + " " + noun;
    }
    if (label.size() > 255) throw std::invalid_argument("Names need 1 to 255 printable characters");
    const auto& instance = *object->instances[instance_index];
    const BoundingBoxf3 instance_bb = object->instance_bounding_box(instance_index);
    const Transform3d no_offset_inverse = instance.get_transformation().get_matrix_no_offset().inverse();

    state_->checkpoint();
    auto* volume = object->add_volume(TriangleMesh(std::move(mesh)), volume_type);
    // Aligned with the bed (desktop GUI_ObjectList.cpp:2513-2515).
    volume->set_transformation(Geometry::Transformation(no_offset_inverse));
    const BoundingBoxf3 mesh_bb = volume->mesh().bounding_box();
    const Vec3d target = beside
        ? Vec3d(instance_bb.max.x(), instance_bb.min.y(), instance_bb.min.z()) + 0.5 * mesh_bb.size()
        : instance_bb.center();
    volume->set_offset(no_offset_inverse * (target - instance.get_offset()));
    volume->name = label;
    int extruder = 0;
    if (volume_type == ModelVolumeType::MODEL_PART && object->config.has("extruder")) extruder = object->config.opt_int("extruder");
    if (extruder > 0) volume->config.set_key_value("extruder", new ConfigOptionInt(extruder));
    // The app hands over a private copy: its path is not worth keeping.
    volume->source.is_from_builtin_objects = shape != "file";
    if (volume->is_model_part()) volume->ensure_part_guid(true);
    const auto vid = identifier(volume->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    if (volume_type == ModelVolumeType::MODEL_PART) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", vid}}.dump();
}

namespace {
// After objects at `removed` (ascending) leave the model, plate membership
// drops them and the later indices close up.
void drop_objects_from_plates(OwnedPlates& plates, const std::vector<std::size_t>& removed) {
    for (auto* plate : plates) {
        std::vector<std::pair<int, int>> kept;
        bool touched = false;
        for (auto member : plate->objects_and_instances) {
            const auto index = std::size_t(member.first);
            if (std::binary_search(removed.begin(), removed.end(), index)) { touched = true; continue; }
            const auto shift = std::size_t(std::lower_bound(removed.begin(), removed.end(), index) - removed.begin());
            if (shift > 0) { member.first -= int(shift); touched = true; }
            kept.push_back(member);
        }
        plate->objects_and_instances = std::move(kept);
        if (touched) invalidate_plate_artifacts(*plate);
    }
}
} // namespace

std::string DocumentSession::split(const std::string& oid, const std::string& vid, const std::string& to) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (to != "objects" && to != "parts") throw std::invalid_argument("Split to objects or to parts");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Split");
    require_unlocked_plates(d, object_index, "splitting");
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    const auto filaments = unsigned(std::max<std::size_t>(1, filament_count(d.config)));
    auto scale_det = [](const ModelObject& owner, const ModelVolume& volume) {
        const Transform3d world = owner.instances[0]->get_matrix() * volume.get_matrix();
        return float(std::abs(world.matrix().block(0, 0, 3, 3).determinant()));
    };
    // A split can both recenter and renumber parts. Resolve part-local ears
    // before either change. Keep the live object intact until validation.
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    auto* staged = staged_model->objects[object_index];
    for (auto& ear : staged->brim_points) {
        if (ear.volume_idx < 0) continue;
        if (std::size_t(ear.volume_idx) >= staged->volumes.size())
            throw std::runtime_error("A brim ear refers to a missing part. Remove it before splitting.");
        ear.set_transform(staged->volumes[ear.volume_idx]->get_matrix());
        ear.volume_idx = -1;
    }
    if (to == "parts") {
        std::size_t index = object->volumes.size();
        if (!vid.empty()) index = find_volume(*object, vid);
        else
            for (std::size_t v = 0; v < object->volumes.size(); ++v)
                if (object->volumes[v]->is_model_part()) {
                    if (index != object->volumes.size()) throw std::invalid_argument("Choose the part to split");
                    index = v;
                }
        if (index >= object->volumes.size()) throw std::invalid_argument("Choose the part to split");
        auto* volume = staged->volumes[index];
        if (!volume->is_splittable()) throw std::runtime_error("This part is one piece, so it can't be split.");
        const auto pieces = volume->split(filaments, scale_det(*staged, *volume));
        if (pieces < 2) throw std::runtime_error("This part could not be split into printable pieces.");
        staged->input_file.clear();
        for (auto* each : staged->volumes) if (each->is_model_part()) each->ensure_part_guid();
        staged->sort_volumes(true);
        staged->invalidate_bounding_box();
        validate_model(*staged_model);
        state_->checkpoint();
        d.model.swap(staged_model);
        d.auxiliary_directory.swap(staged_auxiliary);
        for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
        state_->changed();
        return json{{"parts", pieces}}.dump();
    }

    OwnedPlates staged_plates(d.plates);
    // Desktop splits a one-part object into parts first, keeping colours.
    if (staged->volumes.size() == 1 && staged->volumes[0]->is_splittable())
        staged->volumes[0]->split(filaments, scale_det(*staged, *staged->volumes[0]));
    ModelObjectPtrs pieces;
    staged->split(&pieces);
    if (pieces.size() < 2) throw std::runtime_error("This object is one piece, so it can't be split.");
    // As in desktop, object-space ears go to the closest solid's footprint.
    // For an explicitly tagged part keep its owner even on overlapping bounds.
    std::vector<int> original_parts;
    if (object->volumes.size() > 1) {
        for (std::size_t v = 0; v < object->volumes.size(); ++v)
            if (object->volumes[v]->is_model_part() && object->volumes[v]->mesh().facets_count() >= 3)
                original_parts.push_back(int(v));
    }
    for (std::size_t i = 0; i < staged->brim_points.size(); ++i) {
        auto ear = staged->brim_points[i];
        const Vec3d at = staged->instances.front()->get_matrix() * ear.pos.cast<double>();
        const auto owner = object->brim_points[i].volume_idx;
        ModelObject* nearest = nullptr;
        double best = std::numeric_limits<double>::infinity();
        for (std::size_t p = 0; p < pieces.size(); ++p) {
            if (owner >= 0 && original_parts.size() == pieces.size() && original_parts[p] != owner) continue;
            const auto box = pieces[p]->instance_bounding_box(0);
            const double dx = std::max({box.min.x() - at.x(), 0., at.x() - box.max.x()});
            const double dy = std::max({box.min.y() - at.y(), 0., at.y() - box.max.y()});
            if (dx*dx + dy*dy < best) { best = dx*dx + dy*dy; nearest = pieces[p]; }
        }
        if (!nearest) throw std::runtime_error("A brim ear could not be matched to a solid part.");
        ear.pos = (nearest->instances.front()->get_matrix().inverse() * at).cast<float>();
        nearest->brim_points.push_back(ear);
    }
    std::vector<std::size_t> instance_plates(staged->instances.size(), staged_plates.size());
    for (std::size_t p = 0; p < staged_plates.size(); ++p)
        for (const auto& member : staged_plates[p]->objects_and_instances)
            if (std::size_t(member.first) == object_index && std::size_t(member.second) < instance_plates.size())
                instance_plates[std::size_t(member.second)] = p;
    staged_model->delete_object(object_index);
    drop_objects_from_plates(staged_plates, {object_index});
    json added = json::array();
    for (auto* piece : pieces) {
        const auto found = std::find(staged_model->objects.begin(), staged_model->objects.end(), piece);
        if (found == staged_model->objects.end()) continue;
        const int index = int(found - staged_model->objects.begin());
        piece->sort_volumes(true);
        for (auto* volume : piece->volumes) if (volume->is_model_part()) volume->ensure_part_guid();
        piece->invalidate_bounding_box();
        piece->ensure_on_bed();
        for (std::size_t i = 0; i < piece->instances.size(); ++i) {
            const std::size_t plate = i < instance_plates.size() ? instance_plates[i] : staged_plates.size();
            if (plate < staged_plates.size()) staged_plates[plate]->objects_and_instances.emplace_back(index, int(i));
        }
        added.push_back({{"object_id", identifier(piece->id())}, {"name", piece->name}});
    }
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"objects", added}}.dump();
}

std::string DocumentSession::assemble(const std::vector<std::string>& oids) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    std::vector<std::size_t> indices;
    for (const auto& oid : oids) {
        const auto index = find_object(*d.model, oid);
        if (std::find(indices.begin(), indices.end(), index) != indices.end()) continue;
        const auto* object = d.model->objects[index];
        require_structurally_editable(*d.model, *object, "Assemble");
        require_unlocked_plates(d, index, "assembling");
        if (object->instances.size() != 1) throw std::runtime_error("\"" + object->name + "\" has several copies. Assemble works on single objects.");
        indices.push_back(index);
    }
    if (indices.size() < 2) throw std::invalid_argument("Choose two or more objects to assemble");
    std::size_t first_plate = d.plates.size();
    for (std::size_t p = 0; p < d.plates.size() && first_plate == d.plates.size(); ++p)
        for (const auto& member : d.plates[p]->objects_and_instances)
            if (std::size_t(member.first) == indices.front()) { first_plate = p; break; }

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto* assembly = staged_model->add_object();
    assembly->name = "Assembly";
    assembly->add_instance();
    for (const auto index : indices) {
        const auto* object = staged_model->objects[index];
        const Transform3d placement = object->instances[0]->get_matrix();
        for (const auto* volume : object->volumes) {
            // Desktop (ObjectList::merge): each part keeps where it was.
            auto* part = assembly->add_volume(*volume);
            part->set_transformation(Geometry::Transformation(placement * volume->get_matrix()));
            if (object->volumes.size() > 1) part->config.assign_config(volume->config);
            if (!part->config.has("extruder") && object->config.has("extruder"))
                part->config.set_key_value("extruder", new ConfigOptionInt(object->config.opt_int("extruder")));
        }
        for (const auto& key : object->config.keys())
            if (!assembly->config.has(key) && key != "extruder") assembly->config.set_key_value(key, object->config.option(key)->clone());
        for (const auto& range : object->layer_config_ranges) assembly->layer_config_ranges.emplace(range);
    }
    assembly->sort_volumes(true);
    for (auto* volume : assembly->volumes) if (volume->is_model_part()) volume->ensure_part_guid();
    assembly->ensure_on_bed();
    assembly->center_around_origin();
    assembly->translate_instances(-assembly->origin_translation);
    assembly->origin_translation = Vec3d::Zero();
    assembly->invalidate_bounding_box();

    auto removed = indices;
    std::sort(removed.begin(), removed.end());
    for (auto it = removed.rbegin(); it != removed.rend(); ++it) staged_model->delete_object(*it);
    drop_objects_from_plates(staged_plates, removed);
    if (first_plate < staged_plates.size())
        staged_plates[first_plate]->objects_and_instances.emplace_back(int(staged_model->objects.size() - 1), 0);
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"object_id", identifier(assembly->id())}, {"name", assembly->name}}.dump();
}

// The selected-parts desktop merge concatenates placed meshes, rather than
// performing a boolean union. Preserve per-face painting and use the last
// volume's config, matching ModelObject::merge_volumes. Work on a staged
// model so invalid inputs or allocation failures cannot change the project.
std::string DocumentSession::merge_parts(const std::string& oid, bool discard_part_assembly_poses) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto index = find_object(*d.model, oid);
    const auto* source = d.model->objects[index];
    require_structurally_editable(*d.model, *source, "Merge parts");
    require_unlocked_plates(d, index, "merging parts");
    if (source->volumes.size() < 2) throw std::invalid_argument("Choose an object with at least two parts");
    if (!source->brim_points.empty()) throw std::runtime_error("Merge parts is not available for objects with brim ears; remove them first.");
    bool has_part_assembly_poses = false;
    for (const auto* volume : source->volumes) {
        if (!volume->is_model_part() || volume->mesh().empty())
            throw std::invalid_argument("Merge parts needs solid, nonempty parts; modifiers and holes cannot be merged.");
        if (!volume->assembly_src_guid().empty())
            throw std::runtime_error("Merge parts cannot preserve assembly links; use desktop Studio.");
        has_part_assembly_poses = has_part_assembly_poses || volume->is_assemble_initialized();
        if (!volume->get_text_info().m_text.empty() || volume->emboss_shape)
            throw std::runtime_error("Merge parts cannot preserve editable text or SVG; use desktop Studio.");
    }
    if (has_part_assembly_poses && !discard_part_assembly_poses)
        throw std::runtime_error("Merging these parts combines their assembly-view positions. Review and confirm before continuing.");
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto* object = staged_model->objects[index];
    TriangleMesh combined;
    std::vector<std::string> support, seam, material, fuzzy;
    for (const auto* volume : object->volumes) {
        const auto faces = volume->mesh().its.indices.size();
        for (std::size_t face = 0; face < faces; ++face) {
            support.emplace_back(volume->supported_facets.get_triangle_as_string(int(face)));
            seam.emplace_back(volume->seam_facets.get_triangle_as_string(int(face)));
            material.emplace_back(volume->mmu_segmentation_facets.get_triangle_as_string(int(face)));
            fuzzy.emplace_back(volume->fuzzy_skin_facets.get_triangle_as_string(int(face)));
        }
        TriangleMesh placed(volume->mesh());
        placed.transform(volume->get_matrix(), true);
        combined.merge(placed);
    }
    DynamicPrintConfig last_config = object->volumes.back()->config.get();
    // Desktop's reader folds a sole part's filament into its object. Apply
    // that canonical form before saving, so reopen preserves the result.
    if (last_config.has("extruder")) {
        const int filament = last_config.opt_int("extruder");
        if (filament > 0) object->config.set_key_value("extruder", new ConfigOptionInt(filament));
        last_config.erase("extruder");
    }
    const auto count = object->volumes.size();
    object->clear_volumes();
    auto* merged = object->add_volume(std::move(combined), ModelVolumeType::MODEL_PART);
    merged->name = "Merged Parts";
    merged->config.assign_config(last_config);
    for (std::size_t face = 0; face < material.size(); ++face) {
        if (!support[face].empty()) merged->supported_facets.set_triangle_from_string(int(face), support[face]);
        if (!seam[face].empty()) merged->seam_facets.set_triangle_from_string(int(face), seam[face]);
        if (!material[face].empty()) merged->mmu_segmentation_facets.set_triangle_from_string(int(face), material[face]);
        if (!fuzzy[face].empty()) merged->fuzzy_skin_facets.set_triangle_from_string(int(face), fuzzy[face]);
    }
    merged->ensure_part_guid();
    // Match the 3MF reader's single-volume origin normalization while
    // keeping each instance's printed world geometry and assembly pose.
    const auto transform = merged->get_transformation();
    for (auto* instance : object->instances)
        instance->set_offset((instance->get_transformation() * transform).get_offset());
    merged->set_offset(Vec3d::Zero());
    object->invalidate_bounding_box();
    for (auto* plate : staged_plates) invalidate_plate_artifacts(*plate);
    validate_model(*staged_model);
    const auto volume_id = identifier(merged->id());
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", volume_id}, {"source_parts", count},
                {"settings_policy", "last_part"}, {"discarded_part_assembly_poses", has_part_assembly_poses}}.dump();
}

namespace {
// OpenMeshCraft reports a backend failure and a mathematically empty result
// through different channels. Never drop one failed operand of a group.
bool is_boolean_solid(const TriangleMesh& mesh) {
    return !mesh.empty() && !mesh.stats().has_open_edges() && mesh.stats().manifold();
}

void require_boolean_solid(const TriangleMesh& mesh) {
    if (!is_boolean_solid(mesh))
        throw std::runtime_error("Mesh Boolean needs closed, manifold parts. Repair the open or non-manifold mesh first.");
}

TriangleMesh combine_solids(const TriangleMesh& x, const TriangleMesh& y, const std::string& op,
                            const std::function<bool()>& canceled) {
    if (canceled()) throw CanceledException();
    require_boolean_solid(x);
    require_boolean_solid(y);
    // An exactly planar intersection of the bounds rules out any shared
    // volume. Do not round a thin overlap or a small gap into face contact.
    const Vec3f overlap = x.stats().max.cwiseMin(y.stats().max) - x.stats().min.cwiseMax(y.stats().min);
    const bool face_contact = (overlap.array() == 0.f).count() == 1 && (overlap.array() > 0.f).count() == 2;
    if (face_contact && op == "INTERSECTION") return {};
    if (face_contact && op == "A_NOT_B") return x;
    std::vector<TriangleMesh> pieces;
    bool failed = false;
    MeshBoolean::make_boolean(x, y, pieces, op, canceled, nullptr, [&] { failed = true; });
    if (canceled()) throw CanceledException();
    if (failed || (pieces.empty() && op == "UNION"))
        throw std::runtime_error("Mesh Boolean failed. Check for overlapping or coplanar faces and repair the parts before trying again.");
    // With a smaller part flush against a larger face, OpenMeshCraft can
    // drop the smaller shell and return an open surface. Recompute the
    // union from the two validated originals, never by filling that hole.
    if (face_contact && op == "UNION" &&
        std::any_of(pieces.begin(), pieces.end(), [](const TriangleMesh& piece) { return !is_boolean_solid(piece); })) {
        TriangleMesh joined(x);
        MeshBoolean::cgal::plus(joined, y);
        if (canceled()) throw CanceledException();
        require_boolean_solid(joined);
        return joined;
    }
    TriangleMesh result;
    for (const auto& piece : pieces) {
        require_boolean_solid(piece);
        result.merge(piece);
    }
    return result;
}
} // namespace

std::string DocumentSession::mesh_boolean_objects(const std::vector<std::string>& a_ids, const std::vector<std::string>& b_ids,
                                                  const std::string& operation, bool keep_originals) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (operation != "union" && operation != "intersection" && operation != "difference")
        throw std::invalid_argument("Unite, intersect or subtract");
    const bool difference = operation == "difference";
    auto& d = *state_->document;
    // Each object once, single copies, editable, all on one plate (desktop's is_on_same_plate).
    std::vector<std::size_t> a, b;
    std::size_t plate = d.plates.size();
    auto plate_of = [&](std::size_t index) {
        for (std::size_t p = 0; p < d.plates.size(); ++p)
            for (const auto& member : d.plates[p]->objects_and_instances)
                if (std::size_t(member.first) == index) return p;
        return d.plates.size();
    };
    auto collect = [&](const std::vector<std::string>& ids, std::vector<std::size_t>& into) {
        for (const auto& id : ids) {
            const auto index = find_object(*d.model, id);
            if (std::find(into.begin(), into.end(), index) != into.end()) continue;
            if (&into == &b && std::find(a.begin(), a.end(), index) != a.end())
                throw std::invalid_argument("An object can't be on both sides of a subtraction");
            const auto* object = d.model->objects[index];
            require_structurally_editable(*d.model, *object, "Mesh boolean");
            require_unlocked_plates(d, index, "combining objects");
            if (object->instances.size() != 1) throw std::runtime_error("\"" + object->name + "\" has several copies. Mesh boolean works on single objects.");
            if (std::none_of(object->volumes.begin(), object->volumes.end(), [](const ModelVolume* v) { return v->is_model_part(); }))
                throw std::invalid_argument("\"" + object->name + "\" has no solid part");
            const auto on = plate_of(index);
            if (into.empty() && &into == &a) plate = on;
            else if (on != plate) throw std::invalid_argument("Put the objects on the same plate first");
            into.push_back(index);
        }
    };
    collect(a_ids, a);
    if (difference) collect(b_ids, b);
    else if (!b_ids.empty()) throw std::invalid_argument("Union and intersection take one group of objects");
    if (a.empty()) throw std::invalid_argument("Choose the objects to combine");
    if (operation == "intersection" && a.size() < 2) throw std::invalid_argument("Choose at least two objects to intersect");
    if (difference && b.empty()) throw std::invalid_argument("Choose the objects to subtract");

    auto canceled = [this] { return state_->cancel_requested.load(); };
    auto combine = [&](const TriangleMesh& x, const TriangleMesh& y, const char* op) {
        return combine_solids(x, y, op, canceled);
    };
    // Desktop's group_and_union_by_object: an object's solid parts, united, where they are.
    auto world = [&](std::size_t index) {
        const auto* object = d.model->objects[index];
        const Transform3d placement = object->instances[0]->get_matrix();
        TriangleMesh united;
        bool first = true;
        for (const auto* volume : object->volumes) {
            if (!volume->is_model_part()) continue;
            TriangleMesh part(volume->mesh());
            part.transform(placement * volume->get_matrix(), true);
            if (first) { require_boolean_solid(part); united = std::move(part); first = false; }
            else united = combine(united, part, "UNION");
        }
        return united;
    };
    std::vector<std::pair<std::size_t, TriangleMesh>> results;
    if (difference) {
        // A_i - (B_1 ∪ … ∪ B_n) for each A_i.
        TriangleMesh cutter = world(b.front());
        for (std::size_t i = 1; i < b.size(); ++i) cutter = combine(cutter, world(b[i]), "UNION");
        for (const auto index : a) {
            auto left = combine(world(index), cutter, "A_NOT_B");
            if (left.facets_count() > 0) results.emplace_back(index, std::move(left));
        }
    } else {
        TriangleMesh total = world(a.front());
        for (std::size_t i = 1; i < a.size() && !total.empty(); ++i) total = combine(total, world(a[i]), operation == "union" ? "UNION" : "INTERSECTION");
        if (total.facets_count() > 0) results.emplace_back(a.front(), std::move(total));
    }
    if (results.empty()) throw std::runtime_error("Nothing is left after that. The objects may not overlap.");

    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    const auto* first = staged_model->objects[a.front()];
    auto* made = staged_model->add_object();
    made->name = first->name + "_Boolean";
    made->config.assign_config(first->config);
    made->add_instance();
    for (auto& [index, mesh] : results) {
        // Each result takes the settings of its object's first solid part (desktop's create_result_volume).
        const auto* object = staged_model->objects[index];
        const auto* source = *std::find_if(object->volumes.begin(), object->volumes.end(), [](const ModelVolume* v) { return v->is_model_part(); });
        auto* volume = made->add_volume(std::move(mesh), ModelVolumeType::MODEL_PART);
        volume->name = results.size() == 1 ? made->name : object->name;
        volume->config.assign_config(source->config);
        if (!volume->config.has("extruder") && object->config.has("extruder"))
            volume->config.set_key_value("extruder", new ConfigOptionInt(object->config.opt_int("extruder")));
        volume->ensure_part_guid();
    }
    made->sort_volumes(true);
    made->center_around_origin();
    made->translate_instances(-made->origin_translation);
    made->origin_translation = Vec3d::Zero();
    made->ensure_on_bed();
    made->invalidate_bounding_box();

    std::vector<std::size_t> removed;
    if (difference) { removed = a; if (!keep_originals) removed.insert(removed.end(), b.begin(), b.end()); }
    else if (!keep_originals) removed = a;
    std::sort(removed.begin(), removed.end());
    for (auto it = removed.rbegin(); it != removed.rend(); ++it) staged_model->delete_object(*it);
    drop_objects_from_plates(staged_plates, removed);
    if (plate < staged_plates.size())
        staged_plates[plate]->objects_and_instances.emplace_back(int(staged_model->objects.size() - 1), 0);
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"object_id", identifier(made->id())}, {"name", made->name}, {"removed", removed.size()}}.dump();
}

std::string DocumentSession::mesh_boolean_parts(const std::string& oid, const std::vector<std::string>& a_ids,
                                                const std::vector<std::string>& b_ids, const std::string& operation,
                                                bool keep_originals) {
    std::lock_guard<std::mutex> lock(core_mutex);
    std::string op;
    if (operation == "union") op = "UNION";
    else if (operation == "intersection") op = "INTERSECTION";
    else if (operation == "difference") op = "A_NOT_B";
    else throw std::invalid_argument("Unite, intersect or subtract");
    const bool difference = operation == "difference";
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Mesh boolean");
    require_unlocked_plates(d, object_index, "combining parts");
    std::vector<std::size_t> a, b;
    auto collect = [&](const std::vector<std::string>& ids, std::vector<std::size_t>& into) {
        for (const auto& id : ids) {
            const auto index = find_volume(*object, id);
            if (std::find(into.begin(), into.end(), index) != into.end()) continue;
            if (&into == &b && std::find(a.begin(), a.end(), index) != a.end())
                throw std::invalid_argument("A part can't be on both sides of a subtraction");
            const auto* volume = object->volumes[index];
            // Desktop's Entity only: solid parts; a negative part may be subtracted.
            if (!volume->is_model_part() && !(&into == &b && volume->type() == ModelVolumeType::NEGATIVE_VOLUME))
                throw std::invalid_argument("\"" + volume->name + "\" is not a solid part");
            into.push_back(index);
        }
    };
    collect(a_ids, a);
    if (difference) collect(b_ids, b);
    else if (!b_ids.empty()) throw std::invalid_argument("Union and intersection take one group of parts");
    if (!difference && a.size() < 2) throw std::invalid_argument(operation == "union" ? "Union operation requires at least two volumes."
                                                                                     : "Intersection operation requires at least two volumes.");
    if (difference && (a.empty() || b.empty()))
        throw std::invalid_argument("Difference operation requires at least one volume in both A and B lists.");

    auto canceled = [this] { return state_->cancel_requested.load(); };
    auto combine = [&](const TriangleMesh& x, const TriangleMesh& y, const std::string& how) {
        return combine_solids(x, y, how, canceled);
    };
    // Every part in the object's coordinates, as the gizmo combines them.
    auto placed = [&](std::size_t index) {
        TriangleMesh mesh(object->volumes[index]->mesh());
        mesh.transform(object->volumes[index]->get_matrix(), true);
        return mesh;
    };
    std::vector<std::pair<std::size_t, TriangleMesh>> results;
    if (difference) {
        // Part mode: A_i - B_1 - B_2 - … for each A_i.
        for (const auto index : a) {
            TriangleMesh left = placed(index);
            for (const auto cutter : b) {
                left = combine(left, placed(cutter), op);
                if (left.facets_count() == 0) break;
            }
            if (left.facets_count() > 0) results.emplace_back(index, std::move(left));
        }
    } else {
        TriangleMesh total = placed(a.front());
        for (std::size_t i = 1; i < a.size() && !total.empty(); ++i) total = combine(total, placed(a[i]), op);
        if (total.facets_count() > 0) results.emplace_back(a.front(), std::move(total));
    }
    if (results.empty()) throw std::runtime_error("Nothing is left after that. The parts may not overlap.");

    state_->checkpoint();
    std::vector<std::string> made;
    for (auto& [index, mesh] : results) {
        const auto* source = object->volumes[index];
        auto* volume = object->add_volume(std::move(mesh), source->type());
        volume->name = source->name;
        volume->config.assign_config(source->config.get());
        volume->ensure_part_guid();
        made.push_back(identifier(volume->id()));
    }
    std::vector<std::size_t> removed;
    if (difference) { removed = a; if (!keep_originals) removed.insert(removed.end(), b.begin(), b.end()); }
    else if (!keep_originals) removed = a;
    std::sort(removed.begin(), removed.end());
    for (auto it = removed.rbegin(); it != removed.rend(); ++it) object->delete_volume(*it);
    // Upstream renumbers a part left alone, so read the ids afterwards.
    made.clear();
    for (std::size_t i = object->volumes.size() - results.size(); i < object->volumes.size(); ++i) made.push_back(identifier(object->volumes[i]->id()));
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"volume_ids", made}}.dump();
}

std::string DocumentSession::simplify(const std::string& oid, const std::string& vid, double keep_fraction,
                                      double max_error, bool replace_previous) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const bool by_error = max_error > 0;
    if (by_error) {
        // GLGizmoSimplify's detail levels run from 0.001 (extra high) to 1 (extra low).
        if (!std::isfinite(max_error) || max_error < 0.0001 || max_error > 10) throw std::invalid_argument("Choose a detail level");
    } else if (!std::isfinite(keep_fraction) || keep_fraction < 0.01 || keep_fraction >= 1)
        throw std::invalid_argument("Keep 1% to 99% of the triangles");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Simplify");
    require_unlocked_plates(d, object_index, "simplifying");
    // The panel's preview: the step just made for this object is replaced, so
    // the new amount is taken from the mesh before it, not from the preview.
    const bool replacing = replace_previous && state_->simplify_token != 0 && state_->simplify_token == state_->token &&
                           state_->simplify_object == oid && !state_->group_active && !state_->undo.empty() && state_->undo.back().model;
    const ModelObject* source = object;
    if (replacing) {
        const auto& before_model = *state_->undo.back().model;
        const auto before_index = find_object(before_model, oid);
        source = before_model.objects[before_index];
        if (source->volumes.size() != object->volumes.size()) throw std::runtime_error("The model changed; open Simplify again.");
    }
    std::vector<std::size_t> targets;
    if (!vid.empty()) targets.push_back(find_volume(*object, vid));
    else for (std::size_t v = 0; v < object->volumes.size(); ++v) if (object->volumes[v]->is_model_part()) targets.push_back(v);
    // Simplify every target first, so a failure changes nothing.
    std::vector<indexed_triangle_set> results;
    std::size_t before = 0, after = 0;
    for (const auto v : targets) {
        const auto* volume = source->volumes[v];
        auto its = volume->mesh().its;
        before += its.indices.size();
        const auto throw_on_cancel = [this] { if (state_->cancel_requested.load()) throw CanceledException(); };
        if (by_error) {
            // GLGizmoSimplify::process with use_count off: no triangle target, the error bounds it.
            float limit = float(max_error);
            its_quadric_edge_collapse(its, 0, &limit, throw_on_cancel, nullptr);
        } else {
            const auto wanted = std::max<std::size_t>(4, std::size_t(double(its.indices.size()) * keep_fraction));
            if (wanted < its.indices.size()) {
                float limit = std::numeric_limits<float>::max();
                its_quadric_edge_collapse(its, uint32_t(wanted), &limit, throw_on_cancel, nullptr);
            }
        }
        if (its.indices.empty()) throw std::runtime_error("Simplifying left nothing of \"" + volume->name + "\". Keep more triangles.");
        after += its.indices.size();
        results.push_back(std::move(its));
    }
    if (after >= before) throw std::runtime_error("This model is already as simple as that.");
    if (replacing) {
        // Back to the mesh before the replaced step; that step leaves no Redo.
        state_->restore(state_->undo.back());
        state_->undo.pop_back();
        object = d.model->objects[find_object(*d.model, oid)];
    }
    bool paint_removed = false;
    state_->checkpoint();
    for (std::size_t i = 0; i < targets.size(); ++i) {
        auto* volume = object->volumes[targets[i]];
        if (results[i].indices.size() == volume->mesh().its.indices.size()) continue;
        // Desktop (Plater::clear_before_change_mesh): paint can't follow a new mesh.
        paint_removed |= !volume->supported_facets.empty() || !volume->seam_facets.empty() ||
                         !volume->mmu_segmentation_facets.empty() || !volume->fuzzy_skin_facets.empty();
        volume->supported_facets.reset(); volume->seam_facets.reset();
        volume->mmu_segmentation_facets.reset(); volume->fuzzy_skin_facets.reset();
        volume->set_mesh(TriangleMesh(std::move(results[i])));
        volume->calculate_convex_hull();
        volume->invalidate_convex_hull_2d();
        volume->set_new_unique_id();
    }
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    state_->simplify_token = state_->token;
    state_->simplify_object = oid;
    // "replaced": the step before this one is gone, so the app's undo names stay as they were.
    return json{{"before", before}, {"after", after}, {"paint_removed", paint_removed}, {"replaced", replacing}}.dump();
}

bool DocumentSession::discard_simplify(const std::string& oid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (state_->simplify_token == 0 || state_->simplify_token != state_->token || state_->simplify_object != oid ||
        state_->group_active || state_->undo.empty() || !state_->undo.back().model) return false;
    state_->restore(state_->undo.back());
    state_->undo.pop_back();
    state_->simplify_token = 0;
    state_->simplify_object.clear();
    return true;
}

namespace {
// Bambu's built-in mesh repair, step for step (libslic3r/TextureToColor/
// Repair.hpp RepairMesh and its limits; that header needs libslic3r's own
// include directory, so its steps are repeated here): polygon-soup repair,
// consistent orientation, stitched borders, split non-manifold vertices, and
// holes closed unless the open boundary is too long to triangulate sensibly.
bool repair_like_desktop(const indexed_triangle_set& mesh, indexed_triangle_set& out, const std::function<bool()>& canceled) {
    namespace PMP = CGAL::Polygon_mesh_processing;
    using Kernel = CGAL::Exact_predicates_inexact_constructions_kernel;
    using Surface = CGAL::Surface_mesh<Kernel::Point_3>;
    using Halfedge = boost::graph_traits<Surface>::halfedge_descriptor;
    using Face = boost::graph_traits<Surface>::face_descriptor;
    constexpr std::size_t max_hole_edges = 500, max_boundary_edges = 5000; // MAX_REPAIRABLE_MESH_*
    std::vector<Kernel::Point_3> points;
    std::vector<std::vector<std::size_t>> triangles;
    points.reserve(mesh.vertices.size());
    for (const auto& v : mesh.vertices) points.emplace_back(v.x(), v.y(), v.z());
    triangles.reserve(mesh.indices.size());
    for (const auto& f : mesh.indices) triangles.push_back({std::size_t(f[0]), std::size_t(f[1]), std::size_t(f[2])});
    if (canceled()) return false;
    PMP::repair_polygon_soup(points, triangles);
    if (canceled()) return false;
    PMP::orient_polygon_soup(points, triangles);
    if (canceled()) return false;
    Surface surface;
    PMP::polygon_soup_to_polygon_mesh(points, triangles, surface);
    PMP::remove_degenerate_faces(surface);
    if (canceled()) return false;
    PMP::stitch_borders(surface);
    PMP::duplicate_non_manifold_vertices(surface);
    std::vector<Halfedge> cycles;
    PMP::extract_boundary_cycles(surface, std::back_inserter(cycles));
    std::size_t total_edges = 0, longest = 0;
    for (const Halfedge first : cycles) {
        std::size_t length = 0;
        Halfedge h = first;
        do { ++length; h = next(h, surface); } while (h != first);
        longest = std::max(longest, length); total_edges += length;
    }
    if (total_edges <= max_boundary_edges && longest <= max_hole_edges) {
        // CloseBoundariesAndRepairManifoldness
        PMP::stitch_borders(surface);
        PMP::duplicate_non_manifold_vertices(surface);
        cycles.clear();
        PMP::extract_boundary_cycles(surface, std::back_inserter(cycles));
        for (const Halfedge h : cycles) {
            if (canceled()) return false;
            std::vector<Face> patch;
            PMP::triangulate_hole(surface, h, std::back_inserter(patch));
        }
        PMP::remove_degenerate_faces(surface);
        PMP::duplicate_non_manifold_vertices(surface);
    }
    if (canceled()) return false;
    // cgalutils::cgal_to_trimesh
    out.clear();
    std::map<Surface::Vertex_index, std::size_t> index;
    for (auto v : surface.vertices()) {
        if (!surface.is_valid(v) || surface.is_removed(v)) continue;
        const auto point = surface.point(v);
        index[v] = out.vertices.size();
        out.vertices.emplace_back(float(point.x()), float(point.y()), float(point.z()));
    }
    for (auto f : surface.faces()) {
        if (!surface.is_valid(f) || surface.is_removed(f)) continue;
        const auto h = surface.halfedge(f);
        out.indices.emplace_back(int(index[surface.target(h)]), int(index[surface.target(surface.next(h))]),
                                 int(index[surface.target(surface.next(surface.next(h)))]));
    }
    return true;
}

struct MeshIssueTotals {
    std::size_t open_edges = 0, non_manifold_edges = 0, non_manifold_vertices = 0, reversed = 0;
    std::size_t total() const { return open_edges + non_manifold_edges + non_manifold_vertices + reversed; }
    // TriangleMesh's own counts: the ones the object list shows, so Repair reports in the same terms.
    void add(const TriangleMeshStats& stats) {
        open_edges += stats.open_edges; non_manifold_edges += stats.non_manifold_edges;
        non_manifold_vertices += stats.non_manifold_vertices; reversed += stats.has_reversed_faces ? 1 : 0;
    }
    json to_json() const {
        return {{"open_edges", open_edges}, {"non_manifold_edges", non_manifold_edges},
                {"non_manifold_vertices", non_manifold_vertices}, {"reversed_faces", reversed > 0}};
    }
};
} // namespace

std::string DocumentSession::repair_mesh(const std::string& oid, const std::string& vid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Repair");
    require_unlocked_plates(d, object_index, "repairing");
    std::vector<ModelVolume*> targets;
    if (!vid.empty()) targets.push_back(object->volumes[find_volume(*object, vid)]);
    else for (auto* volume : object->volumes) if (volume->mesh().stats().has_any_issue()) targets.push_back(volume);
    if (targets.empty()) throw std::runtime_error("This model has no errors to repair.");
    const auto canceled = [this] { return state_->cancel_requested.load(); };
    // Repair every target first, so a failure changes nothing.
    struct Result { ModelVolume* volume; TriangleMesh mesh; };
    std::vector<Result> improved;
    MeshIssueTotals before, after;
    std::size_t triangles_before = 0, triangles_after = 0;
    for (auto* volume : targets) {
        const auto& its = volume->mesh().its;
        // CGAL holds the whole mesh several times over; an iPad has room for about this much.
        if (its.indices.size() > 1500000)
            throw std::runtime_error("\"" + volume->name + "\" has too many triangles to repair on this iPad. Simplify it first.");
        const auto& was = volume->mesh().stats();
        MeshIssueTotals was_totals; was_totals.add(was);
        before.add(was);
        triangles_before += its.indices.size();
        indexed_triangle_set candidate;
        bool finished = false;
        // CGAL reports what it cannot handle by throwing; that part then stays as it is.
        try { finished = was_totals.total() > 0 && repair_like_desktop(its, candidate, canceled); }
        catch (const CanceledException&) { throw; }
        catch (const std::exception&) { finished = false; }
        if (canceled()) throw CanceledException();
        if (!finished) candidate.clear();
        // The soup is oriented consistently, not necessarily outward.
        else if (!candidate.indices.empty() && its_volume(candidate) < 0) its_flip_triangles(candidate);
        MeshIssueTotals now_totals;
        const bool has_candidate = !candidate.indices.empty();
        TriangleMesh repaired(std::move(candidate));
        if (has_candidate) now_totals.add(repaired.stats());
        if (has_candidate && now_totals.total() < was_totals.total()) {
            after.add(repaired.stats());
            triangles_after += repaired.its.indices.size();
            improved.push_back({volume, std::move(repaired)});
        } else {
            after.add(was);
            triangles_after += its.indices.size();
        }
    }
    if (improved.empty()) throw std::runtime_error("These errors couldn't be repaired automatically. The model is unchanged.");
    bool paint_removed = false;
    const bool sinking = object->bounding_box().min.z() < SINKING_Z_THRESHOLD;
    state_->checkpoint();
    for (auto& result : improved) {
        auto* volume = result.volume;
        // Desktop (Plater::clear_before_change_mesh): paint can't follow a new mesh.
        paint_removed |= !volume->supported_facets.empty() || !volume->seam_facets.empty() ||
                         !volume->mmu_segmentation_facets.empty() || !volume->fuzzy_skin_facets.empty();
        volume->supported_facets.reset(); volume->seam_facets.reset();
        volume->mmu_segmentation_facets.reset(); volume->fuzzy_skin_facets.reset();
        volume->set_mesh(std::move(result.mesh));
        volume->calculate_convex_hull();
        volume->invalidate_convex_hull_2d();
        volume->set_new_unique_id();
    }
    object->invalidate_bounding_box();
    if (!sinking) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"before", before.to_json()}, {"after", after.to_json()}, {"errors_before", before.total()}, {"errors_after", after.total()},
                {"parts_repaired", improved.size()}, {"triangles_before", triangles_before}, {"triangles_after", triangles_after},
                {"paint_removed", paint_removed}}.dump();
}

std::string DocumentSession::subdivide(const std::string& oid, const std::string& vid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Subdivision");
    require_unlocked_plates(d, object_index, "subdividing");
    std::vector<ModelVolume*> targets;
    if (!vid.empty()) targets.push_back(object->volumes[find_volume(*object, vid)]);
    else targets.assign(object->volumes.begin(), object->volumes.end());
    // Subdivide every target first, so a failure changes nothing.
    std::vector<TriangleMesh> results;
    std::size_t before = 0, after = 0;
    for (auto* volume : targets) {
        if (state_->cancel_requested.load()) throw CanceledException();
        bool ok = false;
        auto smoothed = TriangleMeshDeal::smooth_triangle_mesh(volume->mesh(), ok);
        if (!ok || smoothed.its.indices.empty()) throw std::runtime_error("\"" + volume->name + "\" part's mesh contains errors. Please repair it first.");
        before += volume->mesh().its.indices.size();
        after += smoothed.its.indices.size();
        results.push_back(std::move(smoothed));
    }
    // Desktop warns past a million; an iPad holds a few.
    if (after > 4000000) throw std::runtime_error("That would make " + std::to_string(after) + " triangles, too many for this iPad. Simplify first.");
    bool paint_removed = false;
    state_->checkpoint();
    for (std::size_t i = 0; i < targets.size(); ++i) {
        auto* volume = targets[i];
        paint_removed |= !volume->supported_facets.empty() || !volume->seam_facets.empty() ||
                         !volume->mmu_segmentation_facets.empty() || !volume->fuzzy_skin_facets.empty();
        volume->supported_facets.reset(); volume->seam_facets.reset();
        volume->mmu_segmentation_facets.reset(); volume->fuzzy_skin_facets.reset();
        volume->set_mesh(std::move(results[i]));
        volume->calculate_convex_hull();
        volume->invalidate_convex_hull_2d();
        volume->set_new_unique_id();
    }
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"before", before}, {"after", after}, {"paint_removed", paint_removed}}.dump();
}

std::string DocumentSession::replace_volume(const std::string& oid, const std::string& vid, const std::string& path) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Replace with STL");
    require_unlocked_plates(d, object_index, "replacing a part");
    const auto volume_index = find_volume(*object, vid);
    // Any mesh file import_file reads (desktop's replace dialog: model files,
    // not projects), STEP at the default detail, geometry only.
    const fs::path file(path);
    const auto file_name = lower_file_name(path);
    if (!is_mesh_model_file(file_name)) throw std::runtime_error("Choose an STL, STEP, OBJ, AMF, glTF, FBX, USD, PLY or Alembic file.");
    Model loaded = std::move(load_model_file(path, {}, [this] { return state_->cancel_requested.load(); }, {}).model);
    loaded.texture_mesh.reset();
    if (loaded.objects.size() != 1 || loaded.objects.front()->volumes.size() != 1)
        throw std::runtime_error("Unable to replace with more than one volume");
    validate_model(loaded);
    for (auto* each : loaded.objects) { each->center_around_origin(); each->ensure_on_bed(); }
    if (loaded.objects.front()->volumes.front()->mesh().its.indices.empty()) throw std::runtime_error("The file has no geometry.");

    state_->checkpoint();
    ModelVolume* old_volume = object->volumes[volume_index];
    const bool sinking = object->bounding_box().min.z() < SINKING_Z_THRESHOLD;
    ModelVolume* new_volume = object->add_volume(*loaded.objects.front()->volumes.front());
    new_volume->set_new_unique_id();
    new_volume->config.apply(old_volume->config);
    new_volume->set_type(old_volume->type());
    new_volume->set_material_id(old_volume->material_id());
    new_volume->set_transformation(old_volume->get_transformation());
    new_volume->translate(new_volume->get_transformation().get_matrix(true) * (new_volume->source.mesh_offset - old_volume->source.mesh_offset));
    if (old_volume->source.is_converted_from_inches) new_volume->convert_from_imperial_units();
    else if (old_volume->source.is_converted_from_meters) new_volume->convert_from_meters();
    // Desktop keeps the paint; it only fits the same triangles, so other meshes start clean.
    const bool same_triangles = new_volume->mesh().its.indices.size() == old_volume->mesh().its.indices.size();
    const bool had_paint = !old_volume->supported_facets.empty() || !old_volume->seam_facets.empty() ||
                           !old_volume->mmu_segmentation_facets.empty() || !old_volume->fuzzy_skin_facets.empty();
    if (same_triangles) {
        new_volume->supported_facets.assign(old_volume->supported_facets);
        new_volume->fuzzy_skin_facets.assign(old_volume->fuzzy_skin_facets);
        new_volume->seam_facets.assign(old_volume->seam_facets);
        new_volume->mmu_segmentation_facets.assign(old_volume->mmu_segmentation_facets);
    }
    new_volume->name = file.stem().string();
    if (new_volume->is_model_part()) new_volume->ensure_part_guid(true);
    std::swap(object->volumes[volume_index], object->volumes.back());
    object->delete_volume(object->volumes.size() - 1);
    if (!sinking) object->ensure_on_bed();
    object->sort_volumes(true);
    if (object->volumes.size() == 1) object->name = object->volumes.front()->name;
    object->invalidate_bounding_box();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"volume_id", identifier(new_volume->id())}, {"name", new_volume->name},
                {"triangles", new_volume->mesh().its.indices.size()}, {"paint_removed", had_paint && !same_triangles}}.dump();
}

namespace {
// Sets a setting the way desktop's set_config_values does: every entry of a
// per-filament or per-extruder list gets the value.
void set_calibration_value_in(DynamicPrintConfig& config, const std::string& key, const std::string& value) {
    const ConfigOption* option = config.option(key);
    if (!option) throw std::runtime_error("This printer has no " + key + " setting for the calibration");
    if (option->is_vector()) {
        const auto count = std::max<std::size_t>(1, static_cast<const ConfigOptionVectorBase*>(option)->size());
        std::string joined;
        for (std::size_t i = 0; i < count; ++i) joined += (i ? "," : "") + value;
        config.set_deserialize_strict(key, joined);
    } else {
        config.set_deserialize_strict(key, value);
    }
}

void set_object_value(ModelObject& object, const std::string& key, const std::string& value) {
    ConfigSubstitutionContext substitutions{ForwardCompatibilitySubstitutionRule::Disable};
    object.config.set_deserialize(key, value, substitutions);
}

std::string number_text(double value) {
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out << value;
    return out.str();
}

// Desktop's cut(0, 0, get_cut_plane(bb, height), keep): a flat cut at
// `height` above the object's bottom, keeping one side, resting on the bed.
ModelObject* cut_flat(Model& model, std::size_t index, double height, bool keep_lower) {
    auto* object = model.objects[index];
    const auto box = object->bounding_box();
    if (height <= 0 || height >= box.size().z()) return object;
    const Vec3d offset = object->instances.front()->get_offset();
    const Transform3d matrix = Geometry::translation_transform(Vec3d(box.center().x(), box.center().y(), box.min.z() + height) - offset);
    Cut cut(object, 0, matrix, keep_lower ? ModelObjectCutAttributes(ModelObjectCutAttribute::KeepLower)
                                          : ModelObjectCutAttributes(ModelObjectCutAttribute::KeepUpper));
    const auto& results = cut.perform_with_plane();
    if (results.empty()) throw std::runtime_error("The calibration model could not be cut to size");
    auto* kept = model.add_object(*results.front());
    model.delete_object(index);
    // Back at the same index, so later steps find it.
    std::rotate(model.objects.begin() + index, model.objects.end() - 1, model.objects.end());
    kept->invalidate_bounding_box();
    kept->ensure_on_bed();
    return kept;
}

// Desktop's max volumetric speed model is a STEP file
// (resources/calib/volumetric_speed/SpeedTestStructure.step). Rather than
// mesh it with OpenCASCADE on every calibration, the core rebuilds it: its B-rep is simple: a 0.8 mm serpentine
// wall 280 mm tall whose front face has a 0.2 mm-radius groove every 2 mm as a
// height scale. This rebuilds that solid from the STEP's own dimensions.
indexed_triangle_set speed_test_structure() {
    struct Turn { double x, y, outer, inner, from, to; };
    // The wall's bends in path order (degrees); straight runs join them.
    static const Turn turns[] = {{40.005, 80, 20, 19.2, 180, 270}, {190.005, 70, 10, 9.2, -90, 90},
                                 {50.005, 90, 10, 10.8, 270, 90},   {190.005, 110, 10, 9.2, -90, 90},
                                 {50.005, 130, 10, 10.8, 270, 90},  {190.005, 150, 10, 9.2, -90, 90},
                                 {40.005, 140, 20, 19.2, 90, 180}};
    const double front = 20.005, groove_x = 20.0222, groove_r = 0.2, height = 280;
    std::vector<Vec2d> outer, inner;
    for (const auto& turn : turns) {
        const int count = static_cast<int>(std::lround(std::abs(turn.to - turn.from) / (turn.outer > 15 ? 1.0 : 3.0)));
        for (int i = 0; i <= count; ++i) {
            const double angle = (turn.from + (turn.to - turn.from) * i / count) * M_PI / 180;
            outer.emplace_back(turn.x + turn.outer * std::cos(angle), turn.y + turn.outer * std::sin(angle));
            inner.emplace_back(turn.x + turn.inner * std::cos(angle), turn.y + turn.inner * std::sin(angle));
        }
    }
    // Heights with the groove's floor at each: the bottom, every groove's
    // profile (a circle about x = groove_x cut into the front), the top.
    std::vector<std::pair<double, double>> levels{{0.0, 0.0}};
    const double edge = std::asin((front - groove_x) / groove_r);
    for (int groove = 1; groove <= 139; ++groove)
        for (int i = 0; i <= 8; ++i) {
            const double angle = edge + (M_PI - 2 * edge) * i / 8;
            levels.emplace_back(2.0 * groove - groove_r * std::cos(angle), groove_x + groove_r * std::sin(angle));
        }
    levels.emplace_back(height, 0.0);

    indexed_triangle_set mesh;
    struct Column { std::vector<int> ids; std::vector<double> z; };
    // Only the front (and the start of its corners) reaches the grooves.
    auto column = [&](const Vec2d& point, bool outside) {
        Column result;
        const bool grooved = outside && point.x() < groove_x + groove_r;
        for (const auto& [z, floor] : levels) {
            if (!grooved && z > 0 && z < height) continue;
            result.ids.push_back(static_cast<int>(mesh.vertices.size()));
            result.z.push_back(z);
            mesh.vertices.emplace_back(float(std::max(point.x(), floor)), float(point.y()), float(z));
        }
        return result;
    };
    // The wall between two columns faces right of the path (outward on the
    // outside), left on the inside; columns with different heights are zipped.
    auto wall = [&](const Column& a, const Column& b, bool inside) {
        auto triangle = [&](int p, int q, int r) { mesh.indices.emplace_back(p, inside ? r : q, inside ? q : r); };
        std::size_t i = 0, j = 0;
        while (i + 1 < a.ids.size() || j + 1 < b.ids.size()) {
            if (j + 1 < b.ids.size() && (i + 1 == a.ids.size() || b.z[j + 1] <= a.z[i + 1])) { triangle(a.ids[i], b.ids[j], b.ids[j + 1]); ++j; }
            else { triangle(a.ids[i], b.ids[j], a.ids[i + 1]); ++i; }
        }
    };
    std::vector<Column> outside, insides;
    for (std::size_t i = 0; i < outer.size(); ++i) { outside.push_back(column(outer[i], true)); insides.push_back(column(inner[i], false)); }
    for (std::size_t i = 0; i < outer.size(); ++i) {
        const std::size_t next = (i + 1) % outer.size();
        wall(outside[i], outside[next], false);
        wall(insides[i], insides[next], true);
        const int o0 = outside[i].ids.front(), o1 = outside[next].ids.front(), n0 = insides[i].ids.front(), n1 = insides[next].ids.front();
        mesh.indices.emplace_back(o0, n1, o1); mesh.indices.emplace_back(o0, n0, n1);
        const int t0 = outside[i].ids.back(), t1 = outside[next].ids.back(), m0 = insides[i].ids.back(), m1 = insides[next].ids.back();
        mesh.indices.emplace_back(t0, t1, m1); mesh.indices.emplace_back(t0, m1, m0);
    }
    return mesh;
}

// ---- The flow dynamics wizard (desktop CalibrationWizard and CalibUtils) ----

// Desktop's build plates (BedType); "Default Plate" is not a plate.
std::string calibration_plate_type(const std::string& plate) {
    ConfigOptionEnum<BedType> bed;
    if (!bed.deserialize(plate) || bed.value == btDefault)
        throw std::invalid_argument("Choose the build plate: Cool Plate, Engineering Plate, High Temp Plate, Textured PEI Plate or Supertack Plate");
    return bed.serialize();
}

std::string calibration_nozzle_name(std::size_t extruder, std::size_t extruders) {
    return extruders == 2 ? (extruder == 0 ? "left nozzle" : "right nozzle") : "nozzle";
}

// "#RRGGBB" in capitals, or empty when it is not an opaque RGB colour.
std::string calibration_colour(const std::string& value) {
    if ((value.size() != 7 && value.size() != 9) || value[0] != '#' ||
        !std::all_of(value.begin() + 1, value.end(), [](char c) { return std::isxdigit(static_cast<unsigned char>(c)); }) ||
        (value.size() == 9 && (std::toupper(static_cast<unsigned char>(value[7])) != 'F' || std::toupper(static_cast<unsigned char>(value[8])) != 'F')))
        return {};
    std::string rgb = value.substr(0, 7);
    std::transform(rgb.begin(), rgb.end(), rgb.begin(), [](unsigned char c) { return char(std::toupper(c)); });
    return rgb;
}

// `connected`: made for the printer the request names, not the open project's.
struct CalibrationPrinter { std::string name, process; std::size_t extruders = 1; double nozzle = 0; bool connected = false; json row; };

// The presets the wizard's test is made with. Desktop uses system presets
// only (CalibrationPresetPage::get_printer_preset / get_print_preset): the
// connected printer model's system preset for the nozzle size and that
// preset's default process, never the open project's. With `requested` (the
// connected printer's preset, system or the owner's own of that model) Studio
// does exactly that: that model's system printer for the nozzle and its
// default process. A nozzle size of 0 is the requested preset's size on
// `extruder`. Without `requested` (older callers) the model is the open
// project's, and the open project's printer preset is kept when it is that
// model and nozzle size (it keeps the owner's edits), else desktop's system one.
CalibrationPrinter calibration_printer(ProfileCatalog& catalog, const Document& current, double nozzle,
                                       const std::string& requested = {}, int extruder = 0) {
    const auto& config = current.config;
    const auto summary = catalog.summary();
    std::string model, open_printer;
    if (!requested.empty()) {
        const json* named = nullptr;
        for (const auto& row : summary.at("printers"))
            if (row.value("name", std::string()) == requested) { named = &row; break; }
        if (!named) throw std::invalid_argument("Studio has no printer profile named " + requested);
        model = named->value("printer_model", std::string());
        if (model.empty()) throw std::invalid_argument("Studio can't tell which printer " + requested + " is for");
        if (nozzle <= 0 && named->contains("nozzle_diameters") && named->at("nozzle_diameters").is_array()) {
            const auto& sizes = named->at("nozzle_diameters");
            const std::size_t at = extruder >= 0 && std::size_t(extruder) < sizes.size() ? std::size_t(extruder) : 0;
            if (at < sizes.size() && sizes[at].is_number()) nozzle = sizes[at].get<double>();
        }
        if (!std::isfinite(nozzle) || nozzle <= 0 || nozzle > 2) throw std::invalid_argument("Choose the nozzle size to calibrate");
    } else {
        model = config.has("printer_model") ? config.opt_string("printer_model") : std::string();
        if (model.empty()) throw std::invalid_argument("Choose your printer first");
        open_printer = config.has("printer_settings_id") ? config.opt_string("printer_settings_id") : std::string();
    }
    const auto fits = [&](const json& row) {
        if (row.value("printer_model", std::string()) != model || !row.contains("nozzle_diameters")) return false;
        const auto& sizes = row.at("nozzle_diameters");
        return sizes.is_array() && !sizes.empty() && sizes.front().is_number() && std::abs(sizes.front().get<double>() - nozzle) < 1e-3;
    };
    const json* system = nullptr;
    const json* open = nullptr;
    for (const auto& row : summary.at("printers")) {
        if (!fits(row)) continue;
        if (row.value("system", false)) system = &row; // the last one, as desktop's loop keeps
        if (row.value("name", std::string()) == open_printer) open = &row;
    }
    if (!system) throw std::invalid_argument("Studio has no " + model + " profile for a " + number_text(nozzle) + " mm nozzle");
    CalibrationPrinter result;
    result.row = open ? *open : *system;
    result.name = result.row.value("name", std::string());
    result.extruders = std::max<std::size_t>(1, result.row.at("nozzle_diameters").size());
    result.nozzle = nozzle;
    result.connected = !requested.empty();
    const auto known = [&](const std::string& name) {
        if (name.empty()) return false;
        for (const auto& row : summary.at("processes")) if (row.value("name", std::string()) == name) return true;
        return false;
    };
    result.process = system->value("default_print_profile", std::string());
    // The open project's process is for its own printer, so only an older
    // caller's test (made for that printer) falls back to it.
    if (!known(result.process) && !result.connected)
        result.process = config.has("print_settings_id") ? config.opt_string("print_settings_id") : std::string();
    if (!known(result.process)) throw std::invalid_argument("Studio has no process profile for the " + model + " " + number_text(nozzle) + " mm nozzle");
    return result;
}

// The hotends a test uses on a printer with a hotend rack (the H2C's right
// nozzle, the H3C), as desktop plans them (calib_generic_auto_pa_cali,
// calib_generic_PA): Nozzle Manual grouping with each filament pinned by
// filament_nozzle_map to the hotend it calibrates on. The key is its
// nozzle_pos as get_filament_nozzle_map_value turns it into one (two nozzles:
// the right nozzle's hotend 0, the left's 1, rack hotend n is n + 2; a
// one-nozzle rack numbers its hotends from 0). Filaments on the same hotend
// share it, so the slice plans no hotend change between them, and the
// printer's nozzle_mapping (the positions) says the same.
struct CalibrationHotends { bool rack = false; std::vector<int> positions, keys; };

CalibrationHotends calibration_hotends(const CalibrationPrinter& printer, const std::vector<CalibrationFilament>& filaments) {
    const std::size_t extruders = printer.extruders;
    const json capabilities = printer.row.contains("nozzle_capabilities") ? printer.row.at("nozzle_capabilities") : json::array();
    std::vector<int> maximum(extruders, 1), physical(extruders, 0);
    for (std::size_t e = 0; e < extruders; ++e) {
        if (e < capabilities.size()) maximum[e] = std::max(1, capabilities[e].value("maximum_count", 1));
        physical[e] = int(e);
    }
    // Desktop's extruder ids are the printer's (H2C: physical 0 is the right nozzle).
    if (printer.row.contains("physical_extruder_map") && printer.row.at("physical_extruder_map").is_array() &&
        printer.row.at("physical_extruder_map").size() == extruders)
        for (std::size_t e = 0; e < extruders; ++e) physical[e] = printer.row.at("physical_extruder_map")[e].get<int>();
    CalibrationHotends result;
    result.rack = std::any_of(maximum.begin(), maximum.end(), [](int count) { return count > 1; });
    const bool direct = extruders == 1 && result.rack;
    constexpr int rack_base = 0x10;
    std::map<int, std::pair<int, int>> shared; // key -> (extruder, flow)
    for (const auto& filament : filaments) {
        const auto e = std::size_t(filament.extruder);
        const std::string nozzle = calibration_nozzle_name(e, extruders);
        int position = filament.nozzle_pos.value_or(physical[e]);
        int key = position;
        if (direct) {
            // A one-nozzle rack has no hotend on the nozzle to default to; desktop always asks.
            if (!filament.nozzle_pos) throw std::invalid_argument("Choose the hotend for each filament");
            if (position < rack_base || position - rack_base >= maximum[0]) throw std::invalid_argument("Choose one of this printer's hotends for each filament");
            key = position - rack_base;
        } else if (position >= rack_base) {
            if (maximum[e] <= 1) throw std::invalid_argument("The " + nozzle + " has no hotend rack. Calibrate its filaments on its own hotend");
            if (position - rack_base >= maximum[e]) throw std::invalid_argument("Choose one of this printer's hotends for each filament");
            key = position - rack_base + 2;
        } else if (position != physical[e]) {
            throw std::invalid_argument("Calibrate each filament on a hotend of its own nozzle");
        }
        const int flow = filament.volume_type == int(nvtHybrid) ? int(nvtStandard) : filament.volume_type;
        const auto [it, inserted] = shared.emplace(key, std::make_pair(filament.extruder, flow));
        if (!inserted && it->second.second != flow)
            throw std::invalid_argument("Filaments that share a hotend need the same nozzle type");
        result.positions.push_back(position);
        result.keys.push_back(key);
    }
    return result;
}

// sync_calib_per_slot_nozzle_options and the Nozzle Manual keys on a rack
// printer: the hotends in use, one per (nozzle, key) in that order, each in
// the slot its key names, and every filament on its key.
void pin_calibration_hotends(DynamicPrintConfig& config, const CalibrationHotends& hotends, const std::vector<CalibrationFilament>& filaments) {
    if (!hotends.rack) return;
    const auto* diameters = config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const std::size_t extruders = std::max<std::size_t>(1, diameters ? diameters->size() : 1);
    std::map<std::pair<int, int>, std::size_t> unique; // (extruder, key) -> the first filament on it
    for (std::size_t i = 0; i < filaments.size(); ++i) unique.emplace(std::make_pair(filaments[i].extruder, hotends.keys[i]), i);
    std::vector<int> counts(extruders, 0), types, slots;
    std::vector<double> sizes;
    for (const auto& [where, first] : unique) {
        ++counts[std::size_t(where.first)];
        const int volume = filaments[first].volume_type;
        types.push_back(volume == int(nvtHybrid) ? int(nvtStandard) : volume);
        sizes.push_back(diameters ? diameters->get_at(std::size_t(where.first)) : 0.4);
        slots.push_back(where.second);
    }
    config.option<ConfigOptionInts>("extruder_nozzle_count", true)->values = counts;
    config.option<ConfigOptionEnumsGeneric>("extruder_nozzle_volume_type", true)->values = types;
    config.option<ConfigOptionFloats>("extruder_nozzle_diameter", true)->values = sizes;
    config.option<ConfigOptionInts>("extruder_nozzle_slot", true)->values = slots;
    config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode", true)->value = fmmNozzleManual;
    config.option<ConfigOptionInts>("filament_nozzle_map", true)->values = hotends.keys;
}

// CalibUtils' PresetBundle::construct_full_config for the test: the chosen
// filament presets in this order, each on its nozzle (filament_map) and flow
// type (filament_volume_map), Manual grouping (Nozzle Manual with each
// filament on its hotend on a rack printer, `hotends`), and the plate.
EffectiveProfile compose_calibration(ProfileCatalog& catalog, const CalibrationPrinter& printer, const Document& current,
                                     const std::vector<CalibrationFilament>& filaments, const std::string& plate,
                                     CalibrationHotends& hotends) {
    const std::size_t extruders = printer.extruders;
    const json capabilities = printer.row.contains("nozzle_capabilities") ? printer.row.at("nozzle_capabilities") : json::array();
    json selection = {{"printer", printer.name}, {"process", printer.process}, {"filaments", json::array()},
                      {"filament_map", json::array()}, {"filament_volume_map", json::array()}, {"filament_map_mode", "Manual"}};
    std::vector<std::map<int, int>> counts(extruders);
    for (const auto& filament : filaments) {
        if (filament.extruder < 0 || std::size_t(filament.extruder) >= extruders)
            throw std::invalid_argument(extruders == 1 ? "This printer has one nozzle. Choose it for every filament"
                                                       : "Choose the left or right nozzle for each filament");
        const auto extruder = std::size_t(filament.extruder);
        // A filament prints on one hotend; on a Hybrid nozzle it prints as Standard.
        const int flow = filament.volume_type == int(nvtHybrid) ? int(nvtStandard) : filament.volume_type;
        bool supported = false;
        if (extruder < capabilities.size() && capabilities[extruder].contains("flow_types"))
            for (const auto& type : capabilities[extruder].at("flow_types")) supported |= type.value("value", -1) == flow;
        if (!supported)
            throw std::invalid_argument("The " + calibration_nozzle_name(extruder, extruders) + " of this printer takes no " +
                                        get_nozzle_volume_type_string(NozzleVolumeType(flow)) + " hotend");
        selection["filaments"].push_back(filament.preset);
        selection["filament_map"].push_back(filament.extruder + 1);
        selection["filament_volume_map"].push_back(flow);
        ++counts[extruder][flow];
    }
    // The hotends: desktop counts one per filament on each nozzle and flow
    // type (ExtruderNozzleStat in calib_generic_auto_pa_cali), at most what
    // the nozzle holds. A nozzle without a test keeps the open project's
    // hotends when the test is for the open project's printer preset, else
    // the printer's own.
    json kept;
    if (!printer.connected && current.provenance.is_object() && current.provenance.contains("selection")) {
        const auto& previous = current.provenance.at("selection");
        if (previous.is_object() && previous.value("printer", std::string()) == printer.name && previous.contains("nozzle_configuration") &&
            previous.at("nozzle_configuration").is_array() && previous.at("nozzle_configuration").size() == extruders)
            kept = previous.at("nozzle_configuration");
    }
    const auto plain = [](const json& entries) {
        if (!entries.is_array() || entries.empty()) return false;
        for (const auto& entry : entries) if (!entry.is_object() || entry.contains("diameter")) return false;
        return true;
    };
    json configuration = json::array();
    for (std::size_t e = 0; e < extruders; ++e) {
        const json capability = e < capabilities.size() ? capabilities[e] : json::object();
        const int maximum = std::max(1, capability.value("maximum_count", 1));
        if (counts[e].empty()) {
            json entries = !kept.is_null() && plain(kept[e]) ? kept[e] : capability.value("default_configuration", json::array());
            if (!plain(entries)) entries = json::array({{{"volume_type", int(nvtStandard)}, {"count", 1}}});
            configuration.push_back(entries);
            continue;
        }
        if (int(counts[e].size()) > maximum)
            throw std::invalid_argument("The " + calibration_nozzle_name(e, extruders) + " has one hotend, so its filaments need the same nozzle type");
        int total = 0;
        for (const auto& [flow, count] : counts[e]) total += count;
        while (total > maximum) {
            auto largest = std::max_element(counts[e].begin(), counts[e].end(), [](const auto& a, const auto& b) { return a.second < b.second; });
            if (largest->second <= 1) break;
            --largest->second; --total;
        }
        json entries = json::array();
        for (const auto& [flow, count] : counts[e]) entries.push_back({{"volume_type", flow}, {"count", count}});
        configuration.push_back(entries);
    }
    // After the one-hotend check above, which names the nozzle.
    hotends = calibration_hotends(printer, filaments);
    if (hotends.rack) {
        selection["filament_map_mode"] = "Nozzle Manual";
        selection["filament_nozzle_map"] = hotends.keys;
    }
    selection["nozzle_configuration"] = configuration;
    selection["overrides"] = {{"curr_bed_type", plate}};
    try {
        auto profile = catalog.compose(selection);
        pin_calibration_hotends(profile.config, hotends, filaments);
        return profile;
    } catch (const std::exception& error) {
        std::string reason = error.what();
        const std::string prefix = "ProfileCatalog: ";
        if (reason.rfind(prefix, 0) == 0) reason.erase(0, prefix.size());
        for (const auto& filament : filaments) {
            if (reason == "missing bundled preset: " + filament.preset)
                throw std::invalid_argument("Studio has no filament preset named " + filament.preset);
            if (reason == "filament is incompatible with selected printer/process: " + filament.preset)
                throw std::invalid_argument(filament.preset + " is not a preset for the " + printer.name + ". Choose one made for this printer");
        }
        if (reason.find("variant") != std::string::npos)
            throw std::invalid_argument("A chosen filament can't print on the nozzle picked for it. Choose another nozzle or filament");
        // The catalog's reason names presets and settings; it goes to the log, not on screen.
        BOOST_LOG_TRIVIAL(warning) << "Flow dynamics calibration: the presets could not be composed: " << reason;
        throw std::invalid_argument("Studio couldn't set up these filaments for the calibration. Choose other filaments or another nozzle");
    }
}

// The test model's modifiers carry per-nozzle speeds laid out for the printer
// Bambu saved it for (H2D, H2S or A1): rows named by print_extruder_id and
// print_extruder_variant. This project has its own rows, so each value moves
// to the row of the same nozzle and flow type; a row with no value in the
// model inherits (nil), as the model's High Flow rows already do.
void remap_calibration_rows(ModelConfig& settings, const DynamicPrintConfig& from, const DynamicPrintConfig& to) {
    const auto* from_ids = from.option<ConfigOptionInts>("print_extruder_id");
    const auto* from_variants = from.option<ConfigOptionStrings>("print_extruder_variant");
    const auto* to_ids = to.option<ConfigOptionInts>("print_extruder_id");
    const auto* to_variants = to.option<ConfigOptionStrings>("print_extruder_variant");
    if (!from_ids || !from_variants || !to_ids || !to_variants || from_ids->size() != from_variants->size() || to_ids->size() != to_variants->size())
        return;
    for (const auto& key : settings.keys()) {
        if (!print_options_with_variant.count(key)) continue;
        const auto* values = dynamic_cast<const ConfigOptionFloatsNullable*>(settings.option(key));
        if (!values || values->size() != from_variants->size()) continue;
        std::vector<double> rows(to_variants->size(), ConfigOptionFloatsNullable::nil_value());
        for (std::size_t r = 0; r < rows.size(); ++r)
            for (std::size_t s = 0; s < from_variants->size(); ++s)
                if (from_ids->values[s] == to_ids->values[r] && from_variants->values[s] == to_variants->values[r]) { rows[r] = values->values[s]; break; }
        settings.set_key_value(key, new ConfigOptionFloatsNullable(rows));
    }
}

// The outer wall speed's row for this nozzle and flow type (desktop's
// get_index_for_extruder_parameter).
std::size_t calibration_speed_row(const DynamicPrintConfig& config, int extruder, int volume_type) {
    const auto* speeds = config.option<ConfigOptionFloatsNullable>("outer_wall_speed");
    const auto* types = config.option<ConfigOptionEnumsGeneric>("extruder_type");
    const auto type = types && std::size_t(extruder) < types->size() ? ExtruderType(types->values[extruder]) : etDirectDrive;
    const auto flow = NozzleVolumeType(volume_type == int(nvtHybrid) ? int(nvtStandard) : volume_type);
    const int row = config.get_index_for_extruder(extruder + 1, "print_extruder_id", type, flow, "print_extruder_variant");
    if (row >= 0 && speeds && std::size_t(row) < speeds->size()) return std::size_t(row);
    return speeds && !speeds->values.empty() ? std::min<std::size_t>(std::size_t(extruder), speeds->size() - 1) : 0;
}

// CalibPressureAdvance::find_optimal_PA_speed for one test line: its outer
// wall at least 100 mm/s, at most what its filament's maximum volumetric speed
// allows for the line, rounded down. Desktop reads the first filament's nozzle
// and filament 0 for every line (set_for_auto_pa_model_and_config) from rows
// laid out per flow type; here each line reads its own nozzle's row and its
// own filament, which gives the same value whenever those match.
double calibration_wall_speed(const DynamicPrintConfig& config, int extruder, int volume_type, std::size_t filament) {
    const auto* nozzles = config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const auto* speeds = config.option<ConfigOptionFloatsNullable>("outer_wall_speed");
    const auto* limits = config.option<ConfigOptionFloatsNullable>("filament_max_volumetric_speed");
    const double nozzle = nozzles->get_at(std::size_t(extruder));
    const Flow line(float(config.opt_float("line_width")), float(config.opt_float("layer_height")), float(nozzle));
    const double wall = speeds->get_at(calibration_speed_row(config, extruder, volume_type));
    return std::floor(std::min(std::max(100.0, wall), limits->get_at(filament) / line.mm3_per_mm()));
}

// The chosen filaments' colours and IDs, with desktop's flushing volumes for
// them (set_for_auto_pa_model_and_config: no support rules, every nozzle).
void set_calibration_filaments(DynamicPrintConfig& config, const std::vector<std::string>& colours, const std::vector<std::string>& ids) {
    config.option<ConfigOptionStrings>("filament_colour", true)->values = colours;
    for (const char* key : {"filament_multi_colour", "filament_colour_type"})
        if (auto* option = config.option<ConfigOptionStrings>(key); option && option->size() == colours.size())
            for (std::size_t i = 0; i < colours.size(); ++i) option->values[i] = std::string(key) == "filament_multi_colour" ? colours[i] : "1";
    config.option<ConfigOptionStrings>("filament_ids", true)->values = ids;
    const auto* nozzles = config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const std::size_t count = std::max<std::size_t>(1, nozzles ? nozzles->size() : 1);
    std::vector<double> matrix;
    for (std::size_t nozzle = 0; nozzle < count; ++nozzle)
        for (const int volume : suggested_flush_volumes(config, nozzle, ids, colours, nullptr, nullptr)) matrix.push_back(volume);
    config.option<ConfigOptionFloats>("flush_volumes_matrix", true)->values = matrix;
}

// The project's filaments for a by-eye test without a chosen filament: its first.
CalibrationFilament project_calibration_filament(const DynamicPrintConfig& config, int extruder) {
    CalibrationFilament filament;
    const auto* presets = config.option<ConfigOptionStrings>("filament_settings_id");
    if (!presets || presets->values.empty() || presets->values.front().empty()) throw std::invalid_argument("Choose a filament first");
    filament.preset = presets->values.front();
    const auto* colours = config.option<ConfigOptionStrings>("filament_colour");
    filament.colour = colours && !colours->values.empty() ? calibration_colour(colours->values.front()) : std::string();
    if (filament.colour.empty()) filament.colour = "#FFFFFF";
    filament.extruder = extruder;
    const auto* types = config.option<ConfigOptionEnumsGeneric>("nozzle_volume_type");
    filament.volume_type = types && std::size_t(extruder) < types->size() ? types->values[extruder] : int(nvtStandard);
    return filament;
}
} // namespace

std::string DocumentSession::calibrate_auto_pa_line(const CalibrationOptions& options) {
    // Bambu's job name for this test (CalibUtils get_calib_mode_name), which the
    // printer reports back as subtask_name.
    const std::string title = "auto_pa_line_calib_mode";
    json calibration;
    {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& current = *state_->document;
    const auto& chosen = options.filaments;
    if (chosen.empty() || chosen.size() > 8) throw std::invalid_argument("Choose 1 to 8 filaments to calibrate");
    if (!std::isfinite(options.nozzle_diameter) || options.nozzle_diameter <= 0 || options.nozzle_diameter > 2)
        throw std::invalid_argument("Choose the nozzle size to calibrate");
    const auto plate = calibration_plate_type(options.plate_type);
    // Desktop's refusals that need no printer (check_printable_status_before_cali,
    // check_tpu_volume_type_before_cali); the rest follow the presets below.
    if (std::abs(options.nozzle_diameter - 0.2) < 1e-6)
        throw std::invalid_argument("A 0.2 mm nozzle can't calibrate flow dynamics automatically");
    for (const auto& filament : chosen)
        if (filament.volume_type == int(nvtTPUHighFlow) || filament.volume_type == int(nvtTPU285))
            throw std::invalid_argument("A TPU nozzle can't calibrate flow dynamics automatically");
    auto& catalog = state_->catalog();
    const auto printer = calibration_printer(catalog, current, options.nozzle_diameter, options.printer);
    const std::size_t extruders = printer.extruders;
    // Which test line each filament prints. Desktop's preset page numbers the
    // left nozzle's slots 0-3 and the right nozzle's 4-7 on two-nozzle printers
    // (create_slot_items_sizer: i, or i + 4 for the main extruder), and the
    // dual model's objects 0-3 are on the left half; one nozzle counts from 0.
    // Within a nozzle the lines follow the request's order (desktop: the slot's
    // place in the AMS). The project's filaments are numbered in line order
    // (set_for_auto_pa_model_and_config sorts by object).
    struct Line { std::size_t request = 0, object = 0; CalibrationFilament filament; };
    std::vector<Line> lines;
    std::vector<std::size_t> taken(extruders, 0);
    for (std::size_t i = 0; i < chosen.size(); ++i) {
        auto filament = chosen[i];
        filament.colour = calibration_colour(filament.colour);
        if (filament.colour.empty()) throw std::invalid_argument("Each filament needs its color as #RRGGBB");
        if (filament.extruder < 0 || std::size_t(filament.extruder) >= extruders)
            throw std::invalid_argument(extruders == 1 ? "This printer has one nozzle. Choose it for every filament"
                                                       : "Choose the left or right nozzle for each filament");
        const auto extruder = std::size_t(filament.extruder);
        if (extruders > 1 && taken[extruder] >= 4)
            throw std::invalid_argument("The " + calibration_nozzle_name(extruder, extruders) + " calibrates up to 4 filaments at a time");
        lines.push_back({i, (extruders > 1 ? 4 * extruder : 0) + taken[extruder]++, filament});
    }
    std::stable_sort(lines.begin(), lines.end(), [](const Line& a, const Line& b) { return a.object < b.object; });
    std::vector<CalibrationFilament> ordered;
    for (const auto& line : lines) ordered.push_back(line.filament);
    CalibrationHotends hotends;
    const auto profile = compose_calibration(catalog, printer, current, ordered, plate, hotends);
    DynamicPrintConfig config;
    config.apply(FullPrintConfig::defaults());
    config.apply(profile.config);
    const auto& composed = profile.metadata.contains("filaments") ? profile.metadata.at("filaments") : json::array();
    for (const auto& row : composed)
        if (const auto id = row.value("filament_id", std::string()); id == "GFU03" || id == "GFU04")
            throw std::invalid_argument("TPU 90A and TPU 85A are too soft to calibrate flow dynamics automatically");
    if (const auto* types = config.option<ConfigOptionEnumsGeneric>("extruder_type"))
        for (const auto& line : lines)
            if (std::size_t(line.filament.extruder) < types->size() && ExtruderType(types->values[line.filament.extruder]) == etBowden)
                throw std::invalid_argument("The " + calibration_nozzle_name(std::size_t(line.filament.extruder), extruders) +
                                            " is a Bowden nozzle, which can't calibrate flow dynamics automatically");

    // calib_generic_auto_pa_cali: the dual model on two-nozzle printers,
    // single_all on one nozzle with a hotend rack, single otherwise.
    const bool rack = extruders == 1 && is_single_ext_multi_nozzle(config);
    const std::string file = extruders > 1 ? "auto_pa_line_dual.3mf" : rack ? "auto_pa_line_single_all.3mf" : "auto_pa_line_single.3mf";
    const fs::path path = fs::path(state_->resources) / "calib" / "pressure_advance" / file;
    if (!fs::exists(path)) throw std::runtime_error("This calibration's test model is missing from Studio");
    if (extruders > 2) throw std::invalid_argument("Studio can't calibrate flow dynamics on this printer yet");
    // read_model_from_file: the model only, every object on the bed.
    auto source = read_3mf(path.string(), current);
    auto incoming = std::make_unique<Document>();
    incoming->model = std::move(source->model);
    auto& model = *incoming->model;
    model.add_default_instances();
    for (auto* object : model.objects) object->ensure_on_bed();
    if (model.objects.size() < (extruders > 1 ? 8 : lines.size()))
        throw std::invalid_argument("This printer calibrates up to " + std::to_string(model.objects.size()) + " filaments at a time");

    // set_for_auto_pa_model_and_config: desktop's PA pattern settings for the
    // nozzle, Arachne walls, no prime tower, no wrapping detection.
    const double nozzle = config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->get_at(0);
    const SuggestedConfigCalibPAPattern suggested;
    for (const auto& [key, value] : suggested.float_pairs(nozzle)) set_calibration_value_in(config, key, number_text(value));
    for (const auto& [key, values] : suggested.floats_pairs) set_calibration_value_in(config, key, number_text(values.front()));
    for (const auto& [key, ratio] : suggested.nozzle_ratio_pairs) set_calibration_value_in(config, key, number_text(nozzle * ratio / 100));
    // Each test line's outer wall at desktop's PA speed for its nozzle and filament.
    const auto* walls = config.option<ConfigOptionFloatsNullable>("outer_wall_speed");
    for (std::size_t k = 0; k < lines.size(); ++k) {
        const auto& line = lines[k];
        auto speeds = walls->values;
        speeds[calibration_speed_row(config, line.filament.extruder, line.filament.volume_type)] =
            calibration_wall_speed(config, line.filament.extruder, line.filament.volume_type, k);
        model.objects[line.object]->config.set_key_value("outer_wall_speed", new ConfigOptionFloatsNullable(speeds));
    }
    for (const auto& [key, value] : suggested.int_pairs) set_calibration_value_in(config, key, std::to_string(value));
    set_calibration_value_in(config, suggested.brim_pair.first, "no_brim");
    set_calibration_value_in(config, "wall_generator", "arachne");
    set_calibration_value_in(config, "enable_prime_tower", "0");
    set_calibration_value_in(config, "enable_wrapping_detection", "0");
    std::vector<std::string> colours, ids;
    for (std::size_t k = 0; k < lines.size(); ++k) {
        colours.push_back(lines[k].filament.colour);
        ids.push_back(k < composed.size() ? composed[k].value("filament_id", std::string()) : std::string());
    }
    set_calibration_filaments(config, colours, ids);
    if (const auto errors = config.validate(true); !errors.empty()) {
        // The setting's name and rule go to the log; the screen gets a plain sentence.
        BOOST_LOG_TRIVIAL(warning) << "Calibration: the test's settings failed validation: " << errors.begin()->first << " " << errors.begin()->second;
        throw std::runtime_error("Studio couldn't set up this calibration. Try other filaments, another nozzle or other values");
    }

    // Only the chosen lines print, each with its filament (numbered in line
    // order); the parts' own filaments go, so the object's applies.
    for (std::size_t i = 0; i < model.objects.size(); ++i) {
        auto* object = model.objects[i];
        remap_calibration_rows(object->config, source->config, config);
        for (auto* volume : object->volumes) remap_calibration_rows(volume->config, source->config, config);
        const auto line = std::find_if(lines.begin(), lines.end(), [&](const Line& each) { return each.object == i; });
        if (line == lines.end()) {
            object->printable = false;
            for (auto* instance : object->instances) instance->printable = false;
        }
        // An unused line keeps no filament this project lacks (desktop leaves
        // the model's numbers on it; they never print).
        object->config.set_key_value("extruder", new ConfigOptionInt(line == lines.end() ? 1 : int(line - lines.begin()) + 1));
        for (auto* volume : object->volumes) if (volume->config.has("extruder")) volume->config.erase("extruder");
    }
    // process_and_store_3mf: the whole model centred on the plate.
    const auto* area = config.option<ConfigOptionPoints>("printable_area");
    Vec2d middle(128, 128);
    if (area && !area->values.empty()) middle = BoundingBoxf(area->values).center();
    BoundingBoxf3 all;
    for (auto* object : model.objects) { object->invalidate_bounding_box(); all.merge(object->bounding_box()); }
    const Vec3d shift(middle.x() - all.center().x(), middle.y() - all.center().y(), 0);
    for (auto* object : model.objects) {
        for (auto* instance : object->instances) instance->set_offset(instance->get_offset() + shift);
        object->invalidate_bounding_box();
        for (auto* volume : object->volumes) if (volume->is_model_part()) volume->ensure_part_guid(true);
    }
    validate_model(model);
    reset_single_plate(*incoming);
    incoming->config = std::move(config);
    incoming->provenance = profile.metadata;
    Calib_Params params;
    params.mode = CalibMode::Calib_Auto_PA_Line;
    params.start = params.end = params.step = 0;
    incoming->calib = params;
    incoming->source.clear();
    calibration = {{"mode", "auto_pa_line"}, {"title", title}, {"subtask_name", title}, {"display_title", "Flow dynamics calibration"},
                   {"start", 0}, {"end", 0}, {"step", 0}, {"printer", printer.name}, {"process", printer.process},
                   {"plate_type", plate}, {"nozzle_diameter", options.nozzle_diameter}, {"model", file}, {"filaments", json::array()}};
    for (std::size_t k = 0; k < lines.size(); ++k)
        calibration["filaments"].push_back({{"filament", k + 1}, {"request_index", lines[k].request}, {"object_index", lines[k].object},
                                            {"object_id", identifier(model.objects[lines[k].object]->id())},
                                            {"extruder", lines[k].filament.extruder}, {"preset", lines[k].filament.preset},
                                            {"color", lines[k].filament.colour}, {"nozzle_pos", hotends.positions[k]}});
    state_->replace_document(std::move(incoming));
    state_->undo.clear(); state_->redo.clear(); state_->changed();
    }
    auto result = json::parse(snapshot_json(false));
    result["calibration"] = calibration;
    return result.dump();
}

std::string DocumentSession::calibrate(const std::string& mode, double start, double end, double step, int pass,
                                       const CalibrationOptions& options) {
    if (mode == "auto_pa_line") return calibrate_auto_pa_line(options);
    // The wizard's by-eye tests; the Calibration menu's tests are unchanged.
    const bool wizard = options.wizard && (mode == "pa_line" || mode == "pa_pattern");
    std::string title, warning;
    json wizard_info;
    {
    // The snapshot below takes this lock itself, so it is released first.
    std::lock_guard<std::mutex> lock(core_mutex);
    for (const double value : {start, end, step})
        if (!std::isfinite(value)) throw std::invalid_argument("Calibration values must be numbers");
    const auto& current = *state_->document;
    Calib_Params params;
    params.start = start; params.end = end; params.step = step;
    std::string file;
    if (mode == "flow_rate") {
        if (pass != 1 && pass != 2) throw std::invalid_argument("Flow rate calibration has pass 1 and pass 2");
        file = "filament_flow/flowrate-test-pass" + std::to_string(pass) + ".3mf";
        title = "Flowrate Test - Pass" + std::to_string(pass);
        params.mode = CalibMode::Calib_Flow_Rate;
    } else if (mode == "temperature") {
        // Desktop's dialog: 5 degree blocks from 350 down.
        if (start < 170 || start > 350 || end < 170 || end > 350 || end > start) throw std::invalid_argument("Temperatures run from 350 down to 170 °C, start above end");
        file = "temperature_tower/temperature_tower.stl"; title = "Nozzle temperature test";
        params.mode = CalibMode::Calib_Temp_Tower;
    } else if (mode == "pa_pattern") {
        if (start < 0 || end <= start || step <= 0 || end > 2 || (end - start) / step > 100) throw std::invalid_argument("The pattern runs from 0 to 2 in up to 100 steps");
        title = wizard ? "pa_pattern_calib_mode" : "Pressure Advance Test";
        params.mode = CalibMode::Calib_PA_Pattern;
    } else if (mode == "pa_tower" || mode == "pa_line") {
        if (start < 0 || end <= start || step <= 0 || end > 2 || (end - start) / step > 1000) throw std::invalid_argument("Pressure advance runs from 0 to 2 in up to 1000 steps");
        file = mode == "pa_tower" ? "pressure_advance/tower_with_seam.stl" : "pressure_advance/pressure_advance_test.stl";
        title = wizard ? "pa_line_calib_mode" : "Pressure Advance Test";
        params.mode = mode == "pa_tower" ? CalibMode::Calib_PA_Tower : CalibMode::Calib_PA_Line;
    } else if (mode == "retraction") {
        if (start < 0 || end <= start || step <= 0 || end > 10) throw std::invalid_argument("Retraction runs from 0 to 10 mm, start below end");
        file = "retraction/retraction_tower.stl"; title = "Retraction test";
        params.mode = CalibMode::Calib_Retraction_tower;
    } else if (mode == "vfa") {
        // Desktop's dialog: start above 10 mm/s, end at least one step above it.
        if (start <= 10 || step <= 0 || end < start + step || end > 1000) throw std::invalid_argument("VFA speeds start above 10 mm/s and end at least one step higher, up to 1000");
        file = "vfa/VFA.stl"; title = "VFA test";
        params.mode = CalibMode::Calib_VFA_Tower;
    } else if (mode == "vol_speed") {
        if (start <= 0 || step <= 0 || end < start + step || end > 200) throw std::invalid_argument("Volumetric speeds start above 0 and end at least one step higher, up to 200 mm³/s");
        title = "Max volumetric speed test";
        params.mode = CalibMode::Calib_Vol_speed_Tower;
    } else {
        throw std::invalid_argument("Unknown calibration: " + mode);
    }
    const fs::path path = fs::path(state_->resources) / "calib" / file;
    if (!file.empty() && !fs::exists(path)) throw std::runtime_error("This calibration's test model is missing from Studio");
    // The wizard's range rule (CalibUtils is_pa_params_valid).
    if (wizard && (start < 0 || end > 2 || step < 0.001 || end < start + step))
        throw std::invalid_argument("Use a start of 0 or more, a step of at least 0.001 and an end up to 2, at least one step above the start");
    if (wizard) params.print_numbers = options.print_numbers;

    // The wizard's test on a chosen nozzle or filament (CalibrationWizard's
    // manual start): the filament preset on its nozzle, made like auto_pa_line
    // (calibration_printer: the connected printer's system preset for the
    // nozzle and its default process; for an older caller without a printer,
    // the open project's printer when it is that size). Without a chosen
    // filament it is the project's first; without a nozzle, the left (0).
    std::optional<EffectiveProfile> chosen;
    CalibrationFilament tested;
    if (wizard && (options.extruder || !options.filaments.empty() || !options.printer.empty())) {
        if (options.filaments.size() > 1) throw std::invalid_argument("The test prints one filament");
        const auto* sizes = current.config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
        const int extruder = !options.filaments.empty() ? options.filaments.front().extruder : options.extruder.value_or(0);
        if (options.extruder && *options.extruder != extruder) throw std::invalid_argument("Choose one nozzle for the test");
        tested = options.filaments.empty() ? project_calibration_filament(current.config, extruder) : options.filaments.front();
        tested.colour = calibration_colour(tested.colour);
        if (tested.colour.empty()) throw std::invalid_argument("The filament needs its color as #RRGGBB");
        double size = options.nozzle_diameter;
        // Without a size: the connected printer's (calibration_printer) or the open project's nozzle.
        if (options.printer.empty()) {
            if (size <= 0 && sizes && extruder >= 0 && std::size_t(extruder) < sizes->size()) size = sizes->get_at(extruder);
            if (!std::isfinite(size) || size <= 0 || size > 2) throw std::invalid_argument("Choose the nozzle size to calibrate");
        }
        std::string plate = options.plate_type;
        if (plate.empty() && current.config.has("curr_bed_type")) plate = current.config.option("curr_bed_type")->serialize();
        plate = calibration_plate_type(plate);
        auto& catalog = state_->catalog();
        const auto printer = calibration_printer(catalog, current, size, options.printer, extruder);
        size = printer.nozzle;
        CalibrationHotends hotends;
        chosen = compose_calibration(catalog, printer, current, {tested}, plate, hotends);
        wizard_info = {{"printer", printer.name}, {"process", printer.process}, {"plate_type", plate}, {"nozzle_diameter", size},
                       {"extruder", extruder}, {"preset", tested.preset}, {"color", tested.colour}, {"nozzle_pos", hotends.positions.front()}};
    }

    auto incoming = std::make_unique<Document>();
    if (chosen) {
        incoming->config.apply(chosen->config);
        incoming->provenance = chosen->metadata;
    } else {
        incoming->config = current.config;
        incoming->provenance = current.provenance;
    }
    if (params.mode == CalibMode::Calib_PA_Pattern) {
        // Desktop's _calib_pa_pattern: a small "handle" cube; the pattern itself is custom G-code.
        auto* handle = incoming->model->add_object("Cube", "", TriangleMesh(its_make_cube(1, 1, 1)));
        handle->add_instance();
        handle->center_around_origin(false);
    } else if (params.mode == CalibMode::Calib_Vol_speed_Tower) {
        incoming->model->add_object("SpeedTestStructure", "", TriangleMesh(speed_test_structure()))->add_instance();
    } else if (path.extension() == ".3mf") {
        auto source = read_3mf(path.string(), current);
        incoming->model = std::move(source->model);
    } else {
        *incoming->model = Model::read_from_file(path.string());
    }
    auto& model = *incoming->model;
    if (model.objects.empty()) throw std::runtime_error("The calibration model is empty");
    for (auto* object : model.objects) if (object->instances.empty()) object->add_instance();

    auto& config = incoming->config;
    // A test after another puts back what the last one changed, unless the
    // owner set it since (pass 2 keeps the flow ratio chosen after pass 1).
    // The wizard's test on its own presets starts from them instead.
    if (!chosen)
        for (const auto& [key, change] : current.calib_changes)
            if (const auto* option = config.option(key); option && option->serialize() == change.second)
                config.set_deserialize_strict(key, change.first);
    if (chosen) {
        const auto& rows = chosen->metadata.contains("filaments") ? chosen->metadata.at("filaments") : json::array();
        set_calibration_filaments(config, {tested.colour}, {rows.empty() ? std::string() : rows[0].value("filament_id", std::string())});
    }
    auto& changes = incoming->calib_changes;
    auto set_calibration_value = [&](DynamicPrintConfig& target, const std::string& key, const std::string& value) {
        const ConfigOption* option = target.option(key);
        const std::string before = option ? option->serialize() : std::string();
        ::Studio::set_calibration_value_in(target, key, value);
        if (!changes.count(key)) changes[key] = {before, target.option(key)->serialize()};
        else changes[key].second = target.option(key)->serialize();
    };
    // The same record for an edit that isn't one value everywhere.
    auto edit_calibration_value = [&](const std::string& key, const std::function<void(ConfigOption&)>& change) {
        ConfigOption* option = config.option(key);
        if (!option) return;
        const std::string before = option->serialize();
        change(*option);
        if (!changes.count(key)) changes[key] = {before, option->serialize()};
        else changes[key].second = option->serialize();
    };
    // Keep the flush speed when the maximum is raised (desktop's fix): a 0
    // flush speed falls back to the maximum, so it takes the old maximum.
    auto keep_flush_speed = [&] {
        const auto* speeds = config.option<ConfigOptionFloatsNullable>("filament_max_volumetric_speed");
        if (!speeds || speeds->values.empty()) return;
        const auto maximum = speeds->values;
        edit_calibration_value("filament_flush_volumetric_speed", [&](ConfigOption& option) {
            if (auto* flush = dynamic_cast<ConfigOptionFloatsNullable*>(&option))
                for (std::size_t i = 0; i < flush->values.size(); ++i)
                    if (flush->values[i] == 0) flush->values[i] = maximum[std::min(i, maximum.size() - 1)];
        });
    };
    auto raise_max_layer_height = [&](double layer) {
        edit_calibration_value("max_layer_height", [&](ConfigOption& option) {
            if (auto* heights = dynamic_cast<ConfigOptionFloatsNullable*>(&option))
                for (auto& value : heights->values) value = std::max(value, layer);
        });
    };
    const auto* nozzles = config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    const double nozzle = nozzles && !nozzles->values.empty() ? nozzles->values.front() : 0.4;
    set_calibration_value(config, "enable_wrapping_detection", "0");
    switch (params.mode) {
    case CalibMode::Calib_Flow_Rate: {
        // Plater::calib_flowrate: the model is made for a 0.4 nozzle; seven layers.
        const double layer = nozzle / 2.0;
        double first = config.opt_float("initial_layer_print_height");
        first = std::max(first, layer);
        const double xy = nozzle / 0.6, z = (first + 6 * layer) / 1.4;
        for (auto* object : model.objects) {
            if (xy > 1.2) object->scale(xy, xy, z); else object->scale(1, 1, z);
            object->ensure_on_bed();
            for (const auto& [key, value] : std::vector<std::pair<std::string, std::string>>{
                     {"wall_loops", "3"}, {"top_one_wall_type", "topmost"}, {"sparse_infill_density", "35%"}, {"top_area_threshold", "100%"},
                     {"bottom_shell_layers", "1"}, {"top_shell_layers", "5"}, {"detect_thin_wall", "1"}, {"sparse_infill_pattern", "zig-zag"},
                     {"top_surface_line_width", number_text(nozzle * 1.2)}, {"internal_solid_infill_line_width", number_text(nozzle * 1.2)},
                     {"top_surface_pattern", "monotonic"}, {"infill_direction", "45"}, {"ironing_type", "no ironing"}})
                set_object_value(*object, key, value);
            // The object's name carries its flow change: flowrate_m5 is -5 %.
            std::string name = object->name.size() > 9 ? object->name.substr(9) : "0";
            if (!name.empty() && name[0] == 'm') name[0] = '-';
            double change = 0;
            try { change = std::stod(name); } catch (...) { change = 0; }
            set_object_value(*object, "print_flow_ratio", number_text(1.0 + change / 100.0));
        }
        set_calibration_value(config, "layer_height", number_text(layer));
        set_calibration_value(config, "initial_layer_print_height", number_text(first));
        set_calibration_value(config, "reduce_crossing_wall", "1");
        break;
    }
    case CalibMode::Calib_Temp_Tower: {
        const auto temperature = std::to_string(std::lround(start));
        set_calibration_value(config, "nozzle_temperature_initial_layer", temperature);
        set_calibration_value(config, "nozzle_temperature", temperature);
        auto* tower = model.objects.front();
        set_object_value(*tower, "brim_type", "outer_only");
        set_object_value(*tower, "brim_width", "5");
        set_object_value(*tower, "brim_object_gap", "0");
        tower->ensure_on_bed();
        // Ten-millimetre blocks from 350 °C down: keep the ones from start to end.
        const auto top_blocks = std::lround((350 - end) / 5 + 1);
        if (top_blocks > 0) cut_flat(model, 0, top_blocks * 10.0 + EPSILON, true);
        const auto bottom_blocks = std::lround((350 - start) / 5);
        if (bottom_blocks > 0) cut_flat(model, 0, bottom_blocks * 10.0 + EPSILON, false);
        break;
    }
    case CalibMode::Calib_PA_Tower: {
        set_calibration_value(config, "slow_down_layer_time", "1");
        if (const auto* walls = config.option("wall_generator"); walls && walls->serialize() == "arachne")
            set_calibration_value(config, "wall_transition_angle", "25");
        set_object_value(*model.objects.front(), "seam_position", "back");
        model.objects.front()->ensure_on_bed();
        cut_flat(model, 0, std::ceil((end - start) / step) + 1, true);
        break;
    }
    case CalibMode::Calib_PA_Line:
        model.objects.front()->ensure_on_bed();
        if (wizard) {
            // process_and_store_3mf: one line every 3.5 mm, 10 mm kept clear.
            const auto* bed = config.option<ConfigOptionPoints>("printable_area");
            const int depth = bed && !bed->values.empty() ? int(BoundingBoxf(bed->values).size().y()) : 256;
            const int most = int((depth - 10) / 3.5);
            if (std::llround(std::ceil((end - start) / step)) + 1 > most)
                throw std::invalid_argument("That range needs more lines than fit on the plate. Raise the step or narrow the range");
        }
        break;
    case CalibMode::Calib_PA_Pattern: {
        // SuggestedConfigCalibPAPattern: layer heights, first-layer speed, widths, walls, no skirt or brim.
        const SuggestedConfigCalibPAPattern suggested;
        for (const auto& [key, value] : suggested.float_pairs(nozzle)) set_calibration_value(config, key, number_text(value));
        for (const auto& [key, values] : suggested.floats_pairs) set_calibration_value(config, key, number_text(values.front()));
        for (const auto& [key, ratio] : suggested.nozzle_ratio_pairs) set_calibration_value(config, key, number_text(nozzle * ratio / 100));
        if (chosen) {
            // CalibUtils::calib_pa_pattern: the test nozzle's outer wall at
            // desktop's PA speed. The pattern reads its wall and first-layer
            // speeds at row extruder_id (CalibPressureAdvancePattern, its only
            // use), so that is the test nozzle's row; desktop leaves it 0,
            // which is that row only for the first nozzle.
            const auto row = calibration_speed_row(config, tested.extruder, tested.volume_type);
            const double speed = calibration_wall_speed(config, tested.extruder, tested.volume_type, 0);
            edit_calibration_value("outer_wall_speed", [&](ConfigOption& option) {
                if (auto* speeds = dynamic_cast<ConfigOptionFloatsNullable*>(&option); speeds && row < speeds->values.size())
                    speeds->values[row] = speed;
            });
            params.extruder_id = int(row);
        }
        for (const auto& [key, value] : suggested.int_pairs) set_calibration_value(config, key, std::to_string(value));
        set_calibration_value(config, suggested.brim_pair.first, "no_brim");
        break;
    }
    case CalibMode::Calib_Retraction_tower: {
        auto* tower = model.objects.front();
        for (const auto& [key, value] : std::vector<std::pair<std::string, std::string>>{
                 {"wall_loops", "2"}, {"top_shell_layers", "0"}, {"bottom_shell_layers", "3"}, {"sparse_infill_density", "0%"},
                 {"initial_layer_print_height", "0.2"}, {"layer_height", "0.2"}})
            set_object_value(*tower, key, value);
        raise_max_layer_height(0.2);
        tower->ensure_on_bed();
        cut_flat(model, 0, 1.0 + 0.4 + (end - start) / step, true);
        break;
    }
    case CalibMode::Calib_VFA_Tower: {
        set_calibration_value(config, "slow_down_layer_time", "0");
        keep_flush_speed();
        set_calibration_value(config, "filament_max_volumetric_speed", "200");
        set_calibration_value(config, "enable_overhang_speed", "0");
        set_calibration_value(config, "enable_height_slowdown", "0");
        set_calibration_value(config, "timelapse_type", "0");
        set_calibration_value(config, "wall_loops", "1");
        set_calibration_value(config, "top_shell_layers", "0");
        set_calibration_value(config, "bottom_shell_layers", "1");
        set_calibration_value(config, "sparse_infill_density", "0%");
        set_calibration_value(config, "spiral_mode", "1");
        auto* tower = model.objects.front();
        set_object_value(*tower, "brim_type", "outer_only");
        set_object_value(*tower, "brim_width", "3");
        set_object_value(*tower, "brim_object_gap", "0");
        tower->ensure_on_bed();
        cut_flat(model, 0, 5 * ((end - start) / step + 1), true);
        break;
    }
    case CalibMode::Calib_Vol_speed_Tower: {
        // Plater::calib_max_vol_speed: one wall in vase mode, the outer wall
        // speeding up with height until the extruder can't keep up.
        auto* tower = model.objects.front();
        if (const auto* area = config.option<ConfigOptionPoints>("printable_area"); area && !area->values.empty()) {
            const double room = BoundingBoxf(area->values).size().x() - 10, width = tower->bounding_box().size().x();
            if (width > 0 && room / width < 1.0) tower->scale(room / width, 1, 1);
        }
        const double line_width = nozzle * 1.75, layer = nozzle * 0.8;
        raise_max_layer_height(layer);
        keep_flush_speed();
        set_calibration_value(config, "filament_max_volumetric_speed", "200");
        set_calibration_value(config, "slow_down_layer_time", "0");
        set_calibration_value(config, "enable_overhang_speed", "0");
        set_calibration_value(config, "enable_height_slowdown", "0");
        set_calibration_value(config, "timelapse_type", "0");
        set_calibration_value(config, "wall_loops", "1");
        set_calibration_value(config, "top_shell_layers", "0");
        set_calibration_value(config, "bottom_shell_layers", "1");
        set_calibration_value(config, "sparse_infill_density", "0%");
        set_calibration_value(config, "spiral_mode", "1");
        set_calibration_value(config, "outer_wall_line_width", number_text(line_width));
        set_calibration_value(config, "initial_layer_print_height", number_text(layer));
        set_calibration_value(config, "layer_height", number_text(layer));
        set_object_value(*tower, "brim_type", "outer_and_inner");
        set_object_value(*tower, "brim_width", "3");
        set_object_value(*tower, "brim_object_gap", "0");
        tower->ensure_on_bed();
        // One step per millimetre of height (desktop's sizing).
        const double height = (end - start + 1) / step;
        if (height < tower->bounding_box().size().z()) cut_flat(model, 0, height, true);
        else warning = "The current settings produce a model that is too large. Please narrow the range or increase the step size. "
                       "(Model size is proportional to (End - Start) / Step size.)";
        // The G-code sets the outer wall's speed: mm³/s over the line's mm³ per mm.
        const auto* ratio = config.option<ConfigOptionFloatsNullable>("filament_flow_ratio");
        const double per_mm = Flow(float(line_width), float(layer), float(nozzle)).mm3_per_mm() *
                              (ratio && !ratio->values.empty() ? ratio->get_at(0) : 1.0);
        params.start = start / per_mm; params.end = end / per_mm; params.step = step / per_mm;
        break;
    }
    default: break;
    }
    if (const auto errors = config.validate(true); !errors.empty()) {
        // The setting's name and rule go to the log; the screen gets a plain sentence.
        BOOST_LOG_TRIVIAL(warning) << "Calibration: the test's settings failed validation: " << errors.begin()->first << " " << errors.begin()->second;
        throw std::runtime_error("Studio couldn't set up this calibration. Try other filaments, another nozzle or other values");
    }

    // On the middle of one plate, like desktop's freshly added model (the PA
    // pattern places its handle itself, below).
    const auto* area = config.option<ConfigOptionPoints>("printable_area");
    Vec2d middle(128, 128);
    if (area && !area->values.empty()) middle = BoundingBoxf(area->values).center();
    BoundingBoxf3 all;
    for (auto* object : model.objects) { object->invalidate_bounding_box(); all.merge(object->bounding_box()); }
    const Vec3d shift = params.mode == CalibMode::Calib_PA_Pattern ? Vec3d::Zero()
                                                                    : Vec3d(middle.x() - all.center().x(), middle.y() - all.center().y(), 0);
    for (auto* object : model.objects) {
        for (auto* instance : object->instances) instance->set_offset(instance->get_offset() + shift);
        object->invalidate_bounding_box();
        for (auto* volume : object->volumes) if (volume->is_model_part()) volume->ensure_part_guid(true);
    }
    if (params.mode == CalibMode::Calib_PA_Pattern) {
        // The handle sized for the pattern, the pattern centred on the plate,
        // then its lines written as the plate's custom G-code (desktop's order).
        // A Bambu printer gets Bambu's pattern start; without a printer profile, the generic one.
        bool bbl = false;
        try { bbl = state_->catalog().printer_vendor_id(config) == "BBL"; } catch (const std::exception&) { bbl = false; }
        auto* handle = model.objects.front();
        CalibPressureAdvancePattern pattern(params, config, bbl, model, Vec3d::Zero());
        // CalibUtils::calib_pa_pattern: a Bowden nozzle draws Bambu's Bowden pattern.
        if (const auto* types = config.option<ConfigOptionEnumsGeneric>("extruder_type");
            chosen && types && std::size_t(tested.extruder) < types->size() && ExtruderType(types->values[tested.extruder]) == etBowden)
            pattern.set_bbl_bowden_mode();
        const auto box = handle->bounding_box();
        const Vec3d size = box.size();
        handle->scale(pattern.handle_xy_size() / size.x(), pattern.handle_xy_size() / size.y(), pattern.max_layer_z() / size.z());
        handle->invalidate_bounding_box();
        handle->ensure_on_bed();
        const auto now = handle->bounding_box();
        const Vec3d place(middle.x() - pattern.print_size_x() / 2, middle.y() - pattern.print_size_y() / 2 - pattern.handle_spacing(), 0);
        if (place.x() < 0 || place.y() < 0) throw std::runtime_error("That pattern is too large for the plate. Narrow the range or raise the step.");
        for (auto* instance : handle->instances) instance->set_offset(instance->get_offset() + Vec3d(place.x() - now.center().x(), place.y() - now.center().y(), 0));
        handle->invalidate_bounding_box();
        pattern.generate_custom_gcodes(config, bbl, model, Vec3d::Zero());
        model.calib_pa_pattern = std::make_unique<CalibPressureAdvancePattern>(pattern);
    }
    validate_model(model);
    reset_single_plate(*incoming);
    // The wizard's own presets carry its plate and nozzle; the open plate's
    // settings would override them.
    if (!current.plates.empty() && !chosen) incoming->plates.front()->config = current.plates[active_index(current)]->config;
    incoming->calib = params;
    incoming->source.clear();
    state_->replace_document(std::move(incoming));
    state_->undo.clear(); state_->redo.clear(); state_->changed();
    }
    auto result = json::parse(snapshot_json(false));
    result["calibration"] = {{"mode", mode}, {"title", title}, {"start", start}, {"end", end}, {"step", step}};
    if (!warning.empty()) result["calibration"]["warning"] = warning;
    if (wizard) {
        // Bambu's job name, which the printer reports back as subtask_name.
        result["calibration"]["subtask_name"] = title;
        result["calibration"]["display_title"] = "Flow dynamics calibration";
        result["calibration"]["print_numbers"] = options.print_numbers;
        for (auto it = wizard_info.begin(); it != wizard_info.end(); ++it) result["calibration"][it.key()] = it.value();
    }
    return result.dump();
}

std::size_t DocumentSession::export_stl(const std::string& oid, const std::string& path) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& d = *state_->document;
    const auto* object = d.model->objects[find_object(*d.model, oid)];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    const Transform3d placement = object->instances[0]->get_matrix();
    TriangleMesh mesh;
    for (const auto* volume : object->volumes) {
        if (!volume->is_model_part()) continue;
        TriangleMesh part(volume->mesh());
        part.transform(placement * volume->get_matrix(), true);
        mesh.merge(part);
    }
    if (mesh.facets_count() == 0) throw std::runtime_error("The object has no solid parts to export");
    if (!stl_written(path, mesh)) throw std::runtime_error("Couldn't write the STL file");
    return mesh.facets_count();
}

std::string DocumentSession::export_stl_all(const std::string& path, bool separate, bool boolean) const {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& d = *state_->document;
    if (d.model->objects.empty()) throw std::runtime_error("There are no objects to export");
    const fs::path target(path);
    if (separate ? !fs::is_directory(target) : !fs::is_directory(target.parent_path()))
        throw std::invalid_argument("The export folder is missing");
    auto canceled = [this] { return state_->cancel_requested.load(); };
    auto combine = [&](const TriangleMesh& x, const TriangleMesh& y, const char* op) {
        return combine_solids(x, y, op, canceled);
    };
    json fallbacks = json::array();
    // One object's parts in its own frame (desktop's mesh_to_export_fff_no_boolean
    // or combine_mesh_fff), then at each copy.
    auto object_mesh = [&](const ModelObject& object) {
        TriangleMesh mesh;
        std::vector<TriangleMesh> parts, holes;
        for (const auto* volume : object.volumes) {
            if (!volume->is_model_part() && volume->type() != ModelVolumeType::NEGATIVE_VOLUME) continue;
            TriangleMesh part(volume->mesh());
            part.transform(volume->get_matrix(), true);
            (volume->is_model_part() ? parts : holes).push_back(std::move(part));
        }
        for (const auto& part : parts) mesh.merge(part);
        if (boolean && !holes.empty() && !parts.empty()) {
            TriangleMesh solid;
            try {
                solid = parts.front();
                for (std::size_t i = 1; i < parts.size(); ++i) solid = combine(solid, parts[i], "UNION");
                for (const auto& hole : holes) solid = combine(solid, hole, "A_NOT_B");
            } catch (const CanceledException&) { throw; } catch (...) { solid = TriangleMesh(); }
            if (solid.facets_count() > 0) mesh = std::move(solid);
            else fallbacks.push_back(object.name);
        }
        TriangleMesh all;
        for (const auto* instance : object.instances) {
            TriangleMesh copy = mesh;
            copy.transform(instance->get_matrix(), true);
            all.merge(copy);
        }
        return all;
    };
    json files = json::array();
    std::size_t triangles = 0;
    if (!separate) {
        TriangleMesh mesh;
        for (const auto* object : d.model->objects) mesh.merge(object_mesh(*object));
        if (mesh.facets_count() == 0) throw std::runtime_error("The objects have no solid parts to export");
        if (!stl_written(path, mesh)) throw std::runtime_error("Couldn't write the STL file");
        files.push_back(target.filename().string());
        triangles = mesh.facets_count();
    } else {
        std::set<std::string> used;
        for (const auto* object : d.model->objects) {
            TriangleMesh mesh = object_mesh(*object);
            if (mesh.facets_count() == 0) continue;
            mesh.translate(-object->origin_translation.cast<float>());
            // The object's name without its model file's extension, made safe as a file name.
            std::string name = object->name;
            const auto dot = name.find_last_of('.');
            if (dot != std::string::npos) {
                std::string ext = name.substr(dot);
                std::transform(ext.begin(), ext.end(), ext.begin(), [](unsigned char c) { return char(std::tolower(c)); });
                if (ext == ".stl" || ext == ".obj" || ext == ".3mf" || ext == ".step" || ext == ".stp" || ext == ".amf") name.erase(dot);
            }
            for (char& c : name) if (std::string("/\\:*?\"<>|").find(c) != std::string::npos || (unsigned char)c < 32) c = '_';
            if (name.empty()) name = "Object";
            std::string file = name + ".stl";
            for (int n = 1; used.count(file) || fs::exists(target / file); ++n) file = name + "(" + std::to_string(n) + ").stl";
            used.insert(file);
            if (!stl_written((target / file).string(), mesh)) throw std::runtime_error("Couldn't write " + file);
            files.push_back(file);
            triangles += mesh.facets_count();
        }
        if (files.empty()) throw std::runtime_error("The objects have no solid parts to export");
    }
    return json{{"files", files}, {"triangles", triangles}, {"fallbacks", fallbacks}}.dump();
}

bool DocumentSession::invalidate_cut(const std::string& oid) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto index = find_object(*d.model, oid);
    const auto* source = d.model->objects[index];
    if (!source->is_cut() && source->cut_connectors.empty()) throw std::invalid_argument("This object isn't linked to a cut");
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    // ObjectList::invalidate_cut_info_for_object: every object with this cut id.
    const CutObjectBase cut_id = staged_model->objects[index]->cut_id;
    for (auto* object : staged_model->objects)
        if (object->cut_id.is_equal(cut_id) || object == staged_model->objects[index]) object->invalidate_cut();
    // Connectors placed for a cut not made yet go too (desktop's Delete all connectors).
    staged_model->objects[index]->cut_connectors.clear();
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return true;
}

std::string DocumentSession::convert_units(const std::string& oid, const std::string& type) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const ConversionType conversion = type == "from_inch" ? ConversionType::CONV_FROM_INCH : type == "to_inch" ? ConversionType::CONV_TO_INCH
                                    : type == "from_meter" ? ConversionType::CONV_FROM_METER : type == "to_meter" ? ConversionType::CONV_TO_METER
                                    : throw std::invalid_argument("Choose from_inch, to_inch, from_meter or to_meter");
    const auto index = find_object(*d.model, oid);
    const auto* source = d.model->objects[index];
    require_structurally_editable(*d.model, *source, "Unit conversion");
    require_unlocked_plates(d, index, "converting units");
    // Desktop's menu rules (append_menu_items_convert_unit): convert only parts
    // not converted yet, restore only when every part was converted; and never
    // mix inches with meters.
    for (const auto* volume : source->volumes) {
        const bool inch = volume->source.is_converted_from_inches, meter = volume->source.is_converted_from_meters;
        if ((conversion == ConversionType::CONV_FROM_INCH && (inch || meter)) || (conversion == ConversionType::CONV_FROM_METER && (meter || inch)))
            throw std::runtime_error(inch ? "\"" + source->name + "\" is already converted from inches; restore it first"
                                          : "\"" + source->name + "\" is already converted from meters; restore it first");
        if ((conversion == ConversionType::CONV_TO_INCH && !inch) || (conversion == ConversionType::CONV_TO_METER && !meter))
            throw std::runtime_error(std::string("\"") + source->name + "\" wasn't converted from " +
                                     (conversion == ConversionType::CONV_TO_INCH ? "inches" : "meters"));
    }
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    auto* old = staged_model->objects[index];
    const bool sinking = old->bounding_box().min.z() < SINKING_Z_THRESHOLD;
    // A scratch Model owns the converted copy (ModelObject's destructor is private).
    Model scratch;
    old->convert_units(scratch.objects, conversion, {});
    if (scratch.objects.size() != 1) throw std::runtime_error("Unit conversion made no object");
    // The converted copy takes the old object's place (and its plate slots).
    auto* added = staged_model->add_object(*scratch.objects.front());
    added->config.assign_config(old->config);
    auto& list = staged_model->objects;
    std::rotate(list.begin() + std::ptrdiff_t(index), list.end() - 1, list.end());
    staged_model->delete_object(index + 1);
    added->invalidate_bounding_box();
    if (!sinking) added->ensure_on_bed();
    const auto box = added->bounding_box();
    if (!box.min.allFinite() || !box.max.allFinite()) throw std::invalid_argument("The converted object would have non-finite bounds");
    for (auto* plate : staged_plates)
        for (const auto& member : plate->objects_and_instances)
            if (std::size_t(member.first) == index) invalidate_plate_artifacts(*plate);
    validate_model(*staged_model);
    const auto result = json{{"object_id", identifier(added->id())}}.dump();
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return result;
}

std::string DocumentSession::restore_translated_project(const std::string& path, const std::string& journal_json) {
    if (journal_json.size() > 384 * 1024) throw std::invalid_argument("Translation recovery journal is too large");
    const auto journal = json::parse(journal_json);
    if (journal.is_object() && journal.value("schema_version", 0) == 2) {
        if ((journal.size() != 4 && journal.size() != 5) || !journal.contains("base_sha256") || !journal.at("base_sha256").is_string() ||
            !journal.contains("plate_count") || !journal.at("plate_count").is_number_integer() ||
            !journal.contains("objects") || !journal.at("objects").is_array() || journal.at("objects").empty() ||
            journal.at("objects").size() > 4096)
            throw std::invalid_argument("Affine recovery journal is invalid");
        if (journal.size() == 5 && !journal.contains("settings"))
            throw std::invalid_argument("Affine recovery journal has an unknown field");
        if (journal.contains("settings")) {
            const auto& settings = journal.at("settings");
            if (!settings.is_object() || settings.size() != 1 || !settings.contains("layer_height") ||
                !settings.at("layer_height").is_string() || settings.at("layer_height").get<std::string>().size() > 128)
                throw std::invalid_argument("Affine recovery settings are invalid");
        }
        const auto hash = journal.at("base_sha256").get<std::string>();
        const auto count = journal.at("plate_count").get<long long>();
        if (hash.size() != 64 || hash.find_first_not_of("0123456789abcdef") != std::string::npos ||
            count < 1 || count > plates::max_count)
            throw std::invalid_argument("Affine recovery checkpoint is invalid");
        struct AffineMove { std::string name; std::size_t volumes; Transform3d delta; int plate; };
        std::vector<AffineMove> moves; std::set<std::string> names;
        for (const auto& object : journal.at("objects")) {
            if (!object.is_object() || object.size() != 3 || !object.contains("name") || !object.at("name").is_string() ||
                !object.contains("volume_count") || !object.at("volume_count").is_number_integer() ||
                !object.contains("instances") || !object.at("instances").is_array() || object.at("instances").size() != 1)
                throw std::invalid_argument("Affine recovery object is invalid");
            const auto name = object.at("name").get<std::string>();
            const auto volumes = object.at("volume_count").get<long long>();
            if (name.empty() || name.size() > 2048 || !names.insert(name).second || volumes < 1 || volumes > 4096)
                throw std::invalid_argument("Affine recovery requires unique named objects with bounded parts");
            const auto& instance = object.at("instances").at(0);
            if (!instance.is_object() || instance.size() != 2 || !instance.contains("delta_affine") ||
                !instance.at("delta_affine").is_array() || instance.at("delta_affine").size() != 12 ||
                !instance.contains("plate_index") || !instance.at("plate_index").is_number_integer())
                throw std::invalid_argument("Affine recovery instance is invalid");
            const auto plate = instance.at("plate_index").get<long long>();
            if (plate < -1 || plate >= count) throw std::invalid_argument("Affine recovery plate is invalid");
            Transform3d delta = Transform3d::Identity();
            for (int row = 0; row < 3; ++row) for (int column = 0; column < 4; ++column) {
                const auto& value = instance.at("delta_affine").at(row * 4 + column);
                if (!value.is_number()) throw std::invalid_argument("Affine recovery matrix is invalid");
                const double number = value.get<double>();
                if (!std::isfinite(number) || std::abs(number) > (column == 3 ? 1000000. : 1000.))
                    throw std::invalid_argument("Affine recovery matrix is out of bounds");
                delta.matrix()(row, column) = number;
            }
            const double determinant = delta.linear().determinant();
            if (!std::isfinite(determinant) || std::abs(determinant) < 1e-12)
                throw std::invalid_argument("Affine recovery matrix is singular");
            moves.push_back({name, static_cast<std::size_t>(volumes), delta, static_cast<int>(plate)});
        }
        DocumentSession staged; std::uint64_t expected_revision;
        {
            std::lock_guard<std::mutex> lock(core_mutex);
            expected_revision = state_->revision.load();
            staged.state_->resources = state_->resources; staged.state_->work = state_->work;
            // Import must use the same user-preset catalog as the live session.
            // The parent owns it for this staged restore's entire lifetime.
            staged.state_->shared_catalog = &state_->catalog();
        }
        const auto check_cancel = [this] { if (state_->cancel_requested.load()) throw CanceledException(); };
        if (!fs::is_regular_file(fs::symlink_status(path)) || fs::file_size(path) > 512ULL * 1024 * 1024 ||
            PrintPackage::detail::hash_file(path, check_cancel) != hash)
            throw std::runtime_error("Affine recovery base is missing or has changed");
        staged.import_file(path, true, {}, {}, false);
        if (PrintPackage::detail::hash_file(path, check_cancel) != hash)
            throw std::runtime_error("Affine recovery base changed during loading");
        // The only supported setting is independent of plate layout. Validate
        // and apply it on the staged document before replaying instance poses.
        if (journal.contains("settings")) {
            check_cancel();
            staged.set_config_json(journal.at("settings").dump());
        }
        json bases = json::array();
        {
            std::lock_guard<std::mutex> lock(core_mutex);
            auto& d = *staged.state_->document;
            if (!d.project_loaded || d.plates.size() != static_cast<std::size_t>(count) || d.model->objects.size() != moves.size())
                throw std::runtime_error("Affine recovery checkpoint does not match the project");
            std::map<std::string, std::size_t> by_name;
            for (std::size_t i = 0; i < d.model->objects.size(); ++i) {
                const auto* object = d.model->objects[i];
                if (object->name.empty() || object->name.size() > 2048 || object->instances.size() != 1 ||
                    !by_name.emplace(object->name, i).second)
                    throw std::runtime_error("Affine recovery requires unique names and one instance per object");
                json values = json::array(); const auto base = object->instances[0]->get_matrix().matrix();
                for (int r = 0; r < 3; ++r) for (int c = 0; c < 4; ++c) values.push_back(base(r, c));
                bases.push_back(json::array({values}));
            }
            std::set<std::pair<int,int>> members;
            for (std::size_t p = 0; p < d.plates.size(); ++p) {
                if (!d.plates[p] || d.plates[p]->plate_index != static_cast<int>(p)) throw std::runtime_error("Affine recovery plate identities are invalid");
                for (const auto& member : d.plates[p]->objects_and_instances)
                    if (member.first < 0 || static_cast<std::size_t>(member.first) >= moves.size() || member.second != 0 || !members.insert(member).second)
                        throw std::runtime_error("Affine recovery plate membership is invalid");
            }
            for (const auto& move : moves) {
                check_cancel();
                const auto found = by_name.find(move.name);
                if (found == by_name.end()) throw std::runtime_error("Affine recovery object is missing");
                auto* object = d.model->objects[found->second];
                if (object->volumes.size() != move.volumes) throw std::runtime_error("Affine recovery parts do not match");
                auto* instance = object->instances[0];
                const Transform3d target = move.delta * instance->get_matrix();
                if (!target.matrix().allFinite() || std::abs(target.linear().determinant()) < 1e-12)
                    throw std::invalid_argument("Affine recovery result is invalid");
                instance->set_transformation(Geometry::Transformation(target));
                if (!instance->get_matrix().matrix().isApprox(target.matrix(), 1e-8))
                    throw std::invalid_argument("Affine recovery result cannot be represented without shear");
                object->invalidate_bounding_box();
                const auto box = object->instance_bounding_box(0);
                if (!box.defined || !box.min.allFinite() || !box.max.allFinite() ||
                    box.min.cwiseAbs().maxCoeff() > 1000000. || box.max.cwiseAbs().maxCoeff() > 1000000.)
                    throw std::invalid_argument("Affine recovery bounds are invalid");
            }
            for (auto* plate : d.plates) { plate->objects_and_instances.clear(); invalidate_plate_artifacts(*plate); }
            for (const auto& move : moves) if (move.plate >= 0)
                d.plates[static_cast<std::size_t>(move.plate)]->objects_and_instances.emplace_back(static_cast<int>(by_name.at(move.name)), 0);
            validate_model(*d.model);
        }
        check_cancel();
        {
            std::lock_guard<std::mutex> lock(core_mutex);
            if (state_->revision.load() != expected_revision) throw std::runtime_error("The project changed during affine recovery");
            check_cancel();
            state_->paint.reset(); state_->replace_document(std::move(staged.state_->document));
            state_->undo.clear(); state_->redo.clear(); state_->changed(); state_->saved_token = state_->token;
        }
        return bases.dump();
    }
    if (!journal.is_object() || journal.size() != 3 || journal.value("schema_version", 0) != 1 ||
        !journal.contains("base_sha256") || !journal.at("base_sha256").is_string() ||
        !journal.contains("objects") || !journal.at("objects").is_array() || journal.at("objects").empty() ||
        journal.at("objects").size() > 4096)
        throw std::invalid_argument("Translation recovery journal is invalid");
    const auto expected_hash = journal.at("base_sha256").get<std::string>();
    if (expected_hash.size() != 64 || expected_hash.find_first_not_of("0123456789abcdef") != std::string::npos)
        throw std::invalid_argument("Translation recovery hash is invalid");
    struct Move { std::string name; std::size_t volumes; std::array<double, 3> delta; };
    std::vector<Move> moves; std::set<std::string> names;
    for (const auto& object : journal.at("objects")) {
        if (!object.is_object() || object.size() != 3 || !object.contains("name") || !object.at("name").is_string() ||
            !object.contains("volume_count") || !object.at("volume_count").is_number_integer() ||
            !object.contains("instances") || !object.at("instances").is_array() || object.at("instances").size() != 1)
            throw std::invalid_argument("Translation recovery object is invalid");
        const auto name = object.at("name").get<std::string>();
        const auto count = object.at("volume_count").get<long long>();
        if (name.empty() || name.size() > 2048 || !names.insert(name).second || count < 1 || count > 4096)
            throw std::invalid_argument("Translation recovery requires unique named objects with bounded parts");
        const auto& instance = object.at("instances").at(0);
        if (!instance.is_object() || instance.size() != 1 || !instance.contains("delta_mm") ||
            !instance.at("delta_mm").is_array() || instance.at("delta_mm").size() != 3)
            throw std::invalid_argument("Translation recovery instance is invalid");
        std::array<double, 3> delta{};
        for (int axis = 0; axis < 3; ++axis) {
            if (!instance.at("delta_mm").at(axis).is_number()) throw std::invalid_argument("Translation delta is invalid");
            delta[axis] = instance.at("delta_mm").at(axis).get<double>();
            if (!std::isfinite(delta[axis]) || std::abs(delta[axis]) > 1000000.) throw std::invalid_argument("Translation delta is out of bounds");
        }
        moves.push_back({name, static_cast<std::size_t>(count), delta});
    }
    DocumentSession staged;
    std::uint64_t expected_revision;
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        expected_revision = state_->revision.load();
        staged.state_->resources = state_->resources; staged.state_->work = state_->work;
        staged.state_->shared_catalog = &state_->catalog();
    }
    const auto check_cancel = [this] { if (state_->cancel_requested.load()) throw CanceledException(); };
    if (!fs::is_regular_file(fs::symlink_status(path)) || fs::file_size(path) > 512ULL * 1024 * 1024 ||
        PrintPackage::detail::hash_file(path, check_cancel) != expected_hash)
        throw std::runtime_error("Translation recovery base is missing or has changed");
    staged.import_file(path, true, {}, {}, false);
    if (PrintPackage::detail::hash_file(path, check_cancel) != expected_hash)
        throw std::runtime_error("Translation recovery base changed during loading");
    struct Target { std::string oid, iid; std::array<double, 3> position, rotation, scale; };
    std::vector<Target> targets; json offsets = json::array();
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        const auto& d = *staged.state_->document;
        if (!d.project_loaded || d.plates.size() != 1 || d.model->objects.size() != moves.size())
            throw std::runtime_error("Translation recovery requires a single-plate Studio checkpoint with matching objects");
        std::map<std::string, const ModelObject*> by_name;
        for (const auto* object : d.model->objects) {
            if (object->name.empty() || object->name.size() > 2048 || object->instances.size() != 1 ||
                !by_name.emplace(object->name, object).second)
                throw std::runtime_error("Translation recovery requires unique names and one instance per object");
            offsets.push_back(json::array({xyz(object->instances[0]->get_offset())}));
        }
        for (const auto& move : moves) {
            auto found = by_name.find(move.name);
            if (found == by_name.end() || found->second->volumes.size() != move.volumes)
                throw std::runtime_error("Translation recovery objects do not match the checkpoint");
            const auto* object = found->second; const auto* instance = object->instances[0];
            const Vec3d base = instance->get_offset();
            const Vec3d rotation = instance->get_rotation() * degrees;
            const Vec3d scale = instance->get_scaling_factor();
            Target target{identifier(object->id()), identifier(instance->id()), {}, {}, {}};
            for (int axis = 0; axis < 3; ++axis) {
                target.position[axis] = base[axis] + move.delta[axis];
                target.rotation[axis] = rotation[axis]; target.scale[axis] = scale[axis];
                if (!std::isfinite(target.position[axis]) || std::abs(target.position[axis]) > 1000000.)
                    throw std::invalid_argument("Translation recovery position is out of bounds");
            }
            targets.push_back(target);
        }
    }
    for (std::size_t i = 0; i < targets.size(); ++i) {
        check_cancel();
        if (moves[i].delta != std::array<double, 3>{0., 0., 0.})
            staged.transform(targets[i].oid, targets[i].iid, targets[i].position, targets[i].rotation, targets[i].scale);
    }
    check_cancel();
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        if (state_->revision.load() != expected_revision) throw std::runtime_error("The project changed during translation recovery");
        check_cancel();
        state_->paint.reset(); state_->replace_document(std::move(staged.state_->document));
        state_->undo.clear(); state_->redo.clear(); state_->changed(); state_->saved_token = state_->token;
    }
    return offsets.dump();
}

void DocumentSession::restore_empty_project(const std::string& path, const std::string& setup_json) {
    // Work in a separate document so every fallible import/configuration step
    // completes before replacing the live document and its undo history.
    DocumentSession staged;
    std::uint64_t expected_revision;
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        expected_revision = state_->revision.load();
        staged.state_->resources = state_->resources;
        staged.state_->work = state_->work;
    }
    staged.import_file(path, true, {}, {}, false);
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        if (!staged.state_->document->project_loaded)
            throw std::runtime_error("The empty project's base is not a Studio project");
    }
    staged.new_project();
    if (!setup_json.empty()) {
        if (setup_json.size() > 384 * 1024) throw std::invalid_argument("Empty project setup is too large");
        const auto setup = json::parse(setup_json);
        if (!setup.is_object() || setup.value("schema_version", 0) != 1 ||
            !setup.contains("config") || !setup.at("config").is_object() ||
            !setup.contains("selection") || !setup.at("selection").is_object())
            throw std::invalid_argument("Empty project setup is invalid");
        const auto& wanted = setup.at("config");
        for (auto it = wanted.begin(); it != wanted.end(); ++it)
            if (!it.value().is_string()) throw std::invalid_argument("Empty project settings must be serialized strings");
        static const std::set<std::string> structural = {"printer_technology", "printer_settings_id", "printer_model", "printer_variant",
            "print_settings_id", "filament_settings_id", "filament_ids", "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "filament_self_index",
            "nozzle_diameter", "nozzle_volume_type", "default_nozzle_volume_type", "extruder_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new",
            "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant", "filament_extruder_variant"};
        auto current = json::parse(staged.config_json());
        bool different = false;
        for (const auto& key : structural)
            if (wanted.value(key, json()) != current.value(key, json())) { different = true; break; }
        // Validate the complete selection even when its structural values match
        // the archive; invalid metadata must not be accepted silently.
        EffectiveProfile profile = [&] {
            std::lock_guard<std::mutex> lock(core_mutex);
            auto& catalog = staged.state_->catalog();
            const auto user_presets = fs::path(staged.state_->work).parent_path() / "Presets";
            if (fs::is_directory(user_presets)) catalog.load_user_presets(user_presets.string());
            return catalog.compose(setup.at("selection"));
        }();
        // The saved selection is what the owner saw for the active plate. Since
        // routing can be kept on a plate, it may differ from the project-wide
        // values in the saved configuration; an empty project has only the one
        // new plate, so the selection's routing becomes the project's.
        {
            const auto composed = options(profile.config);
            for (const auto& key : routing_keys)
                if (composed.value(key, json()) != current.value(key, json())) { different = true; break; }
        }
        if (different) {
            staged.apply_config(profile.config, profile.metadata.dump());
            current = json::parse(staged.config_json());
        }
        // Export intentionally omits host credentials. Reconstitute only missing,
        // explicitly saved empty defaults; never import a host or secret here.
        {
            std::lock_guard<std::mutex> lock(core_mutex);
            auto& config = staged.state_->document->config;
            for (const auto* key : host_credential_keys) {
                if (!wanted.contains(key)) continue;
                if (config.has(key)) continue;
                const auto* definition = config.def()->get(key);
                const auto* default_option = definition ? definition->get_default_value<ConfigOption>() : nullptr;
                if (wanted.at(key) != "" || !definition || definition->type != coString ||
                    !default_option || default_option->serialize() != "")
                    throw std::runtime_error("The empty project's host configuration is unsupported");
                config.set_key_value(key, default_option->clone());
            }
        }
        current = json::parse(staged.config_json());
        json overrides = json::object();
        for (auto it = wanted.begin(); it != wanted.end(); ++it)
            if (!structural.count(it.key()) && current.value(it.key(), json()) != it.value()) overrides[it.key()] = it.value();
        if (!overrides.empty()) staged.set_config_json(overrides.dump());
        current = json::parse(staged.config_json());
        // Compared as the app is shown them: a setup saved by an earlier build
        // lists the empty host fields and the compatibility copy, a current one
        // does not, and both describe the same configuration.
        auto have = presented(current), want = presented(wanted);
        // Routing was taken from the validated selection above, not from these rows.
        for (const auto& key : routing_keys) { have.erase(key); want.erase(key); }
        if (have != want) {
            // Name the first settings that disagree, so the failure can be acted on.
            std::string keys; int listed = 0;
            for (auto it = want.begin(); it != want.end() && listed < 6; ++it)
                if (!have.contains(it.key()) || have.at(it.key()) != it.value()) { keys += (listed++ ? ", " : "") + it.key(); }
            for (auto it = have.begin(); it != have.end() && listed < 6; ++it)
                if (!want.contains(it.key())) { keys += (listed++ ? ", " : "") + it.key() + " (not saved)"; }
            throw std::runtime_error("The empty project's complete configuration could not be restored (" + keys + ")");
        }
    }
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        if (state_->revision.load() != expected_revision) throw std::runtime_error("The project changed during empty project restore");
        if (state_->cancel_requested.load()) throw CanceledException();
        state_->paint.reset();
        state_->replace_document(std::move(staged.state_->document));
        state_->undo.clear(); state_->redo.clear(); state_->changed(); state_->saved_token = state_->token;
    }
}

std::string DocumentSession::new_project() {
    {
        std::lock_guard<std::mutex> lock(core_mutex);
        // Desktop's File › New Project: an empty plate with the presets in use.
        auto incoming = std::make_unique<Document>();
        incoming->config = state_->document->config;
        incoming->provenance = state_->document->provenance;
        reset_single_plate(*incoming);
        incoming->source.clear();
        state_->paint.reset();
        state_->replace_document(std::move(incoming));
        state_->undo.clear(); state_->redo.clear(); state_->changed();
        state_->saved_token = state_->token;
    }
    return snapshot_json(false);
}

std::string DocumentSession::copy_objects(const std::vector<std::string>& object_ids) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto& d = *state_->document;
    if (object_ids.empty()) throw std::invalid_argument("Choose the objects to copy");
    auto clipboard = std::make_unique<Model>();
    json footprints = json::array();
    std::set<std::size_t> seen;
    for (const auto& id : object_ids) {
        const auto index = find_object(*d.model, id);
        if (!seen.insert(index).second) continue;
        const auto* source = d.model->objects[index];
        if (source->instances.empty()) throw std::runtime_error("\"" + source->name + "\" has no copy to take");
        require_structurally_editable(*d.model, *source, "Copy");
        require_unlinked_assembly_parts(*source, "Copy");
        auto* copy = clipboard->add_object(*source);
        copy->config.assign_config(source->config);
        for (std::size_t i = copy->instances.size(); i-- > 1;) copy->delete_instance(i);
        const auto box = source->instance_bounding_box(0);
        footprints.push_back({box.size().x(), box.size().y()});
    }
    state_->clipboard = std::move(clipboard);
    return json{{"count", state_->clipboard->objects.size()}, {"footprints", footprints}}.dump();
}

std::string DocumentSession::paste_objects(const std::vector<std::array<double, 2>>& centers) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    if (!state_->clipboard || state_->clipboard->objects.empty()) throw std::runtime_error("Copy an object first");
    const auto& clip = *state_->clipboard;
    if (centers.size() != clip.objects.size()) throw std::invalid_argument("Give a place for each copied object");
    for (const auto& center : centers)
        if (!std::isfinite(center[0]) || !std::isfinite(center[1])) throw std::invalid_argument("A pasted object needs a finite place");
    if (!d.model->materials.empty())
        throw std::runtime_error("Paste is not available for legacy material records; this project needs desktop Studio for faithful editing");
    require_plate_membership(d, "Paste");
    const std::size_t filaments = std::max<std::size_t>(1, filament_count(d.config));
    // Desktop's normalize_pasted_object_filament_config: a filament the project
    // doesn't have goes back to the default.
    auto normalize = [&](auto& config) {
        for (const char* key : {"support_filament", "support_interface_filament", "wall_filament", "sparse_infill_filament", "solid_infill_filament"})
            if (config.has(key) && config.opt_int(key) > int(filaments)) config.erase(key);
        if (config.has("extruder") && config.opt_int("extruder") > int(filaments)) config.erase("extruder");
    };
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    OwnedPlates staged_plates(d.plates);
    ensure_plate(staged_plates, *staged_model);
    auto* plate = staged_plates[std::min(active_index(d), staged_plates.size() - 1)];
    if (plate->locked) throw std::runtime_error("The plate is locked; unlock it before pasting");
    json pasted_ids = json::array();
    for (std::size_t k = 0; k < clip.objects.size(); ++k) {
        const auto* source = clip.objects[k];
        auto* pasted = staged_model->add_object(*source);
        pasted->config.assign_config(source->config);
        for (auto* volume : pasted->volumes) if (volume->is_model_part()) volume->ensure_part_guid(true);
        if (!pasted->config.has("extruder") || pasted->config.opt_int("extruder") < 1 || pasted->config.opt_int("extruder") > int(filaments))
            pasted->config.set_key_value("extruder", new ConfigOptionInt(1));
        normalize(pasted->config);
        for (auto* volume : pasted->volumes) normalize(volume->config);
        for (auto& range : pasted->layer_config_ranges) normalize(range.second);
        auto* instance = pasted->instances.front();
        instance->loaded_id = 0;
        instance->use_loaded_id_for_label = false;
        const auto box = pasted->instance_bounding_box(0);
        instance->set_offset(instance->get_offset() + Vec3d(centers[k][0] - box.center().x(), centers[k][1] - box.center().y(), 0));
        pasted->invalidate_bounding_box();
        if (!pasted->bounding_box().min.allFinite() || !pasted->bounding_box().max.allFinite())
            throw std::invalid_argument("The pasted object would have non-finite bounds");
        plate->objects_and_instances.emplace_back(int(staged_model->objects.size() - 1), 0);
        pasted_ids.push_back({{"object_id", identifier(pasted->id())}, {"instance_id", identifier(instance->id())}});
    }
    invalidate_plate_artifacts(*plate);
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged_plates);
    state_->changed();
    return json{{"pasted", pasted_ids}}.dump();
}

std::string DocumentSession::layer_range(const std::string& oid, const std::string& action, const std::array<double, 2>& range,
                                         const std::array<double, 2>& to) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_unlocked_plates(d, object_index, "changing height ranges");
    auto& ranges = object->layer_config_ranges;
    auto existing = [&](const std::array<double, 2>& value) {
        const auto found = ranges.find({value[0], value[1]});
        if (found == ranges.end()) throw std::invalid_argument("That height range is gone");
        return found;
    };
    if (action == "add") {
        // Desktop (ObjectList): the first range is 0-2 mm, later ones follow the last.
        const t_layer_height_range next = ranges.empty() ? t_layer_height_range{0., 2.}
            : t_layer_height_range{ranges.rbegin()->first.second, ranges.rbegin()->first.second + 2.};
        DynamicPrintConfig config;
        const double layer_height = object->config.has("layer_height") ? object->config.opt_float("layer_height")
                                                                       : d.config.opt_float("layer_height");
        config.set_key_value("layer_height", new ConfigOptionFloat(layer_height));
        config.set_key_value("extruder", new ConfigOptionInt(0));
        state_->checkpoint();
        ranges[next].assign_config(config);
    } else if (action == "delete") {
        const auto found = existing(range);
        state_->checkpoint();
        ranges.erase(found);
    } else if (action == "edit") {
        const auto found = existing(range);
        if (!std::isfinite(to[0]) || !std::isfinite(to[1]) || to[0] < 0 || to[1] - to[0] < 0.01 || to[1] > 10000)
            throw std::invalid_argument("A height range needs a start below its end, from 0 mm");
        for (const auto& [other, config] : ranges)
            if (other != found->first && to[0] < other.second - 1e-9 && other.first < to[1] - 1e-9)
                throw std::invalid_argument("Height ranges can't overlap");
        const DynamicPrintConfig config = found->second.get();
        state_->checkpoint();
        ranges.erase(found);
        ranges[{to[0], to[1]}].assign_config(config);
    } else {
        throw std::invalid_argument("Add, edit or delete a height range");
    }
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    json out = json::array();
    for (const auto& [value, config] : ranges) out.push_back({value.first, value.second});
    return out.dump();
}

std::string DocumentSession::mesh_boolean(const std::string& oid, const std::string& a, const std::string& b, const std::string& operation) {
    std::lock_guard<std::mutex> lock(core_mutex);
    std::string op;
    if (operation == "union") op = "UNION";
    else if (operation == "difference") op = "A_NOT_B";
    else if (operation == "intersection") op = "INTERSECTION";
    else throw std::invalid_argument("Unite, subtract or intersect");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Mesh boolean");
    require_unlocked_plates(d, object_index, "combining parts");
    const auto ai = find_volume(*object, a), bi = find_volume(*object, b);
    if (ai == bi) throw std::invalid_argument("Choose two different parts");
    const auto* first = object->volumes[ai];
    const auto* second = object->volumes[bi];
    if (!first->is_model_part()) throw std::invalid_argument("Start from a solid part");
    if (!second->is_model_part() && second->type() != ModelVolumeType::NEGATIVE_VOLUME)
        throw std::invalid_argument("Combine with a solid part or a negative part");
    // Both in the object's coordinates, as the gizmo combines them.
    TriangleMesh mesh_a(first->mesh()), mesh_b(second->mesh());
    mesh_a.transform(first->get_matrix(), true);
    mesh_b.transform(second->get_matrix(), true);
    auto result = combine_solids(mesh_a, mesh_b, op, [this] { return state_->cancel_requested.load(); });
    if (result.facets_count() == 0) throw std::runtime_error("Nothing is left after that. The parts may not overlap.");
    state_->checkpoint();
    auto* made = object->add_volume(std::move(result), first->type());
    made->name = first->name;
    made->config.assign_config(first->config.get());
    made->ensure_part_guid();
    // The inputs go, the later one first so the earlier index still holds.
    for (const auto index : {std::max(ai, bi), std::min(ai, bi)}) object->delete_volume(index);
    // Upstream renumbers a part left alone, so read its id afterwards.
    const auto made_id = identifier(made->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"volume_id", made_id}}.dump();
}

namespace {
// Text and SVG: where embossed geometry goes on an instance. Raised geometry
// sinks a little into the surface so it fuses; engraved geometry and
// modifiers sit inside, reaching just past the surface.
Vec3d emboss_target(const ModelObject& object, std::size_t instance_index, bool raised, double depth_mm, const std::string& placement) {
    const BoundingBoxf3 box = object.instance_bounding_box(instance_index);
    const double into = raised ? -(0.5 * depth_mm - std::min(0.2, 0.25 * depth_mm)) : 0.5 * depth_mm - 0.05;
    const Vec3d center = box.center();
    return placement == "top" ? Vec3d(center.x(), center.y(), box.max.z() - into) : Vec3d(center.x(), box.min.y() + into, center.z());
}
} // namespace

namespace {
// The letters in the text's own frame (desktop's EmbossJob): the font's
// outlines extruded along +Z, centred, turned about Z by `rotation_deg`, then
// pushed so raised letters sink a little into the surface and engraved ones
// reach just past it (the surface is z = 0).
TriangleMesh text_mesh(const std::string& text, const std::string& font_path, double size_mm, double depth_mm, bool raised,
                       double rotation_deg, double char_gap_mm, const std::function<bool()>& canceled) {
    auto bytes = std::make_unique<std::vector<unsigned char>>();
    {
        std::ifstream file(font_path, std::ios::binary);
        if (!file) throw std::runtime_error("The font couldn't be read");
        bytes->assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
    }
    if (bytes->size() < 12 || bytes->size() > 64u * 1024 * 1024) throw std::runtime_error("The font couldn't be read");
    auto font = Emboss::create_font_file(std::move(bytes));
    if (!font) throw std::runtime_error("This font can't be used for text");
    Emboss::FontFileWithCache cache(std::move(font));
    FontProp prop;
    prop.size_in_mm = float(size_mm);
    const double scale = Emboss::get_text_shape_scale(prop, *cache.font_file);
    // Desktop's Char gap is in font points.
    if (std::abs(char_gap_mm) > 1e-6) prop.char_gap = int(std::lround(char_gap_mm / scale));
    EmbossShape shape;
    const HealedExPolygons healed = Emboss::text2shapes(shape, cache, text.c_str(), prop, scale, canceled);
    if (canceled()) throw CanceledException();
    if (healed.expolygons.empty()) throw std::runtime_error("This font has no letters for that text");
    Transform3d scaling = Transform3d::Identity();
    scaling.scale(scale);
    Emboss::ProjectTransform projection(std::make_unique<Emboss::ProjectZ>(depth_mm / scale), scaling);
    TriangleMesh mesh(Emboss::polygons2model(healed.expolygons, projection));
    if (mesh.facets_count() == 0) throw std::runtime_error("This font has no letters for that text");
    if (std::abs(rotation_deg) > 1e-9) mesh.transform(Geometry::rotation_transform(Vec3d(0, 0, rotation_deg * PI / 180)), true);
    mesh.translate(0.f, 0.f, float(raised ? -std::min(0.2, 0.25 * depth_mm) : 0.05 - depth_mm));
    return mesh;
}

void check_text(const std::string& text, double size_mm, double depth_mm, const DocumentSession::TextOptions& options) {
    if (text.empty() || text.size() > 400) throw std::invalid_argument("Type 1 to 100 characters");
    if (!std::isfinite(size_mm) || size_mm < 1 || size_mm > 300) throw std::invalid_argument("Text size must be 1 to 300 mm");
    if (!std::isfinite(depth_mm) || depth_mm < 0.1 || depth_mm > 50) throw std::invalid_argument("Text depth must be 0.1 to 50 mm");
    if (!std::isfinite(options.rotation_deg) || std::abs(options.rotation_deg) > 360) throw std::invalid_argument("Text rotation must be -360 to 360°");
    if (!std::isfinite(options.char_gap_mm) || std::abs(options.char_gap_mm) > 50) throw std::invalid_argument("Letter spacing must be -50 to 50 mm");
}

// Desktop's TextInfo, so the letters stay editable here and on desktop.
void store_text_info(ModelVolume& volume, const std::string& text, const std::string& font_path, double size_mm, double depth_mm,
                     const DocumentSession::TextOptions& options, bool surface) {
    TextInfo info;
    info.m_text = text;
    info.m_font_name = options.font_name.empty() ? fs::path(font_path).stem().string() : options.font_name;
    info.m_font_size = float(size_mm);
    info.m_thickness = float(depth_mm);
    info.m_rotate_angle = float(options.rotation_deg);
    info.m_text_gap = float(options.char_gap_mm);
    info.m_surface_type = surface ? TextInfo::SURFACE : TextInfo::HORIZONAL;
    info.text_configuration.text = text;
    info.text_configuration.style.name = info.m_font_name;
    info.text_configuration.style.prop.size_in_mm = float(size_mm);
    volume.set_text_info(info);
}
} // namespace

std::string DocumentSession::add_text(const std::string& oid, const std::string& iid, const std::string& text,
                                      const std::string& font_path, double size_mm, double depth_mm, const std::string& type,
                                      const std::string& placement, const TextOptions& options) {
    std::lock_guard<std::mutex> lock(core_mutex);
    check_text(text, size_mm, depth_mm, options);
    const bool surface = options.position.has_value();
    if (surface != options.normal.has_value()) throw std::invalid_argument("A surface point needs its position and normal");
    if (!surface && placement != "top" && placement != "front") throw std::invalid_argument("Place text on the top or the front");
    const auto volume_type = volume_type_named(type);
    if (volume_type != ModelVolumeType::MODEL_PART && volume_type != ModelVolumeType::NEGATIVE_VOLUME &&
        volume_type != ModelVolumeType::PARAMETER_MODIFIER)
        throw std::invalid_argument("Text is raised, engraved or a modifier");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    std::size_t instance_index = 0;
    if (!iid.empty()) instance_index = find_instance(*d.model, oid, iid).second;
    require_structurally_editable(*d.model, *object, "Adding text");
    require_unlocked_plates(d, object_index, "adding text");

    const bool raised = volume_type == ModelVolumeType::MODEL_PART;
    TriangleMesh mesh = text_mesh(text, font_path, size_mm, depth_mm, raised, options.rotation_deg, options.char_gap_mm,
                                  [this] { return state_->cancel_requested.load(); });
    // Where the text's own frame sits in the world: on the tapped point facing
    // out (desktop's create_transformation_onto_surface), flat on the top, or
    // standing on the front facing the front.
    const auto& instance = *object->instances[instance_index];
    Transform3d frame = Transform3d::Identity();
    if (surface) {
        Vec3d position(options.position->at(0), options.position->at(1), options.position->at(2));
        Vec3d normal(options.normal->at(0), options.normal->at(1), options.normal->at(2));
        if (!position.allFinite() || !normal.allFinite() || normal.norm() < 1e-9) throw std::invalid_argument("The surface point is not valid");
        frame = Emboss::create_transformation_onto_surface(position, normal.normalized());
    } else {
        const BoundingBoxf3 box = object->instance_bounding_box(instance_index);
        const Vec3d center = box.center();
        if (placement == "top") frame = Geometry::translation_transform(Vec3d(center.x(), center.y(), box.max.z()));
        else frame = Geometry::translation_transform(Vec3d(center.x(), box.min.y(), center.z())) * Geometry::rotation_transform(Vec3d(0.5 * PI, 0, 0));
    }

    state_->checkpoint();
    // Not re-centred: the letters' frame origin is the surface point (edits keep it).
    auto* volume = object->add_volume(std::move(mesh), volume_type, false);
    volume->set_transformation(Geometry::Transformation(instance.get_matrix().inverse() * frame));
    std::string label = "Text " + text.substr(0, 40);
    for (auto& c : label) if (static_cast<unsigned char>(c) < 32 || c == 127) c = ' ';
    volume->name = label;
    int extruder = 0;
    if (raised && object->config.has("extruder")) extruder = object->config.opt_int("extruder");
    volume->config.set_key_value("extruder", new ConfigOptionInt(extruder));
    volume->source.is_from_builtin_objects = true;
    store_text_info(*volume, text, font_path, size_mm, depth_mm, options, surface);
    if (raised) volume->ensure_part_guid(true);
    const auto vid = identifier(volume->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    if (raised) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", vid}}.dump();
}

std::string DocumentSession::edit_text(const std::string& oid, const std::string& vid, const std::string& text,
                                       const std::string& font_path, double size_mm, double depth_mm, const std::string& type,
                                       const TextOptions& options) {
    std::lock_guard<std::mutex> lock(core_mutex);
    check_text(text, size_mm, depth_mm, options);
    const auto volume_type = volume_type_named(type);
    if (volume_type != ModelVolumeType::MODEL_PART && volume_type != ModelVolumeType::NEGATIVE_VOLUME &&
        volume_type != ModelVolumeType::PARAMETER_MODIFIER)
        throw std::invalid_argument("Text is raised, engraved or a modifier");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Editing text");
    require_unlocked_plates(d, object_index, "editing text");
    auto* volume = object->volumes[find_volume(*object, vid)];
    if (volume->get_text_info().m_text.empty()) throw std::invalid_argument("That part isn't text");
    const bool raised = volume_type == ModelVolumeType::MODEL_PART;
    if (!raised && volume->is_model_part() && std::count_if(object->volumes.begin(), object->volumes.end(),
                                                             [](const ModelVolume* v) { return v->is_model_part(); }) == 1)
        throw std::invalid_argument("The object needs a solid part besides the text");
    TriangleMesh mesh = text_mesh(text, font_path, size_mm, depth_mm, raised, options.rotation_deg, options.char_gap_mm,
                                  [this] { return state_->cancel_requested.load(); });
    const bool surface = volume->get_text_info().m_surface_type == TextInfo::SURFACE;
    state_->checkpoint();
    volume->set_mesh(std::move(mesh));
    volume->set_new_unique_id();
    volume->calculate_convex_hull();
    volume->set_type(volume_type);
    std::string label = "Text " + text.substr(0, 40);
    for (auto& c : label) if (static_cast<unsigned char>(c) < 32 || c == 127) c = ' ';
    volume->name = label;
    store_text_info(*volume, text, font_path, size_mm, depth_mm, options, surface);
    if (raised) volume->ensure_part_guid(true);
    const auto new_vid = identifier(volume->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    if (raised) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", new_vid}}.dump();
}

std::string DocumentSession::add_svg(const std::string& oid, const std::string& iid, const std::string& svg_path,
                                     double width_mm, double depth_mm, const std::string& type, const std::string& placement,
                                     const std::string& name, const TextOptions& options) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(width_mm) || width_mm < 1 || width_mm > 300) throw std::invalid_argument("The SVG's width must be 1 to 300 mm");
    if (!std::isfinite(depth_mm) || depth_mm < 0.1 || depth_mm > 50) throw std::invalid_argument("The SVG's depth must be 0.1 to 50 mm");
    if (!std::isfinite(options.rotation_deg) || std::abs(options.rotation_deg) > 360) throw std::invalid_argument("The SVG's rotation must be -360 to 360°");
    const bool surface = options.position.has_value();
    if (surface != options.normal.has_value()) throw std::invalid_argument("A surface point needs its position and normal");
    if (!surface && placement != "top" && placement != "front") throw std::invalid_argument("Place the SVG on the top or the front");
    const auto volume_type = volume_type_named(type);
    if (volume_type != ModelVolumeType::MODEL_PART && volume_type != ModelVolumeType::NEGATIVE_VOLUME &&
        volume_type != ModelVolumeType::PARAMETER_MODIFIER)
        throw std::invalid_argument("An SVG is raised, engraved or a modifier");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    std::size_t instance_index = 0;
    if (!iid.empty()) instance_index = find_instance(*d.model, oid, iid).second;
    require_structurally_editable(*d.model, *object, "Adding an SVG");
    require_unlocked_plates(d, object_index, "adding an SVG");

    // Desktop's SVG gizmo: NanoSVG in millimetres, curves to lines at 0.1 mm.
    SvgDrawing drawing = read_svg_drawing(svg_path);
    const bool raised = volume_type == ModelVolumeType::MODEL_PART;
    double scale = 1;
    TriangleMesh mesh = svg_mesh(drawing.shapes, width_mm, depth_mm, raised, &scale);

    // The drawing's frame, as text's: on a tapped point facing out, flat on the
    // top or standing on the front; turned about its own axis (kept in the
    // frame, so an edit keeps the turn).
    const auto& instance = *object->instances[instance_index];
    Transform3d frame = Transform3d::Identity();
    if (surface) {
        Vec3d position(options.position->at(0), options.position->at(1), options.position->at(2));
        Vec3d normal(options.normal->at(0), options.normal->at(1), options.normal->at(2));
        if (!position.allFinite() || !normal.allFinite() || normal.norm() < 1e-9) throw std::invalid_argument("The surface point is not valid");
        frame = Emboss::create_transformation_onto_surface(position, normal.normalized());
    } else {
        const BoundingBoxf3 box = object->instance_bounding_box(instance_index);
        const Vec3d center = box.center();
        if (placement == "top") frame = Geometry::translation_transform(Vec3d(center.x(), center.y(), box.max.z()));
        else frame = Geometry::translation_transform(Vec3d(center.x(), box.min.y(), center.z())) * Geometry::rotation_transform(Vec3d(0.5 * PI, 0, 0));
    }
    if (std::abs(options.rotation_deg) > 1e-9) frame = frame * Geometry::rotation_transform(Vec3d(0, 0, options.rotation_deg * PI / 180));

    state_->checkpoint();
    auto* volume = object->add_volume(std::move(mesh), volume_type, false);
    volume->set_transformation(Geometry::Transformation(instance.get_matrix().inverse() * frame));
    std::string label = name.empty() ? std::string("SVG") : name.substr(0, 60);
    for (auto& c : label) if (static_cast<unsigned char>(c) < 32 || c == 127) c = ' ';
    volume->name = label;
    // Desktop's EmbossShape: the drawing itself travels with the part (and the 3MF).
    volume->emboss_shape = svg_emboss_shape(std::move(drawing), scale, depth_mm, label);
    int extruder = 0;
    if (raised && object->config.has("extruder")) extruder = object->config.opt_int("extruder");
    volume->config.set_key_value("extruder", new ConfigOptionInt(extruder));
    if (raised) volume->ensure_part_guid(true);
    const auto vid = identifier(volume->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    if (raised) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", vid}}.dump();
}

std::string DocumentSession::edit_svg(const std::string& oid, const std::string& vid, double width_mm, double depth_mm,
                                      const std::string& type) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!std::isfinite(width_mm) || width_mm < 1 || width_mm > 300) throw std::invalid_argument("The SVG's width must be 1 to 300 mm");
    if (!std::isfinite(depth_mm) || depth_mm < 0.1 || depth_mm > 50) throw std::invalid_argument("The SVG's depth must be 0.1 to 50 mm");
    const auto volume_type = volume_type_named(type);
    if (volume_type != ModelVolumeType::MODEL_PART && volume_type != ModelVolumeType::NEGATIVE_VOLUME &&
        volume_type != ModelVolumeType::PARAMETER_MODIFIER)
        throw std::invalid_argument("An SVG is raised, engraved or a modifier");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Editing an SVG");
    require_unlocked_plates(d, object_index, "editing an SVG");
    auto* volume = object->volumes[find_volume(*object, vid)];
    if (!volume->emboss_shape || volume->emboss_shape->final_shape.expolygons.empty()) throw std::invalid_argument("That part isn't an SVG");
    const bool raised = volume_type == ModelVolumeType::MODEL_PART;
    if (!raised && volume->is_model_part() && std::count_if(object->volumes.begin(), object->volumes.end(),
                                                             [](const ModelVolume* v) { return v->is_model_part(); }) == 1)
        throw std::invalid_argument("The object needs a solid part besides the SVG");
    double scale = 1;
    TriangleMesh mesh = svg_mesh(volume->emboss_shape->final_shape.expolygons, width_mm, depth_mm, raised, &scale);
    state_->checkpoint();
    volume->set_mesh(std::move(mesh));
    volume->set_new_unique_id();
    volume->calculate_convex_hull();
    volume->set_type(volume_type);
    volume->emboss_shape->scale = scale;
    volume->emboss_shape->projection.depth = depth_mm;
    if (raised) volume->ensure_part_guid(true);
    const auto new_vid = identifier(volume->id());
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    if (raised) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"object_id", oid}, {"volume_id", new_vid}}.dump();
}

std::string DocumentSession::brim_ears(const std::string& oid, const std::string& action, const std::array<double, 2>& position,
                                       int index, double diameter_mm, double max_angle, double detection_radius) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    if (object->instances.empty()) throw std::runtime_error("The object has no instances");
    require_unlocked_plates(d, object_index, "changing brim ears");
    if (!std::isfinite(diameter_mm) || diameter_mm < 0.5 || diameter_mm > 50) throw std::invalid_argument("An ear's diameter must be 0.5 to 50 mm");
    const float radius = float(diameter_mm / 2);
    const Transform3d inverse = object->instances[0]->get_matrix().inverse();
    auto ear_at = [&](double x, double y) {
        // Desktop places ears just under the plate in world space.
        const Vec3d local = inverse * Vec3d(x, y, -0.0001);
        return BrimPoint(local.cast<float>(), radius);
    };
    // Ears print only with the painted brim (desktop's "brim ears" brim type).
    auto use_ears = [&] {
        const auto* own = object->config.get().option<ConfigOptionEnum<BrimType>>("brim_type");
        const auto* global = d.config.option<ConfigOptionEnum<BrimType>>("brim_type");
        const auto type = own ? own->value : global ? global->value : btAutoBrim;
        if (type != btBrimEars) object->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btBrimEars));
    };
    if (action == "add") {
        if (!std::isfinite(position[0]) || !std::isfinite(position[1])) throw std::invalid_argument("An ear needs a place on the plate");
        state_->checkpoint();
        use_ears();
        object->brim_points.push_back(ear_at(position[0], position[1]));
    } else if (action == "remove") {
        if (index < 0 || std::size_t(index) >= object->brim_points.size()) throw std::invalid_argument("That ear is gone");
        state_->checkpoint();
        object->brim_points.erase(object->brim_points.begin() + index);
    } else if (action == "clear") {
        if (object->brim_points.empty()) throw std::invalid_argument("There are no ears to remove");
        state_->checkpoint();
        object->brim_points.clear();
    } else if (action == "auto") {
        if (!std::isfinite(max_angle) || max_angle < 0 || max_angle > 180) throw std::invalid_argument("Max angle must be 0 to 180°");
        if (!std::isfinite(detection_radius) || detection_radius < 0 || detection_radius > 100) throw std::invalid_argument("Detection radius must be 0 to 100 mm");
        // Desktop's first layer: solid parts minus negative parts, sliced 0.1 mm up.
        MeshSlicingParamsEx params;
        params.mode = MeshSlicingParams::SlicingMode::Regular;
        params.closing_radius = 0.1f;
        params.extra_offset = 0.05f;
        params.resolution = 0.01;
        ExPolygons parts, holes;
        const Transform3d placement = object->instances[0]->get_matrix();
        for (const auto* volume : object->volumes) {
            if (!volume->is_model_part() && volume->type() != ModelVolumeType::NEGATIVE_VOLUME) continue;
            indexed_triangle_set its = volume->mesh().its;
            if (its.indices.empty()) continue;
            MeshSlicingParamsEx each(params);
            each.trafo = placement * volume->get_matrix();
            if (each.trafo.linear().determinant() < 0.) its_flip_triangles(its);
            const ExPolygons layer = slice_mesh_ex(its, std::vector<float>{0.1f}, each).front();
            if (volume->is_model_part()) parts = union_ex(parts, layer); else holes = union_ex(holes, layer);
        }
        const ExPolygons first_layer = diff_ex(parts, holes);
        // Desktop's generate_points: simplify by the detection radius, then the
        // outline's sharp convex corners and the holes' sharp concave ones.
        const double threshold = (180 - max_angle) * PI / 180.0;
        auto corners = [&](Polygon polygon, bool outer) {
            if (detection_radius > 0) {
                Points points = polygon.points;
                points.push_back(points.front());
                points = MultiPoint::_douglas_peucker(points, detection_radius / SCALING_FACTOR);
                if (points.size() > 4) points.erase(points.end() - 1);
                polygon.points = points;
            }
            return outer ? polygon.convex_points(threshold) : polygon.concave_points(threshold);
        };
        std::vector<BrimPoint> added;
        for (const auto& shape : first_layer) {
            for (const auto& p : corners(shape.contour, true)) added.push_back(ear_at(p.x() * SCALING_FACTOR, p.y() * SCALING_FACTOR));
            Polygons inner = shape.holes;
            polygons_reverse(inner);
            for (const auto& hole : inner)
                for (const auto& p : corners(hole, false)) added.push_back(ear_at(p.x() * SCALING_FACTOR, p.y() * SCALING_FACTOR));
        }
        if (added.empty()) throw std::runtime_error("No sharp corners found. Raise Max angle, or tap the plate to add ears.");
        state_->checkpoint();
        use_ears();
        object->brim_points.insert(object->brim_points.end(), added.begin(), added.end());
    } else {
        throw std::invalid_argument("Add, remove, clear or auto-generate brim ears");
    }
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return json{{"ears", object->brim_points.size()}}.dump();
}

int DocumentSession::delete_volumes(const std::string& oid, const std::vector<std::string>& vids) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (vids.empty()) throw std::invalid_argument("Choose a part to delete");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Deleting a part");
    require_unlocked_plates(d, object_index, "deleting a part");
    std::vector<std::size_t> indices;
    for (const auto& vid : vids) indices.push_back(find_volume(*object, vid));
    std::sort(indices.begin(), indices.end());
    indices.erase(std::unique(indices.begin(), indices.end()), indices.end());
    std::size_t parts_left = 0;
    for (std::size_t v = 0; v < object->volumes.size(); ++v)
        if (object->volumes[v]->is_model_part() && !std::binary_search(indices.begin(), indices.end(), v)) ++parts_left;
    if (parts_left == 0) throw std::runtime_error("An object needs at least one part. Delete the object instead.");
    state_->checkpoint();
    for (auto it = indices.rbegin(); it != indices.rend(); ++it) object->delete_volume(*it);
    if (object->volumes.size() == 1) {
        // Desktop folds the last part's settings into the object (GUI_ObjectList.cpp:3072-3091).
        auto* last = object->volumes.front();
        DynamicPrintConfig folded = last->config.get();
        if (folded.has("extruder") && folded.opt_int("extruder") == 0) folded.erase("extruder");
        object->config.apply(folded, true);
        last->config.reset();
    }
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return int(indices.size());
}

bool DocumentSession::set_volume_type(const std::string& oid, const std::vector<std::string>& vids, const std::string& type) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto volume_type = volume_type_named(type);
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Changing a part's type");
    require_unlocked_plates(d, object_index, "changing a part");
    std::vector<ModelVolume*> targets;
    for (const auto& vid : vids) targets.push_back(object->volumes[find_volume(*object, vid)]);
    if (std::all_of(targets.begin(), targets.end(), [&](const ModelVolume* v) { return v->type() == volume_type; })) return false;
    std::size_t parts_left = 0;
    for (const auto* v : object->volumes)
        if (std::find(targets.begin(), targets.end(), v) == targets.end() ? v->is_model_part() : volume_type == ModelVolumeType::MODEL_PART) ++parts_left;
    if (parts_left == 0) throw std::runtime_error("An object needs at least one part.");
    state_->checkpoint();
    for (auto* v : targets) v->set_type(volume_type);
    object->sort_volumes(true);
    object->invalidate_bounding_box();
    object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return true;
}

void DocumentSession::transform_volume(const std::string& oid, const std::string& vid, const std::array<double, 3>& offset,
                                       const std::array<double, 3>& rotation_degrees, const std::array<double, 3>& scale) {
    std::lock_guard<std::mutex> lock(core_mutex);
    for (double value : offset) if (!std::isfinite(value) || std::abs(value) > 10000) throw std::invalid_argument("A part's position must be a finite millimeter value");
    for (double value : rotation_degrees) if (!std::isfinite(value)) throw std::invalid_argument("A part's rotation must be finite");
    for (double value : scale) if (!std::isfinite(value) || value <= 0 || value > 1000) throw std::invalid_argument("A part's scale must be above 0 and at most 100,000 %");
    auto& d = *state_->document;
    const auto object_index = find_object(*d.model, oid);
    auto* object = d.model->objects[object_index];
    require_structurally_editable(*d.model, *object, "Moving a part");
    require_unlocked_plates(d, object_index, "moving a part");
    auto* volume = object->volumes[find_volume(*object, vid)];
    state_->checkpoint();
    volume->set_offset(Vec3d(offset[0], offset[1], offset[2]));
    volume->set_rotation(Vec3d(rotation_degrees[0], rotation_degrees[1], rotation_degrees[2]) * (PI / 180.));
    volume->set_scaling_factor(Vec3d(scale[0], scale[1], scale[2]));
    object->invalidate_bounding_box();
    if (volume->is_model_part()) object->ensure_on_bed();
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

void DocumentSession::set_volume_filament(const std::string& oid, const std::vector<std::string>& vids, int filament) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    if (filament < 0 || std::size_t(filament) > filament_count(d.config)) throw std::invalid_argument("Choose one of the project's filaments");
    auto* object = d.model->objects[find_object(*d.model, oid)];
    std::vector<ModelVolume*> targets;
    for (const auto& vid : vids) {
        auto* volume = object->volumes[find_volume(*object, vid)];
        if (!volume->is_model_part() && !volume->is_modifier()) throw std::invalid_argument("Only parts and modifiers print with a filament.");
        targets.push_back(volume);
    }
    state_->checkpoint();
    for (auto* volume : targets) volume->config.set_key_value("extruder", new ConfigOptionInt(filament));
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
}

void DocumentSession::rename_volume(const std::string& oid, const std::string& vid, const std::string& name) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (name.empty() || name.size() > 255 || std::any_of(name.begin(), name.end(), [](unsigned char c) { return c < 32 || c == 127; }))
        throw std::invalid_argument("Names need 1 to 255 printable characters");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, oid)];
    auto* volume = object->volumes[find_volume(*object, vid)];
    state_->checkpoint();
    volume->name = name;
    state_->changed();
}

namespace {
nlohmann::json paint_reply(const Studio::paint::Session& session) {
    return {{"object_id", session.object_id}, {"kind", int(session.kind)}, {"overlay", Studio::paint::overlay(session)},
            {"areas", Studio::paint::areas(session)}, {"can_undo", !session.undo.empty()}, {"can_redo", !session.redo.empty()},
            {"changed", session.changed}};
}
} // namespace

std::string DocumentSession::paint_begin(const std::string& oid, const std::string& iid, const std::string& kind) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    const auto* object = d.model->objects[object_index];
    for (const auto* plate : d.plates)
        for (const auto& member : plate->objects_and_instances)
            if (std::size_t(member.first) == object_index && plate->locked)
                throw std::runtime_error("The object's plate is locked; unlock it before painting");
    state_->paint = Studio::paint::begin(*object, instance_index, Studio::paint::kind_named(kind), oid, iid, revision());
    return paint_reply(*state_->paint).dump();
}

std::string DocumentSession::paint_state() {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto* session = state_->paint.get();
    if (!session || session->revision != revision())
        throw std::runtime_error("The painted object changed; start painting again");
    return paint_reply(*session).dump();
}

std::string DocumentSession::paint_section(const std::string& oid, const std::string& iid, const std::vector<double>& plane) {
    std::lock_guard<std::mutex> lock(core_mutex);
    const auto* session = state_->paint.get();
    if (!session || session->object_id != oid || session->instance_id != iid || session->revision != revision())
        throw std::runtime_error("The painted object changed; start painting again");
    return Studio::paint::section_geometry(*session, plane).dump();
}

std::string DocumentSession::paint_stroke(const std::vector<PaintRay>& rays, const std::array<double, 3>& camera, const std::string& tool,
                                          double radius_mm, int state, bool stroke_start, const PaintToolOptions& options) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto* session = state_->paint.get();
    if (!session) throw std::runtime_error("Start painting first");
    if (session->revision != revision()) throw std::runtime_error("The object changed; start painting again");
    if (!std::isfinite(radius_mm) || radius_mm < 0.1 || radius_mm > 20) throw std::invalid_argument("The brush size must be 0.1 to 20 mm");
    if (rays.size() > 512) throw std::invalid_argument("Send at most 512 brush steps at a time");
    // Fuzzy skin has one state (desktop's Add fuzzy skin); erasing is 0.
    const int top = session->kind == Studio::paint::Kind::colour ? int(EnforcerBlockerType::ExtruderMax)
                  : session->kind == Studio::paint::Kind::fuzzy ? 1 : 2;
    if (state < 0 || state > top) throw std::invalid_argument("Choose what to paint");
    if (session->kind == Studio::paint::Kind::colour && state > 0 && std::size_t(state) > filament_count(state_->document->config))
        throw std::invalid_argument("Choose one of the project's filaments");
    Studio::paint::Brush brush;
    brush.tool = Studio::paint::tool_named(tool);
    if (!Studio::paint::tool_allowed(session->kind, brush.tool))
        throw std::invalid_argument(session->kind == Studio::paint::Kind::seam ? "Seams are painted with the circle or sphere"
                                    : session->kind == Studio::paint::Kind::fuzzy ? "Fuzzy skin is painted with the circle, sphere, triangle or fill"
                                                                                  : "Supports are painted with the circle, sphere or fill");
    const bool edges_off = session->kind == Studio::paint::Kind::colour && options.angle_deg < 0;
    if (!std::isfinite(options.angle_deg) || (!edges_off && (options.angle_deg < 0 || options.angle_deg > 90)))
        throw std::invalid_argument("The fill angle must be 0 to 90°");
    if (!std::isfinite(options.height_mm) || options.height_mm < 0.1 || options.height_mm > 50)
        throw std::invalid_argument("The height range must be 0.1 to 50 mm");
    if (!std::isfinite(options.overhang_deg) || options.overhang_deg < 0 || options.overhang_deg > 90)
        throw std::invalid_argument("The overhang angle must be 0 to 90°");
    brush.radius_mm = float(radius_mm);
    brush.state = EnforcerBlockerType(state);
    brush.angle_deg = edges_off ? -1.f : float(options.angle_deg);
    brush.height_mm = float(options.height_mm);
    brush.overhang_deg = session->kind == Studio::paint::Kind::supports ? float(options.overhang_deg) : 0.f;
    if (!options.section.empty()) {
        if (options.section.size() != 4 || !std::all_of(options.section.begin(), options.section.end(), [](double v) { return std::isfinite(v); }) ||
            Vec3d(options.section[0], options.section[1], options.section[2]).norm() < 1e-9)
            throw std::invalid_argument("The section view needs a direction and a distance");
        brush.clip.section = true;
        brush.clip.normal = Vec3d(options.section[0], options.section[1], options.section[2]);
        brush.clip.offset = options.section[3];
    }
    if (stroke_start) {
        session->undo.push_back(session->snapshot());
        if (session->undo.size() > 64) session->undo.erase(session->undo.begin());
        session->redo.clear();
    }
    const Vec3d eye(camera[0], camera[1], camera[2]);
    int hits = 0;
    for (const auto& ray : rays)
        if (Studio::paint::dab(*session, Vec3d(ray.origin[0], ray.origin[1], ray.origin[2]),
                               Vec3d(ray.direction[0], ray.direction[1], ray.direction[2]), eye, brush)) ++hits;
    if (hits > 0) session->changed = true;
    auto reply = paint_reply(*session);
    reply["hits"] = hits;
    return reply.dump();
}

std::string DocumentSession::paint_gap_fill(double area_mm2) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto* session = state_->paint.get();
    if (!session) throw std::runtime_error("Start painting first");
    if (!std::isfinite(area_mm2) || area_mm2 <= 0 || area_mm2 > 5) throw std::invalid_argument("The gap area must be above 0 and up to 5 mm²");
    auto before = session->snapshot();
    if (Studio::paint::gap_fill(*session, float(area_mm2))) {
        session->undo.push_back(std::move(before));
        if (session->undo.size() > 64) session->undo.erase(session->undo.begin());
        session->redo.clear();
        session->changed = true;
    }
    return paint_reply(*session).dump();
}

std::string DocumentSession::paint_step(bool redo) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto* session = state_->paint.get();
    if (!session) throw std::runtime_error("Start painting first");
    auto& from = redo ? session->redo : session->undo;
    auto& to = redo ? session->undo : session->redo;
    if (!from.empty()) {
        to.push_back(session->snapshot());
        session->restore(from.back());
        from.pop_back();
        session->changed = true;
    }
    return paint_reply(*session).dump();
}

std::string DocumentSession::paint_erase_all() {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto* session = state_->paint.get();
    if (!session) throw std::runtime_error("Start painting first");
    session->undo.push_back(session->snapshot());
    session->redo.clear();
    for (auto& part : session->parts) part.selector->reset();
    session->changed = true;
    return paint_reply(*session).dump();
}

std::string DocumentSession::paint_end(bool commit) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto session = std::move(state_->paint);
    if (!session || !commit || !session->changed) return nlohmann::json{{"changed", false}}.dump();
    if (session->revision != revision()) throw std::runtime_error("The object changed while painting; the paint was not kept");
    auto& d = *state_->document;
    auto* object = d.model->objects[find_object(*d.model, session->object_id)];
    state_->checkpoint();
    bool changed = false;
    for (const auto& part : session->parts)
        if (part.volume_index < object->volumes.size())
            changed |= Studio::paint::facets(*object->volumes[part.volume_index], session->kind).set(*part.selector);
    for (auto* plate : d.plates) invalidate_plate_artifacts(*plate);
    state_->changed();
    return nlohmann::json{{"changed", true}, {"facets_changed", changed}}.dump();
}

// ---- Plates ------------------------------------------------------------------
std::string DocumentSession::plate_add() {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    require_plate_membership(d, "Adding a plate");
    OwnedPlates staged(d.plates);
    ensure_plate(staged, *d.model);
    // PartPlateList::create_plate (PartPlate.cpp:5185-5305), Plater.cpp:18197.
    if (staged.size() >= std::size_t(plates::max_count)) throw std::runtime_error("A project can have at most 36 plates");
    const auto old_grid = plate_grid(d.config, staged.size());
    auto from = plate_origins(old_grid, staged.size());
    auto added = std::make_unique<PlateData>(); added->plate_index = int(staged.size());
    staged.push_back(added.get()); added.release(); from.push_back(Vec2d::Zero());
    const auto new_grid = plate_grid(d.config, staged.size());
    // A new grid column relays out every plate; objects move with them.
    bool moves = false;
    for (std::size_t k = 0; k + 1 < staged.size(); ++k)
        moves |= !staged[k]->objects_and_instances.empty() && !(plates::origin(new_grid, int(k)) - from[k]).isZero();
    fs::path staged_auxiliary; std::unique_ptr<Model> staged_model;
    if (moves) {
        staged_model = copy_document_model(d, &staged_auxiliary);
        move_plate_members(*staged_model, staged, from, new_grid);
        validate_model(*staged_model);
    }
    state_->checkpoint();
    if (staged_model) { d.model.swap(staged_model); d.auxiliary_directory.swap(staged_auxiliary); }
    d.plates.swap(staged);
    d.active_plate = int(d.plates.size()) - 1; // Desktop selects the new plate.
    state_->changed();
    return json{{"plate", d.active_plate}, {"count", d.plates.size()}}.dump();
}

std::string DocumentSession::plate_delete(int plate) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    // PartPlate.cpp:776-787 "At least one plate is required".
    if (d.plates.size() < 2) throw std::runtime_error("At least one plate is required");
    require_plate_membership(d, "Deleting a plate");
    OwnedPlates staged(d.plates);
    const auto index = plate_argument(staged, plate);
    const auto from_grid = plate_grid(d.config, staged.size());
    auto from = plate_origins(from_grid, staged.size());
    // Desktop then selects the previous plate (index - 1, or 0). The deleted
    // plate's objects are kept on that plate at their plate-local positions
    // (desktop parks them beside the plates; this core has no Outside plate).
    const std::size_t destination = index == 0 ? 1 : index - 1;
    const auto moved = staged[index]->objects_and_instances;
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    for (const auto& member : moved)
        shift_instance(*staged_model->objects[member.first]->instances[member.second], from[destination] - from[index]);
    auto& kept = staged[destination]->objects_and_instances;
    kept.insert(kept.end(), moved.begin(), moved.end());
    if (!moved.empty()) invalidate_plate_artifacts(*staged[destination]);
    std::vector<std::size_t> new_index(staged.size(), SIZE_MAX);
    for (std::size_t old = 0; old < staged.size(); ++old) if (old != index) new_index[old] = old < index ? old : old - 1;
    delete staged[index];
    staged.erase(staged.begin() + std::ptrdiff_t(index));
    from.erase(from.begin() + std::ptrdiff_t(index));
    renumber_plates(staged);
    move_plate_members(*staged_model, staged, from, plate_grid(d.config, staged.size()));
    // The deleted plate's prime-tower slot and layer G-code go with it; later
    // plates keep theirs (PartPlateList::delete_plate).
    DynamicPrintConfig staged_config = d.config;
    remap_plate_slots(staged_config, *staged_model, new_index, staged.size());
    for (auto* plate : staged) invalidate_plate_artifacts(*plate);
    if (!staged_model->objects.empty()) validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.config = std::move(staged_config);
    d.plates.swap(staged);
    d.active_plate = int(destination > index ? destination - 1 : destination);
    state_->changed();
    return json{{"deleted", index}, {"active", d.active_plate}, {"moved_instances", moved.size()}}.dump();
}

std::string DocumentSession::plate_move(int plate, int to) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    if (d.plates.size() < 2) throw std::runtime_error("There's only one plate");
    require_plate_membership(d, "Moving a plate");
    OwnedPlates staged(d.plates);
    const auto index = plate_argument(staged, plate), target = plate_argument(staged, to);
    if (index == target) return json{{"changed", false}, {"active", d.active_plate}}.dump();
    const auto grid = plate_grid(d.config, staged.size());
    auto from = plate_origins(grid, staged.size());
    // The plate leaves its place; the ones between close up (desktop's shift).
    std::vector<std::size_t> order(staged.size());
    std::iota(order.begin(), order.end(), std::size_t(0));
    auto move_one = [&](auto& items) {
        if (index < target) std::rotate(items.begin() + std::ptrdiff_t(index), items.begin() + std::ptrdiff_t(index) + 1, items.begin() + std::ptrdiff_t(target) + 1);
        else std::rotate(items.begin() + std::ptrdiff_t(target), items.begin() + std::ptrdiff_t(index), items.begin() + std::ptrdiff_t(index) + 1);
    };
    move_one(staged);
    move_one(from);
    move_one(order);
    std::vector<std::size_t> new_index(staged.size(), SIZE_MAX);
    for (std::size_t now = 0; now < order.size(); ++now) new_index[order[now]] = now;
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    renumber_plates(staged);
    move_plate_members(*staged_model, staged, from, grid);
    // Each plate keeps its prime-tower slot and layer G-code.
    DynamicPrintConfig staged_config = d.config;
    remap_plate_slots(staged_config, *staged_model, new_index, staged.size());
    for (auto* each : staged) invalidate_plate_artifacts(*each);
    if (!staged_model->objects.empty()) validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.config = std::move(staged_config);
    d.plates.swap(staged);
    d.active_plate = int(target);
    state_->changed();
    return json{{"changed", true}, {"active", d.active_plate}}.dump();
}

void DocumentSession::plate_rename(int plate, const std::string& name) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto value = plates::validated_name(name);
    OwnedPlates staged(d.plates);
    ensure_plate(staged, *d.model);
    const auto index = plate_argument(staged, plate);
    if (!d.plates.empty() && staged[index]->plate_name == value) return;
    staged[index]->plate_name = value;
    state_->checkpoint(); d.plates.swap(staged); state_->changed();
}

void DocumentSession::plate_lock(int plate, bool locked) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    OwnedPlates staged(d.plates);
    ensure_plate(staged, *d.model);
    const auto index = plate_argument(staged, plate);
    if (!d.plates.empty() && staged[index]->locked == locked) return;
    staged[index]->locked = locked;
    state_->checkpoint(); d.plates.swap(staged); state_->changed();
}

void DocumentSession::plate_select(int plate) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    d.active_plate = int(plate_argument(d.plates, plate));
}

int DocumentSession::active_plate() const {
    std::lock_guard<std::mutex> lock(core_mutex);
    return int(active_index(*state_->document));
}

std::string DocumentSession::plate_summary_json() const {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto view=plate_view_json(*state_->document);state_->add_slice_input_ids(view);return view.dump();
}

namespace {
bool same_scalar(const ConfigOption* current, const ConfigOption& desired) {
    if (!current || current->type() != desired.type()) return false;
    switch (desired.type()) {
    case coBool: return current->getBool() == desired.getBool();
    case coFloat: case coPercent: return std::abs(current->getFloat() - desired.getFloat()) < 1e-9;
    default: return current->getInt() == desired.getInt();
    }
}
int layer_value(const json& value) {
    if (value.is_string() && (value == "end" || value == "End")) return plates::sequence_end_layer;
    if (!value.is_number_integer()) throw std::invalid_argument("Please input layer value (>= 2).");
    const auto number = value.get<long long>();
    if (number < 0 || number >= INT_MAX) return plates::sequence_end_layer;
    return int(number);
}
std::vector<int> filament_order(const json& value) {
    if (!value.is_array()) throw std::invalid_argument("A filament sequence must be a list of filament numbers");
    std::vector<int> order;
    for (const auto& id : value) {
        if (!id.is_number_integer()) throw std::invalid_argument("A filament sequence must be a list of filament numbers");
        order.push_back(id.get<int>());
    }
    return order;
}
} // namespace

bool DocumentSession::transform_prime_tower(int plate, const std::array<double, 2>& requested_position, double angle) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const int target = marker_plate(d, plate);
    if (!std::isfinite(angle) || std::abs(angle) > 360000 ||
        !std::all_of(requested_position.begin(), requested_position.end(), [](double v) { return std::isfinite(v) && std::abs(v) <= 1e6; }))
        throw std::invalid_argument("Use a finite prime tower position and rotation");
    require_unambiguous_membership(d, "Move prime tower");
    const auto towers = prepare_prime_towers(d, state_->catalog(), state_->resources);
    if (!towers.at(target).value("visible", false)) throw std::runtime_error("This plate has no editable prime tower");
    angle = std::fmod(angle, 360.); if (angle < 0) angle += 360.;
    const double old_angle = d.config.has("wipe_tower_rotation_angle") ? d.config.option("wipe_tower_rotation_angle")->getFloat() : 0;
    const bool rotates = std::abs(angle - old_angle) > 1e-8;
    // Desktop never refuses a drop (wipe_tower_pullback_then_avoid): a tower
    // released past the area every nozzle can reach is pulled back to the
    // nearest position inside it. Do the same, with the footprint and clearance
    // the validation below uses, so the pulled-back position always passes it.
    const auto pulled_back = [&](std::size_t index, Vec2d at) {
        const auto& info = towers.at(index);
        const auto config = active_config(d.config, index < d.plates.size() ? &d.plates[index]->config : nullptr);
        const Vec2d size(info["size_mm"][0].get<double>(), info["size_mm"][1].get<double>());
        const double clearance = std::max(double(WIPE_TOWER_MARGIN), info["clearance_growth_mm"].get<double>());
        // The same area the check below uses: the bed, cut down to what every
        // nozzle reaches. A hair inside it, so rounding cannot fail the check.
        const auto* bed = config.option<ConfigOptionPoints>("printable_area");
        if (!bed || bed->values.size() < 3) return at;
        Polygons allowed{Polygon::new_scale(bed->values)};
        if (const auto* reach = config.option<ConfigOptionPointsGroups>("extruder_printable_area"))
            for (const auto& part : reach->values) if (part.size() >= 3) allowed = intersection(allowed, Polygons{Polygon::new_scale(part)});
        const auto area = get_extents(allowed);
        const auto grown = get_extents(prime_tower_footprint(Vec2d(0, 0), size, angle, clearance));
        if (area.defined && grown.defined) {
            constexpr double hair = 1e-3;
            const Vec2d low = unscaled(area.min) - unscaled(grown.min) + Vec2d(hair, hair);
            const Vec2d high = (unscaled(area.max) - unscaled(grown.max) - Vec2d(hair, hair)).cwiseMax(low);
            at = at.cwiseMax(low).cwiseMin(high);
        }
        return at;
    };
    const Vec2d placed_target = pulled_back(std::size_t(target), Vec2d(requested_position[0], requested_position[1]));
    const std::array<double, 2> position{placed_target.x(), placed_target.y()};
    // A rotation applies to every plate, so each other plate's tower is pulled
    // back with its new footprint too.
    std::vector<Vec2d> tower_at(towers.size(), Vec2d::Zero());
    for (std::size_t i = 0; i < towers.size(); ++i) {
        if (!towers[i].value("visible", false)) continue;
        const Vec2d current(towers[i]["position_mm"][0].get<double>(), towers[i]["position_mm"][1].get<double>());
        tower_at[i] = int(i) == target ? placed_target : (rotates ? pulled_back(i, current) : current);
    }
    if (std::abs(position[0] - 15.) < 1e-6 && std::abs(position[1] - 220.) < 1e-6)
        throw std::invalid_argument("That position is reserved for automatic tower placement; choose a nearby position");
    auto candidate = d.config;
    const std::size_t count = std::max<std::size_t>(1, d.plates.size());
    for (int axis = 0; axis < 2; ++axis) {
        const char* key = axis == 0 ? "wipe_tower_x" : "wipe_tower_y";
        const auto* original = d.config.option<ConfigOptionFloats>(key);
        std::vector<double> values;
        for (std::size_t i = 0; i < count; ++i) {
            // Resolve defaults/clamps once before rotation. The authored pivot
            // must be the same position whose rotated footprint is validated.
            if (rotates && i < towers.size() && towers[i].value("visible", false)) values.push_back(tower_at[i][axis]);
            else values.push_back(original && !original->values.empty() ? original->get_at(i) : axis == 0 ? 15. : 220.);
        }
        values[std::size_t(target)] = position[axis];
        candidate.set_key_value(key, new ConfigOptionFloats(values));
    }
    candidate.set_key_value("wipe_tower_rotation_angle", new ConfigOptionFloat(angle));
    // Desktop stores XY per plate, but rotation once for the whole project.
    // Validate every affected footprint before authoring any configuration.
    for (std::size_t i = 0; i < count; ++i) {
        if (int(i) != target && !rotates) continue;
        if (i < d.plates.size() && d.plates[i]->locked) throw std::runtime_error("Unlock the affected plates before moving or rotating the prime tower");
        if (!towers[i].value("visible", false)) continue;
        const auto config = active_config(candidate, i < d.plates.size() ? &d.plates[i]->config : nullptr);
        const auto& info = towers[i];
        const Vec2d at = tower_at[i];
        const Vec2d size(info["size_mm"][0].get<double>(), info["size_mm"][1].get<double>());
        const double clearance = std::max(double(WIPE_TOWER_MARGIN), info["clearance_growth_mm"].get<double>());
        const auto footprint = prime_tower_footprint(at, size, angle, clearance);
        const auto* bed = config.option<ConfigOptionPoints>("printable_area");
        if (!bed || bed->values.size() < 3) throw std::runtime_error("The printer's build area is unavailable");
        Polygons allowed{Polygon::new_scale(bed->values)};
        if (const auto* reach = config.option<ConfigOptionPointsGroups>("extruder_printable_area"))
            for (const auto& area : reach->values) if (area.size() >= 3) allowed = intersection(allowed, Polygons{Polygon::new_scale(area)});
        if (!diff_ex(footprint, allowed).empty()) throw std::runtime_error("Keep the prime tower and its brim inside the area both nozzles can reach");
        for (const char* key : {"bed_exclude_area", "wrapping_exclude_area"}) {
            if (std::string(key) == "wrapping_exclude_area" && (!config.has("enable_wrapping_detection") || !config.option("enable_wrapping_detection")->getBool())) continue;
            if (const auto* area = config.option<ConfigOptionPoints>(key); area && area->values.size() >= 3 &&
                !intersection_ex(footprint, Polygons{Polygon::new_scale(area->values)}).empty())
                throw std::runtime_error("Move the prime tower away from the printer's excluded area");
        }
    }
    if (options(candidate) == options(d.config)) return false;
    state_->checkpoint(); d.config = std::move(candidate);
    for (std::size_t i = 0; i < d.plates.size(); ++i) if (rotates || int(i) == target) invalidate_plate_artifacts(*d.plates[i]);
    state_->changed();
    return true;
}

std::string DocumentSession::plate_settings(int plate, const std::string& settings_json) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto request = json::parse(settings_json);
    if (!request.is_object()) throw std::invalid_argument("Plate settings must be a JSON object");
    static const std::set<std::string> allowed{"curr_bed_type", "print_sequence", "spiral_mode",
                                               "first_layer_print_sequence", "other_layers_print_sequence"};
    for (const auto& item : request.items())
        if (!allowed.count(item.key())) throw std::invalid_argument("Unknown plate setting: " + item.key());
    require_plate_membership(d, "Plate settings");
    OwnedPlates staged(d.plates);
    ensure_plate(staged, *d.model);
    const auto index = plate_argument(staged, plate);
    auto& config = staged[index]->config;
    const auto previous = active_config(d.config, &config);
    const bool spiral_before = previous.has("spiral_mode") && previous.option("spiral_mode")->getBool();
    const auto filaments = filament_count(d.config);
    bool mixed = false;
    if (const auto* flags = d.config.option<ConfigOptionBools>("filament_is_mixed"))
        for (const auto flag : flags->values) mixed |= bool(flag);
    // PlateSettingsDialog.cpp:517-536
    const char* mixed_message = "The filament list contains mixed filaments. Custom filament sequence will not take effect.";

    // Bed type: written/erased exactly as PartPlate::set_bed_type.
    if (request.contains("curr_bed_type")) {
        const auto& value = request.at("curr_bed_type");
        if (value.is_null()) config.erase("curr_bed_type");
        else {
            BedType bed = btDefault;
            if (!value.is_string() || !ConfigOptionEnum<BedType>::from_string(value.get<std::string>(), bed) || bed == btDefault)
                throw std::invalid_argument("Choose a supported plate type");
            config.set_key_value("curr_bed_type", new ConfigOptionEnum<BedType>(bed));
        }
    }
    // Print sequence: PartPlate::set_print_seq; ByDefault erases.
    if (request.contains("print_sequence")) {
        const auto& value = request.at("print_sequence");
        if (value.is_null()) config.erase("print_sequence");
        else {
            PrintSequence sequence = PrintSequence::ByDefault;
            if (!value.is_string() || !ConfigOptionEnum<PrintSequence>::from_string(value.get<std::string>(), sequence) ||
                (sequence != PrintSequence::ByLayer && sequence != PrintSequence::ByObject))
                throw std::invalid_argument("Print sequence must be By Layer or By Object");
            config.set_key_value("print_sequence", new ConfigOptionEnum<PrintSequence>(sequence));
        }
    }
    // First layer filament sequence (PartPlate.cpp:3900-3917); [0] is Auto.
    if (request.contains("first_layer_print_sequence")) {
        const auto& value = request.at("first_layer_print_sequence");
        if (value.is_null()) config.erase("first_layer_print_sequence");
        else {
            auto order = filament_order(value);
            if (order == std::vector<int>{0}) config.erase("first_layer_print_sequence");
            else {
                if (mixed) throw std::invalid_argument(mixed_message);
                plates::require_order(order, filaments, "The first layer filament sequence");
                config.set_key_value("first_layer_print_sequence", new ConfigOptionInts(order));
            }
        }
    }
    // Other layers: rows encoded flat with a row count (ParameterUtils.cpp:7-45).
    if (request.contains("other_layers_print_sequence")) {
        const auto& value = request.at("other_layers_print_sequence");
        if (value.is_null() || (value.is_array() && value.empty())) {
            config.erase("other_layers_print_sequence"); config.erase("other_layers_print_sequence_nums");
        } else {
            if (mixed) throw std::invalid_argument(mixed_message);
            if (!value.is_array()) throw std::invalid_argument("Other layers filament sequence must be a list of layer ranges");
            std::vector<plates::LayerRange> ranges;
            for (const auto& row : value) {
                if (!row.is_object() || !row.contains("begin") || !row.contains("end") || !row.contains("order"))
                    throw std::invalid_argument("Each layer range needs begin, end and a filament order");
                ranges.push_back({layer_value(row.at("begin")), layer_value(row.at("end")), filament_order(row.at("order"))});
            }
            const auto count = int(ranges.size());
            config.set_key_value("other_layers_print_sequence", new ConfigOptionInts(plates::encode_other_layers(std::move(ranges), filaments)));
            config.set_key_value("other_layers_print_sequence_nums", new ConfigOptionInt(count));
        }
    }
    // Spiral vase: PartPlate::set_spiral_vase_mode. Enabling it (after the
    // UI's YES confirmation) applies set_vase_mode_related_object_config.
    std::unique_ptr<Model> staged_model; fs::path staged_auxiliary;
    DynamicPrintConfig global = d.config; bool global_changed = false;
    std::size_t adjusted_objects = 0;
    if (request.contains("spiral_mode")) {
        const auto& value = request.at("spiral_mode");
        if (value.is_null()) config.erase("spiral_mode");
        else if (!value.is_boolean()) throw std::invalid_argument("Spiral vase must be on, off or same as global");
        else if (!value.get<bool>()) config.set_key_value("spiral_mode", new ConfigOptionBool(false));
        else if (!spiral_before) {
            config.set_key_value("spiral_mode", new ConfigOptionBool(true));
            DynamicPrintConfig object_values, global_values;
            object_values.set_key_value("wall_loops", new ConfigOptionInt(1));
            object_values.set_key_value("top_shell_layers", new ConfigOptionInt(0));
            object_values.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
            object_values.set_key_value("enable_support", new ConfigOptionBool(false));
            object_values.set_key_value("enforce_support_layers", new ConfigOptionInt(0));
            object_values.set_key_value("ensure_vertical_shell_thickness", new ConfigOptionEnum<EnsureVerticalThicknessLevel>(EnsureVerticalThicknessLevel::evtEnabled));
            object_values.set_key_value("detect_thin_wall", new ConfigOptionBool(false));
            global_values.set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
            global_values.set_key_value("z_direction_outwall_speed_continuous", new ConfigOptionBool(false));
            global_values.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
            for (const auto& key : global_values.keys())
                if (!same_scalar(global.option(key), *global_values.option(key))) {
                    global.set_key_value(key, global_values.option(key)->clone()); global_changed = true;
                }
            staged_model = copy_document_model(d, &staged_auxiliary);
            std::set<int> objects;
            for (const auto& member : staged[index]->objects_and_instances) objects.insert(member.first);
            for (const auto o : objects) {
                auto* object = staged_model->objects[o];
                bool changed_object = false;
                for (const auto& key : object_values.keys()) {
                    const auto& desired = *object_values.option(key);
                    const auto* own = object->config.get().option(key);
                    if (!same_scalar(global.option(key), desired) || (own && !same_scalar(own, desired))) {
                        object->config.set_key_value(key, desired.clone()); changed_object = true;
                    }
                }
                adjusted_objects += changed_object ? 1 : 0;
            }
        } else config.set_key_value("spiral_mode", new ConfigOptionBool(true));
    }
    json warnings = json::array();
    auto effective = active_config(global, &config);
    if (effective.has("print_sequence") && effective.option("print_sequence")->getInt() == int(PrintSequence::ByObject) &&
        effective.has("skirt_height") && effective.option("skirt_height")->getInt() > 1 &&
        effective.has("skirt_loops") && effective.option("skirt_loops")->getInt() > 0)
        // Plater.cpp:26752-26760
        warnings.push_back("While printing by Object, the extruder may collide skirt.\nThus, it is recommended to reset the skirt layer to 1 to avoid that.");
    if (const auto errors = validate_effective(effective, &config); !errors.empty())
        throw std::runtime_error("These plate settings conflict with the print settings (" + errors.begin()->first + ": " +
                                 errors.begin()->second + "); the plate was not changed");
    const bool same = !d.plates.empty() && options(config) == options(d.plates[index]->config) && !staged_model && !global_changed;
    if (same) return json{{"changed", false}, {"warnings", warnings}}.dump();
    invalidate_plate_artifacts(*staged[index]);
    if (staged_model) validate_model(*staged_model);
    state_->checkpoint();
    if (staged_model) { d.model.swap(staged_model); d.auxiliary_directory.swap(staged_auxiliary); }
    if (global_changed) d.config = std::move(global);
    d.plates.swap(staged);
    state_->changed();
    return json{{"changed", true}, {"warnings", warnings}, {"spiral_adjusted_objects", adjusted_objects},
                {"spiral_changed_global", global_changed}}.dump();
}

std::string DocumentSession::move_to_plate(const std::string& oid, const std::string& iid, int plate) {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto& d = *state_->document;
    const auto [object_index, instance_index] = find_instance(*d.model, oid, iid);
    require_plate_membership(d, "Moving to another plate");
    OwnedPlates staged(d.plates);
    ensure_plate(staged, *d.model);
    const auto target = plate_argument(staged, plate);
    const int current = plate_of_instance(staged, object_index, instance_index);
    if (current < 0) throw std::runtime_error("The object has no plate; repair this project's plates in desktop Studio");
    if (std::size_t(current) == target) return json{{"moved", false}, {"plate", target}}.dump();
    const auto grid = plate_grid(d.config, staged.size());
    fs::path staged_auxiliary;
    auto staged_model = copy_document_model(d, &staged_auxiliary);
    shift_instance(*staged_model->objects[object_index]->instances[instance_index],
                   plates::origin(grid, int(target)) - plates::origin(grid, current));
    auto& from = staged[current]->objects_and_instances;
    from.erase(std::remove(from.begin(), from.end(), std::make_pair(int(object_index), int(instance_index))), from.end());
    staged[target]->objects_and_instances.emplace_back(int(object_index), int(instance_index));
    invalidate_plate_artifacts(*staged[current]); invalidate_plate_artifacts(*staged[target]);
    validate_model(*staged_model);
    state_->checkpoint();
    d.model.swap(staged_model);
    d.auxiliary_directory.swap(staged_auxiliary);
    d.plates.swap(staged);
    state_->changed();
    return json{{"moved", true}, {"plate", target}}.dump();
}

void DocumentSession::begin_edit_group() {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (state_->group_active) throw std::logic_error("Edit groups can't be nested");
    state_->group_start = std::make_unique<State::UndoState>(state_->capture());
    // Undo states own their models, so the redo stack is moved aside, not copied.
    state_->group_redo = std::move(state_->redo);
    state_->redo.clear();
    state_->group_active = true;
    state_->group_checkpointed = false;
}
bool DocumentSession::end_edit_group(bool commit) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if (!state_->group_active) return false;
    state_->group_active = false;
    const bool changed = state_->group_checkpointed;
    if (commit) {
        if (state_->undo.size() > State::undo_depth) state_->undo.erase(state_->undo.begin());
        // A group that changed nothing keeps the redo history it found.
        if (!changed) state_->redo = std::move(state_->group_redo);
    } else {
        // All or nothing: put the model, plates and history back as they were.
        if (state_->group_checkpointed) {
            state_->undo.pop_back();
            state_->restore(*state_->group_start);
        }
        state_->redo = std::move(state_->group_redo);
    }
    state_->group_start.reset();
    state_->group_redo.clear();
    state_->group_checkpointed = false;
    return commit && changed;
}

bool DocumentSession::undo() {
    std::lock_guard<std::mutex> lock(core_mutex);if(state_->undo.empty())return false;
    state_->redo.push_back(state_->capture(bool(state_->undo.back().model)));
    state_->restore(state_->undo.back());state_->undo.pop_back();return true;
}
bool DocumentSession::redo() {
    std::lock_guard<std::mutex> lock(core_mutex);if(state_->redo.empty())return false;
    state_->undo.push_back(state_->capture(bool(state_->redo.back().model)));
    state_->restore(state_->redo.back());state_->redo.pop_back();return true;
}

// Export-only desktop override metadata. No changes to the live document.
static DynamicPrintConfig desktop_export_config(const DynamicPrintConfig& authored, ProfileCatalog& catalog) {
    const auto* printer = authored.option<ConfigOptionString>("printer_settings_id");
    const auto* process = authored.option<ConfigOptionString>("print_settings_id");
    const auto* filaments = authored.option<ConfigOptionStrings>("filament_settings_id");
    if (!printer || printer->value.empty() || !process || process->value.empty() || !filaments || filaments->values.empty())
        throw std::runtime_error("Cannot preserve desktop project settings: selected presets are incomplete");
    json selection{{"printer",printer->value},{"process",process->value},{"filaments",filaments->values}};
    for (const char* key : {"filament_map", "filament_volume_map", "filament_nozzle_map"})
        if (const auto* value = authored.option<ConfigOptionInts>(key)) selection[key] = value->values;
    if (const auto* mode = authored.option("filament_map_mode")) selection["filament_map_mode"] = mode->serialize();
    // compose resolves real presets, validates compatibility, and never invents a parent.
    // Recompose the actual selected parent inventory, including every variant.
    if (const auto* stats=authored.option<ConfigOptionStrings>("extruder_nozzle_stats")) {
        selection["nozzle_configuration"]=json::array();
        for (const auto& group:get_extruder_nozzle_stats(stats->values)) {
            json rows=json::array();for(const auto& [flow,count]:group)rows.push_back({{"volume_type",int(flow)},{"count",count}});
            selection["nozzle_configuration"].push_back(std::move(rows));
        }
    }
    if(const auto* modes=authored.option<ConfigOptionEnumsGeneric>("nozzle_volume_type"))selection["nozzle_volume_types"]=modes->values;
    const auto baseline = catalog.compose(selection, !expanded_variant_authoring(authored)).config;
    const size_t count = filaments->values.size();
    std::vector<std::set<std::string>> dirty(count + 2);
    if (const auto* previous = authored.option<ConfigOptionStrings>("different_settings_to_system")) {
        if (previous->values.size() > count + 2) throw std::runtime_error("Cannot preserve desktop preset metadata: unexpected group count");
        for (size_t i=0; i<previous->values.size(); ++i) {
            std::vector<std::string> keys;
            if (!unescape_strings_cstyle(previous->values[i], keys)) throw std::runtime_error("Cannot preserve malformed desktop preset metadata");
            dirty[i].insert(keys.begin(),keys.end());
        }
    }
    // Identity/compatibility lists retain their original meaning and are not
    // synthesized. Every other changed option is protected only in its true scope.
    const std::set<std::string> metadata{"inherits", "inherits_group", "different_settings_to_system", "compatible_printers", "compatible_printers_condition", "compatible_prints", "compatible_prints_condition", "print_compatible_printers", "compatible_machine_expression_group", "compatible_process_expression_group", "print_settings_id", "filament_settings_id", "printer_settings_id"};
    auto compare_scope = [&](const std::vector<std::string>& keys, size_t group) {
        for (const auto& key : keys) {
            if (metadata.count(key)) continue;
            const auto* mine=authored.option(key); const auto* base=baseline.option(key);
            if (!mine) continue;
            if (!base || mine->type()!=base->type() || *mine != *base) dirty[group].insert(key);
        }
    };
    compare_scope(Preset::print_options(), 0);
    compare_scope(Preset::printer_options(), count+1);
    for (const auto& key : Preset::filament_options()) {
        if (metadata.count(key)) continue;
        const auto* mine=authored.option(key); const auto* base=baseline.option(key);
        if (!mine) continue;
        const auto* minev=dynamic_cast<const ConfigOptionVectorBase*>(mine);
        const auto* basev=dynamic_cast<const ConfigOptionVectorBase*>(base);
        // Bambu can expand these unchecked overrides to different row counts
        // for the project and its preset. All-nil rows still mean the same
        // thing. Marking them as new overrides makes desktop restore them
        // against a parent table whose size it cannot reconcile.
        if ((key == "filament_retract_length_toolchange" || key == "filament_retract_restart_extra_toolchange") &&
            base && mine->type() == base->type() && mine->is_nil() && base->is_nil())
            continue;
        if (base && mine->type()==base->type() && minev && basev && minev->size()==count && basev->size()==count) {
            for (size_t i=0; i<count; ++i)
                if (serialize_element(authored,key,*minev,i) != serialize_element(baseline,key,*basev,i)) dirty[i+1].insert(key);
        } else if (!base || mine->type()!=base->type() || *mine != *base) {
            // Variant rows do not have one entry per material. Protect the
            // changed key for every material until desktop restores its rows.
            for (size_t i=0; i<count; ++i) dirty[i+1].insert(key);
        }
    }
    std::vector<std::string> values; values.reserve(dirty.size());
    for (const auto& group : dirty) values.push_back(escape_strings_cstyle(std::vector<std::string>(group.begin(),group.end())));
    DynamicPrintConfig result=authored;
    // Existing compatibility restrictions are authoring data. Resolving a parent
    // authorizes no widening or narrowing of an explicit project restriction.
    result.set_key_value("different_settings_to_system",new ConfigOptionStrings(std::move(values)));
    return result;
}

std::string DocumentSession::save_project(const std::string& path, bool verify) {
    std::lock_guard<std::mutex> lock(core_mutex);
    if(state_->work.empty())throw std::runtime_error("Configure sandbox paths before saving 3MF");
    if(fs::path(path).extension()!=".3mf")throw std::runtime_error("Project destination must end in .3mf");
    if(fs::exists(path))throw std::runtime_error("Destination already exists; choose a new export filename");
    validate_model(*state_->document->model);
    auto& d=*state_->document;
    if(!d.model->materials.empty())throw std::runtime_error("Legacy ModelMaterial records are not supported by Bambu project export");
    const fs::path final=fs::absolute(path);fs::create_directories(final.parent_path());
    const auto tick=std::chrono::steady_clock::now().time_since_epoch().count();
    const fs::path temporary=final.parent_path()/(final.stem().string()+"."+std::to_string(tick)+".partial.3mf");
    if(fs::exists(temporary))throw std::runtime_error("Staging project already exists");
    // Clean up our partial archive on every ordinary failure. A semantic
    // mismatch is deliberately retained with its diagnostic JSON below.
    struct StagedProject {
        fs::path path;
        bool retained = false;
        ~StagedProject() { if (!retained) { std::error_code ignored; fs::remove(path, ignored); } }
    } cleanup{temporary};
    const auto publish = [&] {
        // Do not replace an output created after the initial existence check,
        // including a dangling symlink (which fs::exists does not detect).
        if (::renameatx_np(AT_FDCWD, temporary.c_str(), AT_FDCWD, final.c_str(), RENAME_EXCL) != 0)
            throw std::runtime_error(std::string("Could not publish project; destination preserved: ") + std::strerror(errno));
        cleanup.retained = true;
    };
    json before;
    if(verify)before=semantics(d);else require_exportable(d);
    auto export_model=copy_document_model(d);
    store_singleton_filaments(*export_model, d.config);
    auto export_config = d.config;
    std::string desktop_metadata_note;
    if (verify) {
        // The desktop override metadata is an addition to the project. When it
        // cannot be worked out (no presets chosen yet, or a preset that is not on
        // this iPad), the project is still saved exactly as authored, as before,
        // and the result says so. Saving the owner's work is never refused over it.
        try {
            auto with_metadata = desktop_export_config(d.config, state_->catalog());
            before["config"]["different_settings_to_system"] = options(with_metadata).at("different_settings_to_system");
            export_config = std::move(with_metadata);
        } catch (const std::exception& e) { desktop_metadata_note = e.what(); }
    }
    StoreParams params;const auto staged=temporary.string();params.path=staged.c_str();params.model=export_model.get();params.config=&export_config;
    params.plate_data_list=d.plates;params.project_presets=d.presets;params.project=&d.project;
    params.strategy = SaveStrategy::Zip64 | SaveStrategy::Silence;
    // Keep the main build model small for dense projects. Desktop's split
    // layout puts the object triangles in linked parts under the same ZIP cap.
    std::size_t source_triangles = 0;
    for (const auto* object : export_model->objects)
        for (const auto* volume : object->volumes)
            source_triangles += volume->mesh().facets_count();
    if (source_triangles >= 1'000'000)
        params.strategy = params.strategy | SaveStrategy::SplitModel;
    if(!store_bbs_3mf(params)||!fs::is_regular_file(temporary)||fs::file_size(temporary)==0)throw std::runtime_error("Bambu project export failed");
    preserve_project_metadata(d,temporary);
    remove_missing_thumbnail_relationships(temporary);
    if(!verify) {
        // Automatic recovery copy: written by the same exporter, not reopened.
        publish();state_->saved_token=state_->token;
        return json{{"success",true},{"path",final.string()},{"revision",revision()},{"semantic_roundtrip_verified",false},
                    {"verification","none (automatic recovery copy)"}}.dump();
    }
    auto reopened=read_3mf(staged,d);std::string mismatch;
    const auto after=semantics(*reopened);
    bool same=equal_semantics(before,after,"",mismatch);
    // The geometry fingerprint rounds every point to 0.0001 mm; a point that sits on a rounding
    // edge can flip from float storage alone. Then compare the meshes themselves: every point
    // within 0.001 mm and everything else equal is the same project.
    static const std::string geometry_key="geometry_sha256_0.0001mm";
    if(!same&&mismatch.size()>=geometry_key.size()&&mismatch.compare(mismatch.size()-geometry_key.size(),geometry_key.size(),geometry_key)==0
       &&same_geometry_within(*d.model,*reopened->model,0.001)) {
        auto strip=[](json value){for(auto& o:value["objects"])for(auto& v:o["volumes"])v.erase(geometry_key);return value;};
        std::string again;
        same=equal_semantics(strip(before),strip(after),"",again);
        if(!same)mismatch=again;
    }
    if(!same) {
        cleanup.retained = true;
        write_file(staged+".verification.json",json{{"before",before},{"after",after},{"mismatch",mismatch}}.dump(2));
        throw std::runtime_error("3MF round-trip verification failed at "+mismatch+"; destination untouched; staging retained for diagnosis");
    }
    publish();state_->saved_token=state_->token;
    json saved{{"success",true},{"path",final.string()},{"revision",revision()},{"semantic_roundtrip_verified",true},
               {"verification","config, object/volume settings, transformed triangle geometry, instances, paint, adaptive layers, layer ranges, plates, assembly JSON"},
               {"derived_gcode_and_thumbnails","regenerate after slice"}};
    if (!desktop_metadata_note.empty()) saved["desktop_preset_metadata"] = "not written: " + desktop_metadata_note;
    return saved.dump();
}

void DocumentSession::cancel() noexcept {
    std::lock_guard<std::mutex> lock(state_->cancellation_mutex);
    if (state_->operation_committed) return;
    state_->cancel_requested.store(true,std::memory_order_release);
    if(state_->print)state_->print->cancel();
}
void DocumentSession::prepare_operation() noexcept {
    std::lock_guard<std::mutex> lock(state_->cancellation_mutex);
    state_->operation_committed = false;
    state_->cancel_requested.store(false,std::memory_order_release);
}

DocumentSliceResult DocumentSession::slice(const std::string& output,unsigned workers,DocumentProgressCallback progress,std::size_t max_segments,
                                         std::optional<DocumentPackageRequest> package, int plate, PrintPackage::CapturedPlate* collection_capture, bool binary_overview) {
    DocumentSliceResult result;
    if(state_->busy.exchange(true)){result.error="Session already slicing";return result;}
    struct BusyReset{State* s;~BusyReset(){s->busy=false;}} reset{state_.get()};
    std::unique_lock<std::mutex> lock(core_mutex,std::try_to_lock);
    if(!lock.owns_lock()){result.error="Native core is busy";return result;}
    result.revision = revision();result.artifact_revision=result.revision;
    std::optional<PrintPackage::CapturedPlate> retained_capture;
    std::map<int,RetainedPlateSlice> prepared_retention;
    json report={{"schema_version",1},{"revision",result.revision},{"success",false},{"warnings",json::array()},
                 {"pipeline","Print.apply/validate/process/export_gcode + GCodeProcessorResult"},{"physical_print_qualified",false}};
    fs::path partial;std::vector<fs::path> owned_outputs;
    std::unique_ptr<SliceArtifactTransaction> artifact_transaction;
    auto check_cancel=[&]{if(state_->cancel_requested.load())throw CanceledException();};
    // Non-overlapping monotonic phases, ending before report serialization,
    // publication and Print destruction.
    using SliceClock = std::chrono::steady_clock;
    const auto slice_started = SliceClock::now();
    auto phase_started = slice_started;
    json pipeline_times = json::object();
    const auto mark_phase = [&](const char* name) {
        const auto now = SliceClock::now();
        pipeline_times[name] = std::max(0.0, std::chrono::duration<double>(now - phase_started).count());
        phase_started = now;
    };
    try {
        check_cancel();
        if (package && package->expected_revision != result.revision) {
            result.stale = true;
            throw std::runtime_error("The project changed before package export started. Review the current setup and try again");
        }
        if(state_->work.empty())throw std::runtime_error("Configure sandbox paths before slicing");
        if(workers!=1&&workers!=2&&workers!=4&&workers!=6&&workers!=8&&workers!=9)throw std::runtime_error("Worker count must be 1, 2, 4, 6, 8 or 9");
        if(output.empty())throw std::runtime_error("Slice output directory is required");
        auto& d=*state_->document;validate_model(*d.model);
        // One plate per slice, as the desktop's per-plate Print (default: the
        // active plate), built from that plate's members only, single plate too.
        const std::size_t plate_count=std::max<std::size_t>(1,d.plates.size());
        if(plate<-1||(plate>=0&&std::size_t(plate)>=plate_count))throw std::runtime_error("Plate "+std::to_string(plate+1)+" doesn't exist");
        const std::size_t plate_index=plate<0?active_index(d):std::size_t(plate);
        if(!d.plates.empty())require_unambiguous_membership(d,"Slicing");
        const PlateData* plate_data=d.plates.empty()?nullptr:d.plates[plate_index];
        if(plate_data&&plate_data->objects_and_instances.empty())
            throw std::runtime_error("Plate "+std::to_string(plate_index+1)+" is empty. Add objects to it or choose another plate to slice.");
        if(const auto loose=d.plates.empty()?0:unassigned_instances(d))
            report["warnings"].push_back({{"message",std::to_string(loose)+(loose==1?" object is":" objects are")+" not on any plate and will not be printed."},{"level",1}});
        report["plate"]={{"index",plate_index},{"number",plate_index+1},{"name",plate_data?plate_data->plate_name:std::string()},{"count",plate_count}};
        // A grouping estimate slices with its staged plate routing instead.
        const auto* routing = state_->routing_override ? state_->routing_override : plate_data ? &plate_data->config : nullptr;
        const auto view = state_->slice_configuration(routing);
        const auto& authoring_config = view.config;
        auto config = ProfileCatalog::prepare_slice_config(authoring_config);
        const auto printer_vendor = state_->catalog().printer_vendor_id(config);
        report["printer_vendor"] = printer_vendor;
        report["is_bbl_printer"] = printer_vendor == "BBL";
        const auto routing_mode = config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")->value;
        if (routing_mode == fmmAutoForMatch && state_->machine_filaments.empty())
            throw std::runtime_error("Convenience Mode needs the filaments loaded in the printer. Connect to the printer in Device, or choose Custom or Filament-Saving Mode; project settings were preserved");
        if (routing_mode == fmmAutoForQuality) {
            const auto& types = config.option<ConfigOptionEnumsGeneric>("extruder_type")->values;
            if (std::set<int>(types.begin(), types.end()).size() < 2)
                throw std::runtime_error("Quality Mode requires different logical extruder types; choose an available grouping mode");
        }
        const auto* filament=config.option<ConfigOptionStrings>("filament_type");
        if(!filament||filament->values.empty())throw std::runtime_error("No material configuration selected");
        report["cardinalities"]=ProfileCatalog::validate_cardinalities(config,filament->values.size());
        auto engine_config = config;
        engine_config.apply(view.slice_variants);
        result.slice_input_id=slice_dependency_id(d,plate_index,engine_config,state_->machine_filaments_key,state_->slice_mesh_digests);
        report["slice_input_id"]=result.slice_input_id;report["artifact_revision"]=result.artifact_revision;
        const auto* scripts=config.option<ConfigOptionStrings>("post_process");
        if(scripts&&!scripts->values.empty())throw std::runtime_error("External post-processing is unsupported");
        const auto errors=validate_effective(config,plate_data?&plate_data->config:nullptr);if(!errors.empty()){report["config_errors"]=errors;throw std::runtime_error("Configuration validation failed");}
        const fs::path final_directory = fs::absolute(output).lexically_normal();
        fs::path directory = final_directory;
        if (package) {
            artifact_transaction = std::make_unique<SliceArtifactTransaction>(final_directory);
            directory = artifact_transaction->staging();
        } else fs::create_directories(directory);
        const auto gcode=directory/"slice.gcode",preview_path=directory/"preview.json",report_path=directory/"report.json";
        partial=directory/"slice.partial.gcode";
        for(const auto& p:{gcode,partial,preview_path,report_path,directory/"effective-config.json"})if(fs::exists(p))throw std::runtime_error("Slice output already exists: "+p.filename().string());
        owned_outputs={partial,gcode,preview_path,report_path};
        write_file(directory/"effective-config.json",options(config).dump(2));
        set_resources_dir(state_->resources);set_data_dir((fs::path(state_->work)/"data").string());set_temporary_dir((fs::path(state_->work)/"temporary").string());
        set_current_thread_name("StudioSlice");CNumericLocalesSetter locale;
        tbb::global_control control(tbb::global_control::max_allowed_parallelism,workers);tbb::task_arena arena{int(workers)};SliceArenaScheduling arena_scheduling{arena};
        auto next_print=std::make_unique<Print>();
        {std::lock_guard<std::mutex> cancel_lock(state_->cancellation_mutex);state_->print=std::move(next_print);if(state_->cancel_requested)state_->print->cancel();}
        auto& print=*state_->print;
        // Desktop BackgroundSlicingProcess::process_fff initializes this before
        // processing. It selects actual tool-change commands and G29 timing.
        print.set_BBL_Printer(printer_vendor == "BBL");
        // A calibration test varies its value by height (GCode.cpp calib modes).
        print.set_calib_params(d.calib);
        // Plater::priv::get_extruder_filament_info: the synced printer's spools
        // per extruder, which Convenience Mode groups against.
        if (routing_mode == fmmAutoForMatch) print.set_extruder_filament_info(state_->machine_filaments);
        std::mutex report_mutex;
        // G-code export reports a fixed 80% once per layer ("Generating
        // G-code: layer N"). Spread it over 80-89% by the plate's layer count
        // (known after process()) and send at most ~10 layer updates a second.
        std::atomic<std::size_t> gcode_layers{0};
        std::chrono::steady_clock::time_point last_layer_event{};int last_layer_percent=-1;
        static const std::string layer_prefix="Generating G-code: layer ";
        print.set_status_callback([&](const PrintBase::SlicingStatus& s){
            if(s.flags&(PrintBase::SlicingStatus::UPDATE_PRINT_STEP_WARNINGS|PrintBase::SlicingStatus::UPDATE_PRINT_OBJECT_STEP_WARNINGS)) {
                std::lock_guard<std::mutex> guard(report_mutex);if(report["warnings"].size()<256)report["warnings"].push_back({{"message",s.text},{"level",int(s.warning_level)}});
            }
            int percent=s.percent;
            if(percent==80&&s.text.rfind(layer_prefix,0)==0) {
                const auto layers=gcode_layers.load();std::size_t layer=0;
                try{layer=std::stoul(s.text.substr(layer_prefix.size()));}catch(...){}
                if(layers>0)percent=80+int(std::min<std::size_t>(9,layer*10/layers));
                std::lock_guard<std::mutex> guard(report_mutex);
                const auto now=std::chrono::steady_clock::now();
                if(percent==last_layer_percent&&now-last_layer_event<std::chrono::milliseconds(100))return;
                last_layer_event=now;last_layer_percent=percent;
            }
            if(progress)try{progress({package ? std::clamp(percent, 0, 100) * 9 / 10 : percent,s.text,result.revision});}catch(...){}
        });
        auto model_copy=d.plates.empty()?std::make_unique<Model>(*d.model):plate_slice_model(d,plate_index,plate_grid(d.config,d.plates.size()));
        auto& model=*model_copy;model.curr_plate_index=int(plate_index);std::size_t label=1;
        // Desktop update_print_volume_state: refuse parts over the plate edge or
        // above the height limit; leave parts fully off the plate out (warned).
        {
            const auto placement=classify_plate_instances(model,config);
            if(!placement.partly_outside.empty()){
                report["placement"]={{"partly_outside",placement.partly_outside}};
                throw std::runtime_error("Following objects are laid over the boundary of plate or exceeds the height limit:\n"+joined_names(placement.partly_outside,"\n")+
                    "\nPlease solve the problem by moving it totally on or off the plate, and confirming that the height is within the build volume.");
            }
            if(!placement.fully_outside.empty()){
                report["placement"]={{"fully_outside",placement.fully_outside}};
                report["warnings"].push_back({{"message","Objects outside the plate are not printed: "+joined_names(placement.fully_outside,", ")+"."},{"level",1}});
            }
            if(model.objects.empty())throw std::runtime_error("No printable objects: every object on plate "+std::to_string(plate_index+1)+" is outside the plate.");
        }
        // The desktop keeps every plate's prime tower where all nozzles reach
        // it; export_gcode's nozzle-range check refuses a tower they can't.
        if(config.has("enable_prime_tower")&&config.option("enable_prime_tower")->getBool()){
            std::set<int> used;
            const auto tallest=plate_tower_inputs(model,config,plate_index,used);
            if(!expand_tower_filaments(config,used))throw std::runtime_error("Invalid mixed filament for prime tower");
            const auto size=estimate_wipe_tower_size(config,int(used.size()),tallest);
            if(size.x()>EPSILON&&size.y()>EPSILON){
                const auto tower=place_prime_tower(config,plate_index,size,tallest,state_->catalog().printer_model_id(config));
                for(const auto& [key,value]:{std::pair{"wipe_tower_x",tower.position.x()},std::pair{"wipe_tower_y",tower.position.y()}}){
                    auto* values=config.option<ConfigOptionFloats>(key,true);
                    const double fallback=values->values.empty()?value:values->values.front();
                    if(values->values.size()<=plate_index)values->values.resize(plate_index+1,fallback);
                    values->values[plate_index]=value;
                }
                report["prime_tower"]={{"x",tower.position.x()},{"y",tower.position.y()},{"stored",{tower.stored.x(),tower.stored.y()}},
                                       {"estimated_size",{size.x(),size.y()}},{"default_placement",tower.fresh},{"moved",!(tower.position-tower.stored).isZero(1e-6)}};
                write_file(directory/"effective-config.json",options(config).dump(2));
            }
        }
        print.set_plate_index(int(plate_index));if(plate_data)print.set_plate_name(plate_data->plate_name);
        std::map<int,LabelIdentity> label_identity;
        for(auto* o:model.objects){for(auto* i:o->instances){i->use_loaded_id_for_label=true;i->loaded_id=label;
            label_identity[int(label)]={identifier(o->id()),identifier(i->id()),o->name};label++;}print.auto_assign_extruders(o);}
        mark_phase("setup");
        for (const auto* key : {"wipe_tower_x", "wipe_tower_y"})
            if (const auto* value = config.option(key)) engine_config.set_key_value(key, value->clone());
        check_cancel();arena.execute([&]{print.apply(model,std::move(engine_config));});std::size_t ordinal=0;for(auto* o:print.objects())o->set_klipper_object_id(ordinal++);
        // 2.9.1 returns every validation warning, not only the last.
        std::vector<StringObjectException> validation_warnings;const auto error=arena.execute([&]{return print.validate(&validation_warnings);});
        for(const auto& warning:validation_warnings)if(!warning.string.empty())report["warnings"].push_back({{"message",warning.string}});
        if (!error.string.empty()) {
            const auto* option = error.opt_key.empty() ? nullptr : print_config_def.get(error.opt_key);
            if (option && !option->label.empty())
                throw std::runtime_error(option->label + ": " + error.string);
            throw std::runtime_error(error.string);
        }
        if(print.empty())throw std::runtime_error("No printable objects");
        // PartPlate::check_filament_printable (manual mode): a filament may only
        // print on a nozzle its profile allows (filament_printable bit per
        // logical extruder; e.g. H2C TPU right only, PPA-CF left only).
        if(routing_mode==fmmManual||routing_mode==fmmNozzleManual){
            const auto* printable=config.option<ConfigOptionInts>("filament_printable");
            const auto* maps=config.option<ConfigOptionInts>("filament_map");
            const auto* types=config.option<ConfigOptionStrings>("filament_type");
            const auto extruders=config.option<ConfigOptionFloats>("nozzle_diameter")->values.size();
            std::set<unsigned int> used;for(const auto f:print.extruders())used.insert(f);
            const auto global_features=GlobalFeatureFilaments::from_full_config(config);
            for(const auto* o:model.objects)for(const auto* v:o->volumes)for(const int f:v->get_extruders(global_features))if(f>=1)used.insert(unsigned(f-1));
            if(printable&&maps&&extruders>1)for(const auto f:used){
                if(f>=printable->values.size()||f>=maps->values.size())continue;
                const int extruder=maps->values[f]-1;
                if(extruder>=0&&!((printable->values[f]>>extruder)&1))
                    throw std::runtime_error("The "+extruder_display_name(extruder,extruders)+" can't print filament "+std::to_string(f+1)+
                        (types&&f<types->values.size()?" ("+types->values[f]+")":std::string())+". Move it to another nozzle in nozzle grouping.");
            }
        }
        mark_phase("apply_validate");
        check_cancel();std::unordered_map<std::string,long long> times;arena.execute([&]{print.process(&times,false);});check_cancel();
        mark_phase("process");
        {
            // GCode::collect_layers_to_print merges object and support layers by print_z.
            std::set<long long> layer_heights;
            for(const auto* object:print.objects()){
                for(const auto* layer:object->layers())layer_heights.insert(std::llround(layer->print_z*1e4));
                for(const auto* layer:object->support_layers())layer_heights.insert(std::llround(layer->print_z*1e4));
            }
            gcode_layers=layer_heights.size();
        }
        GCodeProcessorResult processed{};
        arena_scheduling.performance();
        const auto exported=arena.execute([&]{return print.export_gcode(partial.string(),&processed,nullptr);});check_cancel();
        arena_scheduling.spread();
        if(exported!=partial.string()||!fs::is_regular_file(partial)||fs::file_size(partial)==0)throw std::runtime_error("G-code export was empty or redirected");
        const auto completed_gcode_sha256 = package ? PrintPackage::detail::hash_file(partial, check_cancel) : std::string{};
        report["routing"] = completed_routing(print, processed, authoring_config, config, view.slice_variants);
        {
            // Desktop GCodeViewer's grouping comparison (BaseRenderer "Color
            // Arrangement Recommendation"): this grouping, the filament-saving
            // best and a single nozzle, from ToolOrdering's statistics.
            const auto by_extruder = print.statistics_by_extruder();
            auto stats = [](const FilamentChangeStats& s) {
                return json{{"flush_g", s.filament_flush_weight}, {"flush_changes", s.flush_filament_change_count},
                            {"filament_changes", s.filament_change_count}};
            };
            report["grouping_stats"] = {{"current", stats(by_extruder.stats_by_multi_extruder_curr)},
                                        {"best", stats(by_extruder.stats_by_multi_extruder_best)},
                                        {"single", stats(by_extruder.stats_by_single_extruder)}};
        }
        if(processed.toolpath_outside)throw std::runtime_error("Processed toolpath leaves the printable area");
        // PartPlate::is_slice_result_ready_for_print: export_gcode's own path
        // checks (plate area/height, H2C nozzle areas/heights) must be clean;
        // only bit 11 (printed mass over the limit) is a warning.
        report["gcode_check"]=gcode_check_json(processed.gcode_check_result);
        report["gcode_check"]["reach"]=print_area_reach(processed,label_identity);
        if(processed.gcode_check_result.error_code&(1<<11))
            report["warnings"].push_back({{"message","The total printed weight exceeds this printer's recommended capacity and may cause slower printing or print defects."},{"level",1}});
        if(const auto errors=gcode_check_errors(processed.gcode_check_result,config.option<ConfigOptionFloats>("nozzle_diameter")->values.size());!errors.empty()){
            std::string text;for(const auto& e:errors){if(!text.empty())text+="\n";text+=e;}
            throw std::runtime_error(text);
        }
        if(processed.filament_printable_reuslt.has_value()){
            std::string ids;for(const int id:processed.filament_printable_reuslt.conflict_filament){if(!ids.empty())ids+=", ";ids+=std::to_string(id+1);}
            throw std::runtime_error("Filaments "+ids+" cannot be printed directly on the surface of this plate.");
        }
        // Desktop shows path conflicts as a serious warning; a package is only
        // published after the owner confirms it (DocumentPackageRequest).
        if(processed.conflict_result){
            const auto& conflict=*processed.conflict_result;
            const auto text="Conflicts of gcode paths have been found at layer "+std::to_string(conflict.layer+1)+
                ". Please separate the conflicted objects farther ("+conflict._objName1+" <-> "+conflict._objName2+").";
            report["conflict"]={{"layer",conflict.layer+1},{"height",conflict._height},{"object_1",conflict._objName1},{"object_2",conflict._objName2},{"message",text}};
            report["warnings"].push_back({{"message",text},{"level",2}});
            if(package&&!package->accept_conflicts){
                result.conflict_confirmation_required=true;
                throw std::runtime_error(text+" Confirm to print anyway.");
            }
        }
        mark_phase("export_gcode_and_checks");
        if (progress) try { progress({package ? 81 : 90, "Building preview…", result.revision}); } catch (...) {}
        auto built=build_preview(processed,max_segments,result.revision,[&]{check_cancel();}, directory / "preview-layers.zip", binary_overview, 2000000, &arena, &report.at("routing"));
        if (binary_overview && built.preview["binary_overview"].value("complete", false)) owned_outputs.push_back(directory / "preview-overview.bin");
        auto& preview=built.preview;const auto& tools=built.tools;const auto& roles=built.roles;const auto& tool_roles=built.tool_roles;
        const std::size_t source_segments=built.source_segments;
        std::size_t layers=0,support=0;for(const auto* o:print.objects()){layers+=o->layer_count();support+=o->support_layer_count();}
        report["model_layer_count"]=layers;report["support_layer_count"]=support;report["move_count"]=processed.moves.size();report["extrusion_tools"]=tools;report["extrusion_role_move_counts"]=roles;report["extrusion_tool_role_move_counts"]=tool_roles;
        for(const auto& warning:processed.warnings)if(report["warnings"].size()<256)report["warnings"].push_back({{"message",warning.msg},{"level",warning.level},{"code",warning.error_code}});
        report["filament_change_count"]=processed.filament_change_count_map;report["estimated_seconds"]=processed.print_statistics.modes[0].time;
        report["model_volumes_per_extruder"]=processed.print_statistics.model_volumes_per_extruder;
        report["support_volumes_per_extruder"]=processed.print_statistics.support_volumes_per_extruder;
        report["statistics"]=slice_statistics(print,processed,config);
        report["preview_segments"]=preview.contains("binary_overview") && preview["binary_overview"].value("complete",false) ? preview["binary_overview"]["segments"] : json(preview["segments"].size());report["preview_source_segments"]=source_segments;report["core_slice_times"]=times;report["max_workers"]=workers;
        check_cancel();result.stale=revision()!=result.revision;if(result.stale)throw std::runtime_error("Slice belongs to an older document revision");
        if (progress) try { progress({package ? 85 : 95, "Saving preview…", result.revision}); } catch (...) {}
        write_file(preview_path,preview.dump());check_cancel();
        mark_phase("preview_and_report_data");
        if (package) {
            if (collection_capture && package->allow_preview_only_on_package_failure)
                throw std::runtime_error("Preview-only fallback is unavailable for all-plate export");
            if (progress) try { progress({91, "Rendering plate thumbnail…", result.revision}); } catch (...) {}
            std::vector<std::size_t> completed_labels;
            for (const auto* object : print.objects()) for (const auto& instance : object->instances()) {
                if (!instance.model_instance) throw std::runtime_error("The completed slice lost an object instance");
                completed_labels.push_back(instance.model_instance->loaded_id);
            }
            std::optional<PrintPackage::RevisionThumbnail> thumbnail;
            try {
                thumbnail = PrintPackage::render_print_thumbnail(print, model, config, result.revision,
                                                                  completed_labels, check_cancel);
            } catch (const PrintPackage::UnsupportedThumbnail& error) {
                if (!package->allow_preview_only_on_package_failure) throw;
                check_cancel();
                if (revision() != result.revision) { result.stale = true; throw std::runtime_error("Slice belongs to an older document revision"); }
                if (PrintPackage::detail::hash_file(partial, check_cancel) != completed_gcode_sha256)
                    throw std::runtime_error("Completed G-code changed before preview publication");
                report["preview_only"] = true;
                report["package_error"] = error.what();
                report["warnings"].push_back({{"message", std::string("Print package unavailable: ") + error.what()}, {"level", 1}});
            }
            if (thumbnail) {
            const auto model_id = state_->catalog().printer_model_id(config);
            const auto auxiliaries = existing_auxiliary_directory(d);
            verify_existing_auxiliaries(d, auxiliaries, check_cancel);
            if(!plate_data)throw std::runtime_error("The project has no plate to package");
            PrintPackage::CompletedSlice completed{print, model, config, processed, *plate_data, d.presets,
                                                   &d.project, auxiliaries, completed_gcode_sha256, &d.plates,
                                                   package->accept_conflicts};
            const auto package_path = directory / "slice.gcode.3mf";
            PrintPackage::Request request{package_path, partial, model_id, result.revision, *thumbnail,
                [&] { return revision(); }, [&] { return state_->cancel_requested.load(); }, {}};
            if(!collection_capture)retained_capture.emplace();
            request.capture = collection_capture ? collection_capture : &*retained_capture;
            request.progress = [&](int, int, int, bool&) {
                if (progress) try { progress({94, "Creating sliced print package…", result.revision}); } catch (...) {}
            };
            auto exported_package = arena.execute([&] { return PrintPackage::export_completed_slice(completed, request); });
            check_cancel();
            verify_existing_auxiliaries(d, auxiliaries, check_cancel);
            const auto final_package = final_directory / "slice.gcode.3mf";
            exported_package.receipt["path"] = final_package.string();
            exported_package.receipt["thumbnail_renderer"] = thumbnail->from_sliced_sections
                ? "verified_sliced_sections" : "full_geometry_cpu_orthographic_2x";
            exported_package.receipt["thumbnail_revision"] = result.revision;
            write_file(directory / "package-manifest.json", exported_package.expected_manifest.dump(2));
            write_file(directory / "package-receipt.json", exported_package.receipt.dump(2));
            result.package_path = final_package.string();
            result.package_receipt_json = exported_package.receipt.dump();
            report["package"] = std::move(exported_package.receipt);
            report["package_manifest_path"] = (final_directory / "package-manifest.json").string();
            }
        }
        mark_phase("package");
        if (collection_capture) collection_capture->plate.gcode_file = (final_directory / "slice.gcode").string();
        if(retained_capture)retained_capture->plate.gcode_file=(final_directory/"slice.gcode").string();
        fs::rename(partial,gcode);
        result.gcode_path=(final_directory/"slice.gcode").string();result.preview_path=(final_directory/"preview.json").string();report["success"]=true;
        report["gcode_path"]=result.gcode_path;report["preview_path"]=result.preview_path;report["gcode_bytes"]=fs::file_size(gcode);
        mark_phase("finalize_before_report");
        pipeline_times["total_before_report"] = std::max(0.0, std::chrono::duration<double>(phase_started - slice_started).count());
        report["pipeline_wall_seconds"] = std::move(pipeline_times);
        if(!collection_capture){SliceInputDigest identity;identity.text("studio.retained-plate/1");identity.scalar(d.identity);identity.scalar(++state_->retained_sequence);identity.text(result.slice_input_id);identity.text(final_directory.string());result.retained_slice_token=identity.finish();report["retained_slice_token"]=result.retained_slice_token;}
        result.report_json=report.dump();write_file(report_path,report.dump(2));check_cancel();
        if(!collection_capture){
            RetainedPlateSlice retained;retained.document_identity=d.identity;retained.artifact_revision=result.artifact_revision;retained.token=result.retained_slice_token;retained.input_id=result.slice_input_id;retained.report_json=result.report_json;retained.directory=final_directory;retained.capture=std::move(retained_capture);retained.effective_config=config;
            retained.files=slice_artifact_hashes(directory,check_cancel);prepared_retention.emplace(int(plate_index),std::move(retained));
        }
        if (artifact_transaction) {
            if (progress) try { progress({99, "Finishing sliced package…", result.revision}); } catch (...) {}
            // All allocations, serialization, hashing and writes precede this
            // boundary. The short lock orders cancel against exclusive rename.
            std::lock_guard<std::mutex> commit_lock(state_->cancellation_mutex);
            check_cancel();
            if (revision() != result.revision) { result.stale = true; throw std::runtime_error("The sliced package belongs to an older project revision"); }
            artifact_transaction->publish();
            // A child package is private inside the collection transaction.
            // Keep cancellation live until the whole collection is published.
            if (!collection_capture) state_->operation_committed = true;
        }
        if(!prepared_retention.empty()){const auto index=prepared_retention.begin()->first;state_->retained_slices.erase(index);state_->retained_slices.insert(prepared_retention.extract(prepared_retention.begin()));}
        result.success=true;
    }catch(const CanceledException& e){result.canceled=true;result.error=e.what();}
     catch(const std::exception& e){result.error=e.what();result.canceled=state_->cancel_requested.load();}
    std::unique_ptr<Print> completed_print;
    {std::lock_guard<std::mutex> cancel_lock(state_->cancellation_mutex);completed_print=std::move(state_->print);}
    completed_print.reset(); // Expensive destruction stays outside the UI cancel mutex.
#if defined(__APPLE__)
    // Return unused system allocator pages after the completed Print has
    // been destroyed. The next slice may start immediately.
    malloc_zone_pressure_relief(malloc_default_zone(), 0);
#endif
    if(!result.success){result.retained_slice_token.clear();for(const auto& p:owned_outputs){std::error_code ignored;fs::remove(p,ignored);}result.gcode_path.clear();result.preview_path.clear();result.package_path.clear();result.package_receipt_json.clear();report.erase("package");report.erase("package_manifest_path");report.erase("gcode_path");report.erase("preview_path");report["success"]=false;report["error"]=result.error;report["canceled"]=result.canceled;report["stale"]=result.stale;result.report_json=report.dump();}
    return result;
}


DocumentSliceResult DocumentSession::revalidate_slice(const std::string& token,int plate,std::uint64_t expected_revision,
                                                     const std::string& output,std::optional<DocumentPackageRequest> package) {
    DocumentSliceResult result;
    if(state_->busy.exchange(true)){result.error="Session already slicing";return result;}
    struct BusyReset{State* state;~BusyReset(){state->busy=false;}} reset{state_.get()};
    std::unique_lock<std::mutex> lock(core_mutex,std::try_to_lock);
    if(!lock.owns_lock()){result.error="Native core is busy";return result;}
    result.revision=revision();
    try {
        const auto check=[&]{if(state_->cancel_requested.load())throw CanceledException();if(revision()!=expected_revision){result.stale=true;throw std::runtime_error("The project changed while the retained slice was being verified");}};
        check();
        if(expected_revision==UINT64_MAX||plate<0||output.empty())throw std::invalid_argument("Retained slice needs a plate, current revision and fresh output directory");
        auto& document=*state_->document;const auto found=state_->retained_slices.find(plate);
        if(found==state_->retained_slices.end()||found->second.document_identity!=document.identity||found->second.token!=token){result.success=true;return result;}
        const auto& retained=found->second;
        if(std::size_t(plate)>=std::max<std::size_t>(1,document.plates.size())||state_->slice_input_id(std::size_t(plate))!=retained.input_id){result.success=true;return result;}
        if(package&&(!retained.capture||document.plates.empty())){result.success=true;return result;}
        if(package&&package->expected_revision!=expected_revision)throw std::runtime_error("Package revision differs from revalidation admission");
        const auto source_report=json::parse(retained.report_json);
        if(package&&source_report.contains("conflict")&&!package->accept_conflicts){result.conflict_confirmation_required=true;throw std::runtime_error("The retained slice has G-code path conflicts; confirm before publishing its package");}
        if(slice_artifact_hashes(retained.directory,check)!=retained.files)throw std::runtime_error("A retained slice artifact changed; source artifacts were preserved");
        SliceArtifactTransaction transaction(fs::absolute(output).lexically_normal());const auto directory=transaction.staging(),final_directory=fs::absolute(output).lexically_normal();
        for(const auto& [name,expected]:retained.files){
            if(name=="report.json"||name=="slice.gcode.3mf"||name=="package-manifest.json"||name=="package-receipt.json")continue;
            check();const auto source=retained.directory/name,target=directory/name;fs::copy_file(source,target);
            if(PrintPackage::detail::hash_file(target,check)!=expected||PrintPackage::detail::hash_file(source,check)!=expected)throw std::runtime_error("Retained artifact changed while copying");
        }
        auto report=source_report;report["revision"]=result.revision;report["artifact_revision"]=retained.artifact_revision;report["reused"]=true;
        report["slice_input_id"]=retained.input_id;report["retained_slice_token"]=retained.token;
        report["pipeline"]="Revalidated unchanged plate inputs and verified immutable slice artifacts";
        report.erase("package");report.erase("package_manifest_path");
        if(report.contains("plate")){report["plate"]["index"]=plate;report["plate"]["number"]=plate+1;if(!document.plates.empty())report["plate"]["name"]=document.plates[plate]->plate_name;}
        result.slice_input_id=retained.input_id;result.retained_slice_token=retained.token;result.artifact_revision=retained.artifact_revision;
        result.gcode_path=(final_directory/"slice.gcode").string();result.preview_path=(final_directory/"preview.json").string();
        report["gcode_path"]=result.gcode_path;report["preview_path"]=result.preview_path;
        if(package){
            const auto auxiliaries=existing_auxiliary_directory(document);verify_existing_auxiliaries(document,auxiliaries,check);
            auto capture=*retained.capture;capture.plate.gcode_file=(directory/"slice.gcode").string();
            auto exported=PrintPackage::export_retained_slice(capture,retained.effective_config,*document.plates[plate],document.presets,&document.project,auxiliaries,&document.plates,directory/"slice.gcode.3mf",result.revision,[&]{return revision();},[&]{return state_->cancel_requested.load();});
            verify_existing_auxiliaries(document,auxiliaries,check);
            exported.receipt["path"]=(final_directory/"slice.gcode.3mf").string();
            const bool sliced_image = source_report.contains("package") &&
                source_report.at("package").value("thumbnail_renderer", "") == "verified_sliced_sections";
            exported.receipt["thumbnail_renderer"] = sliced_image
                ? "verified_retained_sliced_sections" : "verified_retained_full_geometry";
            exported.receipt["thumbnail_revision"] = result.revision;
            exported.receipt["artifact_revision"]=retained.artifact_revision;
            write_file(directory/"package-manifest.json",exported.expected_manifest.dump(2));write_file(directory/"package-receipt.json",exported.receipt.dump(2));
            result.package_path=(final_directory/"slice.gcode.3mf").string();result.package_receipt_json=exported.receipt.dump();report["package"]=exported.receipt;report["package_manifest_path"]=(final_directory/"package-manifest.json").string();
        }
        report["success"]=true;result.report_json=report.dump();write_file(directory/"report.json",report.dump(2));check();
        {
            std::lock_guard<std::mutex> commit(state_->cancellation_mutex);check();transaction.publish();state_->operation_committed=true;
        }
        result.reused=true;result.success=true;
    }catch(const CanceledException& error){result.canceled=true;result.error=error.what();}
     catch(const std::exception& error){result.error=error.what();result.canceled=state_->cancel_requested.load();}
    if(!result.success){result.gcode_path.clear();result.preview_path.clear();result.package_path.clear();result.package_receipt_json.clear();result.retained_slice_token.clear();}
    return result;
}

DocumentSliceResult DocumentSession::slice_all_package(const std::string& output, unsigned workers,
                                                       DocumentProgressCallback progress, DocumentPackageRequest package) {
    DocumentSliceResult result; result.revision = package.expected_revision;
    std::vector<PrintPackage::CapturedPlate> captures; std::vector<int> indices;
    json reports = json::array(), conflicts = json::array();
    auto check = [&] {
        if (state_->cancel_requested.load()) throw CanceledException();
        if (revision() != package.expected_revision) { result.stale = true; throw std::runtime_error("The project changed during all-plate export. Slice again."); }
    };
    try {
        check();
        if (output.empty() || (workers != 1 && workers != 2 && workers != 4 && workers != 6 && workers != 8 && workers != 9)) throw std::runtime_error("A new output directory and 1, 2, 4, 6, 8 or 9 workers are required");
        {
            std::unique_lock<std::mutex> lock(core_mutex, std::try_to_lock);
            if (!lock.owns_lock() || state_->busy.load()) throw std::runtime_error("Native core is busy");
                    check(); const auto& d = *state_->document; require_unambiguous_membership(d, "All-plate export");
            if (d.plates.empty() || d.plates.size() > 36) throw std::runtime_error("All-plate export needs 1 to 36 plates");
            captures.resize(d.plates.size());
            for (std::size_t i = 0; i < d.plates.size(); ++i) {
                const auto* source = d.plates[i];
                if (!source || source->plate_index != int(i)) throw std::runtime_error("Project plates are not in order");
                auto& record = captures[i].plate;
                record.plate_index = int(i); record.plate_name = source->plate_name; record.locked = source->locked; record.config = source->config;
                if (!source->objects_and_instances.empty()) indices.push_back(int(i));
            }
        }
        if (indices.empty()) throw std::runtime_error("There are no objects to export");
        SliceArtifactTransaction transaction(fs::absolute(output));
        for (std::size_t n = 0; n < indices.size(); ++n) {
            check(); const int index = indices[n];
            const auto child = transaction.staging() / ("plate_" + std::to_string(index + 1));
            auto sliced = slice(child.string(), workers, [&](const DocumentProgress& event) {
                if (progress) progress({int((n * 100 + std::size_t(std::clamp(event.percent, 0, 100))) * 90 / (indices.size() * 100)),
                                        "Plate " + std::to_string(index + 1) + ": " + event.message, package.expected_revision});
            }, 200000, package, index, &captures[std::size_t(index)]);
            if (!sliced.success) {
                if (sliced.conflict_confirmation_required && !sliced.canceled && !sliced.stale) {
                    conflicts.push_back({{"plate", index}, {"message", sliced.error}});
                    check(); continue; // Collect every plate's warning before asking once.
                }
                result.canceled = sliced.canceled; result.stale = sliced.stale;
                result.report_json = sliced.report_json;
                throw std::runtime_error("Plate " + std::to_string(index + 1) + ": " + sliced.error);
            }
            auto report = json::parse(sliced.report_json);
            for (const auto* key : {"gcode_path", "preview_path", "package", "package_manifest_path"}) report.erase(key);
            reports.push_back(std::move(report));
            // Deliberately outside the child commit: cancellation here must
            // cancel the collection, including an already completed first plate.
            if (progress) progress({int((n + 1) * 90 / indices.size()), "Completed plate " + std::to_string(index + 1), package.expected_revision});
            check();
        }
        if (!conflicts.empty()) {
            result.conflict_confirmation_required = true;
            result.report_json = json{{"conflicts", conflicts}, {"revision", package.expected_revision}}.dump();
            std::string message;
            for (const auto& conflict : conflicts) {
                if (!message.empty()) message += "\n\n";
                message += "Plate " + std::to_string(conflict.at("plate").get<int>() + 1) + ": " + conflict.at("message").get<std::string>();
            }
            throw std::runtime_error(message);
        }
        std::unique_lock<std::mutex> lock(core_mutex, std::try_to_lock);
        if (!lock.owns_lock() || state_->busy.load()) throw std::runtime_error("Native core is busy");
        check(); const auto& d = *state_->document;
        auto global = state_->active_configuration(d.config, nullptr);
        if (reconcile_x2d_process(state_->catalog(), d, global) == ProfileCatalog::X2DProcess::review)
            throw std::runtime_error(x2d_process_review);
        const auto config = ProfileCatalog::prepare_slice_config(global);
        const auto auxiliaries = existing_auxiliary_directory(d); verify_existing_auxiliaries(d, auxiliaries, check);
        tbb::global_control control(tbb::global_control::max_allowed_parallelism, workers); tbb::task_arena arena{int(workers)}; SliceArenaScheduling arena_scheduling{arena};
        auto exported = arena.execute([&] { return PrintPackage::export_plate_collection(captures, config, d.presets, &d.project, auxiliaries,
            transaction.staging() / "all-plates.gcode.3mf", package.expected_revision, [&] { return revision(); },
            [&] { return state_->cancel_requested.load(); }, [&](int, int, int, bool&) {
                if (progress) progress({94, "Creating all-plate sliced 3MF…", package.expected_revision});
            }); });
        check(); verify_existing_auxiliaries(d, auxiliaries, check);
        // Per-plate packages/previews were private working files, never user
        // exports or cache entries. The published collection has no stale paths.
        for (int index : indices) { check(); fs::remove_all(transaction.staging() / ("plate_" + std::to_string(index + 1))); }
        const auto final_package = transaction.destination() / "all-plates.gcode.3mf";
        exported.receipt["path"] = final_package.string();
        write_file(transaction.staging() / "collection-manifest.json", exported.expected_manifest.dump(2));
        write_file(transaction.staging() / "collection-receipt.json", exported.receipt.dump(2));
        json report = {{"success", true}, {"revision", package.expected_revision}, {"artifact_kind", "sliced_plate_collection"},
                       {"physical_print_qualified", false}, {"plates", reports}, {"collection", exported.receipt}};
        result.package_path = final_package.string(); result.package_receipt_json = exported.receipt.dump(); result.report_json = report.dump();
        write_file(transaction.staging() / "report.json", report.dump(2));
        if (progress) progress({99, "Finishing all-plate export…", package.expected_revision});
        std::lock_guard<std::mutex> commit_lock(state_->cancellation_mutex); check();
        transaction.publish(); state_->operation_committed = true; result.success = true;
    } catch (const CanceledException& e) { result.canceled = true; result.error = e.what(); }
      catch (const std::exception& e) { result.error = e.what(); result.canceled = result.canceled || state_->cancel_requested.load(); }
    if (!result.success) {
        result.package_path.clear(); result.package_receipt_json.clear();
        // A conflict report may carry the exact plate and path-crossing detail.
        auto report = result.report_json.empty() ? json::object() : json::parse(result.report_json);
        report["success"] = false; report["error"] = result.error; report["canceled"] = result.canceled; report["stale"] = result.stale;
        report.erase("collection"); result.report_json = report.dump();
    }
    return result;
}

void DocumentSession::create_parity_fixture() {
    std::lock_guard<std::mutex> lock(core_mutex);
    auto d=std::make_unique<Document>();d->config=state_->document->config;d->provenance=state_->document->provenance;
    auto* bridge=d->model->add_object();bridge->name="Bridge with painted support";
    auto add_box=[&](const char* name,double x,double y,double z,const Vec3d& offset,ModelVolumeType type){auto* v=bridge->add_volume(make_cube(x,y,z),type,false);v->name=name;v->set_offset(offset);return v;};
    add_box("Left pillar",6,14,14,Vec3d(0,0,0),ModelVolumeType::MODEL_PART);
    add_box("Right pillar",6,14,14,Vec3d(34,0,0),ModelVolumeType::MODEL_PART);
    auto* deck=add_box("Bridge deck",40,14,4,Vec3d(0,0,14),ModelVolumeType::MODEL_PART);
    deck->config.set_key_value("extruder",new ConfigOptionInt(2));
    deck->supported_facets.set_triangle_from_string(0,"4");deck->seam_facets.set_triangle_from_string(2,"4");
    auto* insert=add_box("Second material insert",10,8,3,Vec3d(15,3,18),ModelVolumeType::MODEL_PART);
    insert->config.set_key_value("extruder",new ConfigOptionInt(2));insert->mmu_segmentation_facets.set_triangle_from_string(4,"8");
    auto* modifier=add_box("Dense central modifier",14,14,4,Vec3d(13,0,14),ModelVolumeType::PARAMETER_MODIFIER);
    modifier->config.set_key_value("sparse_infill_density",new ConfigOptionPercent(65));
    bridge->config.set_key_value("enable_support",new ConfigOptionBool(true));
    bridge->layer_height_profile.set({0,0.20,12,0.20,14,0.16,18,0.16,21,0.20});
    auto* instance=bridge->add_instance();instance->set_offset(Vec3d(80,100,0));
    reset_single_plate(*d);d->plates.front()->plate_name="Painted bridge parity";
    d->source="generated:painted_two_material_bridge";state_->replace_document(std::move(d));state_->undo.clear();state_->redo.clear();state_->changed();
}
} // namespace Studio
