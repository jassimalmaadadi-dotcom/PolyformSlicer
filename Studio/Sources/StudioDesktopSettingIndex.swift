import Foundation

/// Resolves source layout indices only for non-material scalar-vector controls.
/// Strings, geometry, grouped vectors and scalar definitions bypass this resolver.
/// It deliberately does not infer an active hybrid variant.
enum StudioDesktopSettingIndex {
    enum Resolution: Equatable {
        case wholeValue
        case element(Int)
        case unsupported(String)
    }

    // Exact pinned PrintConfig.cpp:7712–7721, printer_extruder_options.
    static let physicalExtruderKeys: Set<String> = [
        "extruder_type", "nozzle_diameter", "default_nozzle_volume_type",
        "extruder_printable_area", "extruder_printable_height", "min_layer_height",
        "max_layer_height", "extruder_max_nozzle_count"
    ]
    // Exact pinned PrintConfig.cpp:7723–7747, printer_options_with_variant_1.
    static let printerVariantKeys: Set<String> = [
        "nozzle_volume", "retraction_length", "z_hop", "retract_lift_above", "retract_lift_below",
        "z_hop_types", "retraction_speed", "deretraction_speed", "retraction_minimum_travel",
        "retract_when_changing_layer", "wipe", "wipe_distance", "retract_before_wipe",
        "retract_length_toolchange", "retract_restart_extra", "retract_restart_extra_toolchange",
        "long_retractions_when_cut", "retraction_distances_when_cut", "printer_extruder_id",
        "printer_extruder_variant", "hotend_cooling_rate", "hotend_heating_rate", "nozzle_flush_dataset"
    ]
    // Exact pinned PrintConfig.cpp:7750–7766, printer_options_with_variant_2.
    static let motionVariantKeys: Set<String> = [
        "machine_max_acceleration_x", "machine_max_acceleration_y", "machine_max_acceleration_z",
        "machine_max_acceleration_e", "machine_max_acceleration_extruding", "machine_max_acceleration_retracting",
        "machine_max_acceleration_travel", "machine_max_speed_x", "machine_max_speed_y", "machine_max_speed_z",
        "machine_max_speed_e", "machine_max_jerk_x", "machine_max_jerk_y", "machine_max_jerk_z", "machine_max_jerk_e"
    ]

    // Exact pinned PrintConfig.cpp:7619–7661, print_options_with_variant.
    static let processVariantKeys: Set<String> = [
        "initial_layer_speed", "initial_layer_infill_speed", "outer_wall_speed", "inner_wall_speed",
        "small_perimeter_speed", "small_perimeter_threshold", "sparse_infill_speed", "internal_solid_infill_speed",
        "vertical_shell_speed", "top_surface_speed", "enable_overhang_speed", "overhang_1_4_speed",
        "overhang_2_4_speed", "overhang_3_4_speed", "overhang_4_4_speed", "overhang_totally_speed",
        "enable_height_slowdown", "slowdown_start_height", "slowdown_start_speed", "slowdown_start_acc",
        "slowdown_end_height", "slowdown_end_speed", "slowdown_end_acc", "bridge_speed", "gap_infill_speed",
        "support_speed", "support_interface_speed", "travel_speed", "travel_speed_z", "default_acceleration",
        "travel_acceleration", "travel_short_distance_acceleration", "initial_layer_travel_acceleration",
        "initial_layer_acceleration", "outer_wall_acceleration", "inner_wall_acceleration", "sparse_infill_acceleration",
        "top_surface_acceleration", "print_extruder_id", "print_extruder_variant", "top_solid_infill_flow_ratio"
    ]

    /// Tab.cpp:8373–8383 preserves physical indices but remaps other fields by
    /// variant. PresetBundle.cpp:3327–3328 compacts resolved printer variants;
    /// PrintConfig.cpp:8925–8954 may retain several variants for a hybrid nozzle.
    /// Only the unambiguous compact IDs 1...N support direct native controls.
    static func resolve(key: String, sourceIndex: String?, extruderIndex: Int?,
                        motionExtruderIndex: Int?, processExtruderIndex: Int = 0,
                        values: [String: String]) -> Resolution {
        guard let sourceIndex else { return .wholeValue }
        let physical = physicalExtruderKeys.contains(key)
        let variant = printerVariantKeys.contains(key)
        let motion = motionVariantKeys.contains(key)
        let process = processVariantKeys.contains(key)
        guard physical || variant || motion || process else {
            return .unsupported("Can't edit this per nozzle here.")
        }
        guard let nozzles = tokens(values["nozzle_diameter"]), !nozzles.isEmpty else {
            return .unsupported("The selected printer does not provide a valid nozzle layout.")
        }
        let count = nozzles.count
        if !physical {
            guard let ids = tokens(values[process ? "print_extruder_id" : "printer_extruder_id"]),
                  ids.count == count, ids.enumerated().allSatisfy({ Int($0.element) == $0.offset + 1 }) else {
                return .unsupported("Can't edit this per nozzle here.")
            }
        }
        let index: Int
        let expectedCount: Int
        if process {
            // TabPrint::build uses source slot 0. Tab::switch_excluder replaces
            // it with the selected process variant; it is not a fixed slot 0.
            guard sourceIndex == "0", (0..<count).contains(processExtruderIndex) else {
                return .unsupported("Select an available extruder before editing this process value.")
            }
            index = processExtruderIndex
            expectedCount = count
        } else if motion {
            // PrintConfig.cpp:8984–9021 preserves Normal/Silent adjacent cells
            // at variantIndex * 2 + modeIndex. A physical selection is required.
            guard let extruder = motionExtruderIndex, (0..<count).contains(extruder),
                  let mode = Int(sourceIndex), (0...1).contains(mode) else {
                return .unsupported("Select an available extruder and motion mode before editing this value.")
            }
            index = extruder * 2 + mode
            expectedCount = count * 2
        } else {
            let requested = sourceIndex == "extruder_idx" ? extruderIndex : Int(sourceIndex)
            guard let requested, (0..<count).contains(requested) else {
                return .unsupported("This source row does not identify an available extruder.")
            }
            index = requested
            expectedCount = count
        }
        guard let entries = tokens(values[key]), entries.count == expectedCount else {
            return .unsupported("This value does not have the expected number of entries for the selected printer.")
        }
        return .element(index)
    }

    private static func tokens(_ raw: String?) -> [String]? {
        guard let raw else { return nil }
        let values = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return values.isEmpty || values.contains(where: \.isEmpty) ? nil : values
    }
}
