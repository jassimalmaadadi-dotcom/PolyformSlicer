#include "CoreSliceHarness.hpp"
#include <atomic>
#include <chrono>
#include <csignal>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <thread>

namespace {
volatile std::sig_atomic_t interrupted = 0;
void signal_handler(int) { interrupted = 1; } // Only signal-safe state here.
void usage() {
    std::cerr << "Usage: E0HostSlice --manifest PATH --output FRESH_DIRECTORY [--fixture ID]\n"
                 "                   [--resources PATH] [--data PATH] [--temporary PATH]\n"
                 "                   [--workers 1|2|4]\n"
                 "                   [--cancel-after-ms MILLISECONDS]\n";
}
}

int main(int argc, char **argv) {
    E0::SliceRequest request;
    long long cancel_after_ms = -1;
    try {
        for (int i = 1; i < argc; ++i) {
            const std::string key = argv[i];
            if (key == "--help") { usage(); return 0; }
            if (i + 1 == argc) throw std::runtime_error("Missing value for " + key);
            const std::string value = argv[++i];
            if (key == "--manifest") request.manifest_path = value;
            else if (key == "--output") request.output_directory = value;
            else if (key == "--fixture") request.fixture_id = value;
            else if (key == "--resources") request.resource_directory = value;
            else if (key == "--data") request.data_directory = value;
            else if (key == "--temporary") request.temporary_directory = value;
            else if (key == "--workers") {
                if (value != "1" && value != "2" && value != "4") throw std::runtime_error("Workers must be 1, 2 or 4");
                request.max_workers = static_cast<unsigned int>(std::stoul(value));
            }
            else if (key == "--cancel-after-ms") {
                size_t used = 0;
                cancel_after_ms = std::stoll(value, &used);
                if (used != value.size() || cancel_after_ms < 0) throw std::runtime_error("Invalid cancel delay");
            } else throw std::runtime_error("Unknown argument: " + key);
        }
        if (request.manifest_path.empty() || request.output_directory.empty()) {
            usage(); return 2;
        }
        const auto ids = request.fixture_id.empty() ? E0::fixture_ids(request.manifest_path)
                                                    : std::vector<std::string>{request.fixture_id};
        if (ids.empty()) throw std::runtime_error("Manifest has no fixtures");
        std::signal(SIGINT, signal_handler);
        std::signal(SIGTERM, signal_handler);
        for (const auto &id : ids) {
            request.fixture_id = id;
            E0::CoreSliceSession session;
            std::atomic<bool> active{true};
            const auto start = std::chrono::steady_clock::now();
            std::thread monitor([session, &active, start, cancel_after_ms] () mutable {
                while (active.load(std::memory_order_acquire)) {
                    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::steady_clock::now() - start).count();
                    if (interrupted || (cancel_after_ms >= 0 && elapsed >= cancel_after_ms)) {
                        session.cancel();
                        break;
                    }
                    std::this_thread::sleep_for(std::chrono::milliseconds(20));
                }
            });
            const auto result = session.run(request, [&](const E0::SliceProgress &event) {
                std::cerr << id << " " << event.percent << "% " << event.message << '\n';
            });
            active.store(false, std::memory_order_release);
            monitor.join(); // Print/session survives the monitor and synchronous slice.
            std::cout << result.report_json << '\n';
            if (!result.success) return result.canceled ? 130 : 1;
        }
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "E0HostSlice: " << error.what() << '\n';
        return 2;
    }
}
