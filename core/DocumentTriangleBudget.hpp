#pragma once

#include <cstddef>
#include <stdexcept>

namespace Studio::detail {
inline constexpr std::size_t max_source_triangles = 3000000;

// Admission arithmetic is shared by validation and append preflight. Subtract
// only after checking the current total; neither addition nor subtraction can
// wrap, including a corrupt or already-over-budget current count.
inline std::size_t checked_triangle_total(std::size_t current, std::size_t incoming) {
    if (current > max_source_triangles || incoming > max_source_triangles - current)
        throw std::runtime_error("Document exceeds the 3 million triangle limit");
    return current + incoming;
}
// Dense indexed meshes can fit even when the ordinary face count is exceeded.
// Bound the expanded print workload as well as the source's allocated storage.
struct IndexedMeshBudget {
    static constexpr std::size_t max_faces = 4000000;
    static constexpr std::size_t max_bytes = 128 * 1024 * 1024;
    std::size_t faces = 0, placed = 0, bytes = 0;

    static void accumulate(std::size_t& total, std::size_t count, std::size_t stride, std::size_t limit) {
        if (total > limit || !stride) return;
        total = count > (limit - total) / stride ? limit + 1 : total + count * stride;
    }

    void add_faces(std::size_t count, std::size_t instances) {
        accumulate(faces, count, 1, max_faces);
        accumulate(placed, count, instances, max_faces);
    }
    void add_storage(std::size_t capacity, std::size_t stride) {
        accumulate(bytes, capacity, stride, max_bytes);
    }
    void validate(bool memory_available) const {
        if (faces <= max_source_triangles) return;
        if (!memory_available || faces > max_faces || placed > max_faces || bytes > max_bytes)
            throw std::runtime_error("This model needs more memory than is available for editing at full resolution.");
    }
};
} // namespace Studio::detail
