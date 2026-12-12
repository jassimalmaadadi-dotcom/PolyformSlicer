#pragma once

#include <libslic3r/PrintConfig.hpp>
#include <nlohmann/json.hpp>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace Studio {

struct EffectiveProfile {
    Slic3r::DynamicPrintConfig config;
    nlohmann::json metadata;
};

// A synchronous adapter. Use on the caller's serialized core worker/queue.
// Queue jobs may migrate OS threads; concurrent use is rejected.
// The caller initializes Slic3r resources_dir/data_dir once for the process.
class ProfileCatalog {
public:
    explicit ProfileCatalog(const std::string& profiles_directory);
    ~ProfileCatalog();
    ProfileCatalog(const ProfileCatalog&) = delete;
    ProfileCatalog& operator=(const ProfileCatalog&) = delete;

    // Lists real bundled presets. Optional printer/process names add compatibility
    // flags using upstream expressions. No preset is silently substituted.
    nlohmann::json summary(const std::string& printer = {}, const std::string& process = {});

    // The owner's own presets, in Bambu Studio's user-preset layout:
    // <directory>/{process,filament,machine}/[base/]<name>.json (+ .info).
    // Each file holds the differences from its parent (`inherits`) or, for a
    // root preset, its own values. Files are only read: one that can't load
    // is listed in `problems` and left byte-for-byte as it was (desktop
    // deletes unreadable files; this never does). A later call reloads the
    // folder. Returns {loaded, problems:[{file, type, reason}]}.
    nlohmann::json load_user_presets(const std::string& directory);

    // Desktop's Save dialog name rules (SavePresetDialog::Item::update) plus
    // file-system limits, for "process" or "filament". {ok, replace, message}:
    // `replace` means it names one of the owner's presets, which saving replaces.
    nlohmann::json check_user_preset_name(const std::string& scope, const std::string& name);

    // Saves the project's values of one scope as the owner's preset `name`,
    // in Bambu Studio's user format (only the differences from the parent,
    // plus "<name>.info") under the folder given to load_user_presets.
    // scope "process", or "filament" with the 0-based project filament.
    // The parent follows desktop's save_current_preset: the project's preset
    // when it is a base (system or user root), else that preset's parent.
    // Per-nozzle values go back to their (nozzle, variant) rows; rows the
    // project doesn't use keep the source preset's values. Saving over an
    // existing user preset needs `replace`. Returns the new catalog row.
    nlohmann::json save_user_preset(const std::string& scope, const Slic3r::DynamicPrintConfig& document,
                                    std::optional<std::size_t> filament, const std::string& name, bool replace);

    // Copies the owner's preset files into the user folder, like desktop's
    // import (PresetBundle::import_presets): plain .json presets, and the
    // .bbscfg / .bbsflmt / .zip bundles Bambu Studio exports. Each file keeps
    // its exact bytes; root presets go to base/. A file is skipped, with the
    // reason, when it can't be read, is from a newer Bambu Studio, needs a
    // base preset that isn't here, or its name is taken (unless `replace`
    // and the name is one of the owner's own). Then the folder reloads.
    // Returns {imported:[{type, name}], skipped:[{file, reason}], problems}.
    nlohmann::json import_user_presets(const std::vector<std::string>& paths, bool replace);

    // The owner's own presets only ("process", "filament" or "printer").
    // Delete removes the preset's .json and .info; it is refused while other
    // user presets inherit from it (desktop Tab::delete_preset). Rename
    // rewrites the file under the new name (its "name" and *_settings_id),
    // points its children's "inherits" at it, then removes the old files;
    // on any failure the old files stay. Both reload the folder and return
    // {problems}. The caller refuses presets the open project uses.
    nlohmann::json delete_user_preset(const std::string& type, const std::string& name);
    nlohmann::json rename_user_preset(const std::string& type, const std::string& from, const std::string& to);

    // Desktop "Compare presets" (DiffPresetDialog): every setting where two
    // presets of one type ("process", "filament", "printer") differ, as
    // [{key, left, right}] with serialized values (per-nozzle vectors whole).
    // Names and parentage are left out; they always differ.
    nlohmann::json compare_presets(const std::string& type, const std::string& left, const std::string& right);

