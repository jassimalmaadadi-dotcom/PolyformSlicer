#pragma once

#include <set>
#include <string>

namespace Studio {

// Identity, topology, colours and project placement are not preset edits
// (desktop also skips the selection-describing keys full_config writes,
// PresetBundle.cpp:3544-3549). Shared by preset_edits, preset_modified and
// saving a user preset (which keeps the source preset's values for these).
inline const std::set<std::string>& preset_identity_keys() {
    static const std::set<std::string> keys{
        "printer_settings_id", "print_settings_id", "filament_settings_id", "filament_ids", "filament_self_index",
        "filament_map", "filament_volume_map", "filament_map_mode", "filament_nozzle_map", "nozzle_volume_type",
        "default_nozzle_volume_type", "extruder_nozzle_stats", "extruder_nozzle_stats_new", "extruder_nozzle_count",
        "extruder_nozzle_volume_type", "extruder_max_nozzle_count", "extruder_type", "nozzle_diameter",
        "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant", "filament_extruder_variant",
        "curr_bed_type", "inherits", "compatible_printers", "compatible_printers_condition", "compatible_prints",
        "compatible_prints_condition", "filament_colour", "default_filament_colour", "filament_multi_colour", "filament_colour_type",
        "filament_type", "filament_vendor", "wipe_tower_x", "wipe_tower_y",
        "inherits_group", "different_settings_to_system", "compatible_machine_expression_group",
        "compatible_process_expression_group", "print_compatible_printers"};
    return keys;
}

} // namespace Studio
