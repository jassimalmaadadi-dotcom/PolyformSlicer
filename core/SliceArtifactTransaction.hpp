#pragma once
#include <cerrno>
#include <cstring>
#include <cstdlib>
#include <filesystem>
#include <stdexcept>
#include <string>
#include <vector>
#include <fcntl.h>
#include <sys/stdio.h>
#include <unistd.h>

namespace Studio {
// Apple public SDK: renameatx_np/RENAME_EXCL is available on iOS 10/macOS
// 10.12 and later. No replacing-rename fallback is allowed for this contract.
// The caller performs final cancellation arbitration before publish(), and
// must perform no fallible work or cancellation check after it succeeds.
class SliceArtifactTransaction final {
public:
    explicit SliceArtifactTransaction(const std::filesystem::path& destination)
        : destination_(std::filesystem::absolute(destination).lexically_normal()) {
        if (destination.empty() || destination_.filename().empty() || destination_.filename() == "." || destination_.filename() == "..")
            throw std::runtime_error("A new slice output directory is required");
        const auto parent = destination_.parent_path();
        std::filesystem::create_directories(parent);
        const auto status = std::filesystem::symlink_status(destination_);
        if (status.type() != std::filesystem::file_type::not_found)
            throw std::runtime_error("Slice output already exists; the previous output was preserved");
        const auto pattern = (parent / ".studio-slice-XXXXXX").string();
        std::vector<char> name(pattern.begin(), pattern.end()); name.push_back('\0');
        if (!::mkdtemp(name.data())) throw std::runtime_error("Could not create private slice staging directory");
        // Path assignment can allocate: remove our new empty directory if that
        // allocation fails before construction, when no destructor will run.
        try { staging_ = name.data(); }
        catch (...) { ::rmdir(name.data()); throw; }
    }
    ~SliceArtifactTransaction() {
        if (!published_ && !staging_.empty()) { std::error_code ignored; std::filesystem::remove_all(staging_, ignored); }
    }
    SliceArtifactTransaction(const SliceArtifactTransaction&) = delete;
    SliceArtifactTransaction& operator=(const SliceArtifactTransaction&) = delete;
    const std::filesystem::path& staging() const noexcept { return staging_; }
    const std::filesystem::path& destination() const noexcept { return destination_; }
    bool published() const noexcept { return published_; }
    void publish() {
        if (published_) throw std::logic_error("Slice result was already published");
        if (::renameatx_np(AT_FDCWD, staging_.c_str(), AT_FDCWD, destination_.c_str(), RENAME_EXCL) != 0) {
            const int failure = errno;
            if (failure == EEXIST || failure == ENOTEMPTY)
                throw std::runtime_error("Slice output was created by another operation; no existing output was replaced");
            throw std::runtime_error(std::string("Could not publish slice output: ") + std::strerror(failure));
        }
        published_ = true;
    }
private:
    std::filesystem::path destination_, staging_;
    bool published_ = false;
};
} // namespace Studio
