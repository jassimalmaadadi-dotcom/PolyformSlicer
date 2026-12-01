#pragma once
#include <cstdint>
#include <stdexcept>
#include <string>

namespace Studio::detail {
// The app has one ordered paint queue and retries only its head. Retain one
// bounded authoring receipt, not a duplicate of its potentially huge overlay.
// An exception inside the native operation is indeterminate; do not replay a
// possibly partial history mutation. Cancel uses a fresh identity and remains
// available to discard that paint session explicitly.
class PaintOperationReceipt {
    std::string id_, authoring_;
    std::uint64_t revision_ = 0;
    bool complete_ = false, changed_ = false;
public:
    void clear() { id_.clear(); authoring_.clear(); complete_ = false; changed_ = false; }
    bool begin(const std::string& id, const std::string& authoring, std::uint64_t revision) {
        if (id.empty() || id.size() > 128 || authoring.size() > 512 * 1024)
            throw std::invalid_argument("Paint operation identity or payload is too large");
        if (id == id_) {
            if (authoring != authoring_)
                throw std::invalid_argument("A paint operation identity cannot describe different marks");
            if (!complete_)
                throw std::runtime_error("The previous paint request did not finish safely. Discard painting to leave this session.");
            if (revision != revision_)
                throw std::runtime_error("The project changed after this paint operation");
            return true;
        }
        // Allocate before replacing the last acknowledged receipt. A failed
        // allocation must not erase protection for the previous FIFO head.
        std::string next_id(id), next_authoring(authoring);
        id_.swap(next_id); authoring_.swap(next_authoring);
        complete_ = false; changed_ = false; revision_ = revision;
        return false;
    }
    void complete(std::uint64_t revision, bool changed) { revision_ = revision; changed_ = changed; complete_ = true; }
    bool changed() const { return changed_; }
};
}
