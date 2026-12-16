#include "ThumbnailRenderer.hpp"
#include "PackageInternal.hpp"
#include "PaintStreamPreflight.hpp"
#include <libslic3r/Exception.hpp>
#include <libslic3r/FilamentMixer.hpp>
#include <libslic3r/MeshBoolean.hpp>
#include <libslic3r/Model.hpp>
#include <algorithm>
#include <limits>
#include <locale>
#include <set>
#include <sstream>
#include <string_view>
#include <libslic3r/Layer.hpp>
#include <libslic3r/Print.hpp>
#include <numeric>
namespace Studio::PrintPackage {
RevisionThumbnail render_revision_thumbnail_full(const Slic3r::Model&,const Slic3r::DynamicPrintConfig&,std::uint64_t,const std::vector<std::size_t>&,const std::function<void()>&,ThumbnailLimits);
RevisionThumbnail render_revision_thumbnail_sparse(const Slic3r::Model&,const Slic3r::DynamicPrintConfig&,std::uint64_t,const std::vector<std::size_t>&,const std::function<void()>&,ThumbnailLimits);
RevisionThumbnail render_revision_thumbnail_snapshot(const Slic3r::Model&,const Slic3r::DynamicPrintConfig&,std::uint64_t,const std::vector<std::size_t>&,const std::function<void()>&,ThumbnailLimits);

PlatePreviewVariants detail::render_x2d_plate_previews(const Slic3r::DynamicPrintConfig& config,
    const std::function<Slic3r::Vec3d(const Slic3r::Vec3d&)>& iso_projection,
    const Slic3r::Vec3d& iso_center, double iso_scale, const PreviewTriangleSource& triangles,
    const std::function<void()>& checkpoint) {
    using namespace Slic3r;
    const auto* model = config.option<ConfigOptionString>("printer_model");
    const auto* bed = config.option<ConfigOptionPoints>("printable_area");
    if (!model || model->value != "Bambu Lab X2D" || !bed || bed->values.size() < 3) return {};

    Vec2d low = Vec2d::Constant(std::numeric_limits<double>::infinity()), high = -low;
    for (const auto& position : bed->values) {
        low = low.cwiseMin(position);
        high = high.cwiseMax(position);
    }
    const Vec2d span = high - low;
    if (!span.allFinite() || span.minCoeff() <= 0) return {};

    constexpr int dimension = 512;
    const Vec2d bed_center = low + span * .5;
    const double bed_scale = dimension / span.maxCoeff();
    const Vec3d light = Vec3d(.35, -.45, .82).normalized(), fill = Vec3d(-.6, .2, .5).normalized();
    // Optional previews run after the main render. A resource limit can omit
    // them without consuming the main render's time budget or swallowing cancellation.
    struct PreviewLimit {};
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    auto check = [&] {
        if (checkpoint) checkpoint();
        if (std::chrono::steady_clock::now() >= deadline) throw PreviewLimit{};
    };
    std::uint64_t remaining_visits = 32000000;
    PlatePreviewVariants result;
    struct Target {
        ThumbnailData& image;
        std::vector<float> depth;
        bool visible = false;
    };
    auto target = [](ThumbnailData& image) {
        image.set(dimension, dimension);
        std::fill(image.pixels.begin(), image.pixels.end(), 0);
        return Target{image, std::vector<float>(dimension * dimension, -std::numeric_limits<float>::infinity())};
    };
    auto edge = [](const Vec3d& a, const Vec3d& b, double x, double y) {
        return (x - a.x()) * (b.y() - a.y()) - (y - a.y()) * (b.x() - a.x());
    };
    auto draw = [&](Target& canvas, const PreviewTriangle& points, const auto& write_pixel) {
        const double area = edge(points[0], points[1], points[2].x(), points[2].y());
        if (!std::isfinite(area) || std::abs(area) < 1e-10) return;
        auto first = [](double a, double b, double c) { return int(std::clamp(std::floor(std::min({a,b,c})), 0., double(dimension))); };
        auto last = [](double a, double b, double c) { return int(std::clamp(std::ceil(std::max({a,b,c})), -1., double(dimension - 1))); };
        const int x0 = first(points[0].x(), points[1].x(), points[2].x());
        const int x1 = last(points[0].x(), points[1].x(), points[2].x());
        const int y0 = first(points[0].y(), points[1].y(), points[2].y());
        const int y1 = last(points[0].y(), points[1].y(), points[2].y());
        if (x1 < x0 || y1 < y0) return;
        const auto visits = std::uint64_t(x1 - x0 + 1) * std::uint64_t(y1 - y0 + 1);
        if (visits > remaining_visits) throw PreviewLimit{};
        remaining_visits -= visits;
        for (int y = y0; y <= y1; ++y) {
            if ((y & 15) == 0) check();
            for (int x = x0; x <= x1; ++x) {
                const double a = edge(points[1], points[2], x + .5, y + .5) / area;
                const double b = edge(points[2], points[0], x + .5, y + .5) / area;
                const double c = 1 - a - b;
                if (a < -1e-12 || b < -1e-12 || c < -1e-12) continue;
                const double depth = a * points[0].z() + b * points[1].z() + c * points[2].z();
                const auto index = std::size_t(y * dimension + x);
                if (depth < canvas.depth[index]) continue;
                canvas.depth[index] = float(depth);
                canvas.visible = true;
                write_pixel(4 * index);
            }
        }
    };
    try {
        auto no_light = target(result.no_light);
        auto top = target(result.top);
        result.pick.set(dimension, dimension);
        std::fill(result.pick.pixels.begin(), result.pick.pixels.end(), 0);
        triangles([&](const PreviewTriangle& world, bool reflected, const auto& rgb,
                      std::size_t material, std::size_t instance_id) {
            if (material == 0 || material > 255 || instance_id == 0 || instance_id > 0x00ffffff) throw PreviewLimit{};
            Vec3d normal = (world[1] - world[0]).cross(world[2] - world[0]);
            if (normal.squaredNorm() < 1e-24) return;
            if (reflected) normal = -normal;
            normal.normalize();
            if (!normal.allFinite()) return;
            PreviewTriangle iso_points, top_points;
            for (std::size_t i = 0; i < world.size(); ++i) {
                iso_points[i] = iso_projection(world[i]) - iso_center;
                iso_points[i].head<2>() = iso_points[i].head<2>() * iso_scale + Vec2d::Constant(dimension * .5);
                const Vec2d on_bed = (world[i].head<2>() - bed_center) * bed_scale;
                top_points[i] = Vec3d(dimension * .5 + on_bed.x(), dimension * .5 - on_bed.y(), world[i].z());
                if (!iso_points[i].allFinite() || !top_points[i].allFinite()) return;
            }
            // Bambu's unlit image encodes the zero-based project filament slot
            // in alpha. Sampling once per pixel keeps those slot values exact.
            const std::array<unsigned char, 4> unlit{rgb[0], rgb[1], rgb[2], static_cast<unsigned char>(256 - material)};
            draw(no_light, iso_points, [&](std::size_t offset) {
                std::copy(unlit.begin(), unlit.end(), no_light.image.pixels.begin() + offset);
            });
            const double shade = .36 + .52 * std::max(0., normal.dot(light)) + .12 * std::max(0., normal.dot(fill));
            std::array<unsigned char, 4> shaded{0, 0, 0, 255};
            for (std::size_t channel = 0; channel < rgb.size(); ++channel)
                shaded[channel] = static_cast<unsigned char>(std::lround(rgb[channel] * shade));
            // The pick image uses the completed slice's identify_id in RGB.
            // Sharing the top raster pass gives both images identical visibility.
            const std::array<unsigned char, 4> pick_color{
                static_cast<unsigned char>(instance_id & 0xff),
                static_cast<unsigned char>((instance_id >> 8) & 0xff),
                static_cast<unsigned char>((instance_id >> 16) & 0xff),
                255
            };
            draw(top, top_points, [&](std::size_t offset) {
                std::copy(shaded.begin(), shaded.end(), top.image.pixels.begin() + offset);
                std::copy(pick_color.begin(), pick_color.end(), result.pick.pixels.begin() + offset);
            });
        }, check);
        check();
        if (!top.visible) {
            result.top.reset();
            result.pick.reset();
        }
        if (!no_light.visible) result.no_light.reset();
        return result;
    } catch (const PreviewLimit&) {
        return {};
    }
}

static std::array<unsigned char, 4> decode_thumbnail_color(std::string_view value) {
    using detail::require;
    require((value.size() == 7 || value.size() == 9) && value.front() == '#',
            "thumbnail needs explicit RGB or RGBA material colors");
    const auto digit = [](char c) {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        throw std::runtime_error("Print package: invalid thumbnail material color");
    };
    const auto byte = [&](std::size_t offset) {
        return static_cast<unsigned char>(16 * digit(value[offset]) + digit(value[offset + 1]));
    };
    return {byte(1), byte(3), byte(5), value.size() == 9 ? byte(7) : static_cast<unsigned char>(255)};
}

std::string detail::filament_mix_error(const Slic3r::DynamicPrintConfig& config, std::size_t index,
                                       std::size_t count, const std::function<void()>& check) {
    using namespace Slic3r;
    const auto* flags = config.option<ConfigOptionBools>("filament_is_mixed");
    const auto* components = config.option<ConfigOptionStrings>("filament_mixed_components");
    const auto* ratios = config.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios");
    const auto* gradients = config.option<ConfigOptionBools>("filament_mixed_gradient");
    if (!flags || index >= flags->size() || !flags->values[index]) {
        if ((components && index < components->size() && !components->values[index].empty()) ||
            (ratios && index < ratios->size() && !ratios->values[index].empty()) ||
            (gradients && index < gradients->size() && gradients->values[index]))
            return "missing mixed filament flag";
        return {};
    }
    if (flags->size() != count || !components || components->size() != count || !ratios || ratios->size() != count)
        return "mix does not match the project filament slots";

    // The engine's validator accepts numeric prefixes and a trailing comma.
    // Check whole tokens before it checks distinct physical IDs and ratio counts.
    const auto complete_list = [&](const std::string& text, auto value) {
        std::istringstream in(text);
        in.imbue(std::locale::classic());
        double sum = 0;
        for (std::size_t i = 0; i < count; ++i) {
            if (check) check();
            if (!(in >> value) || value <= 0 || !std::isfinite(sum += value)) return false;
            in >> std::ws;
            if (in.eof()) return true;
            if (in.get() != ',') return false;
        }
        return false;
    };
    if (!complete_list(components->values[index], 0)) return "invalid components";
    // An empty entry means equal shares in FilamentMixer.
    if (!ratios->values[index].empty() && !complete_list(ratios->values[index], 0.0)) return "invalid ratios";
    const auto* ranges = config.option<ConfigOptionStrings>("filament_mixed_gradient_range");
    const auto* curves = config.option<ConfigOptionStrings>("filament_mixed_gradient_curve");
    const std::vector<unsigned char> no_flags;
    const std::vector<std::string> no_strings;
    const auto errors = validate_mixed_filament_params(flags->values, components->values, ratios->values,
        gradients ? gradients->values : no_flags, ranges ? ranges->values : no_strings, curves ? curves->values : no_strings);
    return errors.empty() ? std::string{} : errors.begin()->second;
}

detail::ThumbnailMaterialColor detail::validate_thumbnail_material(
    const Slic3r::DynamicPrintConfig& config, std::size_t material, const std::function<void()>& check) {
    using namespace Slic3r;
    const auto* colors = config.option<ConfigOptionStrings>("filament_colour");
    require(colors && material > 0 && material <= colors->size(), "thumbnail part has an invalid material slot");
    const auto index = material - 1;
    const auto primary = decode_thumbnail_color(colors->values[index]);
    const auto* types = config.option<ConfigOptionStrings>("filament_colour_type");
    const auto* mixed = config.option<ConfigOptionStrings>("filament_multi_colour");
    const bool explicit_color = mixed && index < mixed->size() && !mixed->values[index].empty();
    if (types && index < types->size()) {
        const auto& type = types->values[index];
        require(type.empty() || type == "0" || type == "1" || (type == "2" && explicit_color),
                "invalid thumbnail material color type");
    }
    ThumbnailMaterialColor result{{primary[0], primary[1], primary[2]}, primary[3] != 255, false};
    if (explicit_color) {
        std::istringstream stream(mixed->values[index]);
        std::string token;
        std::array<unsigned char, 4> first{};
        std::size_t count = 0;
        while (stream >> token) {
            if (check) check();
            const auto rgba = decode_thumbnail_color(token);
            if (count++ == 0) first = rgba;
            result.translucent |= rgba[3] != 255;
        }
        require(count > 0, "invalid thumbnail material color");
        // The desktop plate uses the project display color. A typed slot with
        // one opaque swatch can keep an independent spool color. One swatch
        // does not make a gradient or a multicolor material.
        const bool typed = types && index < types->size() && !types->values[index].empty();
        if (count == 1 && (!typed || result.translucent))
            require(std::equal(result.rgb.begin(), result.rgb.end(), first.begin()),
                    "single thumbnail material color differs from the configured color");
        result.multicolor = count > 1;
    }
    // A virtual slot already carries its blended project display color in
    // filament_colour. Keep that color and the original authoring slot.
    if (const auto error = filament_mix_error(config, index, colors->size(), check); !error.empty())
        throw std::runtime_error("Print package: invalid thumbnail mix: " + error);
    return result;
}

void detail::ThumbnailCuts::add(const Slic3r::ModelObject& object, const std::function<void()>& check) {
    using namespace Slic3r;
    // Corefinement is synchronous. Bound the total operands before any mesh
    // copy and checkpoint between operations on the render's shared deadline.
    constexpr std::size_t max_boolean_input_faces = 50000;
    constexpr std::size_t max_boolean_face_pairs = 2000000;
    auto validate_operand = [&](const indexed_triangle_set& mesh, const Transform3d& placement) {
        const double determinant = placement.linear().determinant();
        if (mesh.indices.empty() || !placement.matrix().allFinite() ||
            !std::isfinite(determinant) || std::abs(determinant) < 1e-20)
            throw UnsupportedThumbnail("negative-volume geometry has no usable surface or transform");
        if (mesh.indices.size() > max_boolean_input_faces || mesh.vertices.size() > max_boolean_input_faces)
            throw SlicedImageRequired("negative-volume geometry exceeds the print thumbnail work limit");
        for (std::size_t i = 0; i < mesh.vertices.size(); ++i) {
            if ((i & 255) == 0) check();
            require(mesh.vertices[i].allFinite(), "negative-volume thumbnail contains a non-finite vertex");
        }
        for (std::size_t i = 0; i < mesh.indices.size(); ++i) {
            if ((i & 255) == 0) check();
            const auto& face = mesh.indices[i];
            for (int j = 0; j < 3; ++j)
                require(face[j] >= 0 && std::size_t(face[j]) < mesh.vertices.size() && face[j] != face[(j + 1) % 3],
                        "negative-volume thumbnail contains an invalid triangle");
        }
    };
    struct Cutter { const ModelVolume* volume; Transform3d placement; BoundingBoxf3 bounds; };
    std::vector<Cutter> cutters;
    for (const auto* volume : object.volumes) {
        check();
        require(volume != nullptr, "thumbnail contains an absent part");
        if (!volume->is_negative_volume()) continue;
        const auto placement = volume->get_matrix();
        validate_operand(volume->mesh().its, placement);
        if (cutters.size() == 256)
            throw UnsupportedThumbnail("too many negative volumes for a print thumbnail");
        cutters.push_back({volume, placement, volume->mesh().transformed_bounding_box(placement)});
    }
    if (cutters.empty()) return;
    std::size_t remaining_cutters = cutters.size();
    for (const auto* part : object.volumes) {
        check();
        if (part->is_negative_volume()) { --remaining_cutters; continue; }
        if (!part->is_model_part() || remaining_cutters == 0) continue;
        const auto placement = part->get_matrix();
        const auto bounds = part->mesh().transformed_bounding_box(placement);
        std::optional<TriangleMesh> surface;
        // PrintObjectSlice clips the positive regions preceding each cutter.
        for (std::size_t i = cutters.size() - remaining_cutters; i < cutters.size(); ++i) {
            check();
            const auto& cutter = cutters[i];
            if ((bounds.max.array() <= cutter.bounds.min.array()).any() ||
                (bounds.min.array() >= cutter.bounds.max.array()).any()) continue;
            if (part->is_mm_painted() || !part->mmu_segmentation_facets.get_data().second.empty())
                throw SlicedImageRequired("a negative volume intersects a painted part; use its sliced material image");
            const auto source_faces = surface ? surface->its.indices.size() : part->mesh().its.indices.size();
            const auto cutter_faces = cutter.volume->mesh().its.indices.size();
            const auto work = source_faces + cutter_faces;
            if (work > max_boolean_input_faces - boolean_input_faces ||
                source_faces > (max_boolean_face_pairs - boolean_face_pairs) / cutter_faces)
                throw SlicedImageRequired("negative-volume geometry exceeds the print thumbnail work limit");
            boolean_input_faces += work;
            boolean_face_pairs += source_faces * cutter_faces;
            if (!surface) {
                validate_operand(part->mesh().its, placement);
                surface.emplace(part->mesh());
                surface->transform(placement, true);
            }
            TriangleMesh tool(cutter.volume->mesh());
            tool.transform(cutter.placement, true);
            using namespace MeshBoolean::cgal;
            try {
                auto solid = triangle_mesh_to_cgal(*surface);
                auto mask = triangle_mesh_to_cgal(tool);
                if (!does_bound_a_volume(*solid) || !does_bound_a_volume(*mask))
                    throw UnsupportedThumbnail("negative-volume thumbnails require closed, consistently oriented solids");
                minus(*solid, *mask);
                if (!empty(*solid) && !does_bound_a_volume(*solid))
                    throw UnsupportedThumbnail("negative-volume subtraction did not produce a closed surface");
                *surface = cgal_to_triangle_mesh(*solid);
            } catch (const Slic3r::CriticalException&) {
                throw UnsupportedThumbnail("a negative volume could not be resolved for this print thumbnail");
            }
            check();
            if (surface->empty()) break;
            if (surface->its.indices.size() > max_boolean_input_faces ||
                surface->its.vertices.size() > max_boolean_input_faces)
                throw UnsupportedThumbnail("negative-volume subtraction exceeds the print thumbnail geometry limit");
        }
        if (surface) meshes.emplace(part, std::move(surface->its));
    }
}

// Render a solid view from the finished object cross sections. They already
// contain the slice's cutouts and placed instances, even when firmware-specific
// G-code has no object labels. Supports, towers and travel are separate data.
static bool validate_sliced_image_inputs(const Slic3r::Model& model, const Slic3r::DynamicPrintConfig& config,
                                         const std::vector<std::size_t>& labels,
                                         const std::function<void()>& checkpoint, ThumbnailLimits limits) {
    using namespace Slic3r;
    using detail::require;
    const auto start = std::chrono::steady_clock::now();
    const auto check = [&] {
        if (checkpoint) checkpoint();
        require(std::chrono::steady_clock::now() - start <= limits.max_duration,
                "sliced image input validation exceeded its time budget");
    };
    const auto* colors = config.option<ConfigOptionStrings>("filament_colour");
    require(colors && !colors->values.empty(), "thumbnail needs explicit material colors");
    const std::set<std::size_t> completed(labels.begin(), labels.end());
    std::set<std::size_t> used_materials;
    // Examine every printed volume before allowing a capability fallback. A
    // budget or translucent color on the first part must not hide corrupt
    // annotation data elsewhere. The stream parser never creates a selector.
    constexpr auto unexpanded = std::numeric_limits<std::size_t>::max();
    const detail::PaintBudget grammar_only{unexpanded, unexpanded, 128,
        static_cast<unsigned>(std::min<std::size_t>(32, colors->values.size()))};
    for (const auto* object : model.objects) {
        check();
        require(object != nullptr, "thumbnail contains an absent object");
        const auto printed = std::any_of(object->instances.begin(), object->instances.end(), [&](const auto* instance) {
            check();
            require(instance != nullptr, "thumbnail contains an absent instance");
            return completed.count(instance->loaded_id) != 0;
        });
        if (!printed) continue;
        for (const auto* volume : object->volumes) {
            check();
            require(volume != nullptr, "thumbnail contains an absent part");
            if (!volume->is_model_part()) continue;
            const auto material = volume->extruder_id();
            require(material > 0 && std::size_t(material) <= colors->size(), "thumbnail part has an invalid material slot");
            used_materials.insert(material);
            const auto& mesh = volume->mesh().its;
            for (std::size_t i = 0; i < mesh.vertices.size(); ++i) {
                if ((i & 255) == 0) check();
                require(mesh.vertices[i].allFinite(), "sliced image source has a non-finite vertex");
            }
            for (std::size_t i = 0; i < mesh.indices.size(); ++i) {
                if ((i & 255) == 0) check();
                const auto& face = mesh.indices[i];
                for (int side = 0; side < 3; ++side)
                    require(face[side] >= 0 && std::size_t(face[side]) < mesh.vertices.size(),
                            "sliced image source has an invalid triangle index");
            }
            const auto& paint = volume->mmu_segmentation_facets.get_data();
            if (paint.first.empty() && paint.second.empty()) continue;
            const auto stats = detail::preflight_paint(paint, mesh.indices.size(), grammar_only, check);
            for (std::size_t state = 1; state < stats.states.size(); ++state)
                if (stats.states[state]) used_materials.insert(state);
        }
    }

    bool multicolor = false;
    for (const auto material : used_materials)
        multicolor |= detail::validate_thumbnail_material(config, material, check).multicolor;
    return multicolor;
}

static RevisionThumbnail render_sliced_thumbnail(const Slic3r::Print& print,
    const Slic3r::Model& model, std::uint64_t revision, const std::vector<std::size_t>& labels,
    const std::function<void()>& checkpoint, ThumbnailLimits limits) {
    using namespace Slic3r;
    using detail::require;
    constexpr int size = 512;
    constexpr double cosine = 0.82, sine = 0.57;
    const auto start = std::chrono::steady_clock::now();
    auto check = [&] {
        if (checkpoint) checkpoint();
        if (std::chrono::steady_clock::now() - start > limits.max_duration)
            throw UnsupportedThumbnail("the sliced object image exceeded its time budget");
    };
    std::uint64_t work = 0;
    auto charge = [&](std::uint64_t amount) {
        if (amount > limits.max_pixel_visits - work)
            throw UnsupportedThumbnail("the sliced object image exceeded its work budget");
        work += amount;
    };
    const std::set<std::size_t> expected(labels.begin(), labels.end());
    require(!expected.empty() && expected.size() == labels.size() &&
            *expected.begin() > 0 && *expected.rbegin() <= 0xffffff, "invalid completed object labels");
    RevisionThumbnail image;
    image.revision = revision;
    image.from_sliced_sections = true;
    for (const auto* object : model.objects) for (const auto* instance : object->instances)
        if (expected.count(instance->loaded_id)) {
            require(instance->use_loaded_id_for_label, "object image lost its instance label");
            image.loaded_labels.push_back(instance->loaded_id);
        }
    require(image.loaded_labels.size() == expected.size() &&
            std::set<std::size_t>(image.loaded_labels.begin(), image.loaded_labels.end()) == expected,
            "completed object labels do not match the model");
    struct Section { const Layer* layer; Vec2d shift; };
    std::vector<Section> sections;
    std::set<std::size_t> represented;
    Vec2d low = Vec2d::Constant(std::numeric_limits<double>::infinity()), high = -low;
    auto project = [](const Point& point, const Vec2d& shift, double z) -> Vec2d {
        const Vec2d world = point.cast<double>() * SCALING_FACTOR + shift;
        return {(world.x() + world.y()) * 0.7071067812,
                (world.y() - world.x()) * 0.7071067812 * sine + cosine * z};
    };
    for (const auto* object : print.objects()) for (const auto& instance : object->instances()) {
        check();
        require(instance.model_instance && expected.count(instance.model_instance->loaded_id),
                "the sliced image contains an unexpected object");
        const Vec2d shift = instance.shift_without_plate_offset().cast<double>() * SCALING_FACTOR;
        const auto before = sections.size();
        for (const auto* layer : object->layers()) {
            check();
            if (layer->lslices.empty()) continue;
            require(std::isfinite(layer->print_z) && layer->lslices_bboxes.size() == layer->lslices.size(),
                    "the completed layer is missing its object bounds");
            if (sections.size() >= limits.max_expanded_triangles ||
                sections.size() >= limits.max_paint_working_bytes / (2 * sizeof(Section)))
                throw UnsupportedThumbnail("too many sections for a sliced object image");
            sections.push_back({layer, shift});
            for (const auto& box : layer->lslices_bboxes) {
                for (auto x : {box.min.x(), box.max.x()}) for (auto y : {box.min.y(), box.max.y()}) {
                    const auto p = project(Point(x,y), shift, layer->print_z);
                    low = low.cwiseMin(p); high = high.cwiseMax(p);
                }
            }
        }
        require(sections.size() > before && represented.insert(instance.model_instance->loaded_id).second,
                "the sliced object image has an empty or duplicate instance");
    }
    require(represented == expected && low.allFinite() && high.allFinite(), "incomplete sliced object image");
    const auto span = (high-low).maxCoeff();
    require(std::isfinite(span) && span > 0, "empty sliced object bounds");
    const double scale = (size-24)/span;
    const Vec2d origin = Vec2d::Constant(size*0.5) - (low+high)*(0.5*scale);
    // At the same screen pixel the highest intersecting section is nearest.
    // Each pixel is shaded once. The successor table skips already filled spans.
    std::sort(sections.begin(),sections.end(),[](const Section& a,const Section& b) {
        return a.layer->print_z > b.layer->print_z;
    });
    std::vector<int> successor(size*(size+1));
    std::iota(successor.begin(),successor.end(),0);
    auto unfilled = [&](int index) {
        while (successor[index] != index) {
            successor[index] = successor[successor[index]];
            index = successor[index];
        }
        return index;
    };
    std::vector<float> heights(size*size, -std::numeric_limits<float>::infinity());
    std::array<std::vector<double>,size> crossings;
    std::size_t edges = 0, intersections = 0, visible = 0;
    for (const auto& section : sections) {
        const auto& layer = *section.layer;
        check();
        for (const auto& outline : layer.lslices) {
            int from = size, to = -1;
            auto trace = [&](const Polygon& ring) {
                if (ring.points.size() < 3) return;
                auto pixel = [&](const Point& p) -> Vec2d { return project(p,section.shift,layer.print_z)*scale+origin; };
                Vec2d a = pixel(ring.points.back());
                for (const auto& point : ring.points) {
                    if (++edges > limits.max_expanded_triangles)
                        throw UnsupportedThumbnail("too many contour edges for a sliced object image");
                    if ((edges & 1023) == 0) check();
                    const Vec2d b = pixel(point);
                    const int begin = std::max(0,int(std::ceil(std::min(a.y(),b.y())-0.5)));
                    const int end = std::min(size,int(std::ceil(std::max(a.y(),b.y())-0.5)));
                    for (int y=begin; y<end; ++y) {
                        if (++intersections > limits.max_paint_working_bytes / (4*sizeof(double)))
                            throw UnsupportedThumbnail("the sliced contour exceeds the image memory budget");
                        crossings[y].push_back(a.x() + (y+0.5-a.y())*(b.x()-a.x())/(b.y()-a.y()));
                    }
                    if (end > begin) { from = std::min(from,begin); to = std::max(to,end-1); }
                    a = b;
                }
            };
            trace(outline.contour);
            for (const auto& hole : outline.holes) trace(hole);
            charge(intersections);
            for (int y=from; y<=to; ++y) {
                auto& row = crossings[y];
                std::sort(row.begin(),row.end());
                require(row.size()%2 == 0, "open contour in sliced object image");
                const int base = y*(size+1);
                for (std::size_t j=0; j<row.size(); j+=2) {
                    const int left = std::clamp(int(std::ceil(row[j]-0.5)),0,size);
                    const int right = std::clamp(int(std::ceil(row[j+1]-0.5)),0,size);
                    for (int i=unfilled(base+left); i<base+right; i=successor[i]) {
                        heights[y*size+i-base] = float(layer.print_z * scale);
                        successor[i] = unfilled(i+1);
                        ++visible;
                    }
                }
                row.clear();
            }
            intersections = 0;
        }
    }
    check();
    require(visible > 0, "the completed surfaces have no visible pixels");
    image.rgba.set(size,size);
    std::fill(image.rgba.pixels.begin(),image.rgba.pixels.end(),0);
    for (int y=0;y<size;y++) for (int x=0;x<size;x++) {
        const int i=y*size+x;
        const float h=heights[i];
        if (!std::isfinite(h)) continue;
        const auto delta = [&](int neighbor) {
            return std::isfinite(heights[neighbor]) ? std::clamp(h-heights[neighbor],-3.f,3.f) : 1.5f;
        };
        const float light = std::clamp(191.f + 15.f*delta(x ? i-1 : i) + 13.f*delta(y+1<size ? i+size : i),85.f,239.f);
        auto* color = &image.rgba.pixels[4*i];
        color[0]=color[1]=color[2]=static_cast<unsigned char>(light);
        color[3]=255;
    }
    return image;
}

RevisionThumbnail render_revision_thumbnail(const Slic3r::Model& model,const Slic3r::DynamicPrintConfig& config,std::uint64_t revision,const std::vector<std::size_t>& labels,const std::function<void()>& checkpoint,ThumbnailLimits limits) {
    // The regular render and any object snapshot share one time budget.
    const auto start=std::chrono::steady_clock::now();
    bool oversized_paint=false;
    {
        for(const auto* object:model.objects) {
            if(checkpoint)checkpoint();
            if(!object) continue;
            bool selected=false;
            for(const auto* instance:object->instances)
                if(instance && std::find(labels.begin(),labels.end(),instance->loaded_id)!=labels.end()) {selected=true;break;}
            if(!selected) continue;
            for(const auto* volume:object->volumes)
                if(volume && (volume->is_mm_painted() || !volume->mmu_segmentation_facets.get_data().second.empty()) && volume->mesh().its.indices.size()>limits.max_painted_source_triangles)
                    oversized_paint=true;
        }
    }
    const auto remaining_time = [&] {
        const auto used = std::chrono::ceil<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start);
        return used < limits.max_duration ? limits.max_duration - used : std::chrono::milliseconds::zero();
    };
    auto render_limits = limits;
    render_limits.max_duration = remaining_time();
    if (render_limits.max_duration <= std::chrono::milliseconds::zero())
        throw std::runtime_error("Print package: thumbnail exceeded its time budget");
    try {
        return oversized_paint ? render_revision_thumbnail_sparse(model, config, revision, labels, checkpoint, render_limits)
                               : render_revision_thumbnail_full(model, config, revision, labels, checkpoint, render_limits);
    } catch (const PaintedThumbnailMemoryLimit&) {
        // The selector allocations have unwound and the raster has not started.
        // Take a plain image of these same plate objects without expanding paint.
        if (checkpoint) checkpoint();
        render_limits.max_duration = remaining_time();
        if (render_limits.max_duration <= std::chrono::milliseconds::zero())
            throw std::runtime_error("Print package: thumbnail exceeded its time budget");
        return render_revision_thumbnail_snapshot(model, config, revision, labels, checkpoint, render_limits);
    }
}
RevisionThumbnail render_print_thumbnail(const Slic3r::Print& print, const Slic3r::Model& model,
    const Slic3r::DynamicPrintConfig& config, std::uint64_t revision,
    const std::vector<std::size_t>& labels, const std::function<void()>& checkpoint) {
    const ThumbnailLimits limits;
    try {
        return render_revision_thumbnail(model, config, revision, labels, checkpoint, limits);
    } catch (const SlicedImageRequired&) {
        // The editable mesh exceeds the surface renderer's capabilities.
    } catch (const DegeneratePaintSurface&) {
        // The slice has already resolved zero-area faces in the paint mesh.
    } catch (const UnsupportedThumbnail&) {
        // Preview-only output also carries the completed G-code.
        (void)validate_sliced_image_inputs(model, config, labels, checkpoint, limits);
        throw;
    }
    if (validate_sliced_image_inputs(model, config, labels, checkpoint, limits))
        throw UnsupportedThumbnail("multicolor material thumbnails are not available yet");
    return render_sliced_thumbnail(print, model, revision, labels, checkpoint, limits);
}

}
