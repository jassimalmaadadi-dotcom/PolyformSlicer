#include "ThumbnailRenderer.hpp"
#include "PackageInternal.hpp"
#include "PaintStreamPreflight.hpp"
#include <libslic3r/Model.hpp>
#include <libslic3r/TriangleSelector.hpp>
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <tuple>

namespace Studio::PrintPackage {
namespace {
using namespace Slic3r;
using detail::require;
constexpr int image_size = 512, raster_size = image_size * 2;
struct Color { std::array<unsigned char, 3> rgb; std::size_t material; };
struct PaintedSurface {
    std::unique_ptr<TriangleSelector> selector;
    std::array<Color, 33> palette{};
    std::size_t leaves = 0;
};
void validate_painted_geometry(const indexed_triangle_set& mesh, const std::function<void()>& check) {
    bool degenerate = false;
    for (std::size_t i = 0; i < mesh.vertices.size(); ++i) {
        if ((i & 255) == 0) check();
        require(mesh.vertices[i].allFinite(), "painted thumbnail contains non-finite geometry");
    }
    for (std::size_t i = 0; i < mesh.indices.size(); ++i) {
        if ((i & 255) == 0) check();
        const auto& t = mesh.indices[i];
        for (int j = 0; j < 3; ++j)
            require(t[j] >= 0 && std::size_t(t[j]) < mesh.vertices.size() && t[j] != t[(j+1)%3],
                    "painted thumbnail mesh index is invalid or degenerate");
        const auto cross = (mesh.vertices[t[1]] - mesh.vertices[t[0]]).cross(mesh.vertices[t[2]] - mesh.vertices[t[0]]);
        require(cross.allFinite(), "painted thumbnail contains non-finite geometry");
        degenerate |= cross.squaredNorm() == 0;
    }
    if (degenerate)
        throw DegeneratePaintSurface("Print package: painted thumbnail contains degenerate geometry");
}
// Validate before the upstream constructor indexes vertices and computes
// neighbors. The valence limit also bounds its otherwise quadratic neighbor
// search. Nonmanifold or inconsistent surfaces remain an explicit gap.
void validate_painted_mesh(const indexed_triangle_set& mesh, const std::function<void()>& check) {
    bool degenerate = false;
    struct Edge { int low, high; bool reversed; };
    std::vector<unsigned short> degree(mesh.vertices.size(), 0);
    std::vector<Edge> edges;
    edges.reserve(mesh.indices.size() * 3);
    for (std::size_t facet = 0; facet < mesh.indices.size(); ++facet) {
        if ((facet & 255) == 0) check();
        const auto& indices = mesh.indices[facet];
        for (int side = 0; side < 3; ++side) {
            const int a = indices[side], b = indices[(side + 1) % 3];
            require(a >= 0 && std::size_t(a) < mesh.vertices.size(),
                    "painted thumbnail mesh index is invalid");
            require(mesh.vertices[a].allFinite(), "painted thumbnail contains non-finite geometry");
            require(++degree[a] <= 256, "painted thumbnail mesh exceeds the vertex-neighbor budget");
            edges.push_back({std::min(a, b), std::max(a, b), a > b});
        }
        const auto cross = (mesh.vertices[indices[1]] - mesh.vertices[indices[0]])
            .cross(mesh.vertices[indices[2]] - mesh.vertices[indices[0]]);
        require(cross.allFinite(), "painted thumbnail contains non-finite geometry");
        degenerate |= cross.squaredNorm() == 0;
    }
    if (degenerate)
        throw DegeneratePaintSurface("Print package: painted thumbnail contains degenerate geometry");
    auto less = [](const Edge& a, const Edge& b) { return std::tie(a.low, a.high) < std::tie(b.low, b.high); };
    std::sort(edges.begin(), edges.end(), less);
    check();
    std::size_t groups = 0;
    for (std::size_t i = 0; i < edges.size();) {
        // Group widths vary between boundary and shared edges. Counting raw
        // offsets can skip every checkpoint after an odd boundary offset.
        if ((groups++ & 255) == 0) check();
        std::size_t end = i + 1;
        while (end < edges.size() && edges[i].low == edges[end].low && edges[i].high == edges[end].high) ++end;
        // The slicer has already validated the toolpaths. Refuse to render
        // unsupported painted topology while allowing an opted-in preview.
        if (end - i > 2 || (end - i == 2 && edges[i].reversed == edges[i + 1].reversed))
            throw SlicedImageRequired("painted thumbnails require a consistently oriented manifold surface");
        i = end;
    }
}
std::size_t paint_working_bytes(const indexed_triangle_set& mesh, const detail::PaintData& data,
                               const detail::PaintStats& stats, unsigned depth) {
    // Pinned selector: deserialize reserves max(source faces, nibbles), split
    // growth reserves next power of two; vertices append at most 3 per split.
    // Include old+new allocation peaks, neighbor/normal/index construction,
    // validation edges/degree, DFS stack and allocator headroom. Not total RSS.
    std::uint64_t capacity = 1;
    while (capacity < stats.nodes) capacity *= 2;
    capacity = std::max(capacity, std::uint64_t(data.second.size() / 4));
    const auto vertices = std::max(mesh.vertices.size(), mesh.indices.size() / 2) + 3 * stats.splits;
    const std::uint64_t bytes = 3 * capacity * sizeof(std::declval<TriangleSelector&>().get_triangles().front()) +
        3 * std::uint64_t(vertices) * sizeof(std::declval<TriangleSelector&>().get_vertices().front()) +
        128 * std::uint64_t(mesh.indices.size()) + 32 * std::uint64_t(mesh.vertices.size()) +
        128 * std::uint64_t(depth + 1) + 65536;
    require(bytes <= std::numeric_limits<std::size_t>::max(), "painted thumbnail allocation estimate overflows");
    return std::size_t(bytes);
}
struct RenderPart {
    const indexed_triangle_set* mesh;
    Transform3d transform;
    Color color;
    bool reflected;
    std::size_t instance_id;
    std::shared_ptr<PaintedSurface> paint;
};
} // namespace

static RevisionThumbnail render_thumbnail(const Slic3r::Model& model,
                                          const Slic3r::DynamicPrintConfig& config,
                                          std::uint64_t revision,
                                          const std::vector<std::size_t>& completed_labels,
                                          const std::function<void()>& checkpoint,
                                          ThumbnailLimits limits, bool object_snapshot) {
    using namespace Slic3r;
    const auto started = std::chrono::steady_clock::now();
    auto check = [&] {
        if (checkpoint) checkpoint();
        require(std::chrono::steady_clock::now() - started < limits.max_duration,
                "thumbnail exceeded its rendering time budget; ordinary slicing remains available");
    };
    check();
    require(limits.max_expanded_triangles > 0 && limits.max_pixel_visits > 0,
            "thumbnail rendering budget is empty");
    const auto* colors = config.option<ConfigOptionStrings>("filament_colour");
    const auto* types = config.option<ConfigOptionStrings>("filament_type");
    require(colors && types && !colors->values.empty() && colors->values.size() == types->values.size(),
            "thumbnail material color cardinality differs from the slice");
    RevisionThumbnail result; result.revision = revision;
    require(!completed_labels.empty() && completed_labels.size() <= 100000, "completed thumbnail label count is invalid");
    const std::set<std::size_t> expected(completed_labels.begin(), completed_labels.end());
    require(!expected.empty() && expected.size() == completed_labels.size() && expected.size() <= 100000 &&
            *expected.begin() > 0 && *expected.rbegin() <= 0x00ffffff, "completed thumbnail label set is invalid");
    std::vector<RenderPart> parts;
    detail::ThumbnailCuts cuts;
    std::set<std::size_t> label_set;
    std::size_t triangle_count = 0;
    std::size_t paint_bytes = 0;
    std::map<const ModelVolume*, std::shared_ptr<PaintedSurface>> paint_cache;
    const auto material_color = [&](std::size_t material) {
        const auto decoded = detail::validate_thumbnail_material(config, material, check);
        if (decoded.multicolor) throw UnsupportedThumbnail("multicolor material thumbnails are not available yet");
        if (decoded.translucent) throw SlicedImageRequired("Use the sliced plate image for translucent filament.");
        Color color{decoded.rgb, material};
        // Match the viewport's visibility adjustment for very dark materials.
        if (*std::max_element(color.rgb.begin(), color.rgb.end()) < 51) color.rgb = {51, 51, 51};
        return color;
    };
    for (const auto* object : model.objects) {
        check();
        require(object != nullptr, "thumbnail contains an absent object");
        bool checked_cuts = false;
        for (const auto* instance : object->instances) {
            check();
            require(instance != nullptr, "thumbnail contains an absent instance");
            if (!expected.count(instance->loaded_id)) continue;
            require(instance->use_loaded_id_for_label && instance->loaded_id > 0 && instance->loaded_id <= 0x00ffffff &&
                    label_set.insert(instance->loaded_id).second, "thumbnail instance labels are missing or duplicated");
            if (!checked_cuts) {
                cuts.add(*object, check);
                checked_cuts = true;
            }
            result.loaded_labels.push_back(instance->loaded_id);
            bool has_model_part = false;
            for (const auto* volume : object->volumes) {
                check();
                require(volume != nullptr, "thumbnail contains an absent part");
                if (volume->is_negative_volume()) continue;
                if (!volume->is_model_part()) {
                    for (const auto* key : {"extruder", "wall_filament", "solid_infill_filament"})
                        if (volume->config.has(key) && volume->config.opt_int(key) != 0)
                            throw UnsupportedThumbnail("material-changing modifier thumbnails are not available yet; export the editable project instead");
                    continue;
                }
                const auto material = volume->extruder_id();
                require(material > 0 && std::size_t(material) <= colors->values.size(), "thumbnail part has an invalid material slot");
                // Desktop plate thumbnails render the authoring volume's
                // material and painted facets, not feature-specific toolpaths.
                // The slice and package retain their actual feature routing.
                const auto color = material_color(material);
                const auto resolved = cuts.meshes.find(volume);
                const bool cut = resolved != cuts.meshes.end();
                const auto& surface = cut ? resolved->second : volume->mesh().its;
                if (surface.indices.empty() && cut) continue;
                const auto transform = cut ? instance->get_matrix() : instance->get_matrix() * volume->get_matrix();
                require(transform.matrix().allFinite(), "thumbnail contains a non-finite transform");
                const double determinant = transform.linear().determinant();
                require(std::isfinite(determinant) && std::abs(determinant) > 1e-20, "thumbnail contains a singular transform");
                std::shared_ptr<PaintedSurface> paint;
                if (volume->is_mm_painted() || !volume->mmu_segmentation_facets.get_data().second.empty()) {
                    const auto cached = paint_cache.find(volume);
                    if (cached != paint_cache.end()) paint = cached->second;
                    else {
                        const auto& mesh = volume->mesh().its;
                        require(mesh.vertices.size() <= std::size_t(std::numeric_limits<int>::max()) &&
                                limits.max_painted_nodes <= std::size_t(std::numeric_limits<int>::max()) / 4,
                                "painted thumbnail exceeds its index range");
                        const auto& data = volume->mmu_segmentation_facets.get_data();
                        const auto stats = detail::preflight_paint(data, mesh.indices.size(),
                            {limits.max_painted_nodes, limits.max_expanded_triangles - triangle_count,
                             limits.max_paint_depth, unsigned(std::min<std::size_t>(32, colors->values.size()))}, check);
                        const auto bytes = object_snapshot ? 0 : paint_working_bytes(mesh, data, stats, limits.max_paint_depth);
                        if (object_snapshot) {
                            for (unsigned state = 1; state < stats.states.size(); ++state)
                                if (stats.states[state]) (void)material_color(state);
                            validate_painted_geometry(mesh, check);
                            if (data.first.size() > limits.max_painted_source_triangles)
                                throw UnsupportedThumbnail("This painted model is too detailed for a print thumbnail. You can still preview this slice.");
                            // Only one source mesh's validation buffers are live at a time.
                            // The object view draws the original faces in their base colors.
                            const auto validation_bytes = 128 * std::uint64_t(mesh.indices.size()) +
                                32 * std::uint64_t(mesh.vertices.size()) + 65536;
                            if (validation_bytes > limits.max_paint_working_bytes)
                                throw UnsupportedThumbnail("This painted model exceeds the thumbnail working-memory budget. You can still preview this slice.");
                            validate_painted_mesh(mesh, check);
                            paint = std::make_shared<PaintedSurface>();
                            paint->leaves = stats.leaves;
                        } else if (mesh.indices.size() > limits.max_painted_source_triangles ||
                                   bytes > limits.max_paint_working_bytes - paint_bytes) {
                            for (unsigned state = 1; state < stats.states.size(); ++state)
                                if (stats.states[state]) (void)material_color(state);
                            validate_painted_geometry(mesh, check);
                            if (mesh.indices.size() > limits.max_painted_source_triangles)
                                throw UnsupportedThumbnail("This painted model is too detailed for a print thumbnail. You can still preview this slice.");
                            throw PaintedThumbnailMemoryLimit("This painted model exceeds the thumbnail working-memory budget. You can still preview this slice.");
                        } else {
                            // This guard remains mandatory on every path that constructs a selector.
                            require(bytes <= limits.max_paint_working_bytes - paint_bytes,
                                    "painted thumbnail exceeds its working-memory budget; ordinary slicing remains available");
                            paint_bytes += bytes;
                            paint = std::make_shared<PaintedSurface>();
                            paint->palette[0] = color;
                            for (unsigned state = 1; state < stats.states.size(); ++state)
                                if (stats.states[state]) paint->palette[state] = material_color(state);
                            validate_painted_mesh(mesh, check);
                            paint->selector = std::make_unique<TriangleSelector>(volume->mesh());
                            check();
                            paint->selector->deserialize(data, false);
                            check();
                            std::array<std::size_t, 33> actual_states{};
                            std::size_t visited = 0;
                            for (const auto& triangle : paint->selector->get_triangles()) {
                                if ((visited++ & 255) == 0) check();
                                require(triangle.valid(), "painted thumbnail expanded an invalid triangle");
                                if (!triangle.is_split()) {
                                    const int state = int(triangle.get_state());
                                    require(state >= 0 && state < int(actual_states.size()), "painted thumbnail state is invalid");
                                    ++actual_states[state];
                                    ++paint->leaves;
                                }
                            }
                            require(visited == stats.nodes && paint->leaves == stats.leaves && actual_states == stats.states,
                                    "painted thumbnail expansion differs from validated annotation");
                        }
                        paint_cache.emplace(volume, paint);
                    }
                }
                const auto count = paint ? paint->leaves : surface.indices.size();
                require(count > 0 && count <= limits.max_expanded_triangles - triangle_count,
                        "thumbnail exceeds the expanded geometry budget; ordinary slicing remains available");
                triangle_count += count;
                require(parts.size() < 16384, "thumbnail exceeds the placed-part budget; ordinary slicing remains available");
                parts.push_back({&surface, transform, color, determinant < 0, instance->loaded_id, paint});
                has_model_part = true;
            }
            require(has_model_part, "thumbnail instance has no printable surface");
        }
    }
    require(!parts.empty() && label_set == expected, "thumbnail model does not match the completed instance labels");
    const Vec3d view = Vec3d(1, -1, 1).normalized();
    const Vec3d right = Vec3d(1, 1, 0).normalized();
    const Vec3d up = view.cross(right).normalized();
    auto project = [&](const Vec3d& p) { return Vec3d(p.dot(right), -p.dot(up), p.dot(view)); };
    Vec3d low = Vec3d::Constant(std::numeric_limits<double>::infinity()), high = -low;
    auto visit = [&](auto&& raw, const auto& verify) {
        // Everything is cut at the bed first, as desktop's thumbnail shader does.
        auto callback = [&](const std::array<Vec3d, 3>& points, const RenderPart& part, const Color& color) {
            detail::above_bed(points, [&](const std::array<Vec3d, 3>& kept) { raw(kept, part, color); });
        };
        std::size_t seen = 0;
        for (const auto& part : parts) {
            if (part.paint && part.paint->selector) {
                const auto& vertices = part.paint->selector->get_vertices();
                for (const auto& triangle : part.paint->selector->get_triangles()) {
                    if ((seen++ & 255) == 0) verify();
                    if (triangle.is_split()) continue;
                    std::array<Vec3d, 3> points;
                    for (int i = 0; i < 3; ++i) {
                        const int index = triangle.verts_idxs[i];
                        require(index >= 0 && std::size_t(index) < vertices.size(), "painted thumbnail mesh index is invalid");
                        points[i] = part.transform * vertices[index].v.cast<double>();
                        require(points[i].allFinite(), "painted thumbnail contains non-finite geometry");
                    }
                    callback(points, part, part.paint->palette[int(triangle.get_state())]);
                }
                continue;
            }
            const auto& mesh = *part.mesh;
            for (const auto& indices : mesh.indices) {
                if ((seen++ & 255) == 0) verify();
                std::array<Vec3d, 3> points;
                for (int i = 0; i < 3; ++i) {
                    require(indices[i] >= 0 && std::size_t(indices[i]) < mesh.vertices.size(), "thumbnail mesh index is invalid");
                    points[i] = part.transform * mesh.vertices[indices[i]].cast<double>();
                    require(points[i].allFinite(), "thumbnail contains non-finite geometry");
                }
                callback(points, part, part.color);
            }
        }
    };
    visit([&](const auto& points, const RenderPart&, const Color&) {
        for (const auto& point : points) {
            const auto p = project(point); low = low.cwiseMin(p); high = high.cwiseMax(p);
        }
    }, check);
    const double extent = (high - low).head<2>().maxCoeff();
    require((high - low).allFinite() && std::isfinite(extent) && extent > 1e-9 &&
            high.z() - low.z() < double(std::numeric_limits<float>::max()) * .5,
            "thumbnail surface has no representable visible extent");
    const Vec3d center = low + (high - low) * .5;
    const double scale = double(raster_size) * .82 / extent;
    std::vector<float> depths(raster_size * raster_size, -std::numeric_limits<float>::infinity());
    std::vector<unsigned char> pixels(raster_size * raster_size * 4, 0);
    std::uint64_t pixel_visits = 0;
    std::size_t covered = 0;
    auto edge = [](const Vec3d& a, const Vec3d& b, double x, double y) {
        return (x - a.x()) * (b.y() - a.y()) - (y - a.y()) * (b.x() - a.x());
    };
    const Vec3d light = Vec3d(.35, -.45, .82).normalized(), fill = Vec3d(-.6, .2, .5).normalized();
    visit([&](const auto& world, const RenderPart& part, const Color& color) {
        auto normal = (world[1] - world[0]).cross(world[2] - world[0]);
        if (normal.squaredNorm() < 1e-24) return;
        normal.normalize();
        if (part.reflected) normal = -normal;
        std::array<Vec3d, 3> p;
        for (int i = 0; i < 3; ++i) {
            p[i] = project(world[i]) - center;
            p[i].head<2>() = p[i].head<2>() * scale + Vec2d(raster_size * .5, raster_size * .5);
        }
        const double area = edge(p[0], p[1], p[2].x(), p[2].y());
        if (std::abs(area) < 1e-10) return;
        const int x0 = std::max(0, int(std::floor(std::min({p[0].x(), p[1].x(), p[2].x()}))));
        const int x1 = std::min(raster_size - 1, int(std::ceil(std::max({p[0].x(), p[1].x(), p[2].x()}))));
        const int y0 = std::max(0, int(std::floor(std::min({p[0].y(), p[1].y(), p[2].y()}))));
        const int y1 = std::min(raster_size - 1, int(std::ceil(std::max({p[0].y(), p[1].y(), p[2].y()}))));
        if (x1 < x0 || y1 < y0) return;
        const auto visits = std::uint64_t(x1 - x0 + 1) * std::uint64_t(y1 - y0 + 1);
        if (visits > limits.max_pixel_visits - pixel_visits)
            throw SlicedImageRequired("thumbnail exceeds the pixel-work budget; use the sliced plate image");
        pixel_visits += visits;
        const double shade = .36 + .52 * std::max(0., normal.dot(light)) + .12 * std::max(0., normal.dot(fill));
        for (int y = y0; y <= y1; ++y) {
            if ((y & 15) == 0) check();
            for (int x = x0; x <= x1; ++x) {
                const double a = edge(p[1], p[2], x + .5, y + .5) / area;
                const double b = edge(p[2], p[0], x + .5, y + .5) / area;
                const double c = 1 - a - b;
                if (a < -1e-12 || b < -1e-12 || c < -1e-12) continue;
                const double depth = a * p[0].z() + b * p[1].z() + c * p[2].z();
                const auto index = std::size_t(y * raster_size + x);
                if (depth < depths[index]) continue;
                depths[index] = float(depth);
                if (!pixels[4 * index + 3]) ++covered;
                for (int channel = 0; channel < 3; ++channel)
                    pixels[4 * index + channel] = static_cast<unsigned char>(std::lround(color.rgb[channel] * shade));
                pixels[4 * index + 3] = 255;
            }
        }
    }, check);
    require(covered > 0, "thumbnail did not contain any visible surface");
    result.rgba.set(image_size, image_size);
    for (int y = 0; y < image_size; ++y) {
        if ((y & 15) == 0) check();
        for (int x = 0; x < image_size; ++x) {
            unsigned alpha = 0; std::array<unsigned, 3> sum{};
            for (int dy = 0; dy < 2; ++dy) for (int dx = 0; dx < 2; ++dx) {
                const auto i = std::size_t(((2 * y + dy) * raster_size + 2 * x + dx) * 4);
                alpha += pixels[i + 3];
                for (int channel = 0; channel < 3; ++channel) sum[channel] += unsigned(pixels[i + channel]) * pixels[i + 3];
            }
            const auto i = std::size_t((y * image_size + x) * 4);
            for (int channel = 0; channel < 3; ++channel) result.rgba.pixels[i + channel] = alpha ? (sum[channel] + alpha / 2) / alpha : 0;
            result.rgba.pixels[i + 3] = (alpha + 2) / 4;
        }
    }
    check();
    if (!object_snapshot) {
        result.variants = detail::render_x2d_plate_previews(config, project, center, scale * .5,
            [&](const detail::PreviewTriangleConsumer& consume, const std::function<void()>& verify) {
                visit([&](const auto& world, const RenderPart& part, const Color& color) {
                    consume(world, part.reflected, color.rgb, color.material, part.instance_id);
                }, verify);
            }, checkpoint);
    }
    return result;
}

RevisionThumbnail render_revision_thumbnail_full(const Slic3r::Model& model,
    const Slic3r::DynamicPrintConfig& config, std::uint64_t revision,
    const std::vector<std::size_t>& labels, const std::function<void()>& checkpoint, ThumbnailLimits limits) {
    return render_thumbnail(model, config, revision, labels, checkpoint, limits, false);
}

RevisionThumbnail render_revision_thumbnail_snapshot(const Slic3r::Model& model,
    const Slic3r::DynamicPrintConfig& config, std::uint64_t revision,
    const std::vector<std::size_t>& labels, const std::function<void()>& checkpoint, ThumbnailLimits limits) {
    return render_thumbnail(model, config, revision, labels, checkpoint, limits, true);
}
} // namespace Studio::PrintPackage
