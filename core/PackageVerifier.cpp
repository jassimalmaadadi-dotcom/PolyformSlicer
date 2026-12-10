#include "PrintPackage.hpp"
#include "PackageInternal.hpp"
#include <libslic3r/miniz_extension.hpp>
#include <libslic3r/Utils.hpp>
#include <expat.h>
#include <png.h>
#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <map>
#include <set>

namespace Studio::PrintPackage {
namespace {
using namespace detail;
using json = nlohmann::json;
namespace fs = std::filesystem;
struct Element { std::string name; json attributes; unsigned depth; std::string text; };
struct XML {
    XML_Parser parser = XML_ParserCreateNS(nullptr, '|');
    unsigned depth = 0; std::vector<Element> elements; std::vector<std::size_t> open_elements; std::exception_ptr error;
    XML(const std::string& bytes) {
        require(parser != nullptr, "XML parser allocation failed"); XML_SetUserData(parser, this);
        XML_SetStartDoctypeDeclHandler(parser, [](void* context, const XML_Char*, const XML_Char*, const XML_Char*, int) { auto* x = static_cast<XML*>(context); XML_StopParser(x->parser, XML_FALSE); });
        XML_SetElementHandler(parser, [](void* context, const XML_Char* raw, const XML_Char** attributes) {
            auto* x = static_cast<XML*>(context);
            try {
                require(++x->depth <= 64 && x->elements.size() < 100000, "XML exceeds element/depth limit");
                std::string name(raw); const auto separator = name.rfind('|'); if (separator != std::string::npos) name = name.substr(separator + 1);
                Element element{name, json::object(), x->depth};
                for (unsigned a = 0; attributes[a]; a += 2) element.attributes[attributes[a]] = attributes[a + 1];
                x->open_elements.push_back(x->elements.size()); x->elements.push_back(std::move(element));
            } catch (...) { x->error = std::current_exception(); XML_StopParser(x->parser, XML_FALSE); }
        }, [](void* context, const XML_Char*) { auto* x = static_cast<XML*>(context); --x->depth; if (!x->open_elements.empty()) x->open_elements.pop_back(); });
        XML_SetCharacterDataHandler(parser, [](void* context, const XML_Char* data, int count) {
            auto* x = static_cast<XML*>(context);
            try { if (!x->open_elements.empty()) x->elements[x->open_elements.back()].text.append(data, std::size_t(count)); }
            catch (...) { x->error = std::current_exception(); XML_StopParser(x->parser, XML_FALSE); }
        });
        const auto parsed = XML_Parse(parser, bytes.data(), int(bytes.size()), XML_TRUE); XML_ParserFree(parser); parser = nullptr;
        if (error) std::rethrow_exception(error); require(parsed == XML_STATUS_OK, "malformed or unsupported XML");
    }
    ~XML() { if (parser) XML_ParserFree(parser); }
    json attributes(const std::string& tag) const { json result = json::array(); for (const auto& e : elements) if (e.name == tag) result.push_back(e.attributes); return result; }
    // Direct <metadata> children of each <plate>, in document order.
    std::vector<json> plate_metadata() const {
        std::vector<json> plates; unsigned plate_depth = 0; bool inside = false;
        for (const auto& e : elements) {
            if (e.name == "plate") { plates.push_back(json::object()); plate_depth = e.depth; inside = true; continue; }
            if (inside && e.depth <= plate_depth) inside = false;
            if (inside && e.name == "metadata" && e.depth == plate_depth + 1 && e.attributes.contains("key")) {
                const auto key = e.attributes.at("key").get<std::string>(); require(!plates.back().contains(key), "duplicate plate metadata key");
                plates.back()[key] = e.attributes.value("value", json(""));
            }
        }
        return plates;
    }
    // Keep object/filament/nozzle attributes within their own <plate>. Global
    // tag searches would silently mix two plates with reused loaded IDs.
    std::vector<json> plate_attributes(const std::string& tag) const {
        std::vector<json> result; unsigned plate_depth = 0; bool inside = false;
        for (const auto& e : elements) {
            if (e.name == "plate") { result.push_back(json::array()); plate_depth = e.depth; inside = true; continue; }
            if (inside && e.depth <= plate_depth) inside = false;
            if (inside && e.name == tag) result.back().push_back(e.attributes);
        }
        return result;
    }
    json metadata() const {
        json result = json::object();
        for (const auto& e : elements) if (e.name == "metadata" && e.attributes.contains("key")) {
            const auto key = e.attributes.at("key").get<std::string>(); require(!result.contains(key), "duplicate plate metadata key"); result[key] = e.attributes.at("value");
        }
        return result;
    }
};
std::string folded(std::string name) { std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return char(std::tolower(c)); }); return name; }
void safe_name(const std::string& name) {
    require(!name.empty() && name.front() != '/' && name.find_first_of("\\:%?#") == std::string::npos && name.find('\0') == std::string::npos,
            "unsafe archive member name");
    for (const auto& part : fs::path(name)) require(part != ".." && part != "." && !part.empty(), "noncanonical archive member name");
    require(name.find("//") == std::string::npos, "noncanonical archive member name");
}
std::string relationship_target(const std::string& rels, std::string target) {
    // Writer's internal paths have no escaped bytes. Decode URI escapes for
    // validation, then reject traversal rather than normalizing it away.
    std::string decoded;
    for (std::size_t i = 0; i < target.size(); ++i) {
        if (target[i] != '%') { decoded += target[i]; continue; }
        require(i + 2 < target.size() && std::isxdigit(static_cast<unsigned char>(target[i + 1])) && std::isxdigit(static_cast<unsigned char>(target[i + 2])), "malformed relationship URI");
        decoded += char(std::stoul(target.substr(i + 1, 2), nullptr, 16)); i += 2;
    }
    const bool absolute = !decoded.empty() && decoded.front() == '/'; if (absolute) decoded.erase(0, 1);
    safe_name(decoded);
    auto base = fs::path(rels).parent_path().parent_path();
    return (absolute ? fs::path(decoded) : base / decoded).generic_string();
}
std::uint32_t be32(const unsigned char* p) { return (std::uint32_t(p[0]) << 24) | (std::uint32_t(p[1]) << 16) | (std::uint32_t(p[2]) << 8) | p[3]; }
std::string png_rgba_digest(const std::string& png, unsigned dimension) {
    require(png.size() >= 33 && std::memcmp(png.data(), "\x89PNG\r\n\x1a\n", 8) == 0, "invalid PNG signature");
    const auto* bytes = reinterpret_cast<const unsigned char*>(png.data());
    std::vector<unsigned char> compressed; bool ihdr = false, ended = false; std::size_t offset = 8;
    while (offset + 12 <= png.size()) {
        const auto length = be32(bytes + offset); require(length <= png.size() - offset - 12, "truncated PNG chunk");
        const std::string type(png.data() + offset + 4, 4); const auto* data = bytes + offset + 8;
        require(mz_crc32(0, bytes + offset + 4, length + 4) == be32(data + length), "PNG chunk CRC mismatch");
        if (type == "IHDR") { require(!ihdr && offset == 8 && length == 13, "invalid PNG header order"); ihdr = true; require(be32(data) == dimension && be32(data + 4) == dimension && data[8] == 8 && data[9] == 6 && data[10] == 0 && data[11] == 0 && data[12] == 0, "PNG must contain expected RGBA8 noninterlaced dimensions"); }
        else if (type == "IDAT") { require(ihdr, "PNG data precedes header"); compressed.insert(compressed.end(), data, data + length); }
        else if (type == "IEND") { require(ihdr && length == 0, "invalid PNG end"); ended = true; offset += 12; break; }
        else require((static_cast<unsigned char>(type[0]) & 32) != 0, "unknown critical PNG chunk");
        offset += length + 12;
    }
    require(ended && offset == png.size() && !compressed.empty(), "PNG is incomplete or has trailing bytes");
    const auto stride = dimension * 4; std::vector<unsigned char> filtered((stride + 1) * dimension), pixels(stride * dimension);
    mz_ulong size = filtered.size(); require(mz_uncompress(filtered.data(), &size, compressed.data(), compressed.size()) == MZ_OK && size == filtered.size(), "invalid PNG image stream");
    auto paeth = [](int a, int b, int c) { int p = a + b - c, pa = std::abs(p - a), pb = std::abs(p - b), pc = std::abs(p - c); return pa <= pb && pa <= pc ? a : pb <= pc ? b : c; };
    for (unsigned y = 0; y < dimension; ++y) {
        const auto filter = filtered[y * (stride + 1)]; require(filter <= 4, "invalid PNG scanline filter");
        for (unsigned x = 0; x < stride; ++x) {
            const auto at = y * stride + x; const int left = x >= 4 ? pixels[at - 4] : 0, up = y ? pixels[at - stride] : 0, prior = x >= 4 && y ? pixels[at - stride - 4] : 0;
            int prediction = filter == 0 ? 0 : filter == 1 ? left : filter == 2 ? up : filter == 3 ? (left + up) / 2 : paeth(left, up, prior);
            pixels[at] = static_cast<unsigned char>(filtered[y * (stride + 1) + x + 1] + prediction);
        }
    }
    return hash(pixels.data(), pixels.size());
}

