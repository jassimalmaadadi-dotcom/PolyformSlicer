#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>
#include <nlohmann/json_fwd.hpp>

namespace Slic3r { class DynamicPrintConfig; }
namespace Studio {
namespace PrintPackage { struct CapturedPlate; }
class ProfileCatalog;
inline constexpr std::size_t document_display_triangle_budget = 120000;

struct DocumentProgress {
    int percent = 0;
    std::string message;
    std::uint64_t revision = 0;
};
using DocumentProgressCallback = std::function<void(const DocumentProgress&)>;

struct ImportSettingsError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

// How a model file is imported (Engine "open"/"append" "options").
struct DocumentImportOptions {
    // Desktop's StepMeshDialog (AppConfig linear_defletion, angle_defletion,
    // is_split_compound): absolute mm 0.001-0.1, radians 0.01-1.0.
    double step_linear = 0.003;
    double step_angle = 0.5;
    bool step_split = false;
    // Desktop's TextureImportDialog for coloured OBJ, glTF, GLB and FBX: one
    // 1-based project filament per import_colors palette entry, in its order.
    // Empty = "skip" (geometry only, one filament).
    std::vector<int> color_filaments;
    // Colours to reduce to (2-16); 0 = as import_colors without a count.
    std::size_t color_count = 0;
    // import_colors' palette ("#RRGGBB") the filaments were chosen for; when
    // given, a file whose colours no longer match is refused. Empty = unchecked.
    std::vector<std::string> color_palette;
    int source_plate = 0; // Authored Bambu plate ID; 0 opens the whole project.
    bool geometry_only = false; // Explicit recovery without vendor settings or slice data.
    bool validate_append = false; // Check before offering to extend the current material list.
    struct Palette;
    std::shared_ptr<const Palette> append_palette; // Private candidate, committed only with the imported model.
};

struct DocumentSliceResult {
    bool success = false;
    bool canceled = false;
    bool stale = false;
    std::uint64_t revision = 0;
    std::string error;
    std::string gcode_path;
    std::string preview_path;
    std::string package_path;
    std::string package_receipt_json;
    std::string report_json;
    bool reused = false;
    std::uint64_t artifact_revision = 0;
    std::string slice_input_id, retained_slice_token;
    // The slice found G-code path conflicts (report "conflict"); a package is
    // only published when the request accepts them after confirmation.
    bool conflict_confirmation_required = false;
};

struct DocumentPackageRequest {
    // Required identity of the document that requested this independent local
    // export. Package creation never marks an editable project saved.
    std::uint64_t expected_revision = UINT64_MAX;
    // The owner confirmed publishing despite reported path conflicts
    // (desktop's serious "Conflicts of gcode paths" warning).
    bool accept_conflicts = false;
    // Opt-in for an ordinary preview only, never strict Print/export.
    bool allow_preview_only_on_package_failure = false;
};

// One filament of the flow dynamics calibration (desktop CalibUtils CalibInfo):
// a filament preset from the catalog, the spool's colour ("#RRGGBB"), the
// 0-based logical extruder it prints with (0 is the left nozzle on two-nozzle
// printers) and that nozzle's flow type (libslic3r NozzleVolumeType; a Hybrid
// nozzle prints the filament as Standard, as desktop's variant lookup does).
// On a printer with a hotend rack, nozzle_pos is the hotend it calibrates on,
// numbered as the printer and desktop's nozzle_pos_id number it (0 the hotend
// on the right nozzle, 1 the one on the left, 0x10 + n rack hotend n); without
// it, the hotend on its nozzle (desktop's fallback, CalibrationWizardPage.cpp).
struct CalibrationFilament {
    std::string preset;
    std::string colour;
    int extruder = 0;
    int volume_type = 0;
    std::optional<int> nozzle_pos;
};

// What the flow dynamics wizard adds to calibrate() (desktop CalibrationWizard).
// Callers that set none of it get exactly the Calibration menu's tests.
struct CalibrationOptions {
    // pa_line / pa_pattern started from the wizard: Bambu's job name and range
    // rules, and (print_numbers) the value printed beside each PA line.
    bool wizard = false;
    bool print_numbers = false;
    // The by-eye test prints on this 0-based logical extruder.
    std::optional<int> extruder;
    // auto_pa_line: 1 to 8 filaments. By eye: at most one, the test's filament.
    std::vector<CalibrationFilament> filaments;
    // The nozzle size the presets are for (0 = the open project's nozzle) and
    // the build plate as curr_bed_type names it (empty = the project's plate).
    double nozzle_diameter = 0;
    std::string plate_type;
    // The connected printer's preset (system, or a user preset of that model):
    // the test is made for that model's system printer preset. Empty = the
    // open project's printer, as before.
    std::string printer;
};

// One session owns an upstream Model and full DynamicPrintConfig. All methods
// except cancel() are synchronous; call them from a serial worker queue, never
// the UI thread. cancel() is safe from any thread, including a progress callback.
// The wrapper serializes upstream access process-wide. Rejected imports retain
// the previous document. No networking, printer commands or shell execution.
class DocumentSession final {
public:
    DocumentSession();
    ~DocumentSession();
    DocumentSession(const DocumentSession&) = delete;
    DocumentSession& operator=(const DocumentSession&) = delete;

