#pragma once
// Painting (docs/specs/painting.md): supports, colour and seam paint on the
// object's solid parts with upstream TriangleSelector over the full-resolution
// mesh, as desktop's GLGizmoPainterBase does. Header-only; DocumentSession
// owns one session at a time and writes it back as one undo step.

#include <libslic3r/AABBMesh.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/TriangleSelector.hpp>
#include <nlohmann/json.hpp>

#include <cmath>
#include <limits>
#include <memory>
#include <queue>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace Studio::paint {
using namespace Slic3r;

enum class Kind { supports, colour, seam, fuzzy };

inline Kind kind_named(const std::string& name) {
    if (name == "supports") return Kind::supports;
    if (name == "colour" || name == "color") return Kind::colour;
    if (name == "seam") return Kind::seam;
    if (name == "fuzzy" || name == "fuzzy_skin") return Kind::fuzzy;
    throw std::invalid_argument("Paint kind must be supports, colour, seam or fuzzy skin");
}

inline FacetsAnnotation& facets(ModelVolume& volume, Kind kind) {
    switch (kind) {
    case Kind::supports: return volume.supported_facets;
    case Kind::colour: return volume.mmu_segmentation_facets;
    case Kind::seam: return volume.seam_facets;
    case Kind::fuzzy: return volume.fuzzy_skin_facets;
    }
    return volume.supported_facets;
}

using Data = std::pair<std::vector<std::pair<int, int>>, std::vector<bool>>;

struct Part {
    std::size_t volume_index = 0;
    std::shared_ptr<const TriangleMesh> mesh; // TriangleSelector keeps a reference to it
    std::unique_ptr<TriangleSelector> selector;
    std::unique_ptr<AABBMesh> rays;
    Transform3d world = Transform3d::Identity(); // instance × volume
};

struct Session {
    std::string object_id, instance_id;
    Kind kind = Kind::supports;
    std::uint64_t revision = 0;
    std::vector<Part> parts;
    // Each stroke's "before" for in-session undo, and the redone strokes.
    std::vector<std::vector<Data>> undo, redo;
    bool changed = false;

    std::vector<Data> snapshot() const {
        std::vector<Data> all;
        for (const auto& part : parts) all.push_back(part.selector->serialize());
        return all;
    }
    void restore(const std::vector<Data>& all) {
        // Reset first: the saved state replaces what is painted now.
        for (std::size_t i = 0; i < parts.size() && i < all.size(); ++i) parts[i].selector->deserialize(all[i], true);
    }
};

/// Every solid part of one instance, loaded with the paint it already has.
inline std::unique_ptr<Session> begin(const ModelObject& object, std::size_t instance, Kind kind, const std::string& oid,
                                      const std::string& iid, std::uint64_t revision) {
    auto session = std::make_unique<Session>();
    session->object_id = oid; session->instance_id = iid; session->kind = kind; session->revision = revision;
    std::size_t triangles = 0;
    for (std::size_t v = 0; v < object.volumes.size(); ++v) {
        auto* volume = object.volumes[v];
        if (!volume->is_model_part() || volume->mesh().its.indices.empty()) continue;
        triangles += volume->mesh().its.indices.size();
        Part part;
        part.volume_index = v;
        part.mesh = volume->get_mesh_shared_ptr();
        part.selector = std::make_unique<TriangleSelector>(*part.mesh);
        part.selector->deserialize(facets(*volume, kind).get_data(), false);
        part.rays = std::make_unique<AABBMesh>(part.mesh->its);
        part.world = object.instances[instance]->get_matrix() * volume->get_matrix();
        session->parts.push_back(std::move(part));
    }
    if (session->parts.empty()) throw std::runtime_error("This object has no solid part to paint");
    if (triangles > 2000000)
        throw std::runtime_error("This object has too many triangles to paint on iPad (" + std::to_string(triangles) + "). Simplify it first.");
    return session;
}

struct Hit { int part = -1; int facet = -1; Vec3d mesh_point = Vec3d::Zero(); double t = std::numeric_limits<double>::infinity(); };

