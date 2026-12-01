#pragma once

// Pure plate logic ported from Bambu Studio's GUI PartPlate/PartPlateList
// (src/slic3r/GUI/PartPlate.hpp:38-50, PartPlate.cpp:59, :4636-4686,
// :5594-5608) and the plate-settings key rules (PartPlate.cpp:178-367,
// :3877-3940, :3126-3168; PlateSettingsDialog.cpp). No GUI, no rendering:
// the native document owns PlateData records and calls these helpers.

#include <libslic3r/PrintConfig.hpp>
#include <libslic3r/Point.hpp>

#include <algorithm>
#include <climits>
#include <cmath>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace Studio::plates {

// PartPlate.hpp:36 MAX_PLATE_COUNT
inline constexpr int max_count = 36;
// PartPlate.cpp:59 LOGICAL_PART_PLATE_GAP
inline constexpr double logical_gap = 1. / 5.;
// PlateSettingsDialog.cpp:6-7 (End = INT_MAX - 1, minimum begin layer 2)
inline constexpr int sequence_end_layer = INT_MAX - 1;
inline constexpr int sequence_min_layer = 2;
// PartPlate.cpp:776-787 / PlateSettingsDialog.cpp:689-790
inline constexpr std::size_t max_name_bytes = 250;

// compute_colum_count (PartPlate.hpp:38-50), including its float rounding.
inline int column_count(int count) {
    if (count <= 0) return 1;
    const float value = std::sqrt(float(count));
    const float rounded = std::round(value);
    return value > rounded ? int(rounded) + 1 : int(rounded);
}

struct Grid {
    int count = 1;
    int cols = 1;
    // PartPlateList m_plate_width/m_plate_depth: integer logical plate size.
    double width = 256, depth = 256;
    double stride_x = 256 * (1 + logical_gap), stride_y = 256 * (1 + logical_gap);
    // Printable-area bounding box in plate-local coordinates.
    Slic3r::Vec2d bed_min = Slic3r::Vec2d::Zero(), bed_max = Slic3r::Vec2d(256, 256);
};

// Plater.cpp:18148-18152 sizes the plate list from the bed's printable
// bounding box (which always includes the 30 mm origin axes and is widened
// by the axis tip radius, then narrowed by it again). reset_size takes ints.
inline Grid grid(const Slic3r::DynamicPrintConfig& config, int count) {
    Grid result;
    result.count = std::max(1, count);
    result.cols = column_count(result.count);
    const auto* area = config.option<Slic3r::ConfigOptionPoints>("printable_area");
    if (area && area->values.size() >= 3) {
        Slic3r::Vec2d low = area->values.front(), high = low;
        for (const auto& point : area->values) {
            if (!point.allFinite()) throw std::runtime_error("The printer's bed shape is invalid");
            low = low.cwiseMin(point); high = high.cwiseMax(point);
        }
        result.bed_min = low; result.bed_max = high;
        // Bed3D::calc_printable_bounding_box merges the 30 mm axes at the origin.
        const double axes = 30.0;
        const double width = std::max(high.x(), axes) - std::min(low.x(), axes);
        const double depth = std::max(high.y(), axes) - std::min(low.y(), axes);
        if (!(width > 0) || !(depth > 0)) throw std::runtime_error("The printer's bed shape is invalid");
        result.width = double(int(width));
        result.depth = double(int(depth));
    }
    result.stride_x = result.width * (1. + logical_gap);
    result.stride_y = result.depth * (1. + logical_gap);
    return result;
}

// PartPlateList::compute_shape_position (PartPlate.cpp:4673-4686).
inline Slic3r::Vec2d origin(const Grid& grid, int index) {
    const int row = index / grid.cols, col = index % grid.cols;
    return Slic3r::Vec2d(col * grid.stride_x, -row * grid.stride_y);
}

// World-space printable rectangle of plate `index`.
inline bool contains(const Grid& grid, int index, const Slic3r::Vec2d& world_point, double tolerance = 0) {
    const auto local = world_point - origin(grid, index);
    return local.x() >= grid.bed_min.x() - tolerance && local.y() >= grid.bed_min.y() - tolerance &&
           local.x() <= grid.bed_max.x() + tolerance && local.y() <= grid.bed_max.y() + tolerance;
}

