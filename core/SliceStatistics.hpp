#pragma once

// Bambu Studio's sliced-plate statistics (GCodeViewer / PrintStatistics):
// per-filament use (length, weight, cost), flush and prime-tower amounts,
// per-feature times, normal / silent mode estimates. Read-only; added to the
// slice report under "statistics". Header-only: compiled inside
// DocumentSession.cpp (the reviewed adapter source list stays unchanged).
//
// Every number is computed with the desktop's own formula and operand types,
// so the app prints the same "%.2f" values Bambu Studio's Preview legend shows
// (slic3r/GUI/GCodeRenderer/BaseRenderer.cpp render_legend):
//  * per-filament columns (Model / Support / Flushed / Tower / Total) come from
//    GCodeProcessorResult::print_statistics volumes converted with
//    get_used_filament_from_volume (:1676-1681) using the result's float
//    filament diameters and densities;
//  * the Summary / "Total Estimation" totals and the cost come from
//    Print::print_statistics(), filled by GCode.cpp
//    DoExport::update_print_estimated_stats from total_volumes_per_extruder;
//  * line-type rows list the roles the desktop renderer collects from the moves
//    (LegacyRenderer.cpp:1674-1706) with roles_times and used_filaments_per_role.
//
// JSON shape (metric units: metres, grams, seconds; cost in the profile's
// currency per filament_cost, which is per kg):
// {
//   "schema_version": 1,
//   "filaments": [{"index": 1 (1-based), "colour": "#RRGGBB", "type": "PLA",
//                  "model_m", "model_g", "support_m", "support_g",
//                  "flushed_m", "flushed_g", "tower_m", "tower_g",
//                  "total_m", "total_g", "cost"}],
//   "columns":   {"model", "support", "flushed", "tower"}   (bools; desktop column mask)
//   "totals":    {"total_m", "total_g", "cost",              (PrintStatistics)
//                 "model_m", "model_g", "support_m", "support_g", "flushed_m", "flushed_g",
//                 "tower_m", "tower_g", "table_total_m", "table_total_g",   (legend Total row)
//                 "model_filament_m", "model_filament_g"}                    ("Model Filament")
//   "times":     {"normal_s", "prepare_s", "timelapse_s", "model_s",
//                 ["silent_s", "silent_prepare_s", "silent_model_s"]}        (silent only when estimated)
//   "roles":     [{"role", "name", "seconds", "percent", "used_m", "used_g",
//                  ["silent_seconds", "silent_percent"]}]
//   "travel":    {"seconds", "percent", ["silent_seconds", "silent_percent"]}
//   "filament_changes", "flush_filament_changes",
//   "layer_times_s": [per-layer seconds, normal mode; layer 1 without the start G-code],
//   ["layer_time_range_s": [min, max]]   (the desktop Layer Time legend range)
// }

#include <libslic3r/ExtrusionEntity.hpp>
#include <libslic3r/GCode/GCodeProcessor.hpp>
#include <libslic3r/Print.hpp>
#include <libslic3r/libslic3r.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace Studio {
namespace slice_statistics_detail {

// The 2.9.1 processor timestamps moves with cumulative seconds. Attribute
// only the increment on an extrusion, once per source move (never per arc
// subdivision, sampled row or layer). Untimed markers carry zero. Travel,
// load/unload and other overhead are deliberately outside this estimate.
struct PreviewExtrusionTimes {
    struct Mode {
        float previous = 0;
        bool valid = true;
        std::array<double, 256> by_slot{};
    };
    std::array<Mode, 2> modes{};

    void include(const Slic3r::GCodeProcessorResult::MoveVertex& move) {
        for (std::size_t i = 0; i < modes.size(); ++i) {
            auto& mode = modes[i];
            const float end = move.time[i];
            if (!mode.valid || end == 0) continue;
            if (!std::isfinite(end) || end < mode.previous) { mode.valid = false; continue; }
            if (move.type == Slic3r::EMoveType::Extrude)
                mode.by_slot[move.extruder_id] += end - mode.previous;
            mode.previous = end;
        }
    }