/// What the brush may touch. Desktop's Section view (ObjectClipper) cuts
/// away world points with normal·p > offset, and nothing below the plate
/// is painted ("Painting below the build plate is not allowed").
struct Clip {
    bool section = false;
    Vec3d normal{0, 0, 1};
    double offset = 0;
    /// SINKING_Z_THRESHOLD: a part resting on the plate stays paintable.
    static constexpr double plate = 0.001;
    bool clipped(const Vec3d& world) const {
        return world.z() < -plate || (section && normal.dot(world) > offset);
    }
    /// The selector's plane in a part's mesh coordinates (desktop's
    /// get_clipping_plane_in_volume_coordinates): Section view's, else the plate.
    TriangleSelector::ClippingPlane in_mesh(const Transform3d& world) const {
        const double length = normal.norm();
        const bool use_section = section && length > 1e-12;
        const Vec3d n = use_section ? Vec3d(normal / length) : Vec3d(0, 0, -1);
        const double d = use_section ? offset / length : plate;
        const Vec3d mesh_normal = world.linear().transpose() * n;
        const Vec3d point = world.inverse() * Vec3d(n * d);
        return TriangleSelector::ClippingPlane(std::array<float, 4>{float(mesh_normal.x()), float(mesh_normal.y()),
                                                                    float(mesh_normal.z()), float(point.dot(mesh_normal))});
    }
};

/// The nearest solid-part surface under a world ray that `clip` keeps:
/// behind a section cut the ray goes on to the inside.
inline Hit cast(const Session& session, const Vec3d& origin, Vec3d direction, const Clip& clip = {}) {
    Hit best;
    if (!origin.allFinite() || !direction.allFinite() || direction.norm() < 1e-12) return best;
    direction.normalize();
    for (std::size_t p = 0; p < session.parts.size(); ++p) {
        const auto& part = session.parts[p];
        const Transform3d inverse = part.world.inverse();
        const Vec3d local_origin = inverse * origin;
        const Vec3d local_direction = (inverse.linear() * direction).normalized();
        if (!local_origin.allFinite() || !local_direction.allFinite()) continue;
        for (const auto& hit : part.rays->query_ray_hits(local_origin, local_direction)) {
            if (!hit.is_valid() || hit.face() < 0 || !std::isfinite(hit.distance())) continue;
            const Vec3d world = part.world * hit.position();
            const double t = (world - origin).dot(direction);
            if (t <= 0 || clip.clipped(world)) continue;
            if (t < best.t) best = {int(p), hit.face(), hit.position(), t};
            break;
        }
    }
    return best;
}

/// Desktop's painting tools (GLGizmoPainterBase): the circle and sphere
/// brushes, Triangle (one facet), Fill (supports: smart fill by angle;
/// colour: bucket fill of the touched colour, edges by angle when on) and
/// Height range (a horizontal band from the touched height up).
enum class Tool { circle, sphere, triangle, fill, height };

inline Tool tool_named(const std::string& name) {
    if (name == "circle") return Tool::circle;
    if (name == "sphere") return Tool::sphere;
    if (name == "triangle") return Tool::triangle;
    if (name == "fill") return Tool::fill;
    if (name == "height") return Tool::height;
    throw std::invalid_argument("Choose a brush: circle, sphere, triangle, fill or height");
}

/// Which tools each kind has, as desktop's gizmos.
inline bool tool_allowed(Kind kind, Tool tool) {
    switch (kind) {
    case Kind::supports: return tool == Tool::circle || tool == Tool::sphere || tool == Tool::fill;
    case Kind::colour: return true;
    case Kind::seam: return tool == Tool::circle || tool == Tool::sphere;
    case Kind::fuzzy: return tool != Tool::height;
    }
    return false;
}

struct Brush {
    Tool tool = Tool::circle;
    float radius_mm = 2.f;
    EnforcerBlockerType state = EnforcerBlockerType::ENFORCER;
    /// Fill: the largest fold between facets that still fills, degrees.
    /// Negative (colour only): no edge detection, the whole touched colour.
    float angle_deg = 30.f;
    /// Height range: the band's height above the touched point, mm.
    float height_mm = 2.f;
    /// Supports: paint only facets overhanging more than this (0: all).
    float overhang_deg = 0.f;
    /// Section view and the plate.
    Clip clip;
};

