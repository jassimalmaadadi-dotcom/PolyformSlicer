// Offline regression cases for core/patches/z-maintenance.patch.
#include "ProfileCatalog.hpp"
#include <libslic3r/Print.hpp>
#include <libslic3r/CutUtils.hpp>
#include <libslic3r/Format/STL.hpp>
#include <libslic3r/GCode/ConflictChecker.hpp>
#include <libslic3r/GCode/ToolOrdering.hpp>
#include <libslic3r/Support/TreeSupportCommon.hpp>
#include <libslic3r/TriangleSelector.hpp>
#include <libslic3r/Utils.hpp>
#include <array>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>

using namespace Slic3r;
using json = nlohmann::json;
namespace engine_fs = std::filesystem;

namespace {
void check(bool condition, const std::string& message)
{
    if (!condition) throw std::runtime_error(message);
}

ModelObject* cube(Model& model, const std::string& name, double x, double y)
{
    auto* object = model.add_object();
    object->name = name;
    object->add_volume(make_cube(12., 12., 2.));
    object->center_around_origin();
    object->add_instance()->set_offset(Vec3d(x, y, 1.));
    object->ensure_on_bed();
    return object;
}

// Adapted from upstream 2273faba's constant plus alternating bands. Without
// capacity constraints the cheapest flush combines all bands on one side.
void check_capacity(bool auxiliary, unsigned count)
{
    auto config = DynamicPrintConfig::full_print_config();
    config.set_num_filaments(count);
    std::vector<std::string> colors{"#E8DBB7", "#C8C8C8", "#3F8E43", "#6F5034", "#FFFF00", "#FFFFFF"};
    colors.resize(count);
    config.set_key_value("filament_colour", new ConfigOptionStrings(colors));
    config.set_key_value("filament_type", new ConfigOptionStrings(std::vector<std::string>(count, "PLA")));
    config.set_key_value("filament_diameter", new ConfigOptionFloats(std::vector<double>(count, 1.75)));
    config.set_key_value("filament_map", new ConfigOptionInts(std::vector<int>(count, 1)));
    config.set_key_value("nozzle_diameter", new ConfigOptionFloats({0.4, 0.4}));
    config.set_key_value("extruder_type", new ConfigOptionEnumsGeneric{int(etDirectDrive), int(auxiliary ? etBowden : etDirectDrive)});
    config.set_key_value("nozzle_volume_type", new ConfigOptionEnumsGeneric{int(nvtStandard), int(nvtStandard)});
    config.set_key_value("extruder_max_nozzle_count", new ConfigOptionInts({1, 1}));
    config.set_key_value("extruder_nozzle_count", new ConfigOptionInts({1, 1}));
    config.set_key_value("extruder_ams_count", new ConfigOptionStrings({"1#0|4#1", auxiliary ? "" : "1#0|4#1"}));
    config.set_key_value("master_extruder_id", new ConfigOptionInt(1));
    config.set_key_value("filament_map_mode", new ConfigOptionEnum<FilamentMapMode>(fmmAutoForFlush));
    std::vector<double> matrix;
    for (double cost : {300., auxiliary ? 30. : 300.})
        for (unsigned from = 0; from < count; ++from)
            for (unsigned to = 0; to < count; ++to)
                matrix.push_back(from == to ? 0. : cost);
    config.set_key_value("flush_volumes_matrix", new ConfigOptionFloats(matrix));
    Model model;
    cube(model, "Bands", 50., 50.);
    Print print;
    print.apply(model, config);
    check(print.config().nozzle_diameter.size() == 2, "Expected a dual-extruder print");
    std::vector<std::vector<unsigned>> bands;
    for (unsigned band = 1; band < count; ++band)
        for (int layer = 0; layer < 10; ++layer)
            bands.push_back({0, band});
    auto result = ToolOrdering::get_recommended_filament_maps(&print, bands, fmmAutoForFlush, {}, {}, {});
    const auto map = result.get_extruder_map(true);
    check(map.size() >= count, "Missing filament assignments");
    std::array<unsigned, 2> used{};
    for (unsigned i = 0; i < count; ++i) {
        check(map[i] == 0 || map[i] == 1, "Unknown extruder");
        ++used[map[i]];
    }
    check(used[0] <= 4 && used[1] <= (auxiliary ? 1 : 4), "Filament grouping exceeded a physical feed capacity");
}

void check_empty_slot()
{
    DynamicPrintConfig config;
    config.set_key_value("ams_nozzle_idx", new ConfigOptionInts({2}));
    config.set_key_value("extruder_ams_count", new ConfigOptionStrings({"1#0|4#1"}));
    config.set_key_value("extruder_nozzle_slot", new ConfigOptionInts({0, 1}));
    check(get_effective_ams_nozzle_idx(config) == -1, "AMS slot without a nozzle was selected");
    config.set_key_value("extruder_nozzle_slot", new ConfigOptionInts({0, 2}));
    check(get_effective_ams_nozzle_idx(config) == 2, "Populated AMS slot was ignored");
    config.set_key_value("extruder_ams_count", new ConfigOptionStrings({"1#0|4#0"}));
    check(get_effective_ams_nozzle_idx(config) == -1, "Disconnected AMS was treated as connected");
}

void check_support()
{
    PrintConfig print;
    PrintObjectConfig object;
    object.support_top_z_distance.value = 0.2;
    object.support_bottom_z_distance.value = 0.;
    object.layer_height.value = 0.2;
    auto params = SlicingParameters::create_from_config(print, object, 10., {0});
    check(params.gap_object_support == 0 && params.gap_support_object > 0, "Zero bottom gap lost");
    object.support_bottom_z_distance.value = -1.;
    params = SlicingParameters::create_from_config(print, object, 10., {0});
    check(params.gap_object_support == params.gap_support_object, "Negative gap lost its fallback");
    const TreeSupport3D::TreeSupportMeshGroupSettings group;
    const TreeSupport3D::TreeSupportSettings a(group, params), b(group, params);
    check(a.support_pattern == smpDefault && b.support_pattern == smpDefault && a == b,
          "Repeated organic support grouping changed");
}

void check_stl(const engine_fs::path& directory)
{
    // Every byte in the sampled facets is <= 127, even the float coordinates.
    const auto path = directory / "zero-normals.stl";
    const std::array<std::array<float, 3>, 4> vertices{{{0, 0, 0}, {2, 0, 0}, {0, 2, 0}, {0, 0, 2}}};
    const int facets[4][3] = {{0, 2, 1}, {0, 1, 3}, {1, 2, 3}, {0, 3, 2}};
    std::ofstream file(path, std::ios::binary);
    file.write(std::string(80, ' ').data(), 80);
    file.write("\4\0\0\0", 4);
    for (const auto& face : facets) {
        file.write(std::string(12, '\0').data(), 12);
        for (int index : face) file.write(reinterpret_cast<const char*>(vertices[index].data()), 12);
        file.write("\0\0", 2);
    }
    file.close();
    Model model;
    check(file.good() && load_stl(path.string().c_str(), &model) && model.objects.size() == 1 &&
          model.objects.front()->volumes.front()->mesh().facets_count() == 4, "Zero-normal binary tetrahedron did not import");
}

void check_paint_stream()
{
    const TriangleMesh mesh = make_cube(5., 5., 5.);
    TriangleSelector selector(mesh);
    for (unsigned bad : {0xDU, 0xEU, 0xFU, 0x7U}) {
        std::vector<bool> bits;
        for (unsigned code : {bad, 0x4U})
            for (unsigned bit = 0; bit < 4; ++bit) bits.push_back((code >> bit) & 1U);
        selector.deserialize({{{0, 0}, {1, 4}}, bits});
        const auto data = selector.serialize();
        check(data.first.size() == 1 && data.first.front().first == 1 && data.second == std::vector<bool>({false, false, true, false}),
              "Invalid split damaged the following valid painted facet");
    }
}

void check_parts()
{
    Model model;
    auto* object = cube(model, "Unassigned", 0., 0.);
    check(!object->volumes.front()->material(), "Fixture unexpectedly has a material");
    // Cut takes instance-local coordinates, excluding the Z translation to the bed.
    const Transform3d plane = Transform3d::Identity();
    Cut cutter(object, 0, plane, ModelObjectCutAttribute::KeepUpper | ModelObjectCutAttribute::KeepLower);
    const auto& halves = cutter.perform_with_plane();
    check(halves.size() == 2 && !halves.front()->volumes.front()->material() && !halves.back()->volumes.front()->material(),
          "Cut failed without a material");
    auto* part = object->add_volume(make_cube(4., 4., 2.));
    part->set_offset(Vec3d(20., 0., 0.));
    part->config.set_key_value("wall_loops", new ConfigOptionInt(5));
    ModelObjectPtrs pieces;
    object->split(&pieces);
    check(pieces.size() == 2 && !pieces.back()->volumes.front()->material() &&
          pieces.back()->config.get().opt_int("wall_loops") == 5, "Split lost an unassigned part or its settings");
}

struct PaintedSlice {
    bool paint_on_cap = false;
    bool paint_on_base = false;
    double width = 0.;
};

// A 0.4 mm cap on top of a 2 mm base. The four-layer top projection
// reaches into the base only when it may cross the part boundary.
PaintedSlice painted_slice(Studio::ProfileCatalog& catalog, bool cross_part, bool unused)
{
    json materials = {"Generic PLA", "Generic PLA"};
    if (unused) materials.push_back("Generic PETG");
    auto config = catalog.compose({{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"},
                                   {"process", "0.20mm Standard @BBL X1C"}, {"filaments", materials}}).config;
    config.set_key_value("cross_part_color_penetration", new ConfigOptionBool(cross_part));
    config.set_key_value("top_color_penetration_layers", new ConfigOptionInt(4));
    std::vector<double> shrink{98., 98.};
    if (unused) shrink.push_back(95.);
    config.set_key_value("filament_shrink", new ConfigOptionPercents(shrink));
    Model model;
    auto* object = model.add_object();
    object->name = "Painted cap";
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    auto* base = object->add_volume(make_cube(20., 20., 2.));
    base->set_offset(Vec3d(0., 0., 1.));
    auto* cap = object->add_volume(make_cube(20., 20., 0.4));
    cap->set_offset(Vec3d(0., 0., 2.2));
    // Upward triangles of make_cube, painted with the second filament.
    cap->mmu_segmentation_facets.set_triangle_from_string(2, "8");
    cap->mmu_segmentation_facets.set_triangle_from_string(3, "8");
    object->add_instance()->set_offset(Vec3d(50., 50., 0.));
    Print print;
    print.set_status_silent();
    print.apply(model, config);
    check(print.objects().size() == 1, "Painted object was dropped");
    auto* sliced = print.get_object(0);
    sliced->slice();
    PaintedSlice result;
    for (const Layer* layer : sliced->layers()) {
        if (std::abs(layer->print_z - 1.) < 0.01)
            result.width = unscale<double>(get_extents(layer->lslices).size().x());
        for (const LayerRegion* region : layer->regions()) {
            if (region->region().config().wall_filament.value != 2) continue;
            for (const auto& surface : region->slices.surfaces) {
                if (!surface.expolygon.contains(Point(0, 0))) continue;
                if (layer->print_z > 2.01) result.paint_on_cap = true;
                if (layer->print_z < 2.01) result.paint_on_base = true;
            }
        }
    }
    return result;
}

void check_painted_slice(Studio::ProfileCatalog& catalog)
{
    const auto open = painted_slice(catalog, true, false);
    const auto limited = painted_slice(catalog, false, false);
    const auto extra = painted_slice(catalog, false, true);
    check(open.paint_on_cap && limited.paint_on_cap && extra.paint_on_cap, "Cap lost its painted surface");
    check(open.paint_on_base && !limited.paint_on_base && !extra.paint_on_base, "Paint did not respect the part boundary");
    check(std::abs(limited.width - 20. / 0.98) < 0.01 && std::abs(limited.width - extra.width) < 0.0001,
          "Unused material changed painted-object shrink compensation");
}

void check_copies(const DynamicPrintConfig& config)
{
    Model model;
    auto* object = cube(model, "Copies", 40., 50.);
    object->add_instance(*object->instances.front())->set_offset(Vec3d(90., 50., 1.));
    object->invalidate_bounding_box();
    cube(model, "Neighbour", 150., 50.);
    Print print;
    print.set_status_silent();
    print.apply(model, config);
    print.process();
    check(print.objects().size() == 2 && print.get_object(0)->instances().size() == 2, "Unusable instance fixture");
    auto* copies = print.get_object(0);
    auto* neighbour = print.get_object(1);
    const auto& first = copies->instances().front();
    auto& second = copies->instances().back();
    const auto original = second.shift;
    check(!ConflictChecker::find_inter_of_lines_in_diff_objs({copies, neighbour}, std::nullopt), "Clear plate reported a collision");
    second.shift = neighbour->instances().front().shift + Point::new_scale(3., 2.);
    auto hit = ConflictChecker::find_inter_of_lines_in_diff_objs({copies, neighbour}, std::nullopt);
    check(hit && hit->_obj1 != hit->_obj2, "Second copy missed the other object");
    second.shift = first.shift + Point::new_scale(3., 2.);
    hit = ConflictChecker::find_inter_of_lines_in_diff_objs({copies}, std::nullopt);
    check(hit && hit->_obj1 == copies && hit->_obj2 == copies, "Copies of one object skipped the collision check");
    second.shift = original;
    FakeWipeTower tower;
    tower.set_fake_extrusion_data({90.f, 50.f}, 20.f, 2.f, .2f, 20.f, 0.f, {0., 0.});
    tower.outer_wall[.2f].push_back(Polyline{Point::new_scale(-10., 1.), Point::new_scale(10., 1.)});
    hit = ConflictChecker::find_inter_of_lines_in_diff_objs({copies}, &tower);
    check(hit && !hit->_obj1 && hit->_obj2 == copies, "Tower missed the second copy");
    copies->instances().pop_back();
    check(!ConflictChecker::find_inter_of_lines_in_diff_objs({copies}, &tower), "Tower touched the first copy unexpectedly");
}
} // namespace

int main(int argc, char** argv)
{
    if (argc != 3) {
        std::cerr << "usage: StudioEngineMaintenanceTests <resources> <output-directory>\n";
        return 2;
    }
    const engine_fs::path resources = engine_fs::canonical(argv[1]), output = engine_fs::absolute(argv[2]);
    engine_fs::create_directories(output / "data");
    set_resources_dir(resources.string());
    set_data_dir((output / "data").string());
    json report{{"tests", json::array()}, {"success", false}};
    auto test = [&](const char* name, auto run) {
        run();
        report["tests"].push_back(name);
        std::cout << "PASS " << name << std::endl;
    };
    try {
        test("H2D 4+4 feeds, five and six colors", [] { check_capacity(false, 5); check_capacity(false, 6); });
        test("X2D four slots plus one external spool", [] { check_capacity(true, 5); });
        test("Empty nozzle and detached AMS", check_empty_slot);
        test("Zero support gap, negative fallback and organic grouping", check_support);
        test("Binary STL with zero normals", [&] { check_stl(output); });
        test("Malformed paint division", check_paint_stream);
        test("Cut and split without material", check_parts);
        Studio::ProfileCatalog catalog((resources / "profiles").string());
        auto config = catalog.compose({{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"}, {"process", "0.20mm Standard @BBL X1C"},
                                       {"filaments", {"Generic PLA"}}}).config;
        test("Clear plate and second-copy collisions with part, sibling and tower", [&] { check_copies(config); });
        test("Paint across a part boundary and unused-spool shrink compensation", [&] { check_painted_slice(catalog); });
        report["success"] = true;
    } catch (const std::exception& error) {
        report["error"] = error.what();
        std::cerr << error.what() << '\n';
    }
    std::ofstream(output / "engine-maintenance-tests.json") << report.dump(2) << '\n';
    return report["success"].get<bool>() ? 0 : 1;
}