    void append(nlohmann::json& row, int slot, const Slic3r::PrintEstimatedStatistics& estimates) const {
        for (std::size_t i = 0; i < modes.size(); ++i) {
            const auto& mode = modes[i];
            const double total = estimates.modes[i].time;
            if (mode.valid && std::isfinite(total) && mode.previous <= total && mode.by_slot[slot] > 0)
                row[i == 0 ? "extrusion_s" : "silent_extrusion_s"] = mode.by_slot[slot];
        }
    }
};

struct FilamentUsage {
    double m{0.0};
    double g{0.0};
};

inline double finite_or_zero(double value) { return std::isfinite(value) ? value : 0.0; }

// BaseRenderer.cpp get_used_filament_from_volume, metric (koef = 0.001):
//   { koef * volume / (PI * sqr(0.5 * m_filament_diameters[id])), volume * m_filament_densities[id] * 0.001 }
// The desktop keeps the diameters / densities as GCodeProcessorResult floats.
inline FilamentUsage used_filament_from_volume(double volume, float diameter, float density)
{
    FilamentUsage usage;
    if (diameter > 0.0f) usage.m = finite_or_zero(0.001 * volume / (::PI * Slic3r::sqr(0.5 * diameter)));
    usage.g = finite_or_zero(volume * density * 0.001);
    return usage;
}

// The desktop's role_time_and_percent / move_time_and_percent pair:
// (time, time / mode.time) as floats, (0, 0) when the role has no time.
template<class Key>
inline std::pair<float, float> time_and_fraction(const std::vector<std::pair<Key, float>>& times, Key key, float total)
{
    const auto it = std::find_if(times.begin(), times.end(), [key](const std::pair<Key, float>& item) { return item.first == key; });
    if (it == times.end()) return {0.0f, 0.0f};
    const float fraction = total > 0.0f ? it->second / total : 0.0f;
    return {it->second, std::isfinite(fraction) ? fraction : 0.0f};
}

// Percent exactly as the legend prints it: sprintf("%.1f%%", percent * 100)
// with a float percent, i.e. float multiplication before promotion.
inline double percent_of(float fraction) { return static_cast<double>(fraction * 100); }

inline std::string string_at(const std::vector<std::string>& values, std::size_t index)
{
    return index < values.size() ? values[index] : std::string();
}

inline float float_at(const std::vector<float>& values, std::size_t index, const Slic3r::ConfigOptionFloats& fallback)
{
    if (index < values.size()) return values[index];
    return fallback.values.empty() ? 0.0f : static_cast<float>(fallback.get_at(index));
}

inline double double_at(const Slic3r::ConfigOptionFloats& option, std::size_t index)
{
    return option.values.empty() ? 0.0 : option.get_at(index);
}

} // namespace slice_statistics_detail