void verify_plate_previews(const std::map<std::string, std::string>& files, const json& metadata,
                           const json& expected_digests, std::size_t plate_number,
                           std::vector<std::string>& required) {
    for (const auto& preview : {no_light_preview, top_preview, pick_preview}) {
        const std::string member = preview_member_path(preview, plate_number);
        if (!expected_digests.contains(member)) {
            require(!metadata.contains(preview.metadata_key) && !files.count(member),
                    "unexpected plate preview variant: " + member);
            continue;
        }
        require(metadata.value(preview.metadata_key, "") == member && files.count(member),
                "plate preview variant reference is missing or incorrect: " + member);
        require(png_rgba_digest(files.at(member), 512) == expected_digests.at(member),
                "plate preview variant pixels differ from the completed slice: " + member);
        required.push_back(member);
    }
}
json sorted(json values) { std::sort(values.begin(), values.end(), [](const auto& a, const auto& b) { return a.dump() < b.dump(); }); return values; }
void finite_json(const json& value) {
    if (value.is_number_float()) require(std::isfinite(value.get<double>()), "non-finite JSON number");
    if (value.is_structured()) for (const auto& child : value) finite_json(child);
}
void no_secrets(const json& value) {
    static const std::set<std::string> host_keys = {"print_host", "print_host_webui", "printhost_apikey", "printhost_cafile", "printhost_user", "printhost_password", "printhost_port",
        "access_code", "access_token", "api_key", "apikey", "password", "client_secret", "device_serial", "printer_serial", "device_id", "printer_ip"};
    if (value.is_object()) for (auto it = value.begin(); it != value.end(); ++it) {
        std::string normalized; bool separator = false;
        for (unsigned char c : it.key()) {
            // All supported schema keys are ASCII. Reject unknown Unicode key
            // aliases rather than claiming ASCII tolower implements casefold.
            require(c < 128, "non-ASCII structured option keys are unsupported");
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
                if (separator && !normalized.empty()) normalized += '_';
                normalized += char(c); separator = false;
            } else separator = true;
        }
        if (host_keys.count(normalized)) {
            const auto& item = it.value();
            require(item.is_null() || (item.is_string() && item.get_ref<const std::string&>().empty()) ||
                    ((item.is_array() || item.is_object()) && item.empty()), "nonempty printer-host or credential option");
        }
        no_secrets(it.value());
    }
    else if (value.is_array()) for (const auto& item : value) no_secrets(item);
}
json strict_json(const std::string& bytes) {
    std::vector<std::set<std::string>> keys;
    auto callback = [&](int depth, json::parse_event_t event, json& parsed) {
        require(depth <= 64, "JSON exceeds nesting limit");
        if (event == json::parse_event_t::object_start) keys.emplace_back();
        else if (event == json::parse_event_t::key) {
            require(!keys.empty() && keys.back().insert(parsed.get<std::string>()).second, "duplicate JSON key");
        } else if (event == json::parse_event_t::object_end) { require(!keys.empty(), "invalid JSON object state"); keys.pop_back(); }
        return true;
    };
    return json::parse(bytes, callback);
}
struct GCodeLabels {
    std::string line; bool discard = false; std::set<std::size_t> ids;
    void finish_line() {
        if (!discard && line.rfind("; OBJECT_ID: ", 0) == 0) {
            const auto value = line.substr(13); require(!value.empty(), "empty G-code object label");
            require(std::all_of(value.begin(), value.end(), [](unsigned char c) { return std::isdigit(c); }), "malformed G-code object label");
            ids.insert(std::stoull(value));
        }
        line.clear(); discard = false;
    }
    void add(const char* bytes, std::size_t size) {
        for (std::size_t i = 0; i < size; ++i) {
            if (bytes[i] == '\n') { finish_line(); continue; }
            if (bytes[i] == '\r') continue;
            if (line.size() < 256) line += bytes[i]; else discard = true;
        }
    }
};
} // namespace

