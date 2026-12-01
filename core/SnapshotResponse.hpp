#pragma once

#include <nlohmann/json.hpp>
#include <cstdint>
#include <exception>
#include <string>
#include <utility>

namespace Studio { namespace detail {
// The command already committed. Build its presentation snapshot and serialize
// the response once. Strict JSON encoding can itself fail (for example, a bad
// UTF-8 name), so it belongs to the same refresh-only failure boundary.
template<class Snapshot>
std::string snapshot_response_json(nlohmann::json response, std::uint64_t revision, Snapshot&& snapshot) {
    try {
        response["document"] = std::forward<Snapshot>(snapshot)();
        return response.dump();
    } catch (const std::exception& error) {
        response.erase("document");
        response["document_refresh_required"] = true;
        response["snapshot_error"] = error.what();
        response["revision"] = revision;
    }
    // A non-snapshot response encoding failure still propagates to the caller.
    return response.dump();
}
} } // namespace Studio::detail