// Plater::has_illegal_filename_characters (Plater.cpp:372-385) and
// PartPlate::set_plate_name's remove_invisible_ascii.
inline std::string validated_name(const std::string& requested) {
    for (const char* illegal = "<>:/\\|?*\""; *illegal; ++illegal)
        if (requested.find(*illegal) != std::string::npos)
            throw std::invalid_argument("Plate names cannot contain < > : / \\ | ? * or quotation marks");
    for (const char* escaped : {"&lt;", "&gt;", "&amp;", "&quot;", "&apos;"})
        if (requested.find(escaped) != std::string::npos)
            throw std::invalid_argument("Plate names cannot contain XML escape sequences");
    std::string name;
    for (unsigned char c : requested) if (c >= 0x20 && c != 0x7f) name.push_back(char(c));
    if (name.size() > max_name_bytes) throw std::invalid_argument("Plate names are limited to 250 characters");
    return name;
}

// The plate-settings keys Bambu stores on PartPlate::m_config and writes to
// Metadata/model_settings.config (bbs_3mf.cpp:8482-8523).
inline const std::vector<std::string>& setting_keys() {
    static const std::vector<std::string> keys{"curr_bed_type", "print_sequence", "spiral_mode",
        "first_layer_print_sequence", "other_layers_print_sequence", "other_layers_print_sequence_nums"};
    return keys;
}

struct LayerRange { int begin = sequence_min_layer; int end = sequence_end_layer; std::vector<int> order; };

// Flat ParameterUtils encoding: [b1,e1,o1...,b2,e2,o2...], all blocks equal.
inline std::vector<LayerRange> decode_other_layers(const std::vector<int>& flat, int count) {
    std::vector<LayerRange> ranges;
    if (count <= 0 || flat.empty() || flat.size() % std::size_t(count) != 0) return ranges;
    const std::size_t block = flat.size() / std::size_t(count);
    if (block < 3) return ranges;
    for (int i = 0; i < count; ++i) {
        LayerRange range;
        const auto start = flat.begin() + std::ptrdiff_t(i * block);
        range.begin = start[0]; range.end = start[1];
        range.order.assign(start + 2, start + std::ptrdiff_t(block));
        ranges.push_back(std::move(range));
    }
    return ranges;
}

// Desktop dialog requires an order for every physical filament (1-based).
inline void require_order(const std::vector<int>& order, std::size_t filaments, const char* what) {
    if (order.size() != filaments) throw std::invalid_argument(std::string(what) + " must list every project filament once");
    std::set<int> seen;
    for (int id : order)
        if (id < 1 || std::size_t(id) > filaments || !seen.insert(id).second)
            throw std::invalid_argument(std::string(what) + " must list every project filament once");
}

// PlateSettingsDialog.cpp:12-26 / :244-273: rows sort by begin then end,
// every begin/end is >= 2 or End, and begin <= end.
inline std::vector<int> encode_other_layers(std::vector<LayerRange> ranges, std::size_t filaments) {
    if (ranges.empty()) throw std::invalid_argument("Other layers filament sequence needs at least one layer range");
    for (auto& range : ranges) {
        if (range.begin == INT_MAX) range.begin = sequence_end_layer;
        if (range.end == INT_MAX) range.end = sequence_end_layer;
        if (range.begin < sequence_min_layer || range.end < sequence_min_layer)
            throw std::invalid_argument("Please input layer value (>= 2).");
        if (range.begin > range.end) throw std::invalid_argument("A layer range must start before it ends");
        require_order(range.order, filaments, "Each layer range's filament sequence");
    }
    std::stable_sort(ranges.begin(), ranges.end(), [](const LayerRange& a, const LayerRange& b) {
        return a.begin != b.begin ? a.begin < b.begin : a.end < b.end;
    });
    std::vector<int> flat;
    for (const auto& range : ranges) {
        flat.push_back(range.begin); flat.push_back(range.end);
        flat.insert(flat.end(), range.order.begin(), range.order.end());
    }
    return flat;
}

// PartPlate.cpp:841-857 "changed" indicator for "Customize current plate".
inline bool has_overrides(const Slic3r::DynamicPrintConfig& plate) {
    for (const auto& key : setting_keys()) if (plate.has(key)) return true;
    return false;
}

} // namespace Studio::plates