inline nlohmann::json slice_statistics(const Slic3r::Print& print, const Slic3r::GCodeProcessorResult& processed,
                                       const Slic3r::DynamicPrintConfig& config)
{
    using namespace slice_statistics_detail;
    using Slic3r::EMoveType;
    using Slic3r::ExtrusionRole;
    using Mode = Slic3r::PrintEstimatedStatistics::Mode;
    using TimeMode = Slic3r::PrintEstimatedStatistics::ETimeMode;
    using json = nlohmann::json;

    const Slic3r::PrintEstimatedStatistics& stats = processed.print_statistics;
    const Slic3r::PrintStatistics& print_stats = print.print_statistics();
    const Slic3r::PrintConfig& print_config = print.config();

    // Filaments and line types the desktop legend lists: every extruder id of
    // an Extrude move, and the role of every Extrude move after the first plus
    // flush unretracts (LegacyRenderer.cpp:1674-1706). std::set gives the same
    // ascending order as sort_remove_duplicates.
    std::set<std::size_t> filament_ids;
    std::set<ExtrusionRole> roles;
    for (std::size_t i = 0; i < processed.moves.size(); ++i) {
        const auto& move = processed.moves[i];
        if (move.type == EMoveType::Extrude) {
            filament_ids.insert(static_cast<std::size_t>(move.extruder_id));
            if (i > 0) roles.insert(move.extrusion_role);
        } else if (move.type == EMoveType::Unretract && move.extrusion_role == Slic3r::erFlush) {
            roles.insert(move.extrusion_role);
        }
    }

    // Colour / type of each filament, from the print config the desktop
    // legend reads (BaseRenderer.cpp:604-606); the full slice config fills in
    // a missing entry.
    const auto* config_colours = config.option<Slic3r::ConfigOptionStrings>("filament_colour");
    const auto* config_types = config.option<Slic3r::ConfigOptionStrings>("filament_type");
    auto colour_of = [&](std::size_t id) {
        std::string colour = string_at(print_config.filament_colour.values, id);
        if (colour.empty() && config_colours) colour = string_at(config_colours->values, id);
        return colour;
    };
    auto type_of = [&](std::size_t id) {
        std::string type = string_at(print_config.filament_type.values, id);
        if (type.empty() && config_types) type = string_at(config_types->values, id);
        return type;
    };

    // Per-filament columns (BaseRenderer.cpp:1840-1915). Column totals are
    // summed per category in filament order, as the desktop's Total row.
    struct Column {
        const std::map<std::size_t, double>* volumes;
        bool shown{false};
        FilamentUsage total;
    };
    Column model{&stats.model_volumes_per_extruder}, support{&stats.support_volumes_per_extruder},
        flushed{&stats.flush_per_filament}, tower{&stats.wipe_tower_volumes_per_extruder};

    json filaments = json::array();
    for (const std::size_t id : filament_ids) {
        const float diameter = float_at(processed.filament_diameters, id, print_config.filament_diameter);
        const float density = float_at(processed.filament_densities, id, print_config.filament_density);
        auto usage_in = [&](Column& column) {
            FilamentUsage usage;
            const auto it = column.volumes->find(id);
            if (it == column.volumes->end()) return usage;
            usage = used_filament_from_volume(it->second, diameter, density);
            column.total.m += usage.m;
            column.total.g += usage.g;
            column.shown = true;
            return usage;
        };
        const FilamentUsage model_use = usage_in(model);
        const FilamentUsage tower_use = usage_in(tower);
        const FilamentUsage flushed_use = usage_in(flushed);
        const FilamentUsage support_use = usage_in(support);

        // The legend's per-row Total accumulates into floats in column order
        // Model, Support, Flushed, Tower (BaseRenderer.cpp:2165-2195).
        float row_m = 0.0f, row_g = 0.0f;
        for (const FilamentUsage* use : {&model_use, &support_use, &flushed_use, &tower_use}) {
            row_m += use->m;
            row_g += use->g;
        }

        // Cost as PrintStatistics::total_cost accumulates it (GCode.cpp
        // update_print_estimated_stats): weight from the total volume and the
        // config density, times filament_cost per kg.
        double cost = 0.0;
        if (const auto total = stats.total_volumes_per_extruder.find(id); total != stats.total_volumes_per_extruder.end()) {
            const double weight = total->second * double_at(print_config.filament_density, id) * 0.001;
            cost = finite_or_zero(weight * double_at(print_config.filament_cost, id) * 0.001);
        }

        filaments.push_back({
            {"index", id + 1}, {"colour", colour_of(id)}, {"type", type_of(id)},
            {"model_m", model_use.m}, {"model_g", model_use.g},
            {"support_m", support_use.m}, {"support_g", support_use.g},
            {"flushed_m", flushed_use.m}, {"flushed_g", flushed_use.g},
            {"tower_m", tower_use.m}, {"tower_g", tower_use.g},
            {"total_m", static_cast<double>(row_m)}, {"total_g", static_cast<double>(row_g)},
            {"cost", cost},
        });
    }

    // Summary / "Total Estimation" figures use PrintStatistics (metres =
    // total_used_filament / 1000). "Model Filament" subtracts the support,
    // flushed and tower column totals (BaseRenderer.cpp:2655-2662).
    const double total_m = finite_or_zero(print_stats.total_used_filament / 1000.0);
    const double total_g = finite_or_zero(print_stats.total_weight);
    const double excluded_m = support.total.m + flushed.total.m + tower.total.m;
    const double excluded_g = support.total.g + flushed.total.g + tower.total.g;
    json totals = {
        {"total_m", total_m}, {"total_g", total_g}, {"cost", finite_or_zero(print_stats.total_cost)},
        {"model_m", model.total.m}, {"model_g", model.total.g},
        {"support_m", support.total.m}, {"support_g", support.total.g},
        {"flushed_m", flushed.total.m}, {"flushed_g", flushed.total.g},
        {"tower_m", tower.total.m}, {"tower_g", tower.total.g},
        {"table_total_m", model.total.m + support.total.m + flushed.total.m + tower.total.m},
        {"table_total_g", model.total.g + support.total.g + flushed.total.g + tower.total.g},
        {"model_filament_m", total_m - excluded_m},
        {"model_filament_g", total_g - excluded_g},
    };

    // Time estimation. Silent ("Stealth") exists only when the processor ran
    // its second machine; the desktop then offers "Switch to silent mode".
    const Mode& normal = stats.modes[static_cast<std::size_t>(TimeMode::Normal)];
    const Mode& silent = stats.modes[static_cast<std::size_t>(TimeMode::Stealth)];
    const float normal_time = static_cast<float>(finite_or_zero(normal.time));
    const bool has_silent = std::isfinite(silent.time) && silent.time > 0.0f && !silent.roles_times.empty();
    double timelapse = 0.0;
    if (const auto it = processed.skippable_part_time.find(Slic3r::SkipType::stTimelapse); it != processed.skippable_part_time.end())
        timelapse = finite_or_zero(it->second);
    // "Model printing time" = time - prepare - timelapse, passed on as float.
    auto model_time = [timelapse](const Mode& mode) {
        return static_cast<double>(static_cast<float>(finite_or_zero(mode.time - mode.prepare_time - timelapse)));
    };
    json times = {
        {"normal_s", static_cast<double>(normal_time)},
        {"prepare_s", finite_or_zero(normal.prepare_time)},
        {"timelapse_s", timelapse},
        {"model_s", model_time(normal)},
    };
    if (has_silent) {
        times["silent_s"] = static_cast<double>(silent.time);
        times["silent_prepare_s"] = finite_or_zero(silent.prepare_time);
        times["silent_model_s"] = model_time(silent);
    }

    // Line types (BaseRenderer.cpp:1919-1957): time, percent of the mode time
    // and used filament per role, in ExtrusionRole order.
    json role_rows = json::array();
    for (const ExtrusionRole role : roles) {
        if (role >= Slic3r::erCount) continue;
        const auto [seconds, fraction] = time_and_fraction(normal.roles_times, role, normal.time);
        FilamentUsage used;
        if (const auto it = stats.used_filaments_per_role.find(role); it != stats.used_filaments_per_role.end())
            used = {finite_or_zero(it->second.first), finite_or_zero(it->second.second)};
        json row = {
            {"role", static_cast<int>(role)}, {"name", Slic3r::ExtrusionEntity::role_to_string(role)},
            {"seconds", static_cast<double>(seconds)}, {"percent", percent_of(fraction)},
            {"used_m", used.m}, {"used_g", used.g},
        };
        if (has_silent) {
            const auto [silent_seconds, silent_fraction] = time_and_fraction(silent.roles_times, role, silent.time);
            row["silent_seconds"] = static_cast<double>(silent_seconds);
            row["silent_percent"] = percent_of(silent_fraction);
        }
        role_rows.push_back(std::move(row));
    }
    const auto [travel_seconds, travel_fraction] = time_and_fraction(normal.moves_times, EMoveType::Travel, normal.time);
    json travel = {{"seconds", static_cast<double>(travel_seconds)}, {"percent", percent_of(travel_fraction)}};
    if (has_silent) {
        const auto [silent_seconds, silent_fraction] = time_and_fraction(silent.moves_times, EMoveType::Travel, silent.time);
        travel["silent_seconds"] = static_cast<double>(silent_seconds);
        travel["silent_percent"] = percent_of(silent_fraction);
    }

    // Layer times as GCodeProcessor::finalize hands them to the preview
    // (GCodeProcessor.cpp:2731-2733, 2783-2790): the start G-code is timed
    // into layer 1, so layer 1 drops the Custom-role ("prepare") time,
    // clamped at 0.
    const float custom_time = time_and_fraction(normal.roles_times, Slic3r::erCustom, normal.time).first;
    json layer_times = json::array();
    for (std::size_t i = 0; i < normal.layers_times.size(); ++i) {
        float seconds = normal.layers_times[i];
        if (i == 0) seconds = std::max(0.f, seconds - custom_time);
        layer_times.push_back(static_cast<double>(std::isfinite(seconds) ? seconds : 0.0f));
    }
    // The desktop Layer Time range (BaseRenderer.cpp:1284-1310): min / max
    // of the finalized move.layer_duration over Extrude moves after the first
    // vertex, positive values only.
    bool has_layer_range = false;
    float layer_min = 0.0f, layer_max = 0.0f;
    for (std::size_t i = 1; i < processed.moves.size(); ++i) {
        const auto& move = processed.moves[i];
        if (move.type != EMoveType::Extrude || !(move.layer_duration > 0.f) || !std::isfinite(move.layer_duration)) continue;
        if (!has_layer_range) { layer_min = layer_max = move.layer_duration; has_layer_range = true; }
        else { layer_min = std::min(layer_min, move.layer_duration); layer_max = std::max(layer_max, move.layer_duration); }
    }

    json statistics = {
        {"schema_version", 1},
        {"filaments", std::move(filaments)},
        {"columns", {{"model", model.shown}, {"support", support.shown}, {"flushed", flushed.shown}, {"tower", tower.shown}}},
        {"totals", std::move(totals)},
        {"times", std::move(times)},
        {"roles", std::move(role_rows)},
        {"travel", std::move(travel)},
        {"filament_changes", stats.total_filament_changes},
        {"flush_filament_changes", stats.total_flush_filament_changes},
        {"layer_times_s", std::move(layer_times)},
    };
    if (has_layer_range)
        statistics["layer_time_range_s"] = {static_cast<double>(layer_min), static_cast<double>(layer_max)};
    return statistics;
}

} // namespace Studio