bool detail::valid_authored_cover(const std::string& bytes) {
    png_image image{};
    image.version = PNG_IMAGE_VERSION;
    struct Cleanup { png_image& image; ~Cleanup() { png_image_free(&image); } } cleanup{image};
    if (!png_image_begin_read_from_memory(&image, bytes.data(), bytes.size()) || !image.width || !image.height ||
        image.width > 4096 || image.height > 4096 || std::uint64_t(image.width) * image.height > 4 * 1024 * 1024)
        return false;
    image.format = PNG_FORMAT_RGBA;
    std::vector<png_byte> pixels(PNG_IMAGE_SIZE(image));
    return png_image_finish_read(&image, nullptr, pixels.data(), 0, nullptr) && !image.warning_or_error;
}

nlohmann::json verify_archive(const fs::path& path, const json& expected, const std::function<void()>& checkpoint) {
    auto check = [&] { if (checkpoint) checkpoint(); }; check();
    const bool collection = expected.value("artifact_kind", "") == "sliced_plate_collection";
    require(expected.at("source_sha") == source_sha && (collection || expected.at("package_plate_index").is_number_integer()), "unsupported package manifest source/plate");
    if (collection) require(expected.at("plates").is_array() && !expected.at("plates").empty() && expected.at("plates").size() <= 36, "invalid collection plate count");
    const int plate_index = collection ? 0 : expected.at("package_plate_index").get<int>();
    require(plate_index >= 0 && plate_index < 36, "unsupported package plate index");
    const std::string plate_number = std::to_string(plate_index + 1), stem = "Metadata/plate_" + plate_number;
    mz_zip_archive zip{}; require(Slic3r::open_zip_reader(&zip, path.string()), "cannot read generated ZIP");
    struct Close { mz_zip_archive* zip; ~Close() { Slic3r::close_zip_reader(zip); } } close{&zip};
    std::map<std::string, std::string> content; std::set<std::string> names, unique;
    std::uint64_t total = 0; const auto count = mz_zip_reader_get_num_files(&zip); require(count > 0 && count <= 10000, "invalid archive member count");
    std::string gcode_sha, gcode_md5; std::set<std::size_t> gcode_labels;
    struct GCodeIdentity { std::string sha, md5; std::set<std::size_t> labels; };
    std::map<std::string, GCodeIdentity> gcodes;
    std::set<std::string> expected_gcodes;
    if (collection) for (std::size_t i = 0; i < expected.at("plates").size(); ++i) {
        const auto& plate = expected.at("plates").at(i);
        require(plate.at("plate_index") == i && plate.at("sliced").is_boolean(), "unordered collection manifest");
        if (plate.at("sliced").get<bool>()) expected_gcodes.insert("Metadata/plate_" + std::to_string(i + 1) + ".gcode");
    }
    require(!collection || !expected_gcodes.empty(), "collection has no sliced plate");
    for (mz_uint index = 0; index < count; ++index) {
        check(); mz_zip_archive_file_stat stat{}; require(mz_zip_reader_file_stat(&zip, index, &stat), "invalid ZIP directory entry");
        const std::string name(stat.m_filename); safe_name(name); require(unique.insert(folded(name)).second, "duplicate/ambiguous ZIP member name");
        require(!stat.m_is_encrypted && ((stat.m_external_attr >> 16) & 0170000) != 0120000, "encrypted or symlink archive member");
        total += stat.m_uncomp_size; require(total <= 1024ULL * 1024 * 1024, "package exceeds 1 GiB expanded limit");
        if (stat.m_is_directory) continue; names.insert(name);
        const bool gcode = collection ? expected_gcodes.count(name) != 0 : name == stem + ".gcode";
        if (collection && fs::path(name).extension() == ".gcode") require(gcode, "unexpected G-code member in collection");
        const auto extension = fs::path(name).extension().string();
        const bool retain = !gcode && (name == "_rels/.rels" || extension == ".xml" || extension == ".rels" || extension == ".model" || extension == ".config" || extension == ".json" || extension == ".png" || extension == ".md5");
        if (retain) require(stat.m_uncomp_size <= 32 * 1024 * 1024, "metadata/image member exceeds 32 MiB limit");
        struct Sink {
            const std::function<void()>& check; bool retain; bool gcode; std::string bytes; Digest sha{EVP_sha256()}, md5{EVP_md5()}; std::uint64_t count = 0; std::exception_ptr error; GCodeLabels labels;
        } sink{checkpoint, retain, gcode};
        const bool ok = mz_zip_reader_extract_to_callback(&zip, index, [](void* p, mz_uint64 offset, const void* data, std::size_t size) -> std::size_t {
            auto& sink = *static_cast<Sink*>(p);
            try { if (sink.check) sink.check(); require(offset == sink.count, "non-sequential ZIP extraction"); sink.sha.add(data, size); sink.md5.add(data, size); if (sink.retain) sink.bytes.append(static_cast<const char*>(data), size); if (sink.gcode) sink.labels.add(static_cast<const char*>(data), size); sink.count += size; return size; }
            catch (...) { sink.error = std::current_exception(); return 0; }
        }, &sink, 0);
        if (sink.error) std::rethrow_exception(sink.error); require(ok && sink.count == stat.m_uncomp_size, "ZIP member CRC/decompression failure");
        if (gcode) { require(sink.count > 0, "empty G-code"); gcode_sha = sink.sha.finish(); gcode_md5 = sink.md5.finish(true); sink.labels.finish_line(); gcode_labels = std::move(sink.labels.ids); if (collection) gcodes.emplace(name, GCodeIdentity{gcode_sha, gcode_md5, gcode_labels}); }
        else if (retain) content.emplace(name, std::move(sink.bytes));
    }
    std::vector<std::string> required = {"[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model", "Metadata/project_settings.config", "Metadata/model_settings.config", "Metadata/slice_info.config", "Metadata/filament_sequence.json"};
    if (collection) for (std::size_t i = 0; i < expected.at("plates").size(); ++i) {
        const auto part = "Metadata/plate_" + std::to_string(i + 1);
        required.push_back(part + ".png"); required.push_back(part + "_small.png");
        if (expected.at("plates").at(i).at("sliced").get<bool>()) for (const auto* suffix : {".gcode", ".gcode.md5", ".json"}) required.push_back(part + suffix);
    } else for (const auto* suffix : {".gcode", ".gcode.md5", ".png", "_small.png", ".json"}) required.push_back(stem + suffix);
    for (const auto& name : required) require(names.count(name), "missing required archive part: " + name);
    if (!collection) require(gcode_sha == expected.at("gcode_sha256") && gcode_md5 == expected.at("gcode_md5") && content.at(stem + ".gcode.md5") == gcode_md5, "embedded G-code/MD5 differs from successful slice");
    std::map<std::string, XML> xml;
    std::map<std::string, json> parsed;
    for (const auto& [name, bytes] : content) {
        check(); const auto ext = fs::path(name).extension().string();
        const auto first = bytes.find_first_not_of(" \r\n\t");
        if (name == "_rels/.rels" || ext == ".xml" || ext == ".rels" || ext == ".model" || (ext == ".config" && first != std::string::npos && bytes[first] == '<')) {
            xml.try_emplace(name, bytes);
            const auto& document = xml.at(name);
            for (const auto& element : document.elements) {
                no_secrets(element.attributes);
                if ((element.name == "metadata" || element.name == "header_item") && element.attributes.contains("key")) {
                    no_secrets(json{{element.attributes.at("key").get<std::string>(), element.attributes.value("value", element.text)}});
                }
            }
            if (ext == ".model") for (const auto& element : document.elements) require(element.name != "mesh" && element.name != "vertex" && element.name != "triangle" && element.name != "item", "editable geometry/build found under SkipModel");
            if (name == "_rels/.rels" || ext == ".rels") for (const auto& element : document.elements) if (element.name == "Relationship") {
                require(element.attributes.value("TargetMode", "Internal") != "External", "external archive relationship is unsupported");
                require(names.count(relationship_target(name, element.attributes.at("Target"))), "dangling archive relationship");
            }
        } else if (ext == ".json" || ext == ".config") { auto value = strict_json(bytes); finite_json(value); no_secrets(value); parsed[name] = std::move(value); }
    }
    require(parsed.at("Metadata/project_settings.config") == expected.at("project_settings"), "archive effective config differs from defined export transformation");
    std::map<std::string, std::string> root_relationships;
    std::set<std::string> relationship_ids;
    for (const auto& entry : xml.at("_rels/.rels").attributes("Relationship")) {
        const auto id = entry.at("Id").get<std::string>(); require(relationship_ids.insert(id).second, "duplicate root relationship ID");
        const auto type = entry.at("Type").get<std::string>(); require(!root_relationships.count(type), "duplicate required relationship type");
        root_relationships[type] = relationship_target("_rels/.rels", entry.at("Target"));
    }
    const auto model_type = "http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel";
    require(root_relationships.count(model_type) && root_relationships.at(model_type) == "3D/3dmodel.model",
            "missing or incorrect model root relationship");
    const auto authored_covers = collection ? expected.value("authored_covers", json::object()) : json::object();
    for (const auto& cover : cover_relationships) {
        std::string target = stem + cover.plate_suffix;
        if (authored_covers.contains(cover.authored)) {
            target = cover.authored;
            const auto& bytes = content.at(target);
            require(hash(bytes) == authored_covers.at(target) && valid_authored_cover(bytes), "authored collection cover differs or is invalid");
            required.push_back(target);
        }
        require(root_relationships.count(cover.type) && root_relationships.at(cover.type) == target,
                "missing or incorrect root cover relationship");
    }
    require(parsed.at("Metadata/project_settings.config").at("version") == expected.at("source_version"), "archive source version differs");
    if (collection) {
        require(parsed.at("Metadata/filament_sequence.json") == expected.at("filament_sequence"), "collection sequences differ from completed plates");
        for (auto it = expected.at("embedded_presets").begin(); it != expected.at("embedded_presets").end(); ++it)
            require(parsed.count(it.key()) && parsed.at(it.key()) == it.value(), "collection embedded preset missing or changed");
        const auto& slice = xml.at("Metadata/slice_info.config"); const auto& model = xml.at("Metadata/model_settings.config");
        const auto slice_records = slice.plate_metadata(), model_records = model.plate_metadata();
        require(slice_records.size() == expected_gcodes.size() && model_records.size() == expected.at("plates").size(), "collection plate count changed");
        json headers = json::object();
        for (const auto& header : slice.attributes("header_item")) { const auto key = header.at("key").get<std::string>(); require(!headers.contains(key), "duplicate slice header key"); headers[key] = header.at("value"); }
        require(headers.value("X-BBL-Client-Type", "") == "slicer" && headers.value("X-BBL-Client-Version", "") == Slic3r::convert_to_full_version(expected.at("source_version").get<std::string>()), "wrong collection source-version header");
        json receipts = json::array(); std::size_t sliced_index = 0;
        for (std::size_t i = 0; i < model_records.size(); ++i) {
            check(); const auto& plate = expected.at("plates").at(i); const auto part = "Metadata/plate_" + std::to_string(i + 1);
            require(model_records[i] == plate.at("model_metadata"), "collection model settings differ on plate " + std::to_string(i + 1));
            for (const auto& [suffix, dimension] : std::vector<std::pair<std::string, unsigned>>{{".png", 512}, {"_small.png", 128}})
                require(png_rgba_digest(content.at(part + suffix), dimension) == plate.at("thumbnail_rgba_sha256").at(part + suffix), "collection thumbnail differs from its plate");
            verify_plate_previews(content, model_records[i], plate.at("thumbnail_rgba_sha256"), i + 1, required);
            json receipt = {{"plate_index", i}, {"plate_number", i + 1}, {"name", model_records[i].at("plater_name")}, {"sliced", plate.at("sliced")}};
            if (plate.at("sliced").get<bool>()) {
                const auto& actual = gcodes.at(part + ".gcode");
                require(actual.sha == plate.at("gcode_sha256") && actual.md5 == plate.at("gcode_md5") && content.at(part + ".gcode.md5") == actual.md5, "collection G-code/MD5 changed");
                require(parsed.at(part + ".json") == plate.at("first_layer"), "collection first-layer data changed");
                for (auto it = plate.at("slice_metadata").begin(); it != plate.at("slice_metadata").end(); ++it)
                    require(slice_records[sliced_index].contains(it.key()) && slice_records[sliced_index].at(it.key()) == it.value(),
                            "collection slice metadata differs on plate " + std::to_string(i + 1) + ": " + it.key());
                require(slice.plate_attributes("object").at(sliced_index) == plate.at("object_labels"), "collection object labels changed");
                std::set<std::size_t> labels;
                for (const auto& label : plate.at("object_labels")) require(labels.insert(std::stoull(label.at("identify_id").get<std::string>())).second, "duplicate collection object label");
                require(actual.labels == labels, "collection G-code labels differ from this plate's slice info");
                for (auto it = plate.at("slice_elements").begin(); it != plate.at("slice_elements").end(); ++it)
                    require(sorted(slice.plate_attributes(it.key()).at(sliced_index)) == sorted(it.value()), "collection completed nozzle/material metadata changed: " + it.key());
                ++sliced_index; receipt["gcode_member"] = part + ".gcode"; receipt["gcode_sha256"] = actual.sha; receipt["gcode_md5"] = actual.md5;
            } else {
                for (const auto* suffix : {".gcode", ".gcode.md5", ".json"}) require(!names.count(part + suffix), "empty collection plate contains derived print data");
            }
            receipts.push_back(std::move(receipt));
        }
        for (const auto& element : model.elements) if (element.name == "metadata" && element.attributes.contains("key")) {
            const auto key = element.attributes.at("key").get<std::string>();
            if (key.size() >= 5 && key.substr(key.size() - 5) == "_file") { const auto target = element.attributes.at("value").get<std::string>(); require(target.empty() || names.count(target), "dangling collection plate asset"); }
        }
        check(); return {{"schema_version", 2}, {"artifact_kind", "sliced_plate_collection"}, {"structurally_verified", true}, {"physical_print_qualified", false},
            {"source_sha", source_sha}, {"source_version", expected.at("source_version")}, {"config_sha256", expected.at("config_sha256")},
            {"archive_sha256", hash_file(path, checkpoint)}, {"plates", receipts}, {"required_members", required}, {"archive_member_count", count},
            {"expanded_bytes", total}, {"omissions", expected.at("omissions")}};
    }
    require(parsed.at(stem + ".json") == expected.at("first_layer"), "archive first-layer data differs from completed Print");
    require(parsed.at("Metadata/filament_sequence.json") == expected.at("filament_sequence"), "archive material/nozzle sequences differ from completed result");
    for (auto it = expected.at("embedded_presets").begin(); it != expected.at("embedded_presets").end(); ++it) require(parsed.count(it.key()) && parsed.at(it.key()) == it.value(), "embedded preset missing or changed");
    const auto& slice = xml.at("Metadata/slice_info.config"); const auto& model = xml.at("Metadata/model_settings.config");
    // One sliced plate; model settings list plates 1..N like a desktop export of plate N.
    require(slice.attributes("plate").size() == 1 && model.attributes("plate").size() == std::size_t(plate_index + 1), "package must contain exactly one sliced plate and its earlier plate records");
    const auto metadata = slice.metadata();
    json headers = json::object();
    for (const auto& header : slice.attributes("header_item")) { const auto key = header.at("key").get<std::string>(); require(!headers.contains(key), "duplicate slice header key"); headers[key] = header.at("value"); }
    require(headers.value("X-BBL-Client-Type", "") == "slicer" && headers.value("X-BBL-Client-Version", "") == Slic3r::convert_to_full_version(expected.at("source_version").get<std::string>()), "missing or wrong slice source-version header");
    for (auto it = expected.at("slice_metadata").begin(); it != expected.at("slice_metadata").end(); ++it) require(metadata.contains(it.key()) && metadata.at(it.key()) == it.value(), "slice metadata differs: " + it.key());
    require(slice.attributes("object") == expected.at("object_labels"), "slice object IDs differ from labeled model");
    std::set<std::size_t> expected_labels;
    for (const auto& object : expected.at("object_labels")) expected_labels.insert(std::stoull(object.at("identify_id").get<std::string>()));
    require(gcode_labels == expected_labels, "G-code object labels differ from slice-info and thumbnail model");
    for (auto it = expected.at("slice_elements").begin(); it != expected.at("slice_elements").end(); ++it) require(sorted(slice.attributes(it.key())) == sorted(it.value()), "slice element metadata differs: " + it.key());
    const auto plate_records = model.plate_metadata();
    require(plate_records.size() == std::size_t(plate_index + 1), "model-settings plate records are incomplete");
    for (int earlier = 0; earlier < plate_index; ++earlier) {
        const auto& record = plate_records[std::size_t(earlier)];
        require(record.value("plater_id", "") == std::to_string(earlier + 1), "model-settings plate records are out of order");
        for (const auto* key : {"gcode_file", "thumbnail_file", "thumbnail_no_light_file", "top_file", "pick_file", "pattern_bbox_file"})
            require(record.value(key, "").empty(), "an unsliced earlier plate references derived assets");
        verify_plate_previews(content, record, json::object(), std::size_t(earlier + 1), required);
    }
    // Retained-slice publication refreshes authoring metadata. When supplied,
    // compare every record exactly, including earlier unsliced name/lock/settings;
    // the generic original schema-1 expectation remains backwards compatible.
    if (expected.contains("model_plate_records")) {
        const auto& records = expected.at("model_plate_records");
        require(records.is_array() && records.size() == plate_records.size(), "invalid expected model-settings plate records");
        for (std::size_t i = 0; i < plate_records.size(); ++i)
            require(records.at(i).is_object() && records.at(i) == plate_records[i], "model-settings metadata differs on plate " + std::to_string(i + 1));
    }
    const auto& model_metadata = plate_records.back();
    require(model_metadata.value("plater_id", "") == plate_number, "model-settings plate identity is not the package plate");
    if (expected.contains("model_plate_routing"))
        for (auto it = expected.at("model_plate_routing").begin(); it != expected.at("model_plate_routing").end(); ++it)
            require(model_metadata.contains(it.key()) && model_metadata.at(it.key()) == it.value(), "model-settings completed routing differs: " + it.key());
    require(model_metadata.value("gcode_file", "") == stem + ".gcode" && model_metadata.value("thumbnail_file", "") == stem + ".png" && model_metadata.value("pattern_bbox_file", "") == stem + ".json", "required plate assets are not canonical package members");
    for (const auto& key : {"gcode_file", "thumbnail_file", "pattern_bbox_file"}) require(model_metadata.contains(key) && names.count(model_metadata.at(key).get<std::string>()), std::string("missing plate file reference: ") + key);
    for (const auto& element : model.elements) if (element.name == "metadata" && element.attributes.contains("key")) {
        const auto key = element.attributes.at("key").get<std::string>();
        if (key.size() >= 5 && key.substr(key.size() - 5) == "_file") { const auto target = element.attributes.at("value").get<std::string>(); require(target.empty() || names.count(target), "dangling plate asset reference"); }
    }
    for (const auto& [name, dimension] : std::vector<std::pair<std::string, unsigned>>{{stem + ".png", 512}, {stem + "_small.png", 128}}) {
        check(); require(png_rgba_digest(content.at(name), dimension) == expected.at("thumbnail_rgba_sha256").at(name), "thumbnail pixels/orientation differ from revision-bound RGBA");
    }
    verify_plate_previews(content, model_metadata, expected.at("thumbnail_rgba_sha256"), plate_index + 1, required);
    check(); return {{"schema_version", 1}, {"structurally_verified", true}, {"physical_print_qualified", false}, {"source_sha", source_sha},
        {"source_version", expected.at("source_version")}, {"config_sha256", expected.at("config_sha256")}, {"archive_sha256", hash_file(path, checkpoint)}, {"gcode_sha256", gcode_sha},
        {"gcode_md5", gcode_md5}, {"required_members", required}, {"archive_member_count", count}, {"expanded_bytes", total}, {"omissions", expected.at("omissions")}};
}
} // namespace Studio::PrintPackage
