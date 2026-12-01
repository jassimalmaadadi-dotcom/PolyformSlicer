#pragma once
#include <functional>
#include <memory>
#include <string>

namespace Studio {
// No upstream or platform types cross this boundary. Construct and invoke on
// the app's single core worker. Only cancel() may run on another thread.
class Engine final {
public:
    using Progress = std::function<void(int, const std::string&)>;
    Engine(const std::string& resources, const std::string& workspace);
    ~Engine();
    Engine(const Engine&) = delete;
    Engine& operator=(const Engine&) = delete;
    // Invalid commands throw; the ObjC++ boundary converts exceptions to errors.
    std::string execute(const std::string& request_json, Progress progress = {});
    // Call at admission, before enqueueing a new operation. Never resets an
    // already-running job. Like cancel(), this touches only the atomic signal.
    void prepare_operation() noexcept;
    void cancel() noexcept;
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace Studio
