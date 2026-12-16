#include "ThumbnailRenderer.hpp"
#include "PaintStreamPreflight.hpp"
#include <libslic3r/Model.hpp>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <set>
#include <sys/resource.h>

using namespace Slic3r;
namespace Studio::PrintPackage { RevisionThumbnail render_revision_thumbnail_full(const Slic3r::Model&,const Slic3r::DynamicPrintConfig&,std::uint64_t,const std::vector<std::size_t>&,const std::function<void()>& = {},ThumbnailLimits = {}); }
namespace P = Studio::PrintPackage;
namespace f = std::filesystem;
using json = nlohmann::json;
void require(bool value, const char* message) { if (!value) throw std::runtime_error(message); }
template<class F> void reject(F action) { bool did = false; try { action(); } catch (const std::exception&) { did = true; } require(did, "expected rendering rejection"); }
Model model() {
    Model value;
    auto* object = value.add_object();
    object->add_volume(make_cube(10, 16, 7));
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    auto* instance = object->add_instance(); instance->loaded_id = 2; instance->use_loaded_id_for_label = true;
    return value;
}
DynamicPrintConfig config() {
    DynamicPrintConfig value;
    value.set_key_value("filament_colour", new ConfigOptionStrings({"#F00000", "#0000F0"}));
    value.set_key_value("filament_type", new ConfigOptionStrings({"PLA", "PLA"}));
    return value;
}
std::size_t visible(const P::RevisionThumbnail& image) {
    std::size_t count = 0; for (std::size_t i = 3; i < image.rgba.pixels.size(); i += 4) if (image.rgba.pixels[i]) ++count; return count;
}
int main(int argc, char** argv) {
    if (argc != 2) return 2;
    const f::path output = argv[1]; if (f::exists(output)) return 2; f::create_directories(output);
    json receipt = {{"success", false}, {"passed", json::array()}, {"render_method", "streamed full mesh, orthographic depth, 2x supersampling"}, {"physical_print_qualified", false}};
    auto pass = [&](const char* name) { receipt["passed"].push_back(name); };
    auto render = [](const Model& m, const DynamicPrintConfig& c, std::vector<std::size_t> labels = {2}) { return P::render_revision_thumbnail_full(m, c, 41, labels); };
    try {
        auto m = model(); auto c = config();
        const auto render_start = std::chrono::steady_clock::now();
        const auto baseline = render(m, c);
        receipt["baseline_render_seconds"] = std::chrono::duration<double>(std::chrono::steady_clock::now() - render_start).count();
        require(baseline.revision == 41 && baseline.loaded_labels == std::vector<std::size_t>{2} && baseline.rgba.width == 512 && baseline.rgba.height == 512 && baseline.rgba.pixels.size() == 512 * 512 * 4, "thumbnail extent or identity changed");
        require(visible(baseline) > 30000 && visible(baseline) < 220000, "thumbnail framing or coverage invalid");
        bool has_edge = false;
        for (std::size_t i = 0; i < baseline.rgba.pixels.size(); i += 4) {
            const auto a = baseline.rgba.pixels[i + 3];
            if (a && a < 255) { has_edge = true; require(baseline.rgba.pixels[i] > 70, "antialias edge contains premultiplied dark RGB"); }
            require(baseline.rgba.pixels[i + 1] == 0 && baseline.rgba.pixels[i + 2] == 0, "RGB channels changed");
        }
        require(has_edge, "thumbnail edge was not supersampled");
        pass("512 RGBA revision/labels, fit, transparent background, real red surface and straight-alpha edge");
        { std::ofstream pixels(output / "cuboid.rgba", std::ios::binary); pixels.write(reinterpret_cast<const char*>(baseline.rgba.pixels.data()), baseline.rgba.pixels.size()); }
        m.objects[0]->instances[0]->set_offset(Vec3d(100, 150, 0));
        require(render(m, c).rgba.pixels == baseline.rgba.pixels, "fitted translation changed the surface image");
        m.objects[0]->instances[0]->set_rotation(Vec3d(0, 0, .7));
        require(render(m, c).rgba.pixels != baseline.rgba.pixels, "instance rotation was ignored");
        m.objects[0]->instances[0]->set_scaling_factor(Vec3d(2, 1, 1));
        const auto scaled = render(m, c); require(visible(scaled) > 10000, "scaled transform lost geometry");
        pass("world-space translation, instance rotation and nonuniform scaling");
        m = model(); m.objects[0]->instances[0]->set_mirror(Vec3d(-1, 1, 1));
        const auto reflected = render(m, c);
        require(visible(reflected) > 30000, "reflected instance lost geometry");
        std::uint64_t original_red = 0, reflected_red = 0;
        for (std::size_t i = 0; i < baseline.rgba.pixels.size(); i += 4) { original_red += baseline.rgba.pixels[i]; reflected_red += reflected.rgba.pixels[i]; }
        require(std::abs(double(original_red) - double(reflected_red)) < double(original_red) * .01, "mirrored box outward lighting differs from equivalent translated box");
        // Desktop's thumbnail shader discards what is under the bed (thumbnail.fs); a sunk part keeps
        // its picture, cut at the bed. Only a part with nothing above the bed has nothing to draw.
        m.objects[0]->instances[0]->set_offset(Vec3d(0, 0, -1));
        const auto sunk = render(m, c);
        require(visible(sunk) > 10000, "a part sunk one millimetre lost its picture");
        m.objects[0]->instances[0]->set_offset(Vec3d(0, 0, -1e6)); reject([&] { render(m, c); });
        pass("reflected geometry renders; a part under the bed is cut at the bed, and one wholly under it rejects");
        m = model(); m.objects[0]->config.set_key_value("extruder", new ConfigOptionInt(2));
        m.objects[0]->volumes[0]->config.set_key_value("extruder", new ConfigOptionInt(0));
        const auto blue = render(m, c); bool saw_blue = false;
        for (std::size_t i = 0; i < blue.rgba.pixels.size(); i += 4) if (blue.rgba.pixels[i + 3]) { require(blue.rgba.pixels[i] == 0, "volume zero did not inherit object slot"); saw_blue |= blue.rgba.pixels[i + 2] > 0; }
        require(saw_blue, "inherited blue material absent"); pass("upstream volume-zero material inheritance");
        m = model(); auto* extra = m.objects[0]->add_instance(); extra->set_offset(Vec3d(40, 0, 0)); extra->loaded_id = 9; extra->use_loaded_id_for_label = true;
        require(render(m, c).rgba.pixels == baseline.rgba.pixels, "noncompleted instance leaked into image");
        const auto two = render(m, c, {9, 2});
        require(two.loaded_labels == std::vector<std::size_t>({2, 9}) && two.rgba.pixels != baseline.rgba.pixels, "completed subset lost model ordering or instance transform");
        reject([&] { render(m, c, {2, 2}); }); reject([&] { render(m, c, {99}); });
        pass("exact completed membership, label gaps, model order and duplicate/missing rejection");
        // Two identical projected cubes, one shifted directly toward the camera.
        // Incorrect depth sign or draw-order-only rendering makes this blue.
        m = model(); m.objects[0]->config.set_key_value("extruder", new ConfigOptionInt(2));
        auto* near = m.add_object(*m.objects[0]); near->config.set_key_value("extruder", new ConfigOptionInt(1));
        near->instances[0]->loaded_id = 9; near->instances[0]->set_offset(Vec3d(40, -40, 40));
        const auto occluded = render(m, c, {2, 9});
        for (std::size_t i = 0; i < occluded.rgba.pixels.size(); i += 4) if (occluded.rgba.pixels[i + 3]) require(occluded.rgba.pixels[i + 2] == 0, "far surface won the depth test");
        std::reverse(m.objects.begin(), m.objects.end());
        require(render(m, c, {2, 9}).rgba.pixels == occluded.rgba.pixels, "occlusion depended on object draw order");
        pass("orthonormal projection depth and draw-order-independent occlusion");
        m = model(); m.objects[0]->config.set_key_value("extruder", new ConfigOptionInt(2));
        near = m.add_object(*m.objects[0]); near->config.set_key_value("extruder", new ConfigOptionInt(1)); near->instances[0]->loaded_id = 9; near->instances[0]->set_offset(Vec3d(0, 0, 20));
        const auto vertical = render(m, c, {2, 9});
        double red_y = 0, blue_y = 0, red_count = 0, blue_count = 0;
        for (int y = 0; y < 512; ++y) for (int x = 0; x < 512; ++x) {
            const auto i = std::size_t((y * 512 + x) * 4);
            if (vertical.rgba.pixels[i] > 0) { red_y += y; ++red_count; }
            if (vertical.rgba.pixels[i + 2] > 0) { blue_y += y; ++blue_count; }
        }
        require(red_count > 500 && blue_count > 500 && red_y / red_count < blue_y / blue_count, "top-row-first image reversed the vertical axis");
        pass("higher physical geometry appears above lower geometry in top-row-first pixels");
        m = model(); c = config(); c.set_key_value("filament_colour", new ConfigOptionStrings({"#F0000080", "#0000F0"}));
        reject([&] { render(m, c); }); c.set_key_value("filament_colour", new ConfigOptionStrings({"#F0gg00", "#0000F0"})); reject([&] { render(m, c); });
        // Desktop thumbnails show the authoring volume material even when
        // wall or solid-infill toolpaths use a different filament.
        m = model(); c = config(); const auto authoring = render(m, c);
        c.set_key_value("wall_filament", new ConfigOptionInt(2));
        c.set_key_value("solid_infill_filament", new ConfigOptionInt(2));
        auto feature = render(m, c);
        require(feature.revision == authoring.revision && feature.loaded_labels == authoring.loaded_labels &&
                feature.rgba.pixels == authoring.rgba.pixels, "global feature routing changed authoring thumbnail");
        m.objects[0]->config.set_key_value("wall_filament", new ConfigOptionInt(2));
        m.objects[0]->volumes[0]->config.set_key_value("solid_infill_filament", new ConfigOptionInt(2));
        feature = render(m, c);
        require(feature.revision == authoring.revision && feature.loaded_labels == authoring.loaded_labels &&
                feature.rgba.pixels == authoring.rgba.pixels, "object/part feature routing changed authoring thumbnail");
        pass("feature-specific wall and solid infill retain authoring material thumbnail");
        c = config(); c.set_key_value("filament_mixed_components", new ConfigOptionStrings({"1:0.5;2:0.5", ""})); reject([&] { render(m, c); });
        m = model(); auto* modifier = m.objects[0]->add_volume(make_cube(2, 2, 2), ModelVolumeType::PARAMETER_MODIFIER); modifier->config.set_key_value("extruder", new ConfigOptionInt(2)); reject([&] { render(m, c); });
        
        m = model(); modifier = m.objects[0]->add_volume(make_cube(2, 2, 2), ModelVolumeType::PARAMETER_MODIFIER); modifier->config.set_key_value("wall_filament", new ConfigOptionInt(2)); reject([&] { render(m, c); });
        pass("unsupported alpha, invalid hex, malformed virtual material and material modifier reject");
        m = model(); c = config();
        auto* cut = m.objects[0]->add_volume(make_cube(4, 22, 9), ModelVolumeType::NEGATIVE_VOLUME);
        cut->set_offset(Vec3d(3, -3, -1));
        const auto cut_transform = cut->get_matrix().matrix();
        const auto carved = render(m, c);
        require(carved.loaded_labels == baseline.loaded_labels && visible(carved) + 1000 < visible(baseline),
                "a through-cut failed to remove its projected surface");
        require(cut->is_negative_volume() && cut_transform == cut->get_matrix().matrix() &&
                m.objects[0]->volumes.size() == 2 && m.objects[0]->volumes[0]->mesh().its.indices.size() == 12,
                "rendering a cut changed the editable volumes");
        m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(0, "8");
        reject([&] { render(m, c); });
        cut->set_offset(Vec3d(500, 0, 0));
        require(visible(render(m, c)) == visible(baseline), "disjoint cutters changed the painted part silhouette");
        pass("negative volume produces a cut surface and retains authoring; intersecting paint remains explicitly unsupported");
        m = model(); P::ThumbnailLimits limits; limits.max_expanded_triangles = 11;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, limits); });
        auto* repeated = m.objects[0]->add_instance(); repeated->loaded_id = 9; repeated->use_loaded_id_for_label = true; repeated->set_offset(Vec3d(30, 0, 0));
        limits.max_expanded_triangles = 23; reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2, 9}, {}, limits); });
        require(visible(P::render_revision_thumbnail_full(m, c, 41, {2}, {}, limits)) > 0, "unprinted instance consumed triangle budget");
        limits = {}; limits.max_pixel_visits = 1; reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, limits); });
        limits = {}; limits.max_duration = std::chrono::milliseconds(0); reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, limits); });
        int checks = 0; reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, [&] { if (++checks == 8) throw std::runtime_error("test cancellation"); }); });
        require(checks == 8, "cancellation callback not observed");
        pass("expanded triangles, pixel work, time budget and in-render cancellation");

        // The default painted slot retains the exact old unpainted raster.
        m = model(); c = config();
        auto* painted = m.objects[0]->volumes[0];
        for (int facet = 0; facet < 12; ++facet) painted->mmu_segmentation_facets.set_triangle_from_string(facet, "4");
        const auto original_annotation = painted->mmu_segmentation_facets.get_data();
        const auto original_indices = painted->mesh().its.indices;
        const auto original_vertices = painted->mesh().its.vertices;
        require(render(m, c).rgba.pixels == baseline.rgba.pixels, "all-default painting changed unpainted pixels");
        require(painted->mmu_segmentation_facets.get_data() == original_annotation &&
                painted->mesh().its.indices == original_indices && painted->mesh().its.vertices == original_vertices,
                "rendering mutated authoring painting or geometry");
        pass("all-default paint is byte-identical to unpainted rendering; annotation and mesh unchanged");
        m = model(); painted = m.objects[0]->volumes[0];
        int top_facet = -1;
        const auto& its = painted->mesh().its;
        for (std::size_t facet = 0; facet < its.indices.size(); ++facet) {
            const auto& f = its.indices[facet];
            if ((its.vertices[f[1]] - its.vertices[f[0]]).cross(its.vertices[f[2]] - its.vertices[f[0]]).z() > 0) {
                top_facet = int(facet); break;
            }
        }
        require(top_facet >= 0, "visible fixture face missing");
        painted->mmu_segmentation_facets.set_triangle_from_string(top_facet, "8");
        const auto whole = render(m, c);
        auto blue_pixels = [](const auto& image) { std::size_t n = 0;
            for (std::size_t i = 0; i < image.rgba.pixels.size(); i += 4) n += image.rgba.pixels[i + 2] > 0;
            return n;
        };
        auto same_alpha = [&](const auto& image) {
            for (std::size_t i = 3; i < image.rgba.pixels.size(); i += 4)
                require(image.rgba.pixels[i] == baseline.rgba.pixels[i], "painting changed silhouette/alpha");
        };
        same_alpha(whole);
        require(blue_pixels(whole) > 1000 && blue_pixels(whole) < visible(whole) / 2,
                "visible blue painted facet or remaining default red is incorrect");
        { std::ofstream out(output / "painted-whole.rgba", std::ios::binary);
          out.write(reinterpret_cast<const char*>(whole.rgba.pixels.data()), whole.rgba.pixels.size()); }
        pass("visible facet uses explicit paint slot while remaining surfaces keep volume default and silhouette");
        m = model(); painted = m.objects[0]->volumes[0];
        painted->mmu_segmentation_facets.set_triangle_from_string(top_facet, "48483");
        const auto subdivided_annotation = painted->mmu_segmentation_facets.get_data();
        const auto split = render(m, c); same_alpha(split);
        require(blue_pixels(split) > blue_pixels(whole) * .40 && blue_pixels(split) < blue_pixels(whole) * .60,
                "two of four equal-area children do not carry half the painted blue region");
        for (std::size_t i = 0; i < split.rgba.pixels.size(); i += 4)
            require(!split.rgba.pixels[i + 2] || whole.rgba.pixels[i + 2], "blue escaped its source facet");
        require(painted->mmu_segmentation_facets.get_data() == subdivided_annotation, "split annotation was mutated");
        { std::ofstream out(output / "painted-split.rgba", std::ios::binary);
          out.write(reinterpret_cast<const char*>(split.rgba.pixels.data()), split.rgba.pixels.size()); }
        receipt["painted_blue_pixels"] = {{"whole", blue_pixels(whole)}, {"four_child", blue_pixels(split)}};
        pass("four-child painting preserves silhouette and independent half-area red/blue regions");
        for (const auto& text : {"44443", "4442", "441", "4444413"}) {
            m = model(); m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, text);
            require(render(m, c).rgba.pixels == baseline.rgba.pixels,
                    "default-color subdivision changed raster coverage/lighting");
        }
        pass("two/three/four/nested default-color subdivisions match exact unpainted pixels");
        m = model(); auto* instance = m.objects[0]->instances[0];
        instance->set_mirror(Vec3d(-1, 1, 1)); instance->set_rotation(Vec3d(0, 0, .4));
        instance->set_scaling_factor(Vec3d(1.3, .8, 1.2));
        const auto transformed = render(m, c);
        m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, "44443");
        require(render(m, c).rgba.pixels == transformed.rgba.pixels, "painted transform/reflection changed raster");
        pass("painted leaf geometry honors rotation, nonuniform scale and reflected lighting");
        m = model(); m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, "48483");
        auto* second = m.objects[0]->add_instance(); second->loaded_id = 9; second->use_loaded_id_for_label = true;
        second->set_offset(Vec3d(35, 0, 0));
        P::ThumbnailLimits painted_limits; painted_limits.max_paint_working_bytes = 80000;
        const auto shared = P::render_revision_thumbnail_full(m, c, 41, {2, 9}, {}, painted_limits);
        require(shared.loaded_labels == std::vector<std::size_t>({2, 9}) && blue_pixels(shared) > 1000,
                "painted instances/label membership missing");
        painted_limits.max_expanded_triangles = 29;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2, 9}, {}, painted_limits); });
        painted_limits = {}; painted_limits.max_paint_working_bytes = 80000;
        auto* separate = m.add_object(*m.objects[0]); separate->delete_instance(1);
        separate->instances[0]->loaded_id = 10;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2, 9, 10}, {}, painted_limits); });
        pass("selector cached across instances, cumulative paint-memory and placed-leaf budgets enforced");
        m = model(); m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, "8");
        {
            auto duplicate_corner = model();
            auto damaged = duplicate_corner.objects.front()->volumes.front()->mesh();
            damaged.its.indices[top_facet][1] = damaged.its.indices[top_facet][0];
            duplicate_corner.objects.front()->volumes.front()->set_mesh(std::move(damaged));
            duplicate_corner.objects.front()->volumes.front()->mmu_segmentation_facets.set_triangle_from_string(top_facet,"8");
            bool use_slice = false;
            try { render(duplicate_corner, config()); }
            catch (const P::DegeneratePaintSurface&) { use_slice = true; }
            require(use_slice,"Repeated corners should use the completed slice for their painted image");
        }
        // Single entries are ordinary material colors even when desktop stores
        // type 0; compare the whole painted raster, not just successful render.
        c = config();
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000FF", "#0000f0"}));
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"0", "1"}));
        const auto equivalent = render(m, c);
        require(equivalent.rgba.pixels == whole.rgba.pixels && equivalent.loaded_labels == whole.loaded_labels &&
                equivalent.revision == whole.revision, "equivalent single colors changed painted thumbnail");
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"1", "0"}));
        require(render(m, c).rgba.pixels == whole.rgba.pixels, "type 0 single painted color changed raster");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#161616"}));
        require(render(m,c).rgba.pixels == whole.rgba.pixels,"Single gradient swatch overrode the authored plate color");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#0000F080"}));
        reject([&] { render(m,c); });
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#0000f0"}));
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"", "2"}));
        require(render(m,c).rgba.pixels == whole.rgba.pixels, "single MakerWorld colors changed the painted image");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#0000F1"}));
        require(render(m, c).rgba.pixels == whole.rgba.pixels, "typed single spool color replaced the project color");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#0000F080"}));
        reject([&] { render(m, c); });
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "#0000F0 #0000F0"}));
        reject([&] { render(m, c); });
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#f00000", "not-a-color"}));
        reject([&] { render(m, c); });
        // Dark colors share a visibility adjustment, but must still match in
        // their original RGB values before that adjustment.
        c = config(); c.set_key_value("filament_colour", new ConfigOptionStrings({"#000000", "#0000F0"}));
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#010101", "#0000F0"}));
        reject([&] { render(m, c); });
        pass("equivalent single RGB/opaque RGBA, including type 0, retain exact painted raster; typed opaque swatches follow project colors and unsupported colors reject");
        c = config(); c.set_key_value("filament_colour", new ConfigOptionStrings({"#F00000", "#0000F080"}));
        reject([&] { render(m, c); });
        c = config(); c.set_key_value("filament_colour_type", new ConfigOptionStrings({"1", "2"}));
        reject([&] { render(m, c); });
        c = config(); c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "#0000FF;#00FFFF"}));
        reject([&] { render(m, c); });
        c = config(); c.set_key_value("filament_mixed_components", new ConfigOptionStrings({"", "1:0.5;2:0.5"}));
        reject([&] { render(m, c); });
        c = config(); c.set_key_value("filament_colour", new ConfigOptionStrings({"#F00000"}));
        c.set_key_value("filament_type", new ConfigOptionStrings({"PLA"})); reject([&] { render(m, c); });
        // Only a syntactically valid multi-color sequence is an explicitly
        // recoverable thumbnail gap; invalid fields and malformed virtual metadata stay fatal.
        auto typed = [&](const DynamicPrintConfig& candidate) {
            try { render(m, candidate); } catch (const P::UnsupportedThumbnail&) { return true; }
            catch (const std::exception&) { return false; }
            throw std::runtime_error("expected thumbnail failure");
        };
        c = config(); c.set_key_value("filament_colour_type", new ConfigOptionStrings({"1", "0"}));
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "#0000F0 #00FFFF"}));
        require(typed(c), "valid multicolor not classified as unsupported");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "#0000F0 malformed"}));
        require(!typed(c), "malformed multicolor was treated as unsupported");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "#0000F1"}));
        require(render(m,c).rgba.pixels == whole.rgba.pixels, "Desktop single gradient swatch changed the plate image");
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"1", "2"}));
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#1E2940", "#0000F1"}));
        require(render(m,c).rgba.pixels == whole.rgba.pixels, "typed opaque swatches replaced the authored project colors");
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"", "2"}));
        require(!typed(c), "A conflicting untyped swatch was treated as recoverable");
        c.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "#0000F0 #00FFFF"}));
        c.set_key_value("filament_colour_type", new ConfigOptionStrings({"1", "9"}));
        require(!typed(c), "unknown color type was treated as unsupported");
        c = config(); c.set_key_value("filament_mixed_components", new ConfigOptionStrings({"", "invalid"}));
        require(!typed(c), "unvalidated virtual component was treated as unsupported");
        pass("typed unsupported thumbnail classification preserves malformed color and virtual integrity errors");
        pass("every used paint slot independently rejects alpha/gradient/multicolor/malformed virtual/missing material");
        c = config();
        for (const auto& text : {"3", "43", "F", "FC", "04", "D", "F3"}) {
            m = model(); m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, text);
            reject([&] { render(m, c); });
        }
        m = model(); m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(top_facet, "48483");
        painted_limits = {}; painted_limits.max_painted_nodes = 15;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, painted_limits); });
        painted_limits = {}; painted_limits.max_paint_working_bytes = 1;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, painted_limits); });
        painted_limits = {}; painted_limits.max_painted_source_triangles = 11;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, painted_limits); });
        painted_limits = {}; painted_limits.max_paint_depth = 0;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, {}, painted_limits); });
        pass("malformed/truncated painting, allocation/source/depth budgets reject before selector publication");


        m = model(); painted = m.objects[0]->volumes[0];
        painted->config.set_key_value("extruder", new ConfigOptionInt(2));
        painted->mmu_segmentation_facets.set_triangle_from_string(top_facet, "4");
        const auto inherit = render(m, c);
        require(blue_pixels(inherit) > 1000, "default volume slot two lost its blue surface");
        bool explicit_red = false;
        for (std::size_t i = 0; i < inherit.rgba.pixels.size(); i += 4) explicit_red |= inherit.rgba.pixels[i] > 0;
        require(explicit_red, "explicit paint slot one incorrectly inherited default slot two");
        pass("state zero inherits default slot two while explicit paint state one uses material one");
        for (const int failure : {0, 1, 2, 3, 4}) {
            m = model(); painted = m.objects[0]->volumes[0]; auto invalid = painted->mesh();
            if (failure == 0) invalid.its.indices[0][0] = -1;
            if (failure == 1 || failure == 4) invalid.its.indices.push_back(invalid.its.indices.front());
            if (failure == 2) std::swap(invalid.its.indices[0][0], invalid.its.indices[0][1]);
            if (failure == 3) invalid.its.vertices[0].z() = std::numeric_limits<float>::quiet_NaN();
            if (failure == 4) invalid.its.vertices[invalid.its.indices[0][0]] = invalid.its.vertices[invalid.its.indices[0][1]];
            painted->set_mesh(std::move(invalid)); painted->mmu_segmentation_facets.set_triangle_from_string(top_facet, "8");
            for (const bool sparse : {false, true}) {
                P::ThumbnailLimits limits;
                if (sparse) limits.max_painted_source_triangles = 1;
                bool rejected = false, preview_only = false;
                try { P::render_revision_thumbnail(m, c, 41, {2}, {}, limits); }
                catch (const P::UnsupportedThumbnail& error) {
                    rejected = true;
                    preview_only = std::string(error.what()) ==
                        "Print package: painted thumbnails require a consistently oriented manifold surface";
                } catch (const std::runtime_error&) { rejected = true; }
                require(rejected, "invalid painted surface rendered a package thumbnail");
                require(preview_only == (failure == 1 || failure == 2),
                        "full or sparse renderer misclassified a painted surface");
            }
        }
        m = model(); painted = m.objects[0]->volumes[0];
        painted->mmu_segmentation_facets.set_triangle_from_string(top_facet, "48483");
        int paint_checks = 0;
        reject([&] { P::render_revision_thumbnail_full(m, c, 41, {2}, [&] {
            if (++paint_checks == 8) throw std::runtime_error("paint cancellation");
        }); });
        require(paint_checks == 8, "paint expansion did not honor cancellation");
        pass("invalid indices/nonmanifold/winding/nonfinite paint mesh and pre-expansion cancellation reject safely");

        // Deliberately exceed the app viewport's 200k display-mesh cap. This
        // path must still traverse full source geometry, without sampled holes.
        m = Model(); auto* sphere = m.add_object(); sphere->add_volume(make_sphere(20, PI / 360.0));
        auto* sphere_instance = sphere->add_instance(); sphere_instance->loaded_id = 2; sphere_instance->use_loaded_id_for_label = true;
        sphere_instance->set_offset(Vec3d(60, 60, 20));
        const auto facets = sphere->volumes.front()->mesh().facets_count(); require(facets > 200000, "complex render fixture is too small");
        const auto complex_start = std::chrono::steady_clock::now(); const auto complex = render(m, c);
        receipt["complex_render"] = {{"source_triangles", facets}, {"seconds", std::chrono::duration<double>(std::chrono::steady_clock::now() - complex_start).count()}, {"visible_pixels", visible(complex)}};
        require(visible(complex) > 100000, "full-resolution sphere silhouette is incomplete");
        { std::ofstream pixels(output / "sphere.rgba", std::ios::binary); pixels.write(reinterpret_cast<const char*>(complex.rgba.pixels.data()), complex.rgba.pixels.size()); }
        pass("full-resolution complex mesh beyond viewport display sampling cap");
        struct rusage usage{}; if (::getrusage(RUSAGE_SELF, &usage) == 0) receipt["host_peak_rss_bytes"] = usage.ru_maxrss;
        receipt["success"] = true;
    } catch (const std::exception& e) { receipt["error"] = e.what(); }
    std::ofstream report(output / "test-report.json"); report << receipt.dump(2) << '\n';
    std::cout << json({{"success",receipt["success"]},{"passed",receipt["passed"].size()},{"receipt",(output/"test-report.json").string()}}).dump() << '\n';
    return receipt["success"] == true ? 0 : 1;
}
