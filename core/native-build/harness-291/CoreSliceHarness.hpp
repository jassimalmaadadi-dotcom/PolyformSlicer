#pragma once

#include <functional>
#include <memory>
#include <string>
#include <vector>

// Test facade only. No platform/UI types escape this interface.
namespace E0 {
struct SliceRequest {
    std::string manifest_path;
    std::string fixture_id;
    std::string output_directory;
    std::string resource_directory; // Empty: manifest-relative resources/.
    std::string data_directory;     // Empty: output_directory/data/.
    std::string temporary_directory;// Empty: output_directory/temporary/.
    unsigned int max_workers = 4;   // E0 accepts 1, 2 or 4 oneTBB workers.
};

struct SliceProgress {
    int percent = -1;
    std::string message;
    unsigned int flags = 0;
    int warning_step = -1;
};
using ProgressCallback = std::function<void(const SliceProgress &)>;

struct SliceResult {
    bool success = false;
    bool canceled = false;
    std::string status;
    std::string error;
    std::string report_json;
};

// Copyable handles share ONE job. Keep a handle at the owner boundary for cancel().
// run() is synchronous: call on an existing host/device worker, never the UI thread.
// Each state accepts one run only; create another session for another fixture.
// State/Print remain alive until both run() and every owner handle have released them.
// Progress can arrive on core worker threads; the receiver must marshal UI updates.
// Only one session can slice per process because upstream paths/caches are global.
class CoreSliceSession {
public:
    CoreSliceSession();
    ~CoreSliceSession();
    CoreSliceSession(const CoreSliceSession &) = default;
    CoreSliceSession &operator=(const CoreSliceSession &) = default;
    SliceResult run(const SliceRequest &request, ProgressCallback progress = {});
    void cancel() noexcept;
private:
    struct State;
    std::shared_ptr<State> state_;
};

// Reads IDs only. Full schema, hashes, config and source identity are checked by run().
std::vector<std::string> fixture_ids(const std::string &manifest_path);
} // namespace E0
