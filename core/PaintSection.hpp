#pragma once
// Read-only cut geometry for Paint. Use the same native mesh slicing and
// hole-aware tessellation as desktop MeshClipper, without a GUI dependency.
#include "PaintSession.hpp"
#include <libslic3r/ClipperUtils.hpp>
#include <libslic3r/Tesselate.hpp>
#include <libslic3r/TriangleMeshSlicer.hpp>

namespace Studio::paint {
inline nlohmann::json section_geometry(const Session& session, const std::vector<double>& plane) {
    using json = nlohmann::json;
    Vec3d normal = Vec3d::UnitZ();
    double distance = 0;
    if (!plane.empty()) {
        if (plane.size() != 4 || !std::all_of(plane.begin(), plane.end(), [](double v) { return std::isfinite(v) && std::abs(v) <= 1e6; }))
            throw std::invalid_argument("Section view needs a finite plane");
        normal = Vec3d(plane[0], plane[1], plane[2]);
        const double length = normal.norm();
        if (length < 1e-9) throw std::invalid_argument("Section view needs a direction");
        normal /= length; distance = plane[3] / length;
        if (std::abs(distance) > 1e6) throw std::invalid_argument("Section view is outside the workspace");
    }
    json triangles = json::array(), outline = json::array();
    constexpr std::size_t max_values = 3'000'000;
    const auto append = [](json& values, const Vec3d& p) {
        if (!p.allFinite() || p.cwiseAbs().maxCoeff() > 1e6) throw std::runtime_error("Invalid section geometry");
        if (values.size() + 3 > max_values) throw std::runtime_error("This section is too detailed to display");
        for (int i = 0; i < 3; ++i) values.push_back(p[i]);
    };
    Transform3d horizontal = Transform3d::Identity();
    horizontal.rotate(Eigen::Quaterniond::FromTwoVectors(normal, Vec3d::UnitZ()));
    const Transform3d world = horizontal.inverse();
    for (const auto& part : session.parts) {
        if (!plane.empty()) {
            MeshSlicingParams parameters;
            parameters.trafo = horizontal * part.world;
            const auto polygons = union_ex(slice_mesh(part.mesh->its, float(distance), parameters));
            const auto flat = triangulate_expolygons_2f(polygons);
            for (std::size_t i = 0; i + 2 < flat.size(); i += 3) {
                std::vector<Vec3d> polygon;
                for (int k = 0; k < 3; ++k) polygon.push_back(world * Vec3d(flat[i + k].x(), flat[i + k].y(), distance));
                // The plate is the second clipping plane. Preserve partially
                // visible triangles rather than dropping their whole face.
                std::vector<Vec3d> visible;
                for (std::size_t k = 0; k < polygon.size(); ++k) {
                    const auto& a = polygon[k]; const auto& b = polygon[(k + 1) % polygon.size()];
                    const bool keep_a = a.z() >= 0, keep_b = b.z() >= 0;
                    if (keep_a) visible.push_back(a);
                    if (keep_a != keep_b) visible.push_back(a + (b - a) * (-a.z() / (b.z() - a.z())));
                }
                for (std::size_t k = 1; k + 1 < visible.size(); ++k)
                    for (const auto& p : {visible[0], visible[k], visible[k + 1]}) append(triangles, p + normal * 0.001);
            }
        }
        // Z=0 outline only for a genuinely sinking solid, not every resting
        // model's lower face. Clip its segments against the Section plane too.
        const auto bounds = part.mesh->transformed_bounding_box(part.world);
        if (bounds.min.z() >= -Clip::plate || bounds.max.z() <= 0) continue;
        MeshSlicingParams bed; bed.trafo = part.world;
        const auto contours = slice_mesh(part.mesh->its, 0.f, bed);
        for (const auto& contour : contours) for (std::size_t i = 0; i < contour.points.size(); ++i) {
            const auto p = unscaled(contour.points[i]);
            const auto q = unscaled(contour.points[(i + 1) % contour.points.size()]);
            Vec3d a(p.x(), p.y(), 0), b(q.x(), q.y(), 0);
            if (!plane.empty()) {
                const double da = normal.dot(a) - distance, db = normal.dot(b) - distance;
                if (da > 0 && db > 0) continue;
                if ((da > 0) != (db > 0)) {
                    const Vec3d cut = a + (b - a) * (da / (da - db));
                    if (da > 0) a = cut; else b = cut;
                }
            }
            a.z() = b.z() = 0.02;
            append(outline, a); append(outline, b);
        }
    }
    return {{"object_id", session.object_id}, {"instance_id", session.instance_id}, {"plane", plane},
            {"triangles", std::move(triangles)}, {"bed_contour", std::move(outline)}};
}
} // namespace Studio::paint
