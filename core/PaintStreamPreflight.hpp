#pragma once
#include "PackageInternal.hpp"
#include "ThumbnailRenderer.hpp"
#include <array>
#include <functional>
#include <limits>
#include <utility>
#include <vector>

namespace Studio::PrintPackage::detail {
using PaintData = std::pair<std::vector<std::pair<int, int>>, std::vector<bool>>;
struct PaintBudget {
    std::size_t nodes, leaves;
    unsigned depth, material_count;
};
struct PaintStats {
    std::size_t nodes = 0, leaves = 0, splits = 0;
    std::array<std::size_t, 33> states{};
};

// Match the pinned TriangleSelector::deserialize nibble grammar, but reject
// incomplete trees, invalid split sides, trailing data and expansion BEFORE
// allocating the selector. Upstream deliberately tolerates truncated painting;
// that is unsuitable for a thumbnail that promises the completed materials.
inline PaintStats preflight_paint(const PaintData& data, std::size_t original_facets,
                                 PaintBudget budget, const std::function<void()>& checkpoint) {
    auto valid = [](bool condition) {
        require(condition, "paint annotation is malformed or exceeds the thumbnail painting budget");
    };
    valid(original_facets > 0 && original_facets <= std::size_t(std::numeric_limits<int>::max()));
    bool too_large = original_facets > budget.nodes || original_facets > budget.leaves;
    auto check_admission = [&] {
        if (too_large) throw SlicedImageRequired("Use the sliced plate image for this detailed paint.");
    };
    constexpr unsigned format_max_depth = 128;
    valid(budget.material_count > 0 && budget.material_count <= 32 && budget.depth <= format_max_depth);
    valid(data.first.size() <= original_facets && data.second.size() <= std::size_t(std::numeric_limits<int>::max()) &&
          data.second.size() % 4 == 0);
    PaintStats stats;
    stats.nodes = stats.leaves = original_facets;
    stats.states[0] = original_facets - data.first.size();
    if (data.first.empty()) {
        valid(data.second.empty());
        check_admission();
        if (checkpoint) checkpoint();
        return stats;
    }
    valid(data.first.front().second == 0);
    std::size_t nibbles = 0;
    struct Frame { unsigned remaining, depth; };
    std::array<Frame, format_max_depth + 1> stack;
    for (std::size_t root = 0; root < data.first.size(); ++root) {
        if (checkpoint) checkpoint();
        const auto [facet, offset] = data.first[root];
        valid(facet >= 0 && std::size_t(facet) < original_facets &&
              (root == 0 || data.first[root - 1].first < facet));
        valid(offset >= 0 && offset % 4 == 0);
        const auto end = root + 1 < data.first.size() ? data.first[root + 1].second : int(data.second.size());
        valid(end > offset && end % 4 == 0 && std::size_t(end) <= data.second.size());
        std::size_t position = std::size_t(offset);
        auto read = [&]() {
            valid(position + 4 <= std::size_t(end));
            if ((nibbles++ & 255) == 0 && checkpoint) checkpoint();
            unsigned value = 0;
            for (unsigned bit = 0; bit < 4; ++bit) value |= unsigned(data.second[position++]) << bit;
            return value;
        };
        std::size_t stack_size = 1;
        stack[0] = {1, 0};
        while (stack_size != 0) {
            auto& top = stack[stack_size - 1];
            const unsigned depth = top.depth;
            if (--top.remaining == 0) --stack_size;
            const unsigned code = read(), sides = code & 3;
            if (sides) {
                const unsigned special = code >> 2, children = sides + 1;
                valid(special < 3 && (sides != 3 || special == 0) && depth < format_max_depth);
                // Finish the bounded streaming validation even after the selector
                // no longer fits. Corrupt tail data must still reject the image.
                too_large |= depth >= budget.depth || stats.nodes + children > budget.nodes ||
                             stats.leaves + sides > budget.leaves;
                stats.nodes += children;
                stats.leaves += sides;
                ++stats.splits;
                stack[stack_size++] = {children, depth + 1};
            } else {
                unsigned state = code >> 2;
                if (state == 3) {
                    valid(state <= budget.material_count);
                    unsigned next = read();
                    while (next == 15) {
                        valid(state + 15 <= budget.material_count);
                        state += 15;
                        next = read();
                    }
                    valid(next <= budget.material_count - state);
                    state += next;
                }
                valid(state <= budget.material_count);
                ++stats.states[state];
            }
        }
        valid(position == std::size_t(end));
    }
    std::size_t counted = 0;
    for (auto count : stats.states) counted += count;
    valid(counted == stats.leaves);
    check_admission();
    if (checkpoint) checkpoint();
    return stats;
}
} // namespace Studio::PrintPackage::detail