    // Sets sandbox-local upstream resource/data/temp directories. Required
    // before project imports or slicing. Existing files are not removed.
    void configure_paths(const std::string& resources, const std::string& work);
    // Uses the caller's already loaded bundled presets for routing, prime
    // tower and vendor lookups instead of loading a second copy lazily. The
    // catalog must outlive this session and share its serial worker.
    void share_profile_catalog(ProfileCatalog* catalog) noexcept;
    // Every model file desktop Bambu Studio (macOS) opens: Bambu projects and
    // generic core-mesh 3MF, STL, OLTP, OBJ (+MTL colours), AMF (.amf,
    // .zip.amf, .amf.xml, .xml), STEP, glTF/GLB/FBX, USD/USDA/USDC/USDZ,
    // Alembic and PLY (ModelIO), and SVG (a new 10 mm raised object).
    // Generic 3MF preserves build placement and the active config, and opens
    // unsaved; foreign settings/material extensions are not reinterpreted.
    // A sliced .gcode.3mf and plain G-code are refused (gcode_preview shows
    // them). Opening replaces the document. Appending adds a file's models
    // to the active plate as one undo step: one object centred, several as
    // one group (a 3MF's settings are not loaded; filaments the project lacks
    // print with filament 1, reported as "filament_remap" {used, available}).
    // Mesh files go through desktop's load_files steps: zero-volume objects
    // dropped, inch/meter units converted, STEP bodies merged into one
    // object unless split, colours painted when asked. The result adds
    // "import" {"warnings":[...], "units_converted"?: "inch"|"meter",
    // "colors_applied"?: n, "objects": n}. A cancel throws CanceledException
    // before anything changes.
    // When include_snapshot is false, return only import and optional filament_remap.
    // A presented replacement validates and encodes its candidate before committing.
    struct OpenPresentation {
        bool include_mesh;
        const std::string* known_colour_paint;
        bool binary_mesh;
        bool defer_commit;
        std::function<std::string(nlohmann::json)> encode;
    };
    std::string linked_plate_choices(const std::string& path) const;
    std::string import_file(const std::string& path, bool replace = true, const DocumentImportOptions& options = {},
                            DocumentProgressCallback progress = {}, bool include_snapshot = true,
                            const OpenPresentation* presentation = nullptr);
    void commit_open(std::uint64_t token);
    void discard_open();
    // Read-only: the colours an OBJ, glTF, GLB or FBX file would be painted
    // with, reduced to `count` (2-16; 0 = the file's colours, at most 4), as
    // {"palette":["#RRGGBB",...],"count":n} in the order import_file's
    // color_filaments follow. Other or uncoloured files give an empty palette.
    std::string import_colors(const std::string& path, std::size_t count = 0);
    void apply_config(const Slic3r::DynamicPrintConfig& config,
                      const std::string& provenance_json = "{}");
    // Native profile edits retain active-plate overrides and global grouping
    // scope. `removed_filament` (1-based, 0 = none) removes that one filament
    // the way desktop deletes a filament: objects, parts, painted regions and
    // tool changes on it move to filament 1 and later filaments shift down,
    // in the same undo step. A routing template changes only source-supported active plate
    // routing keys atomically. Changed preset variants resolve privately.
    void apply_profile_edit(const Slic3r::DynamicPrintConfig& config, const std::string& provenance_json,
                            const Slic3r::DynamicPrintConfig* active_routing = nullptr,
                            bool repair_invalid_routing = false, std::uint64_t expected_revision = UINT64_MAX,
                            bool apply_filament_colors = false, int removed_filament = 0,
                            int replace_filament = 0, int edit_single_color = 0, const std::vector<int>& synced_color_indices = {},
                            std::pair<int, int> replace_on_model = {0, 0}, DocumentImportOptions* stage_append = nullptr);
    // Nozzle-group IDs use desktop's project-level field. An explicit group edit
    // changes that field atomically with active-plate routing, validates every
    // plate, and refuses to alter another plate already using Nozzle Manual.
    struct X2DUSBAMS {
        // Physical units on each hotend, in logical extruder order (left, right).
        std::array<int, 2> single_slot;
        std::array<int, 2> four_slot;
    };
    void apply_active_plate_routing(const Slic3r::DynamicPrintConfig& routing_template, std::uint64_t expected_revision = UINT64_MAX,
                                    bool edit_global_nozzle_groups = false, std::optional<X2DUSBAMS> usb_ams = std::nullopt);
    std::string routing_json() const;
    // ---- Nozzle grouping editor (desktop FilamentMapDialog / GCodeViewer
    // grouping comparison). Neither call sends anything to a printer.
    // Read-only: slices the active plate privately with `routing_template`'s
    // grouping staged on it exactly as apply_active_plate_routing would, and
    // reports {"available","reason"?,"seconds","flush_g","flush_changes",
    // "filament_changes","best":{"flush_g","flush_changes"},"sides":[logical
    // extruder per material, 0 unused],"cached","canceled"?}. flush_g and the
    // change counts are the desktop's ToolOrdering statistics. The document,
    // revision and undo history never change. Results are cached by model,
    // effective configuration and printer material context.
    std::string estimate_routing(const Slic3r::DynamicPrintConfig& routing_template, unsigned max_workers = 2,
                                 DocumentProgressCallback progress = {});
    // Session-only printer material context for Convenience Mode (desktop
    // PresetBundle::get_extruder_filament_info): a list per logical extruder
    // of loaded spools {"type","color","tray","filament_id"?,"support"?}. An
    // empty list clears it. Never saved or undone; a change bumps the revision
    // so slices made with other context are dropped. Returns true if changed.
    bool set_machine_filaments(const std::string& extruders_json);
    void edit_expanded_material_settings_json(std::size_t material, int plate, std::uint64_t expected_revision, const std::string& view_token, const std::string& serialized_values);
    void set_config_json(const std::string& serialized_options_json);
    std::string config_json() const;
    // Raw config_json/config_copy remain the authoritative persistence values.
    bool expanded_authoring_read_only() const;
    std::string presentation_config_json() const;
    /// Bambu Studio's rules for dependent print settings on the current
    /// configuration: hidden and disabled settings, and (with `relations`)
    /// which setting controls which. Read-only.
    std::string setting_rules_json(bool relations) const;
    // A copy of the document's configuration (saving a user preset reads it).
    Slic3r::DynamicPrintConfig config_copy() const;
    // Read-only. Applied edits a preset switch would replace: process values
    // that differ from the current process preset (`presets`, the current
    // selection composed fresh) when the process changes, and per-filament
    // values for each filament whose preset changes in `proposed`.
    // {"edits":[{"key","scope":"process"|"filament","filament"?:index}],
    //  "keep":{key: serialized value on the proposed presets}}.
    std::string preset_edits(const Slic3r::DynamicPrintConfig& presets, const Slic3r::DynamicPrintConfig& proposed) const;
    // Read-only. Applied values that differ from the current presets
    // (`presets`: the current selection composed fresh, without overrides).
    // {"process":{"preset":name,"keys":[{key,value,preset_value}]},
    //  "printer":{...same...},
    //  "filaments":[{"index":i,"preset":name,"keys":[{key,value,preset_value,reset_value}]}],
    //  "reset_values":{key: serialized whole option restoring every reported difference},
    //  "revision":n}
    // Filament values are element i of per-material vectors; reset_value is the
    // whole option with only that element set back, ready for `settings`.
    // Identity, topology, colour and placement keys are never reported.
    std::string preset_modified(const Slic3r::DynamicPrintConfig& presets) const;
    // Mesh data are flattened world-space triangles: vertices = [x,y,z,nx,ny,nz]
    // repeated per vertex, millimeters, right-handed Z up. Display-only mesh
    // simplification is explicit/bounded; source geometry stays full resolution.
    // Every snapshot reports "geometry_token" (display geometry identity:
    // ids, part types, mesh identity and world transforms; not colours) and
    // "mesh_included". Each mesh has a "display_key" naming its exact display
    // geometry. With `unless_geometry` equal to the current token, meshes are
    // omitted even when requested (the caller already shows that geometry).
    // Simplified display meshes are cached per mesh and budget bucket.
    // With `known_colour_paint` (the app's colour paint token) differing from
    // the document's, the painted triangles are included as "colour_paint".
    std::string snapshot_json(bool include_mesh = false, std::size_t max_triangles = document_display_triangle_budget,
                              const std::string& unless_geometry = {}, const std::string* known_colour_paint = nullptr,
                              bool binary_mesh = false) const;
    // Native response assembly avoids serializing and reparsing the snapshot.
    // The string API above retains the same schema and strict JSON encoding.
    nlohmann::json snapshot_value(bool include_mesh = false, std::size_t max_triangles = document_display_triangle_budget,
                                  const std::string& unless_geometry = {}, const std::string* known_colour_paint = nullptr,
                                  bool binary_mesh = false) const;
    // Absolute instance transform. Euler XYZ degrees, position mm, positive
    // scale factors. IDs are decimal strings (never JSON floating-point IDs).
    // Opt-in rotate/scale settlement matches desktop: leave an already sunk
    // instance sunk unless its new bottom rises above SINKING_Z_THRESHOLD.
    void transform(const std::string& object_id, const std::string& instance_id,
                   const std::array<double, 3>& offset_mm,
                   const std::array<double, 3>& rotation_degrees,
                   const std::array<double, 3>& scale, bool settle_on_bed = false);
    // Duplicate one selected instance as a separate object, retaining all its
    // parts/settings/paint. Relative translation is explicit, in millimeters;
    // this does not arrange or promise a collision-free/on-bed placement.
    // Returns JSON with new and source object/instance IDs. Unsupported
    // assembly/plate membership is rejected before document/history mutation.
    std::string duplicate(const std::string& object_id, const std::string& instance_id,
                          const std::array<double, 3>& translation_mm);
    // Plate/object tools (Bambu Studio's object list and plate toolbar). Each
    // stages a copy, validates it, then commits with one undo step; nothing is
    // changed if it throws.
    // Removes one instance, or the whole object when it is its last instance.
    std::string delete_instance(const std::string& object_id, const std::string& instance_id);
    // kind: cube | cylinder | sphere | cone; size in millimeters (1..300).
    // New objects (shapes, appended meshes) are placed on the active plate.
    std::string add_primitive(const std::string& kind, double size_mm);
    // Arranges with spacing in millimeters. plate >= 0 arranges that plate,
    // -1 the active plate, -2 (default) every unlocked plate: objects that do
    // not fit move to further unlocked or new plates (at most 36), and empty
    // unlocked plates other than plate 1 are recycled, as the desktop does.
    // Returns {"arranged":n,"plates":count,"skipped_plates":[numbers]}.
    // `multi_material` is desktop's "Allow multiple materials on same plate"
    // (arrange-all only; off sends objects with other filaments to other
    // plates). `align_y` is desktop's "Align to Y axis" (ignored with rotate).
    std::string arrange(double spacing_mm, int plate = -2, bool rotate = false,
                        bool multi_material = true, bool align_y = false, bool adaptive_plate_packing = false);
    // Desktop's "Object order changed" (ObjectList drag): the object takes
    // position `to` in the object list, which is the order print-by-object
    // prints in. One undo step. Returns {"moved":bool,"from":n,"to":n}.
    std::string reorder_object(const std::string& object_id, int to);

