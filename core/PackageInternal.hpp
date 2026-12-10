#pragma once
#include <openssl/evp.h>
#include <array>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iomanip>
#include <memory>
#include <sstream>
#include <stdexcept>

namespace Studio::PrintPackage::detail {
struct CoverRelationship {
    const char* type;
    const char* authored;
    const char* plate_suffix;
};
inline constexpr CoverRelationship cover_relationships[] = {
    {"http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail", "Auxiliaries/.thumbnails/thumbnail_3mf.png", ".png"},
    {"http://schemas.bambulab.com/package/2021/cover-thumbnail-middle", "Auxiliaries/.thumbnails/thumbnail_middle.png", ".png"},
    {"http://schemas.bambulab.com/package/2021/cover-thumbnail-small", "Auxiliaries/.thumbnails/thumbnail_small.png", "_small.png"}
};
struct PlatePreviewMember {
    const char* metadata_key;
    const char* filename_prefix;
    const char* omission;
};
inline constexpr PlatePreviewMember no_light_preview{"thumbnail_no_light_file", "Metadata/plate_no_light_", "no_light_thumbnail"};
inline constexpr PlatePreviewMember top_preview{"top_file", "Metadata/top_", "top_thumbnail"};
inline constexpr PlatePreviewMember pick_preview{"pick_file", "Metadata/pick_", "semantic_pick_image"};
inline std::string preview_member_path(const PlatePreviewMember& preview, std::size_t plate_number) {
    return preview.filename_prefix + std::to_string(plate_number) + ".png";
}
bool valid_authored_cover(const std::string& bytes);

inline void require(bool yes, const std::string& why) {
    if (!yes) throw std::runtime_error("Print package: " + why);
}
class Digest {
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> ctx{EVP_MD_CTX_new(), EVP_MD_CTX_free};
public:
    explicit Digest(const EVP_MD* type) { require(ctx && EVP_DigestInit_ex(ctx.get(), type, nullptr) == 1, "cannot initialize digest"); }
    void add(const void* bytes, std::size_t size) { require(EVP_DigestUpdate(ctx.get(), bytes, size) == 1, "cannot update digest"); }
    std::string finish(bool uppercase = false) {
        unsigned char bytes[EVP_MAX_MD_SIZE]; unsigned size = 0;
        require(EVP_DigestFinal_ex(ctx.get(), bytes, &size) == 1, "cannot finish digest");
        std::ostringstream s; s << std::hex << std::setfill('0'); if (uppercase) s << std::uppercase;
        for (unsigned i = 0; i < size; ++i) s << std::setw(2) << unsigned(bytes[i]);
        return s.str();
    }
};
/// Bambu Studio's thumbnail shader draws nothing under the bed (thumbnail.fs: `if (world_pos.z < 0.0)
/// discard;`). The same picture here: a triangle is cut at the bed and only what is above it is passed
/// on (none, one or two triangles, in the original winding). A part that sits a hair under the plate,
/// or one sunk on purpose, therefore gets its picture instead of stopping the print file.
template <class Point, class Emit> void above_bed(const std::array<Point, 3>& triangle, Emit&& emit) {
    const bool in[3] = {triangle[0].z() >= 0.0, triangle[1].z() >= 0.0, triangle[2].z() >= 0.0};
    const int count = int(in[0]) + int(in[1]) + int(in[2]);
    if (count == 3) { emit(triangle); return; }
    if (count == 0) return;
    std::array<Point, 4> kept; int n = 0;
    for (int i = 0; i < 3; ++i) {
        const Point& a = triangle[i]; const Point& b = triangle[(i + 1) % 3];
        if (in[i]) kept[n++] = a;
        if (in[i] != in[(i + 1) % 3]) {
            Point cut = a + (b - a) * (a.z() / (a.z() - b.z()));
            cut.z() = 0.0;
            kept[n++] = cut;
        }
    }
    emit(std::array<Point, 3>{kept[0], kept[1], kept[2]});
    if (n == 4) emit(std::array<Point, 3>{kept[0], kept[2], kept[3]});
}
inline std::string hash(const void* bytes, std::size_t size, const EVP_MD* type = EVP_sha256(), bool upper = false) {
    Digest digest(type); digest.add(bytes, size); return digest.finish(upper);
}
inline std::string hash(const std::string& value) { return hash(value.data(), value.size()); }
inline std::string hash_file(const std::filesystem::path& path, const std::function<void()>& check = {}) {
    std::ifstream in(path, std::ios::binary); require(bool(in), "cannot read digest input");
    Digest digest(EVP_sha256()); std::array<char, 65536> buffer{};
    while (in) { if (check) check(); in.read(buffer.data(), buffer.size()); digest.add(buffer.data(), std::size_t(in.gcount())); }
    require(in.eof(), "cannot finish reading digest input"); return digest.finish();
}
inline std::string fixed(double value, unsigned precision = 2) {
    std::ostringstream out; out.imbue(std::locale::classic()); out << std::fixed << std::setprecision(precision) << value; return out.str();
}
template<class Values> std::string joined(const Values& values, const char* separator = " ") {
    std::ostringstream out; bool first = true;
    for (const auto& value : values) { if (!first) out << separator; first = false; out << value; } return out.str();
}
} // namespace Studio::PrintPackage::detail
