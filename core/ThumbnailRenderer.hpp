#pragma once
#include "PrintPackage.hpp"
#include <array>
#include <chrono>
#include <map>
#include <stdexcept>
#include <string>

namespace Slic3r { class ModelObject; class ModelVolume; }
struct indexed_triangle_set;

namespace Studio::PrintPackage {
// A valid slice whose authoring surface cannot yet be represented as a thumbnail.
class UnsupportedThumbnail : public std::runtime_error {
public:
    explicit UnsupportedThumbnail(const std::string& reason) : std::runtime_error("Print package: " + reason) {}
};
class SlicedImageRequired : public UnsupportedThumbnail {
public:
    using UnsupportedThumbnail::UnsupportedThumbnail;
};
class DegeneratePaintSurface : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};
// Resource refusal specific to the paint selector.
class PaintedThumbnailMemoryLimit : public UnsupportedThumbnail {
public:
    using UnsupportedThumbnail::UnsupportedThumbnail;
};
// Full-resolution authoring geometry, rendered synchronously on the serial core
// worker while the admitted labeled model/configuration remain immutable. No
// UI/main-thread callback, sampled viewport JSON, or placeholder asset is used.
struct ThumbnailLimits {
    std::size_t max_expanded_triangles = 8000000;
    std::uint64_t max_pixel_visits = 256000000;
    std::chrono::milliseconds max_duration{10000};
    // Additional conservative admission for the upstream paint selector and
    // its temporary/capacity allocations, shared across placed instances.
    // This bounds thumbnail work, not the memory of an entire slicing job.
    std::size_t max_painted_source_triangles = 250000;
    std::size_t max_painted_nodes = 1000000;
    std::size_t max_paint_working_bytes = 128 * 1024 * 1024;
    unsigned max_paint_depth = 32;
};
namespace detail {
// Shared by tower placement and thumbnails before resolving an authored
// slot. The index is zero-based. Ordinary physical slots need no mix data.
std::string filament_mix_error(const Slic3r::DynamicPrintConfig& config, std::size_t index,
                               std::size_t count, const std::function<void()>& check = {});
struct ThumbnailMaterialColor {
    std::array<unsigned char, 3> rgb;
    bool translucent;
    bool multicolor;
};
ThumbnailMaterialColor validate_thumbnail_material(const Slic3r::DynamicPrintConfig& config, std::size_t material,
                                                    const std::function<void()>& check);

using PreviewTriangle = std::array<Slic3r::Vec3d, 3>;
using PreviewTriangleConsumer = std::function<void(const PreviewTriangle&, bool reflected,
                                                   const std::array<unsigned char, 3>&, std::size_t material,
                                                   std::size_t instance_id)>;
using PreviewTriangleSource = std::function<void(const PreviewTriangleConsumer&, const std::function<void()>&)>;

PlatePreviewVariants render_x2d_plate_previews(const Slic3r::DynamicPrintConfig& config,
    const std::function<Slic3r::Vec3d(const Slic3r::Vec3d&)>& iso_projection,
    const Slic3r::Vec3d& iso_center, double iso_scale, const PreviewTriangleSource& triangles,
    const std::function<void()>& checkpoint);

// Resolved surfaces are in object coordinates so every completed instance of
// a part can share one subtraction. Missing entries keep the authoring mesh.
struct ThumbnailCuts {
    std::map<const Slic3r::ModelVolume*, indexed_triangle_set> meshes;
    void add(const Slic3r::ModelObject& object, const std::function<void()>& check);
private:
    std::size_t boolean_input_faces = 0;
    std::size_t boolean_face_pairs = 0;
};
} // namespace detail

RevisionThumbnail render_print_thumbnail(const Slic3r::Print& print, const Slic3r::Model& model,
    const Slic3r::DynamicPrintConfig& config, std::uint64_t revision,
    const std::vector<std::size_t>& labels, const std::function<void()>& checkpoint);

RevisionThumbnail render_revision_thumbnail(
    const Slic3r::Model& labeled_model,
    const Slic3r::DynamicPrintConfig& effective_config,
    std::uint64_t revision,
    // Exact labels from completed PrintObject::instances(), not authoring
    // printable booleans. Returned labels retain model/instance ordering.
    const std::vector<std::size_t>& completed_labels,
    const std::function<void()>& checkpoint = {},
    ThumbnailLimits limits = {});
} // namespace Studio::PrintPackage
