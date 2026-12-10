#pragma once

// Local sliced-package adapter, independently verified before publication.
#include <libslic3r/Format/bbs_3mf.hpp>
#include <libslic3r/Preset.hpp>
#include <nlohmann/json.hpp>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>

namespace Slic3r { class Print; }
namespace Studio::PrintPackage {
inline constexpr const char* source_sha = "56a57d00a591360cf41bf21383915ee5bf357be5";

// Resolve the actual vendor model name, like Preset::get_printer_type. Reject
// unresolved or ambiguous names; never infer a model ID from the preset title.
std::string resolve_printer_model_id(const Slic3r::VendorMap& vendors,
                                    const Slic3r::DynamicPrintConfig& effective);

struct PlatePreviewVariants {
    Slic3r::ThumbnailData no_light;
    Slic3r::ThumbnailData top;
    Slic3r::ThumbnailData pick;
};

struct RevisionThumbnail {
    std::uint64_t revision = 0;
    // One label for every printable model instance, in model/instance order.
    std::vector<std::size_t> loaded_labels;
    // RGBA8, straight alpha, top row first. Exactly 512x512, from the real
    // revision's geometry/material map. Export converts to upstream bottom-up.
    Slic3r::ThumbnailData rgba;
    bool from_sliced_sections = false;
    PlatePreviewVariants variants;
};

struct CompletedSlice {
    Slic3r::Print& print;
    const Slic3r::Model& labeled_model;
    const Slic3r::DynamicPrintConfig& effective_config;
    Slic3r::GCodeProcessorResult& processed;
    const Slic3r::PlateData& authoring_plate;
    const std::vector<Slic3r::Preset*>& embedded_presets;
    const Slic3r::BBLProject* project = nullptr;
    // Optional existing directory owned by the authoring document. Copied into
    // a fresh model backup directory before exporter access. No symlinks.
    std::filesystem::path auxiliary_directory;
    // Capture immediately when export_gcode completes, before exposing the
    // output. Required so an edited file cannot masquerade as this result.
    std::string completed_gcode_sha256;
    // Every authoring plate, in order. The package keeps plate N's number
    // (Metadata/plate_N.gcode, slice-info index N) like a desktop export of
    // plate N: earlier plates appear as unsliced name/lock/settings records.
    // Null packages authoring_plate alone (it must then be plate 1).
    const Slic3r::PlateDataPtrs* project_plates = nullptr;
    // Path conflicts (processed.conflict_result) were shown and accepted.
    bool conflicts_accepted = false;
};

// An owned snapshot taken while Print and its original processor result are
// alive. PlateData contains value fields; GCodeProcessorResult is never copied.
// gcode_file is rebound by the caller to its committed, attempt-owned G-code.
struct CapturedPlate {
    Slic3r::PlateData plate;
    Slic3r::PlateBBoxData bounds{};
    nlohmann::json manifest;
    PlatePreviewVariants variants;
};

struct Request {
    std::filesystem::path destination; // New .gcode.3mf, parent must exist.
    std::filesystem::path gcode;       // Completed, original export_gcode output.
    std::string printer_model_id;      // Returned by the vendor lookup above.
    std::uint64_t revision = 0;
    const RevisionThumbnail& thumbnail;
    // Caller holds the serial core/document admission lock throughout. The
    // revision check is also repeated at every expensive stage and publication.
    std::function<std::uint64_t()> current_revision;
    std::function<bool()> canceled;
    Slic3r::Export3mfProgressFn progress;
    CapturedPlate* capture = nullptr;
};

struct Result {
    std::filesystem::path path;
    nlohmann::json receipt;
    // Independent host verifier consumes this exact pre-export expectation.
    nlohmann::json expected_manifest;
};

// Synchronous, caller-owned TBB arena/locale/core mutex. It never copies the
// processed result (its assignment loses nozzle_groups/filament_maps), changes
// authoring objects, contacts printers, or marks an editable document clean.
// Throws before publication on unsupported topology, cancellation, stale images,
// archive mismatch or destination collision. Only attempt-owned staging is removed.
Result export_completed_slice(const CompletedSlice& slice, const Request& request);

// Repackage an admitted retained slice without Print, GCodeProcessor, rendering,
// or model geometry. The caller must first bind this snapshot to the same
// document/plate, recompute the identical plate input digest, verify the original
// committed artifacts, and hold serial core/document admission until return.
// Only the document revision and current authoring metadata may be refreshed;
// the original G-code, thumbnail, first-layer bounds and completed nozzle/material
// facts remain authoritative. The schema-1 package is independently verified and
// atomically published to a new destination; the capture and source stay intact.
Result export_retained_slice(const CapturedPlate& capture,
                             const Slic3r::DynamicPrintConfig& effective_config,
                             const Slic3r::PlateData& authoring_plate,
                             const std::vector<Slic3r::Preset*>& embedded_presets,
                             const Slic3r::BBLProject* project,
                             const std::filesystem::path& auxiliary_directory,
                             const Slic3r::PlateDataPtrs* project_plates,
                             const std::filesystem::path& destination,
                             std::uint64_t revision,
                             const std::function<std::uint64_t()>& current_revision,
                             const std::function<bool()>& canceled,
                             Slic3r::Export3mfProgressFn progress = {});

// Collection-only export. Empty records retain their authoring name/settings;
// completed records must come from export_completed_slice at this revision.
// The returned schema-2 receipt deliberately lacks a single print member/hash.
Result export_plate_collection(std::vector<CapturedPlate>& plates,
                               const Slic3r::DynamicPrintConfig& authoring_config,
                               const std::vector<Slic3r::Preset*>& presets,
                               const Slic3r::BBLProject* project,
                               const std::filesystem::path& auxiliary_directory,
                               const std::filesystem::path& destination,
                               std::uint64_t revision,
                               const std::function<std::uint64_t()>& current_revision,
                               const std::function<bool()>& canceled,
                               Slic3r::Export3mfProgressFn progress = {});

// In-process structural verification, independent of the BBS exporter. Reads
// ZIP/XML/JSON, checks exact G-code digest, metadata and decoded PNG pixels.
// This is a structure/content claim, never physical printer qualification.
nlohmann::json verify_archive(const std::filesystem::path& package,
                              const nlohmann::json& expected_manifest,
                              const std::function<void()>& checkpoint = {});
} // namespace Studio::PrintPackage
