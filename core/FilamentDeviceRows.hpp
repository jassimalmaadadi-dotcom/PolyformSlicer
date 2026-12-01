#pragma once

#include <libslic3r/PresetBundle.hpp>
#include <algorithm>
#include <functional>
#include <map>
#include <numeric>
#include <string>
#include <vector>

namespace Studio {
namespace detail {

// Desktop concatenates these lists without padding. The exact named parent
// presets still know the boundaries that the flat project option omits.
inline std::map<std::string, std::vector<std::size_t>>
filament_device_widths(const Slic3r::PresetBundle& bundle, const std::vector<std::string>& names) {
    std::map<std::string, std::vector<std::size_t>> result;
    for (const auto& name : names) {
        const auto* preset = bundle.filaments.find_preset(name, false);
        if (!preset || preset->name != name || preset->is_default) return {};
        for (const auto& key : Slic3r::filament_dev_options) {
            const auto* option = dynamic_cast<const Slic3r::ConfigOptionVectorBase*>(preset->config.option(key));
            if (option) result[key].push_back(option->size());
        }
    }
    return result;
}

inline std::size_t legacy_device_width(const std::string& key, std::size_t width) {
    if ((key == "filament_dev_ams_drying_temperature" || key == "filament_dev_ams_drying_time") && width == 8) return 4;
    if ((key == "filament_dev_ams_drying_heat_distortion_temperature" ||
         key == "filament_dev_drying_softening_temperature") && width == 4) return 1;
    if (key == "filament_dev_ams_drying_ams_limitations" && width == 4) return 2;
    return width;
}

inline std::vector<std::size_t> device_row_offsets(const std::map<std::string, std::vector<std::size_t>>& shapes,
                                                   const std::string& key, std::size_t count, std::size_t total) {
    if (count == 0) return {};
    std::vector<std::size_t> offsets(count + 1);
    const auto found = shapes.find(key);
    if (found != shapes.end() && found->second.size() == count) {
        const auto& widths = found->second;
        std::partial_sum(widths.begin(), widths.end(), offsets.begin() + 1);
        if (offsets.back() == total) return offsets;
        for (std::size_t slot = 0; slot < count; ++slot)
            offsets[slot + 1] = offsets[slot] + legacy_device_width(key, widths[slot]);
        if (offsets.back() == total) return offsets;
        // A divisible total alone cannot identify variable-width rows.
        // A one-cell working view and the older uniform device schemas
        // are the other representations we can actually identify.
        const bool mixed = std::adjacent_find(widths.begin(), widths.end(), std::not_equal_to<std::size_t>{}) != widths.end();
        const std::size_t legacy_uniform = key == "filament_dev_ams_drying_ams_limitations" ? 2 :
            (key == "filament_dev_ams_drying_temperature" || key == "filament_dev_ams_drying_time") ? 4 : 1;
        if (mixed && total != count && total != count * legacy_uniform) return {};
    }
    // Older projects can have uniformly sized columns from a different
    // preset generation. Retain the existing uniform layout in this case.
    if (total % count != 0) return {};
    for (std::size_t slot = 1; slot <= count; ++slot) offsets[slot] = slot * (total / count);
    return offsets;
}

} // namespace detail
} // namespace Studio