    // {printer:string, process:string, filaments:[string,...],
    //  filament_map?:[1-based extruder,...], filament_volume_map?:[core nozzle-volume enum,...],
    //  nozzle_configuration?:[[{volume_type:core enum,count:nonnegative integer},...],...],
    //  nozzle_volume_types?:[core flow mode including Hybrid, per logical extruder],
    //  overrides?:{canonical_option_key:"upstream serialized value",...}}
    // Nozzle configuration describes the requested slicing setup per logical
    // extruder, never a discovered physical hotend/rack/AMS assignment. Omitted
    // configuration retains the bundled printer defaults for older clients.
    // Overrides apply to the effective config and are strictly schema-validated.
    EffectiveProfile compose(const nlohmann::json& selection, bool resolve_variants = true);

    // Number of saved device-setting cells in each named filament preset.
    using DeviceRowWidths = std::map<std::string, std::vector<std::size_t>>;
    DeviceRowWidths filament_device_widths(const std::vector<std::string>& materials);

    // Exact vendor-model lookup from the effective configuration; package
    // identity is never inferred from a printer preset's display title.
    std::string printer_model_id(const Slic3r::DynamicPrintConfig& effective);
    // Match effective printer_model against the trusted loaded vendor model
    // registry, as Preset::is_bbl_vendor_preset does; never infer from a title
    // or the file format. Unknown/ambiguous identities fail explicitly.
    std::string printer_vendor_id(const Slic3r::DynamicPrintConfig& effective);

    // Resolve a source-supported active-plate Custom flow change privately.
    // Authoring configuration remains unchanged; changed variant rows come
    // only from the exact selected bundled presets.
    Slic3r::DynamicPrintConfig resolve_routing_config(const Slic3r::DynamicPrintConfig& config);
    // Some desktop projects omit a tray ID even though they name a bundled
    // filament preset. Fill only blank IDs with an exact preset and type match.
    void resolve_missing_filament_ids(Slic3r::DynamicPrintConfig& config);
    static nlohmann::json nozzle_inventory(const Slic3r::DynamicPrintConfig& config);

    // Safely serializes generic enum values using the matching schema factory.
    static nlohmann::json serialized_options(const Slic3r::DynamicPrintConfig& config);

    // Read-only v2 presentation metadata from the retained runtime PrintConfigDef.
    // All FFF/common definitions are included; clients intersect with the current
    // effective config and apply their own connection/topology policy.
    // label and full_label preserve the upstream short and standalone labels.
    // preset_scopes contains every exact upstream Preset option-list membership,
    // in process/filament/printer order. An empty list means no such membership.
    // per_material identifies vectors indexed by ordered material after
    // full_config(true), using the same predicate as validate_cardinalities.
    // These fields assert neither printer applicability nor dependencies,
    // editability, inherited values or parent defaults. Other vector cardinalities
    // must not be inferred from the preset scope or a coincidentally matching size.
    // enum_choices preserves upstream presentation order (map fallback only
    // when no list exists). Choices on a non-enum type are suggestions. Invalid
    // upstream GUI enum entries are omitted and reported in schema warnings.
    // An alternate definition registry permits isolated serializer tests.
    static nlohmann::json settings_schema(const Slic3r::ConfigDef& definitions = Slic3r::print_config_def);

    // Throws for missing/incorrect material, nozzle or resolved variant extents.
    // The config must already have been composed with full_config(true).
    static nlohmann::json validate_cardinalities(const Slic3r::DynamicPrintConfig& config,
                                                std::size_t materials);
    // For a project made by a newer Bambu Studio: value vectors whose length
    // this engine can't use (per nozzle, per variant, per material) are reset to
    // this engine's default, sized to fit. Identity and routing keys are never
    // touched. Returns [{key, was, now}] for the warning shown on open.
    static nlohmann::json repair_value_extents(Slic3r::DynamicPrintConfig& config, std::size_t materials);
    // Only replace the known stale stock H2C restriction. An embedded process
    // or an explicitly authored restriction takes precedence over its name.
    enum class X2DProcess { unchanged, corrected, review };
    X2DProcess reconcile_x2d_process(Slic3r::DynamicPrintConfig& config, bool embedded);
    static std::string x2d_ams_issue(const Slic3r::DynamicPrintConfig& config);
    // Auto authoring maps are seeds. Resolve only a working copy onto retained
    // exact material variants before Print.apply; never overwrite authoring data.
    static Slic3r::DynamicPrintConfig prepare_slice_config(const Slic3r::DynamicPrintConfig& config);
    static void apply_overrides(Slic3r::DynamicPrintConfig& config,
                                const nlohmann::json& serialized_overrides);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace Studio