/// The first facet of a part with a corner inside the world band [bottom, top].
inline int facet_in_band(const Part& part, float bottom, float top) {
    const auto& its = part.mesh->its;
    for (std::size_t f = 0; f < its.indices.size(); ++f) {
        bool below = true, above = true;
        for (int corner = 0; corner < 3; ++corner) {
            const double z = (part.world * its.vertices[std::size_t(its.indices[f][corner])].cast<double>()).z();
            below = below && z < bottom; above = above && z > top;
        }
        if (!below && !above) return int(f);
    }
    return -1;
}

/// One dab of the tool where a ray meets the object. True when it hit.
inline bool dab(Session& session, const Vec3d& origin, const Vec3d& direction, const Vec3d& camera, const Brush& brush) {
    const Hit hit = cast(session, origin, direction, brush.clip);
    if (hit.part < 0) return false;
    auto& part = session.parts[std::size_t(hit.part)];
    const Transform3d no_translate = Geometry::Transformation(part.world).get_matrix_no_offset();
    const Vec3f camera_mesh = (part.world.inverse() * camera).cast<float>();
    const Vec3f point = hit.mesh_point.cast<float>();
    const TriangleSelector::ClippingPlane clp = brush.clip.in_mesh(part.world);
    switch (brush.tool) {
    case Tool::circle:
    case Tool::sphere: {
        auto cursor = TriangleSelector::SinglePointCursor::cursor_factory(point, camera_mesh, brush.radius_mm,
            brush.tool == Tool::sphere ? TriangleSelector::SPHERE : TriangleSelector::CIRCLE, part.world, clp);
        part.selector->select_patch(hit.facet, std::move(cursor), brush.state, no_translate, true, brush.overhang_deg);
        break;
    }
    case Tool::triangle:
    case Tool::fill:
        if (brush.tool == Tool::triangle)
            part.selector->bucket_fill_select_triangles(point, hit.facet, clp, -1.f, false, true);
        else if (session.kind == Kind::colour)
            part.selector->bucket_fill_select_triangles(point, hit.facet, clp, brush.angle_deg, true, true);
        else
            part.selector->seed_fill_select_triangles(point, hit.facet, no_translate, clp, brush.angle_deg, brush.overhang_deg, true);
        part.selector->seed_fill_apply_on_triangles(brush.state);
        part.selector->seed_fill_unselect_all_triangles();
        break;
    case Tool::height: {
        // Every solid part gets the same world band, as desktop paints it.
        const float bottom = float((part.world * hit.mesh_point).z()), top = bottom + brush.height_mm;
        for (std::size_t p = 0; p < session.parts.size(); ++p) {
            auto& each = session.parts[p];
            const int start = int(p) == hit.part ? hit.facet : facet_in_band(each, bottom, top);
            if (start < 0) continue;
            const Vec3f eye = (each.world.inverse() * camera).cast<float>();
            auto cursor = TriangleSelector::SinglePointCursor::cursor_factory(bottom, eye, brush.height_mm, each.world, brush.clip.in_mesh(each.world));
            each.selector->select_patch(start, std::move(cursor), brush.state,
                                        Geometry::Transformation(each.world).get_matrix_no_offset(), true, brush.overhang_deg);
        }
        break;
    }
    }
    return true;
}