    // ---- Plates (Bambu's PartPlateList, ported without the GUI) -------------
    // Plate indices are 0-based; plate N in the UI and printer is index + 1.
    // Plates sit in Bambu's world grid (ceil(sqrt(n)) columns, 20 % gap);
    // their instances keep world coordinates and move with their plate when
    // the grid changes. Each edit is one undo step unless noted.
    // Adds an empty plate (max 36) and makes it active. Returns {"plate":i}.
    std::string plate_add();
    // Removes a plate (at least one remains). Its objects move, at their
    // plate-local positions, to the plate that becomes active (previous one).
    std::string plate_delete(int plate);
    // Desktop's Move Plate (PartPlateList::move_plate_to_index): the plate
    // goes to position `to`, its objects with it; the plates between shift.
    std::string plate_move(int plate, int to);
    // Empty name = unnamed ("Plate N"). Max 250 characters, no < > : / \ | ? * ".
    void plate_rename(int plate, const std::string& name);
    void plate_lock(int plate, bool locked);
    // Changes the slicing/import context only: not an undo step, revision unchanged.
    void plate_select(int plate);
    int active_plate() const;
    // Per-plate overrides written to 3MF plate metadata exactly as Bambu does:
    // {"curr_bed_type": label|null, "print_sequence": "by layer"|"by object"|null,
    //  "spiral_mode": bool|null, "first_layer_print_sequence": [ids]|null,
    //  "other_layers_print_sequence": [{"begin","end","order":[ids]}]|null}.
    // null erases (Same as global / Auto); absent keys are unchanged. Enabling
    // spiral vase applies the desktop's confirmed object/global changes.
    // Returns {"warnings":[...]} with the desktop's advisory texts.
    std::string plate_settings(int plate, const std::string& settings_json);
    bool transform_prime_tower(int plate, const std::array<double, 2>& position, double angle);
    // Moves one instance to another plate keeping its plate-local position.
    std::string move_to_plate(const std::string& object_id, const std::string& instance_id, int plate);
    // Bambu's auto-orient for one instance, then drops it onto the bed.
    void orient(const std::string& object_id, const std::string& instance_id);
    // axis: 0 X, 1 Y, 2 Z.
    void mirror(const std::string& object_id, const std::string& instance_id, int axis);
    // Whole-object filament (1-based), as the desktop object list sets it.
    void set_object_filament(const std::string& object_id, int filament);
    // Per-object settings (desktop object list "Add settings"), one undo step.
    // Request {"targets":[{"object_id"}], "set":{key: serialized}, "erase":[keys],
    // "reset":bool}. Only object targets for now (part and height-range targets
    // are refused). Keys must be process keys an object can override; never
    // `extruder`. All-"nil" vectors erase. Returns
    // {"model_settings":{"targets":n,"set":[keys],"erased":[keys],"reset":bool},"changed":bool};
    // nothing is committed when nothing changes.
    std::string model_settings(const std::string& request_json);
    // Keys each model_settings target may set: {"object":[keys]} (sorted).
    static std::string model_setting_scopes_json();
    void set_printable(const std::string& object_id, const std::string& instance_id, bool printable);
    void rename(const std::string& object_id, const std::string& name);
    // quality 0..1 as the desktop's adaptive slider; reset clears the profile.
    void adaptive_layers(const std::string& object_id, double quality, bool reset);
    bool undo();
    bool redo();
    // Several edits as one undo step (Engine "batch"). end_edit_group(false)
    // rolls every edit since begin back; returns whether a committed group changed anything.
    void begin_edit_group();
    bool end_edit_group(bool commit);
    // Layer markers (desktop IMSlider ticks) at a layer's print_z, one undo step
    // each. type: "pause" | "filament_change" | "custom" | "template".
    // plate -1 = the active plate. set_custom_gcode returns the plate's markers JSON.
    std::string set_custom_gcode(int plate, double z, const std::string& type, int filament,
                                 const std::string& gcode, bool replace);
    bool delete_custom_gcode(int plate, double z, const std::string& type);   // false = nothing removed
    bool clear_custom_gcode(int plate, std::optional<double> above_z);
    std::string custom_gcode_json() const;
    // The flushing-volume table per nozzle with auto-calculated values (read only).
    std::string flush_matrix_json() const;
    // Desktop Lay on face for one instance. normal_world is the outward normal
    // of the face as drawn; snap_degrees (0..10, 0 = use as given) snaps it to
    // the hull. Returns {"changed","snapped","angle_degrees","synced"}.
    std::string lay_on_face(const std::string& object_id, const std::string& instance_id,
                            const std::array<double, 3>& normal_world, double snap_degrees);
    // Measure tool (desktop GLGizmoMeasure), read-only; nothing is changed or
    // checkpointed. measure_pick casts a world ray (from the camera through the
    // touch) at every model part, takes the nearest hit on the full-resolution
    // mesh, and returns the feature under it: mode "feature" (vertex, edge,
    // circle or plane, as desktop hovers), "plane" or "point". The feature is
    // kept by id until the next edit. Returns {"hit":false} or
    // {"hit":true,"id","object_id","instance_id","feature":{type,…},"hit_point"}.
    std::string measure_pick(const std::array<double, 3>& origin, const std::array<double, 3>& direction,
                             const std::string& mode);
    // Desktop get_measurement between two picked features; `center` uses an
    // edge's midpoint or a circle's centre instead. Returns {"angle_deg"?,
    // "distance"?, "perpendicular", "direct_distance"?, "xyz"?, "from"?, "to"?}.
    std::string measure_between(int first, int second, bool first_center, bool second_center) const;
    // Desktop's Measure assembly (GLGizmoMeasure / GLGizmoAssembly): moves
    // what the second picked feature is on (its part, within one object, or
    // its object) relative to the first. "parallel" turns its plane to face
    // the first; "center" also brings the planes' centres together;
    // "distance" puts its plane `distance_mm` from the first along the first's
    // normal; "point" brings its point onto the first's; "flip" turns it
    // half over about a line in its face; "rotate" turns it `distance_mm`
    // degrees about its face's normal. One undo step.
    std::string measure_assemble(int first, int second, const std::string& action, double distance_mm);
    // Variable layer height (desktop GLCanvas3D::LayersEditing) for one object.
    // layer_height_profile: the object's profile as (z, height) pairs, with the
    // default filled in when it has none, plus the nozzle's min/max, the base
    // layer height, the object height and the layer count.
    std::string layer_height_profile(const std::string& object_id) const;
    // One brush stroke: desktop adjust_layer_height_profile for each sample in
    // order (action 0 thicker, 1 thinner, 2 back to base, 3 smooth; strength
    // per sample, desktop 0.005 per 100 ms tick) within `band_mm`. `commit`
    // false only returns the result (live preview); true stores it as one
    // undo step. Returns the same JSON as layer_height_profile.
    struct LayerHeightSample { double z_mm; int action; double strength; };
    std::string layer_height_stroke(const std::string& object_id, const std::vector<LayerHeightSample>& samples,
                                    double band_mm, bool commit);
    // Desktop "Smooth": smooth_height_profile with radius 1..10 and keep_min.
    std::string layer_height_smooth(const std::string& object_id, int radius, bool keep_min);
    // Desktop Cut by plane (GLGizmoAdvancedCut, planar mode, no connectors).
    // The plane passes through `center_world` with its normal the Z axis
    // turned by `rotation_degrees` (X, Y, Z, as desktop's Rotation fields).
    // What happens to each side follows desktop's "After cut" choices. The
    // object is replaced by the results on the plates its copies were on, as
    // one undo step. Returns {"objects":[{"object_id","instance_id","name"}]}.
    // Parts and modifiers (docs/specs/modifiers-and-per-object-settings.md §4).
    // Types: part, negative, modifier, support_blocker, support_enforcer.
    // Shapes: cube, cylinder, hex_prism, sphere, cone. size_mm <= 0 uses
    // desktop's tenth of the larger bed side. Placement "beside" (desktop's
    // right-front corner, the default for parts) or "center" (the default for
    // the other types). Each is one undo step.
    // Shape "file" loads `path` (any model file import_file opens except SVG,
    // as geometry only) as one part named after it.
    std::string add_volume(const std::string& object_id, const std::string& instance_id, const std::string& type,
                           const std::string& shape, double size_mm, const std::string& placement, const std::string& name,
                           const std::string& path);
    int delete_volumes(const std::string& object_id, const std::vector<std::string>& volume_ids);
    // Desktop's Split: "objects" makes each separate piece its own object on
    // the same plates (a one-part object is split into pieces first);
    // "parts" splits one part (`volume_id`, or the object's only solid part)
    // into a part per piece. One undo step. Returns the new objects or the
    // part count.
    std::string split(const std::string& object_id, const std::string& volume_id, const std::string& to);
    // Desktop's Assemble: the objects become one object named "Assembly"
    // with all their parts where they were, on the first one's plate. One
    // undo step. Returns the new object.
    std::string assemble(const std::vector<std::string>& object_ids);
    // Concatenate a multipart object into one solid part; one undo step.
    std::string merge_parts(const std::string& object_id, bool discard_part_assembly_poses = false);
    // Desktop's Mesh Boolean in object mode: each object's solid parts united,
    // then "union" or "intersection" of all of `a`, or "difference": each of
    // `a` minus the union of `b`. One new object, named after the first,
    // replaces the inputs on their plate; `keep_originals` keeps B (difference)
    // or all of them (union, intersection). One undo step.
    std::string mesh_boolean_objects(const std::vector<std::string>& a, const std::vector<std::string>& b,
                                     const std::string& operation, bool keep_originals);
    // Desktop's Mesh Boolean in part mode (one object): "union" or
    // "intersection" of the parts of `a` into one part, or "difference":
    // each part of `a` minus every part of `b`, in turn. The inputs go unless
    // `keep_originals` (B always stays then). One undo step.
    std::string mesh_boolean_parts(const std::string& object_id, const std::vector<std::string>& a, const std::vector<std::string>& b,
                                   const std::string& operation, bool keep_originals);
    // Desktop's Simplify model: each solid part (or `volume_id`) keeps
    // `keep_fraction` (0.01-1) of its triangles, with upstream's quadric edge
    // collapse. Paint on a simplified part is cleared, as desktop does. One
    // undo step. Returns triangles before and after, and whether paint went.
    // `max_error` > 0 is desktop's Detail level instead (0.001 extra high ...
    // 1 extra low; `keep_fraction` is then ignored). `replace_previous`: when
    // the last undo step is this object's simplify and nothing changed since,
    // that step is replaced, computed from the mesh before it, so trying
    // several amounts leaves one undo step.
    std::string simplify(const std::string& object_id, const std::string& volume_id, double keep_fraction,
                         double max_error = 0, bool replace_previous = false);
    // Drops the simplify step `replace_previous` would replace (Cancel in the
    // simplify panel): the mesh from before it returns and no Redo is left.
    // False when the last step is not that simplify any more.
    bool discard_simplify(const std::string& object_id);
    // Bambu's own mesh repair (TextureToColor/Repair.hpp: polygon-soup repair,
    // consistent orientation, stitched borders, small holes closed) on the
    // object's parts that report errors, or on `volume_id`. Applied only to a
    // part that ends with fewer errors; paint on it is cleared. One undo step.
    // Returns the error counts before and after.
    std::string repair_mesh(const std::string& object_id, const std::string& volume_id);
    // Desktop's Subdivision mesh (ObjectList::smooth_mesh, "Lost color"): each
    // target triangle becomes four, smoothed; paint is cleared. One undo step.
    std::string subdivide(const std::string& object_id, const std::string& volume_id);
    // Desktop's Replace with STL (Plater::priv::replace_volume_with_stl): the
    // part's mesh from a one-part mesh file (STL, OBJ, AMF, STEP, glTF, ...),
    // keeping its place, type and settings.
    std::string replace_volume(const std::string& object_id, const std::string& volume_id, const std::string& path);
    // Desktop's Calibration menu (Plater::calib_flowrate / calib_temp /
    // calib_pa / calib_retraction / calib_VFA): a new project with the test
    // model and desktop's settings; slicing then varies the value by height.
    // `mode` is flow_rate (pass 1 or 2), temperature, pa_tower, pa_line,
    // retraction or vfa. Like opening a project, it clears undo.
    // The flow dynamics wizard (desktop CalibrationWizard and CalibUtils) adds,
    // through `options`: mode auto_pa_line (calib_generic_auto_pa_cali: Bambu's
    // auto_pa_line_*.3mf, one test line per filament, which the printer prints
    // and measures itself) and pa_line / pa_pattern on a chosen nozzle,
    // filament and plate with the line values printed. Those use the system
    // printer preset for the nozzle (of options.printer's model, the connected
    // printer; the open project's model when it is not given) and its default
    // process with the chosen filament presets, as desktop does. On a printer
    // with a hotend rack each filament is pinned to one hotend (desktop's
    // Nozzle Manual grouping), so filaments that share a hotend never plan a
    // hotend change between them. Their result's calibration
    // "title" is Bambu's job name (auto_pa_line_calib_mode, pa_line_calib_mode,
    // pa_pattern_calib_mode). The calibration settings reach a slice only
    // through this project's calibration mode; other projects are untouched.
    std::string calibrate(const std::string& mode, double start, double end, double step, int pass,
                          const CalibrationOptions& options = {});
    // Desktop's preview-only G-code (Plater::load_gcode): the file's moves as a
    // display preview in `output_directory`. Read-only; the project is untouched.
    // A sliced 3MF (.gcode.3mf) shows its Metadata/plate_N.gcode: `plate`
    // (1-based) or the lowest sliced plate when 0, extracted beside the
    // preview; the result adds "plates", "plate" and "gcode_path".
    std::string gcode_preview(const std::string& path, const std::string& output_directory, int plate = 0, bool binary_overview = false, std::size_t binary_segment_limit = 2000000,
                              std::size_t max_preview_segments = 200000);
    // Desktop's Export toolpaths as OBJ (LegacyRenderer::export_toolpaths_to_obj):
    // a G-code file's extrusions as desktop's solid beads, coloured as Preview
    // shows them, at `obj_path` with a .mtl beside it. Read-only. `options`
    // (JSON): first_layer/last_layer (Preview's 0-based layers), last_line (the
    // top layer stops at that G-code line; 0 = whole layer), hidden_roles,
    // hidden_tools, color {mode material|feature|range, palette [[r,g,b]…],
    // value (a range scheme's column), range [low, high]}.
    std::string export_toolpaths_obj(const std::string& gcode_path, const std::string& obj_path, const std::string& options) const;
    // Desktop's Export as STL: the object's solid parts as placed (its first
    // copy), one binary STL at `path`. Changes nothing. Returns the triangles.
    std::size_t export_stl(const std::string& object_id, const std::string& path) const;
    // Desktop's Export all objects as one STL / as STLs (Plater::export_stl):
    // every object's solid parts at every copy. `separate`: one file per
    // object in the folder `path`, named after it; else one STL at `path`.
    // `boolean`: negative parts are subtracted first (combine_mesh_fff); an
    // object whose boolean fails keeps its parts and is named in "fallbacks".
    std::string export_stl_all(const std::string& path, bool separate, bool boolean) const;
    // Desktop's Copy (Selection::copy_to_clipboard): whole objects (parts,
    // settings, paint, ranges, the first copy) to a clipboard that outlives
    // the project. Returns each one's footprint {width, depth} for placing.
    std::string copy_objects(const std::vector<std::string>& object_ids);
    // Desktop's File › New Project: an empty plate with the printer, filament
    // and process in use; undo history cleared, like opening a project.
    std::string new_project();
    // Atomically restore an empty owned project from its base archive and optional setup.
    void restore_empty_project(const std::string& path, const std::string& setup_json = "");
    // Atomically load a verified single-plate checkpoint and replay bounded instance translations.
    std::string restore_translated_project(const std::string& path, const std::string& journal_json);
    // Desktop's Invalidate cut info: the object and every part cut with it
    // become ordinary objects (connector links dropped). One undo step.
    bool invalidate_cut(const std::string& object_id);
    // Desktop's Convert from inch / Restore to inch / Convert from meter /
    // Restore to meter (ModelObject::convert_units): `type` is from_inch,
    // to_inch, from_meter or to_meter. Returns the new object's ID. One undo step.
    std::string convert_units(const std::string& object_id, const std::string& type);
    // Desktop's Paste: the clipboard's objects onto the active plate, each
    // centred at its XY in `centers`, with filament choices the project lacks
    // reset (normalize_pasted_object_filament_config). One undo step.
    std::string paste_objects(const std::vector<std::array<double, 2>>& centers);
    // Desktop's Brim ears (GLGizmoBrimEars): "add" an ear at a plate point
    // (world mm), "remove" one by index, "clear", or "auto" (ears at the
    // first layer's sharp corners: max_angle degrees, detection_radius mm).
    // Adding turns the object's brim to painted ears. One undo step each.
    std::string brim_ears(const std::string& object_id, const std::string& action, const std::array<double, 2>& position,
                          int index, double diameter_mm, double max_angle, double detection_radius);
    // Desktop's Text (emboss): `text` in the font file at `font_path`, letters
    // `size_mm` high and `depth_mm` deep, as a raised part ("part"), engraved
    // ("negative") or a modifier, flat on the object's top ("top") or standing
    // on its front ("front"). One undo step. Returns the new part.
    // Desktop's Text tool's extras: turned about its own axis, letter
    // spacing, and laid on a tapped surface point (world position and normal)
    // instead of the top or front.
    struct TextOptions {
        double rotation_deg = 0, char_gap_mm = 0;
        std::optional<std::array<double, 3>> position, normal;
        std::string font_name;
    };
    std::string add_text(const std::string& object_id, const std::string& instance_id, const std::string& text,
                         const std::string& font_path, double size_mm, double depth_mm, const std::string& type,
                         const std::string& placement, const TextOptions& options);
    // Desktop's text edit: the part's letters made again where they are
    // (its text info names what they were). One undo step.
    std::string edit_text(const std::string& object_id, const std::string& volume_id, const std::string& text,
                          const std::string& font_path, double size_mm, double depth_mm, const std::string& type,
                          const TextOptions& options);
    // Desktop's SVG: the file's filled shapes (NanoSVG, as the SVG gizmo),
    // `width_mm` wide and `depth_mm` deep, raised, engraved or a modifier, on
    // the top or the front. One undo step. Returns the new part.
    // `options` turns it (rotation_deg) and can lay it on a surface point;
    // the drawing is kept on the part (desktop's EmbossShape) for edit_svg.
    std::string add_svg(const std::string& object_id, const std::string& instance_id, const std::string& svg_path,
                        double width_mm, double depth_mm, const std::string& type, const std::string& placement,
                        const std::string& name, const TextOptions& options);
    // Desktop's SVG edit: the kept drawing made again at a new width, depth
    // or type, where it is. One undo step.
    std::string edit_svg(const std::string& object_id, const std::string& volume_id, double width_mm, double depth_mm,
                         const std::string& type);
    // Desktop's Mesh boolean between two parts of one object (mcut, as the
    // gizmo): "union", "difference" (a minus b) or "intersection". The result
    // replaces part a, keeping its type, name and settings; b goes. Paint on
    // a can't follow the new mesh. One undo step. Returns the new part.
    std::string mesh_boolean(const std::string& object_id, const std::string& a, const std::string& b, const std::string& operation);
    // Desktop's Height range modifier (the object's layer_config_ranges):
    // "add" appends 2 mm after the last range (the first is 0-2 mm) with the
    // object's layer height; "edit" moves `range` to `to`; "delete" removes
    // it. Ranges never overlap. One undo step each. Returns the ranges.
    std::string layer_range(const std::string& object_id, const std::string& action, const std::array<double, 2>& range,
                            const std::array<double, 2>& to);
    bool set_volume_type(const std::string& object_id, const std::vector<std::string>& volume_ids, const std::string& type);
    void transform_volume(const std::string& object_id, const std::string& volume_id, const std::array<double, 3>& offset,
                          const std::array<double, 3>& rotation_degrees, const std::array<double, 3>& scale);
    void set_volume_filament(const std::string& object_id, const std::vector<std::string>& volume_ids, int filament);
    void rename_volume(const std::string& object_id, const std::string& volume_id, const std::string& name);
    // Painting (docs/specs/painting.md, core/PaintSession.hpp). One session at
    // a time on one object's solid parts; strokes undo inside the session; Done
    // writes the paint back as one undo step. Kinds: supports, colour, seam.
    // States: 0 erase; supports and seam 1 enforce, 2 block; colour 1..N filament.
    std::string paint_begin(const std::string& object_id, const std::string& instance_id, const std::string& kind);
    // Read-only state used to replay an acknowledged FIFO paint operation.
    std::string paint_state();
    std::string paint_section(const std::string& object_id, const std::string& instance_id, const std::vector<double>& plane);
    struct PaintRay { std::array<double, 3> origin, direction; };
    // Tools: circle, sphere; colour also triangle, height, fill; supports fill.
    // Fill angle 0-90° (colour: negative fills the whole touched colour),
    // height range 0.1-50 mm, supports' overhang-only angle 0-90° (0 off).
    // section: desktop's Section view, world points with (x, y, z)·p > w cut away; empty = off.
    struct PaintToolOptions { double angle_deg = 30, height_mm = 2, overhang_deg = 0; std::vector<double> section; };
    // Desktop's Gap fill: patches smaller than `area_mm2` (0-5) take a
    // neighbour's state; one in-session undo step.
    std::string paint_gap_fill(double area_mm2);
    std::string paint_stroke(const std::vector<PaintRay>& rays, const std::array<double, 3>& camera, const std::string& tool,
                             double radius_mm, int state, bool stroke_start, const PaintToolOptions& options);
    std::string paint_step(bool redo);
    std::string paint_erase_all();
    std::string paint_end(bool commit);
    enum class CutOrientation { keep, place_on_cut, flip };
    // Desktop's connectors on the cut face: a plug (a peg on the lower part,
    // a hole in the upper), a dowel (holes in both and a separate pin), a
    // snap or a thread. `position` is in world mm on the plane; size is
    // across, depth along the normal; tolerances are mm added to the hole
    // (0-2, desktop's sliders). Snap gap and bulge are fractions of the size.
    struct CutConnectorSpec {
        std::array<double, 3> position{0, 0, 0};
        std::string type = "plug", shape = "circle", style = "prism";
        double size_mm = 2.5, depth_mm = 3, size_tolerance = 0, depth_tolerance = 0.1;
        double snap_gap = 0.3, snap_bulge = 0.15;
    };
    struct CutOptions {
        bool keep_upper = true, keep_lower = true, cut_to_parts = false;
        CutOrientation upper = CutOrientation::place_on_cut, lower = CutOrientation::keep;
        std::vector<CutConnectorSpec> connectors;
        // Desktop's Dovetail mode (tongue and groove): 0 depth/width take
        // desktop's defaults from the object's size; angles in degrees.
        bool dovetail = false;
        double groove_depth_mm = 0, groove_width_mm = 0, flap_angle_deg = 60, groove_angle_deg = 0;
        double groove_depth_tolerance = 0.1, groove_width_tolerance = 0.1;
        // Desktop's part selection ("Assign the part to the other side"):
        // each piece above (true) or below, in cut_pieces' order. Empty
        // leaves every piece on the side the plane puts it.
        std::vector<bool> piece_sides;
    };
    std::string cut(const std::string& object_id, const std::string& instance_id, const std::array<double, 3>& center_world,
                    const std::array<double, 3>& rotation_degrees, const CutOptions& options);
    // The cut face for a plane (desktop's clipper islands): the solid parts'
    // section as polygons in the plane's own mm (x, y along its axes, from
    // `center_world`), each an outline with its holes. Read-only.
    std::string cut_section(const std::string& object_id, const std::string& instance_id, const std::array<double, 3>& center_world,
                            const std::array<double, 3>& rotation_degrees);
    // Desktop's PartSelection: the pieces a plane cuts the object into (each
    // solid part split into what holds together), which side each is on, its
    // world bounds and, for pieces up to 30 000 triangles, its world-space
    // triangles (9 numbers each) to draw and pick. Read-only.
    std::string cut_pieces(const std::string& object_id, const std::string& instance_id, const std::array<double, 3>& center_world,
                           const std::array<double, 3>& rotation_degrees);
    // Write a fresh Bambu project, reopen it, and verify supported semantic
    // fields before replacing destination. Throws on any verification failure.
    // `verify` false (automatic recovery copies only) skips the reopen and
    // semantic comparison; the write itself and its safety checks still run.
    std::string save_project(const std::string& path, bool verify = true);
    // Slices one plate (-1 = active) from that plate's instances in
    // plate-local coordinates; preview, report and package (Metadata/
    // plate_<index+1>.gcode) all describe that plate.
    DocumentSliceResult slice(const std::string& output_directory,
                              unsigned max_workers = 2,
                              DocumentProgressCallback progress = {},
                              std::size_t max_preview_segments = 200000,
                              std::optional<DocumentPackageRequest> package = {},
                              int plate = -1,
                              PrintPackage::CapturedPlate* collection_capture = nullptr,
                              bool binary_overview = false);
    DocumentSliceResult revalidate_slice(const std::string& token, int plate, std::uint64_t expected_revision,
                                        const std::string& output_directory, std::optional<DocumentPackageRequest> package = {});
    // One all-or-nothing collection of every nonempty plate, with empty plate
    // records retained. The result is export-only, never one printable plate.
    DocumentSliceResult slice_all_package(const std::string& output_directory,
                                         unsigned max_workers,
                                         DocumentProgressCallback progress,
                                         DocumentPackageRequest package);
    // Indices of plates that currently hold at least one instance.
    std::string plate_summary_json() const;
    void cancel() noexcept;
    // Call once at UI/job admission, before enqueueing the worker. Never reset
    // inside slice(): a cancellation arriving while queued must be retained.
    void prepare_operation() noexcept;
    std::uint64_t revision() const noexcept;

    // Deterministic actual upstream model used by the standalone integration
    // runner: bridge, second-material insert, painted support/seam/material
    // annotations, modifier and adaptive layers. Applies no printer profile.
    void create_parity_fixture();
private:
    std::string calibrate_auto_pa_line(const CalibrationOptions& options);
    struct State;
    static nlohmann::json snapshot_value(State& state, bool include_mesh, std::size_t max_triangles,
                                         const std::string& unless_geometry, const std::string* known_colour_paint,
                                         bool binary_mesh, const std::function<void()>& check_cancel);
    std::unique_ptr<State> state_;
};
} // namespace Studio