/// Desktop's Gap fill (TriangleSelectorPatch): every patch of one state with
/// less than `max_area` (mesh mm²) takes the state of a neighbouring patch.
class GapFiller : public TriangleSelector {
public:
    using TriangleSelector::TriangleSelector;
    int fill(float max_area) {
        auto [neighbors, propagated] = this->precompute_all_neighbors();
        std::vector<bool> visited(m_triangles.size(), false);
        int changed = 0;
        for (std::size_t start = 0; start < m_triangles.size(); ++start) {
            if (visited[start] || !m_triangles[start].valid() || m_triangles[start].is_split()) continue;
            const auto state = m_triangles[start].get_state();
            std::vector<int> facets;
            std::set<EnforcerBlockerType> around;
            double area = 0;
            std::queue<int> queue;
            queue.push(int(start));
            while (!queue.empty()) {
                const int current = queue.front();
                queue.pop();
                if (visited[std::size_t(current)]) continue;
                visited[std::size_t(current)] = true;
                facets.push_back(current);
                const Triangle& triangle = m_triangles[std::size_t(current)];
                const Vec3f& a = m_vertices[std::size_t(triangle.verts_idxs[0])].v;
                const Vec3f& b = m_vertices[std::size_t(triangle.verts_idxs[1])].v;
                const Vec3f& c = m_vertices[std::size_t(triangle.verts_idxs[2])].v;
                area += 0.5 * double((b - a).cross(c - a).norm());
                std::vector<int> touching;
                const Vec3i corners(triangle.verts_idxs[0], triangle.verts_idxs[1], triangle.verts_idxs[2]);
                const Vec3i& sides = neighbors[std::size_t(current)];
                append_touching_subtriangles(sides(0), corners(1), corners(0), touching);
                append_touching_subtriangles(sides(1), corners(2), corners(1), touching);
                append_touching_subtriangles(sides(2), corners(0), corners(2), touching);
                for (const int next : propagated[std::size_t(current)])
                    if (next != -1 && !m_triangles[std::size_t(next)].is_split()) touching.push_back(next);
                for (const int next : touching) {
                    if (next < 0) continue;
                    if (m_triangles[std::size_t(next)].get_state() != state) { around.insert(m_triangles[std::size_t(next)].get_state()); continue; }
                    if (!visited[std::size_t(next)]) queue.push(next);
                }
            }
            if (area < max_area && !around.empty()) {
                for (const int facet : facets) m_triangles[std::size_t(facet)].set_state(*around.begin());
                changed += int(facets.size());
            }
        }
        return changed;
    }
};

/// Gap fill on every part of the session; true when something changed.
inline bool gap_fill(Session& session, float max_area) {
    bool changed = false;
    for (auto& part : session.parts) {
        GapFiller filler(*part.mesh);
        filler.deserialize(part.selector->serialize(), false);
        if (filler.fill(max_area) > 0) {
            part.selector->deserialize(filler.serialize(), true);
            changed = true;
        }
    }
    return changed;
}

/// The painted triangles in world millimetres, grouped by state (1 enforcer
/// or filament 1, 2 blocker or filament 2, …), for the canvas.
inline nlohmann::json overlay(const Session& session) {
    std::vector<std::vector<float>> by_state(std::size_t(EnforcerBlockerType::ExtruderMax) + 1);
    for (const auto& part : session.parts) {
        std::vector<indexed_triangle_set> sets;
        part.selector->get_facets(sets);
        for (std::size_t state = 1; state < sets.size() && state < by_state.size(); ++state) {
            const auto& its = sets[state];
            auto& out = by_state[state];
            for (const auto& face : its.indices)
                for (int corner = 0; corner < 3; ++corner) {
                    const Vec3d world = part.world * its.vertices[std::size_t(face[corner])].cast<double>();
                    out.push_back(float(world.x())); out.push_back(float(world.y())); out.push_back(float(world.z()));
                }
        }
    }
    nlohmann::json groups = nlohmann::json::array();
    for (std::size_t state = 1; state < by_state.size(); ++state)
        if (!by_state[state].empty()) groups.push_back({{"state", state}, {"vertices", by_state[state]}});
    return groups;
}

/// Painted area per state, cm² (the mode bar's status line).
inline nlohmann::json areas(const Session& session) {
    std::vector<double> area(std::size_t(EnforcerBlockerType::ExtruderMax) + 1, 0.);
    for (const auto& part : session.parts) {
        std::vector<indexed_triangle_set> sets;
        part.selector->get_facets(sets);
        for (std::size_t state = 1; state < sets.size() && state < area.size(); ++state)
            for (const auto& face : sets[state].indices) {
                const Vec3d a = part.world * sets[state].vertices[std::size_t(face[0])].cast<double>();
                const Vec3d b = part.world * sets[state].vertices[std::size_t(face[1])].cast<double>();
                const Vec3d c = part.world * sets[state].vertices[std::size_t(face[2])].cast<double>();
                area[state] += 0.5 * (b - a).cross(c - a).norm() / 100.;
            }
    }
    nlohmann::json out = nlohmann::json::object();
    for (std::size_t state = 1; state < area.size(); ++state)
        if (area[state] > 0) out[std::to_string(state)] = area[state];
    return out;
}
} // namespace Studio::paint
