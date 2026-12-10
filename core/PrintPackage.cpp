#include "PrintPackage.hpp"
#include "PackageInternal.hpp"
#include <libslic3r/Exception.hpp>
#include <libslic3r/Layer.hpp>
#include <libslic3r/LocalesUtils.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/Print.hpp>
#include <libslic3r/Utils.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <boost/property_tree/xml_parser.hpp>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <limits>
#include <set>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>

namespace Studio::PrintPackage {
namespace {
using namespace Slic3r;
using namespace detail;
using json = nlohmann::json;
namespace fs = std::filesystem;
const std::set<std::string> host_keys = {"print_host", "print_host_webui", "printhost_apikey", "printhost_cafile", "printhost_user", "printhost_password", "printhost_port"};

ThumbnailData upstream_preview(const ThumbnailData& rgba) {
    if (!rgba.is_valid()) return {};
    require(rgba.width == 512 && rgba.height == 512 && rgba.pixels.size() == 512 * 512 * 4,
            "plate preview variant must be 512x512 RGBA8");
    ThumbnailData image;
    image.set(512, 512);
    for (std::size_t row = 0; row < 512; ++row)
        std::copy_n(rgba.pixels.begin() + row * 512 * 4, 512 * 4, image.pixels.begin() + (511 - row) * 512 * 4);
    return image;
}

void remove_omission(json& manifest, const PlatePreviewMember& preview) {
    auto& omissions = manifest.at("omissions");
    const auto found = std::find(omissions.begin(), omissions.end(), preview.omission);
    if (found != omissions.end()) omissions.erase(found);
}

void record_preview(json& manifest, const PlatePreviewMember& preview, const ThumbnailData& rgba, std::size_t number) {
    if (!rgba.is_valid()) return;
    manifest["thumbnail_rgba_sha256"][preview_member_path(preview, number)] = hash(rgba.pixels.data(), rgba.pixels.size());
    remove_omission(manifest, preview);
}

void record_preview_metadata(json& metadata, const PlateData& plate) {
    const std::size_t number = std::size_t(plate.plate_index + 1);
    if (!plate.no_light_thumbnail_file.empty()) metadata[no_light_preview.metadata_key] = preview_member_path(no_light_preview, number);
    if (!plate.top_file.empty()) metadata[top_preview.metadata_key] = preview_member_path(top_preview, number);
    if (!plate.pick_file.empty()) metadata[pick_preview.metadata_key] = preview_member_path(pick_preview, number);
}

// The vendor writer indexes images by physical plate number and uses the
// PlateData fields as flags when it emits model_settings.config.
struct VendorPreviewSlots {
    ThumbnailData blank;
    std::vector<ThumbnailData*> no_light, top, pick;
    bool any_no_light = false, any_top = false;

    void append(PlateData& plate, PlatePreviewVariants* variants = nullptr) {
        const bool has_no_light = variants && variants->no_light.is_valid();
        const bool has_top = variants && variants->top.is_valid();
        const bool has_pick = variants && variants->pick.is_valid();
        require(!has_pick || has_top, "pick preview requires matching top preview");
        no_light.push_back(has_no_light ? &variants->no_light : &blank);
        top.push_back(has_top ? &variants->top : &blank);
        pick.push_back(has_pick ? &variants->pick : &blank);
        plate.no_light_thumbnail_file = has_no_light ? "valid_no_light" : "";
        plate.top_file = has_top ? "valid_top" : "";
        plate.pick_file = has_pick ? "valid_pick" : "";
        any_no_light |= has_no_light;
        any_top |= has_top;
    }

    void apply(StoreParams& params) {
        if (any_no_light) params.no_light_thumbnail_data = std::move(no_light);
        if (any_top) {
            params.top_thumbnail_data = std::move(top);
            // Keep matching physical-plate slots for both vendor inputs.
            params.pick_thumbnail_data = std::move(pick);
        }
    }
};

void no_host_config(const DynamicPrintConfig& config) {
    for (const auto& key : host_keys) if (const auto* option = config.option(key))
        require(option->serialize().empty(), "clear unsupported host option before export: " + key);
}
// Matches ConfigBase::save_to_json scalar/vector rules. Use schema options for
// enum vectors because DynamicConfig may hold ConfigOptionEnumsGeneric.
json archive_config(const DynamicPrintConfig& config, const std::string& name, const std::string& version) {
    json out = {{"name", name}, {"from", "project"}, {"version", version}};
    for (const auto& key : config.keys()) {
        if (host_keys.count(key)) continue;
        const auto* option = config.option(key);
        std::unique_ptr<ConfigOption> bound;
        if (option->type() == coEnum || option->type() == coEnums) {
            const auto* definition = config.def()->get(key); require(definition != nullptr, "missing enum schema: " + key);
            bound.reset(definition->create_default_option()); bound->set(option); option = bound.get();
        }
        if (option->is_scalar()) {
            if (option->type() == coString) out[key] = static_cast<const ConfigOptionString*>(option)->value;
            else out[key] = option->serialize();
        } else out[key] = static_cast<const ConfigOptionVectorBase*>(option)->vserialize();
    }
    return out;
}
DynamicPrintConfig export_config_copy(const DynamicPrintConfig& config) {
    DynamicPrintConfig result = config;
    for (const auto& key : config.keys()) {
        const auto* option = config.option(key);
        if (option->type() == coEnum || option->type() == coEnums) {
            const auto* definition = config.def()->get(key); require(definition != nullptr, "missing enum schema: " + key);
            std::unique_ptr<ConfigOption> bound(definition->create_default_option()); bound->set(option);
            result.set_key_value(key, bound.release());
        }
    }
    return result;
}
void nonnegative(double value, const std::string& name) { require(std::isfinite(value) && value >= 0, "invalid " + name); }
void positive(double value, const std::string& name) { require(std::isfinite(value) && value > 0, "invalid " + name); }
void xml_attribute(const std::string& text, const std::string& name) {
    // Some upstream slice-info attributes are not escaped. Reject those values
    // before writing; neither rewrite an identity nor ship malformed XML.
    require(text.find_first_of("<>&\"\r\n\t") == std::string::npos, "unsupported XML characters in " + name);
    for (unsigned char c : text) require(c >= 32, "invalid control byte in " + name);
}
const std::vector<std::string>& strings(const DynamicPrintConfig& c, const char* key, std::size_t count) {
    const auto* value = c.option<ConfigOptionStrings>(key);
    require(value && value->values.size() == count, std::string("material cardinality mismatch: ") + key);
    return value->values;
}
struct Stage {
    fs::path path;
    explicit Stage(const fs::path& parent) {
        static std::atomic<std::uint64_t> sequence{0};
        for (unsigned tries = 0; tries != 32; ++tries) {
            path = parent / (".studio-package-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "-" + std::to_string(sequence++));
            if (fs::create_directory(path)) {
                std::error_code error;
                fs::permissions(path, fs::perms::owner_all, fs::perm_options::replace, error);
                if (error) { fs::remove(path); throw std::runtime_error("Print package: cannot protect staging directory"); }
                return;
            }
        }
        throw std::runtime_error("Print package: cannot reserve staging directory");
    }
    ~Stage() { std::error_code error; fs::remove_all(path, error); }
};
// Adjust only the derived metadata that the pinned writer cannot express.
void reconcile_package_metadata(const fs::path& archive, const std::set<int>& wipe_tower_support,
                                const std::set<std::string>& invalid_covers, const std::function<void()>& check) {
    if (wipe_tower_support.empty() && invalid_covers.empty()) return;
    const auto rewritten = archive.parent_path() / "reconciled.gcode.3mf";
    mz_zip_archive reader{}, writer{};
    require(open_zip_reader(&reader, archive.string()), "cannot reopen staged package");
    struct Reader { mz_zip_archive& zip; ~Reader() { close_zip_reader(&zip); } } input{reader};
    require(mz_zip_writer_init_file_v2(&writer, rewritten.c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64), "cannot stage corrected package metadata");
    struct Writer { mz_zip_archive& zip; bool open = true; ~Writer() { if (open) mz_zip_writer_end(&zip); } } output{writer};
    using boost::property_tree::ptree;
    auto remaining_plates = wipe_tower_support;
    std::set<std::string> remaining_covers = invalid_covers;
    for (mz_uint i = 0; i < mz_zip_reader_get_num_files(&reader); ++i) {
        check();
        mz_zip_archive_file_stat stat{};
        require(mz_zip_reader_file_stat(&reader, i, &stat), "invalid staged package entry");
        const std::string name(stat.m_filename);
        const bool slice_info = name == "Metadata/slice_info.config" && !wipe_tower_support.empty();
        const bool relationships = name == "_rels/.rels" && !invalid_covers.empty();
        if (!slice_info && !relationships) {
            require(mz_zip_writer_add_from_zip_reader(&writer, &reader, i), "cannot copy staged package member");
            continue;
        }
        require(stat.m_uncomp_size <= 32 * 1024 * 1024, "staged package metadata is too large");
        std::string xml(stat.m_uncomp_size, '\0');
        require(mz_zip_reader_extract_to_mem(&reader, i, xml.data(), xml.size(), 0), "cannot read staged package metadata");
        std::istringstream stream(xml);
        ptree tree;
        boost::property_tree::read_xml(stream, tree);
        if (slice_info) {
            for (auto& node : tree.get_child("config")) {
                if (node.first != "plate") continue;
                std::optional<int> index;
                ptree* support = nullptr;
                for (auto& item : node.second) {
                    if (item.first != "metadata") continue;
                    const auto key = item.second.get<std::string>("<xmlattr>.key");
                    if (key == "index") {
                        require(!index, "duplicate staged slice index");
                        index = item.second.get<int>("<xmlattr>.value");
                    } else if (key == "support_material_on_wipe_tower") {
                        require(!support, "duplicate staged wipe-tower support flag");
                        support = &item.second;
                    }
                }
                if (index && wipe_tower_support.count(*index)) {
                    require(support && remaining_plates.erase(*index) == 1, "missing or duplicate staged wipe-tower support record");
                    support->put("<xmlattr>.value", "true");
                }
            }
        } else {
            for (auto& node : tree.get_child("Relationships")) {
                if (node.first != "Relationship") continue;
                const auto type = node.second.get<std::string>("<xmlattr>.Type");
                for (const auto& cover : cover_relationships) {
                    if (type != cover.type || !invalid_covers.count(cover.authored)) continue;
                    require(remaining_covers.erase(cover.authored) == 1 &&
                            node.second.get<std::string>("<xmlattr>.Target") == "/" + std::string(cover.authored),
                            "invalid staged cover relationship");
                    node.second.put("<xmlattr>.Target", "/Metadata/plate_1" + std::string(cover.plate_suffix));
                }
            }
        }
        std::ostringstream result;
        boost::property_tree::write_xml(result, tree);
        const auto bytes = result.str();
        require(mz_zip_writer_add_mem(&writer, name.c_str(), bytes.data(), bytes.size(), MZ_DEFAULT_COMPRESSION),
                "cannot write corrected package metadata");
    }
    require(remaining_plates.empty() && remaining_covers.empty(), "missing staged package metadata");
    check();
    require(mz_zip_writer_finalize_archive(&writer), "cannot finalize corrected package");
    const bool closed = mz_zip_writer_end(&writer);
    output.open = false;
    require(closed, "cannot close corrected package");
    fs::rename(rewritten, archive);
}

struct FileDescriptor {
    int value = -1;
    explicit FileDescriptor(int fd) : value(fd) { require(value >= 0, "cannot open owned auxiliary input/output"); }
    ~FileDescriptor() { if (value >= 0) ::close(value); }
    FileDescriptor(const FileDescriptor&) = delete;
    FileDescriptor& operator=(const FileDescriptor&) = delete;
};
int open_relative(int root, const fs::path& relative, bool directory) {
    require(!relative.empty() && !relative.is_absolute(), "invalid auxiliary relative path");
    int parent = ::dup(root); require(parent >= 0, "cannot bind auxiliary directory");
    for (auto it = relative.begin(); it != relative.end(); ++it) {
        const auto component = *it;
        if (component.empty() || component == "." || component == "..") { ::close(parent); throw std::runtime_error("Print package: invalid auxiliary component"); }
        auto next = it; ++next;
        const int flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | ((next != relative.end() || directory) ? O_DIRECTORY : 0);
        const int child = ::openat(parent, component.c_str(), flags); ::close(parent);
        require(child >= 0, "auxiliary path changed, is a symlink, or is unreadable"); parent = child;
    }
    return parent;
}
void copy_auxiliaries(const fs::path& source, const fs::path& destination, const std::function<void()>& check) {
    // Fixed staged admission profile, below the final archive's 1 GiB limit.
    // Complete admission BEFORE copying an auxiliary byte. Sparse file logical
    // size counts too; cancellation is checked within every 64 KiB copy chunk.
    constexpr std::uint64_t max_file = 64ULL * 1024 * 1024, max_bytes = 128ULL * 1024 * 1024;
    constexpr std::size_t max_entries = 1024, max_depth = 16;
    const auto root_status = fs::symlink_status(source);
    require(!fs::is_symlink(root_status) && fs::is_directory(root_status), "auxiliary root must be a real owned directory, not a symlink");
    FileDescriptor root(::open(source.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW));
    struct Entry { fs::path relative; bool directory; std::uint64_t bytes; dev_t device; ino_t inode; };
    std::vector<Entry> admitted; std::uint64_t total = 0;
    for (fs::recursive_directory_iterator iterator(source), end; iterator != end; ++iterator) {
        check(); require(admitted.size() < max_entries, "auxiliary member budget exceeded");
        const auto status = iterator->symlink_status();
        require(!fs::is_symlink(status), "auxiliary symlinks are unsupported");
        const auto relative = iterator->path().lexically_relative(source);
        require(std::size_t(std::distance(relative.begin(), relative.end())) <= max_depth, "auxiliary depth budget exceeded");
        const bool directory = fs::is_directory(status);
        require(directory || fs::is_regular_file(status), "non-file auxiliary payload is unsupported");
        FileDescriptor input(open_relative(root.value, relative, directory)); struct stat info{};
        require(::fstat(input.value, &info) == 0 && (directory ? S_ISDIR(info.st_mode) : S_ISREG(info.st_mode)), "auxiliary file type changed");
        require(info.st_size >= 0, "invalid auxiliary size");
        const auto bytes = directory ? 0 : std::uint64_t(info.st_size);
        require(bytes <= max_file && bytes <= max_bytes - total, "auxiliary byte budget exceeded"); total += bytes;
        admitted.push_back({relative, directory, bytes, info.st_dev, info.st_ino});
    }
    check(); fs::create_directories(destination);
    for (const auto& entry : admitted) {
        check(); FileDescriptor input(open_relative(root.value, entry.relative, entry.directory)); struct stat before{};
        require(::fstat(input.value, &before) == 0 && before.st_dev == entry.device && before.st_ino == entry.inode,
                "auxiliary source changed after admission");
        const auto target = destination / entry.relative;
        if (entry.directory) { require(S_ISDIR(before.st_mode), "auxiliary directory changed"); fs::create_directories(target); continue; }
        require(S_ISREG(before.st_mode) && before.st_size >= 0 && std::uint64_t(before.st_size) == entry.bytes, "auxiliary source size changed");
        FileDescriptor output(::open(target.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600));
        std::array<char, 65536> buffer{}; std::uint64_t copied = 0;
        while (copied < entry.bytes) {
            check(); const auto wanted = std::min<std::uint64_t>(buffer.size(), entry.bytes - copied);
            const auto count = ::read(input.value, buffer.data(), std::size_t(wanted));
            if (count < 0 && errno == EINTR) continue;
            require(count > 0, "auxiliary read failed or file shrank");
            std::size_t written = 0;
            while (written < std::size_t(count)) {
                check(); const auto amount = ::write(output.value, buffer.data() + written, std::size_t(count) - written);
                if (amount < 0 && errno == EINTR) continue;
                require(amount > 0, "auxiliary write failed"); written += std::size_t(amount);
            }
            copied += std::uint64_t(count);
        }
        check(); char extra; ssize_t trailing;
        do { trailing = ::read(input.value, &extra, 1); } while (trailing < 0 && errno == EINTR);
        struct stat after{};
        require(trailing == 0 && ::fstat(input.value, &after) == 0 && after.st_size == before.st_size &&
                after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
                "auxiliary source changed during copy");
    }
}
std::vector<std::size_t> labels(const Print& print, const Model& model, PlateData& plate, json& objects) {
    std::vector<std::size_t> values; std::set<std::size_t> unique, actual;
    for (const auto* object : print.objects()) for (const auto& instance : object->instances()) {
        const auto* source = instance.model_instance;
        require(source && source->use_loaded_id_for_label && source->loaded_id > 0 && source->loaded_id <= 0x00ffffff,
                "completed Print requires positive 24-bit loaded instance IDs");
        require(actual.insert(source->loaded_id).second, "completed Print has duplicate loaded instance IDs");
    }
    require(!actual.empty(), "completed Print has no labeled instances");
    for (std::size_t o = 0; o < model.objects.size(); ++o) {
        const auto* object = model.objects[o];
        for (std::size_t i = 0; i < object->instances.size(); ++i) {
            const auto* instance = object->instances[i];
            // The completed Print is authoritative. Local authoring copies may
            // have stale printable/volume-state flags; neither is membership.
            if (!actual.count(instance->loaded_id)) continue;
            require(instance->use_loaded_id_for_label && instance->loaded_id > 0 && instance->loaded_id <= 0x00ffffff,
                    "slice requires its original positive 24-bit loaded instance IDs");
            require(unique.insert(instance->loaded_id).second, "duplicate loaded instance ID");
            values.push_back(instance->loaded_id); plate.objects_and_instances.emplace_back(int(o), int(i));
            objects.push_back({{"identify_id", std::to_string(instance->loaded_id)}, {"name", object->name}, {"skipped", "false"}});
        }
    }
    require(unique == actual, "labeled model and completed Print instance IDs are not a bijection"); return values;
}
PlateBBoxData first_layer(const CompletedSlice& slice, const PlateData& plate, const std::vector<std::size_t>& model_labels) {
    auto& print = slice.print; auto& processed = slice.processed;
    // Brim.cpp establishes one union over all instances and support/brim. Its
    // aggregate box is already in plate-local coordinates. Without brim, extend
    // PrintObject::get_first_layer_bbox's single-instance recipe to every actual
    // PrintInstance. Never treat PrintObject IDs as loaded skip-object labels.
    require(print.get_plate_origin().isZero(), "nonzero plate origins need a qualified coordinate conversion");
    PlateBBoxData bounds{}; bounds.first_layer_time = processed.initial_layer_time;
    bounds.is_seq_print = print.config().print_sequence.value == PrintSequence::ByObject;
    unsigned first_material = print.tool_ordering().first_extruder();
    if (print.is_sequential_print()) {
        first_material = unsigned(-1);
        const auto& sequential = print.sequential_print_data();
        require(bool(sequential), "completed sequential slice has no object/tool ordering");
        for (auto* object : sequential->print_object_order) {
            const auto order = sequential->object_tool_ordering_map.find(object);
            require(order != sequential->object_tool_ordering_map.end(), "sequential object is missing tool ordering");
            if (order->second.first_extruder() != unsigned(-1)) { first_material = order->second.first_extruder(); break; }
        }
    }
    require(first_material != unsigned(-1) && first_material <= unsigned(std::numeric_limits<int>::max()), "completed slice has no first material");
    bounds.first_extruder = int(first_material);
    bounds.bed_type = bed_type_to_gcode_string(print.config().curr_bed_type.value);
    nonnegative(bounds.first_layer_time, "first-layer time");
    require(processed.nozzle_group_result != nullptr, "completed result has no nozzle-group topology");
    const auto first_nozzle = processed.nozzle_group_result->get_first_nozzle_for_filament(bounds.first_extruder);
    require(bool(first_nozzle), "first material has no resolved first nozzle");
    bounds.nozzle_diameter = float(string_to_double_decimal_point(first_nozzle->diameter.c_str()));
    positive(bounds.nozzle_diameter, "first-layer nozzle diameter");
    BoundingBoxf all; std::set<std::size_t> seen_labels;
    for (auto* object : print.objects()) {
        require(object && object->layer_count() > 0 && !object->instances().empty(), "printed object has no first layer or instances");
        BBoxData data{}; data.id = int(object->id().id);
        require(object->id().id <= std::size_t(std::numeric_limits<int>::max()), "first-layer PrintObject ID exceeds archive integer range");
        auto box = object->get_first_layer_bbox(data.area, data.layer_height, data.name);
        if (object->instances().size() > 1 && !object->has_brim()) {
            box = BoundingBox{};
            for (const auto& instance : object->instances()) for (auto local_box : object->get_layer(0)->lslices_bboxes) {
                const auto shift = instance.shift_without_plate_offset(); local_box.translate(shift.x(), shift.y()); box.merge(local_box);
            }
        }
        // Brim.cpp:1754 also includes first support footprints in its aggregate
        // box. Do the same when brim is disabled; model lslices alone can miss
        // support extending past the model. Area retains upstream model-section
        // semantics, while bbox covers the actual first support footprint.
        if (!object->has_brim() && !object->support_layers().empty()) {
            for (const auto& contour : object->support_layers().front()->support_fills.polygons_covered_by_spacing())
                for (const auto& instance : object->instances()) { auto shifted = contour; shifted.translate(instance.shift_without_plate_offset()); box.merge(get_extents(shifted)); }
        }
        require(box.defined, "empty first-layer object bounds");
        const auto unscaled_box = unscaled(box); all.merge(unscaled_box);
        data.bbox = {unscaled_box.min.x(), unscaled_box.min.y(), unscaled_box.max.x(), unscaled_box.max.y()};
        data.area *= float(SCALING_FACTOR * SCALING_FACTOR * object->instances().size());
        positive(data.area, "first-layer model area"); positive(data.layer_height, "first-layer height");
        for (double coordinate : data.bbox) require(std::isfinite(coordinate), "non-finite first-layer bounds");
        for (const auto& instance : object->instances()) {
            require(instance.model_instance && instance.model_instance->use_loaded_id_for_label, "PrintInstance lost loaded label semantics");
            require(seen_labels.insert(instance.model_instance->loaded_id).second, "duplicate PrintInstance label");
        }
        bounds.bbox_objs.push_back(std::move(data));
    }
    require(seen_labels == std::set<std::size_t>(model_labels.begin(), model_labels.end()), "printed instances differ from package model membership");
    // Prime tower, as Bambu's exporter adds it (BambuStudio.cpp, Plater.cpp:
    // name "wipe_tower", id = plate index + 1000, box merged into bbox_all).
    // Upstream builds the box from corners [0] and [2] only and leaves area and
    // layer_height uninitialized; here the box spans all four corners (equal
    // for the unrotated tower, still valid when rotated), the area is the
    // tower's nominal footprint and the height is the first layer's.
    if (print.has_wipe_tower()) {
        const auto corners = print.first_layer_wipe_tower_corners();
        if (!corners.empty()) {
            BoundingBox scaled_tower;
            for (const auto& corner : corners) scaled_tower.merge(corner);
            require(scaled_tower.defined, "empty prime tower first-layer bounds");
            const auto tower = unscaled(scaled_tower);
            require(plate.plate_index >= 0 && plate.plate_index <= std::numeric_limits<int>::max() - 1000, "invalid plate index for the prime tower");
            BBoxData data{};
            data.name = "wipe_tower";
            data.id = plate.plate_index + 1000;
            data.bbox = {tower.min.x(), tower.min.y(), tower.max.x(), tower.max.y()};
            for (double coordinate : data.bbox) require(std::isfinite(coordinate), "non-finite prime tower bounds");
            const auto& footprint = print.wipe_tower_data().bbx;
            data.area = float((footprint.max.x() - footprint.min.x()) * (footprint.max.y() - footprint.min.y()));
            data.layer_height = float(print.config().initial_layer_print_height.value);
            positive(data.area, "prime tower first-layer area"); positive(data.layer_height, "prime tower first-layer height");
            all.merge(tower);
            bounds.bbox_objs.push_back(std::move(data));
        }
    }
    require(all.defined && !bounds.bbox_objs.empty(), "first-layer plate bounds are empty");
    bounds.bbox_all = {all.min.x(), all.min.y(), all.max.x(), all.max.y()};
    for (const auto& material : plate.slice_filaments_info) { bounds.filament_ids.push_back(material.id); bounds.filament_colors.push_back(material.color); }
    return bounds;
}
void populate_plate(const CompletedSlice& slice, PlateData& plate) {
    const auto& config = slice.effective_config; auto& result = slice.processed;
    const auto* types_option = config.option<ConfigOptionStrings>("filament_type");
    require(types_option && !types_option->values.empty(), "missing material configuration");
    const auto count = types_option->values.size();
    const auto& ids = strings(config, "filament_ids", count); const auto& colors = strings(config, "filament_colour", count);
    const auto& types = types_option->values;
    require(result.filament_diameters.size() == count && result.filament_densities.size() == count, "processed material physical cardinality differs from effective configuration");
    const auto* mapping = config.option<ConfigOptionInts>("filament_map");
    require(mapping && mapping->values.size() == count, "effective material map is missing or incomplete");
    // Like BackgroundSlicingProcess::process_fff, the sliced plate owns the
    // completed Print's maps. Automatic authoring maps are starting seeds;
    // they must not override a verified completed route in slice metadata.
    const auto resolved_maps = slice.print.get_filament_maps();
    const auto resolved_flows = slice.print.get_filament_volume_maps();
    const auto* flows = config.option<ConfigOptionInts>("filament_volume_map");
    const auto* mode = config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    const auto* diameters = config.option<ConfigOptionFloatsNullable>("nozzle_diameter");
    require(mode && flows && flows->values.size() == count && diameters && !diameters->values.empty(), "effective routing configuration is incomplete");
    require(resolved_maps.size() == count && resolved_flows.size() == count, "completed material routing extent differs from effective configuration");
    for (std::size_t id = 0; id < count; ++id) {
        require(resolved_maps[id] >= 1 && std::size_t(resolved_maps[id]) <= diameters->values.size(), "completed material map references an unknown logical extruder");
        require(resolved_flows[id] == nvtStandard || resolved_flows[id] == nvtHighFlow || resolved_flows[id] == nvtHybrid ||
                resolved_flows[id] == nvtTPUHighFlow || resolved_flows[id] == nvtTPU285 || resolved_flows[id] == nvtE3DHighFlow, "completed material flow is unknown");
    }
    const bool automatic = is_auto_filament_map_mode(mode->value);
    if (!automatic) require(resolved_maps == mapping->values && resolved_flows == flows->values,
                            "completed manual routing differs from effective slice configuration");
    require(result.filament_maps.empty() || result.filament_maps == resolved_maps, "processed filament map differs from completed Print routing");
    plate.filament_maps = resolved_maps;
    if (automatic) {
        // This is the private export plate, never the editable authoring plate.
        // An explicit mode makes the writer retain these plate-level overrides.
        plate.config.set_key_value("filament_map_mode", mode->clone());
        plate.config.set_key_value("filament_map", new ConfigOptionInts(resolved_maps));
        plate.config.set_key_value("filament_volume_map", new ConfigOptionInts(resolved_flows));
    }
    require(result.nozzle_group_result != nullptr, "completed result is missing nozzle-group metadata");
    require(std::dynamic_pointer_cast<MultiNozzleUtils::LayeredNozzleGroupResult>(result.nozzle_group_result) != nullptr,
            "unsupported static nozzle-group result: exporter requires completed layered topology");
    require(!result.print_statistics.total_volumes_per_extruder.empty(), "completed slice contains no physical material usage");
    for (const auto& [id, volume] : result.print_statistics.total_volumes_per_extruder) {
        require(id < count, "physical material index is outside effective configuration");
        nonnegative(volume, "physical material volume"); positive(result.filament_diameters[id], "material diameter"); positive(result.filament_densities[id], "material density");
        require(!ids[id].empty() && !types[id].empty() && !colors[id].empty(), "used material is missing profile ID/type/color");
        xml_attribute(ids[id], "filament_ids"); xml_attribute(types[id], "filament_type"); xml_attribute(colors[id], "filament_colour");
        const auto nozzles = result.nozzle_group_result->get_nozzles_for_filament(int(id));
        require(!nozzles.empty(), "used material has no nozzle groups");
        for (const auto& nozzle : nozzles) {
            require(nozzle.group_id >= 0 && nozzle.extruder_id >= 0, "invalid nozzle group/extruder ID"); positive(string_to_double_decimal_point(nozzle.diameter.c_str()), "resolved nozzle diameter");
            require(result.nozzle_group_result->is_support_dynamic_nozzle_map() ||
                    (nozzle.extruder_id + 1 == resolved_maps[id] && int(nozzle.volume_type) == resolved_flows[id]),
                    "completed nozzle groups differ from completed Print material routing");
        }
    }
    for (const auto& [id, seconds] : result.print_statistics.load_time_per_filament) { require(id < count, "load-time material index is invalid"); nonnegative(seconds, "material load time"); }
    for (const auto& [id, seconds] : result.print_statistics.unload_time_per_filament) { require(id < count, "unload-time material index is invalid"); nonnegative(seconds, "material unload time"); }
    for (const auto& used : result.used_filaments) require(used.filament_id >= 0 && std::size_t(used.filament_id) < count, "used-filament index is invalid");
    for (const auto id : result.filament_change_sequence) require(id < count, "filament change sequence index is invalid");
    for (const auto& [sequence, ranges] : result.layer_filaments) {
        for (const auto id : sequence) require(id < count, "layer material sequence index is invalid");
        for (const auto& range : ranges) require(range.first >= 0 && range.second >= range.first, "invalid inclusive layer range");
    }
    require(result.limit_filament_maps.empty() || result.limit_filament_maps.size() == count, "material constraint extent differs from effective configuration");
    plate.parse_filament_info(&result); // exactly once, original result, empty plate
    auto identity_config = config; // upstream get_filament_type is non-const
    for (auto& info : plate.slice_filaments_info) {
        std::string display; info.type = identity_config.get_filament_type(display, info.id); info.filament_id = ids[info.id]; info.color = colors[info.id];
        xml_attribute(info.type, "resolved filament type"); nonnegative(info.used_m, "used material length"); nonnegative(info.used_g, "used material weight");
    }
    auto mixed = result.used_mixed_filaments;
    if (mixed.empty()) mixed = slice.print.get_slice_used_mixed_filaments();
    if (!mixed.empty()) {
        const auto& components = strings(config, "filament_mixed_components", count);
        for (const auto id : mixed) { require(id < count && !components[id].empty(), "used virtual filament has no physical component identity"); xml_attribute(components[id], "mixed material components"); plate.mixed_filaments_info.push_back({int(id + 1), types[id], colors[id], components[id]}); }
    }
    const auto seconds = result.print_statistics.modes[static_cast<std::size_t>(PrintEstimatedStatistics::ETimeMode::Normal)].time;
    nonnegative(seconds, "normal estimated time"); require(double(seconds) <= double(std::numeric_limits<int>::max()), "estimated time exceeds upstream integer range");
    nonnegative(slice.print.print_statistics().total_weight, "total print weight"); nonnegative(result.initial_layer_time, "first-layer time");
    plate.gcode_prediction = std::to_string(int(seconds)); plate.gcode_weight = fixed(slice.print.print_statistics().total_weight);
    plate.first_layer_time = std::to_string(result.initial_layer_time);
    plate.is_support_used = slice.print.is_support_used(); plate.support_material_on_wipe_tower = slice.print.support_material_on_wipe_tower();
    plate.toolpath_outside = result.toolpath_outside; plate.is_label_object_enabled = result.label_object_enabled;
    require(!plate.toolpath_outside, "processed toolpath is outside printable area");
    // libslic3r never sets toolpath_outside; export_gcode's path checks do the
    // real work (PartPlate::is_slice_result_ready_for_print). Bit 11 is a warning.
    require((result.gcode_check_result.error_code & ~(1 << 11)) == 0,
            "sliced G-code leaves the plate or a nozzle's printable range (check code " + std::to_string(result.gcode_check_result.error_code) + ")");
    require(!result.filament_printable_reuslt.has_value(), "a used filament cannot be printed on this plate's surface");
    require(!result.conflict_result || slice.conflicts_accepted, "G-code path conflicts were not confirmed by the owner");
    plate.timelapse_warning_code = result.timelapse_warning_code; plate.limit_filament_maps = result.limit_filament_maps;
    plate.layer_filaments = result.layer_filaments; plate.filament_change_sequence = result.filament_change_sequence;
    plate.nozzle_change_sequence = result.nozzle_change_sequence; plate.optimal_assignment = result.optimal_assignment; plate.pause_printing = result.pause_printing;
    for (const auto& pause : plate.pause_printing) require(pause.percent >= 0 && pause.percent <= 100 && pause.remaining_time >= 0, "invalid pause progress/time");
    for (const auto& warning : plate.warnings) { xml_attribute(warning.msg, "warning code"); xml_attribute(warning.error_code, "warning error code"); }
    plate.is_sliced_valid = true;
}
json plate_expectations(const PlateData& plate, const DynamicPrintConfig& config) {
    const auto number = std::to_string(plate.plate_index + 1);
    const bool dynamic = plate.nozzle_group_result->is_support_dynamic_nozzle_map();
    int timelapse = int(config.opt_enum<TimelapseType>("timelapse_type"));
    for (const auto& warning : plate.warnings) if (warning.msg == NOT_GENERATE_TIMELAPSE) timelapse = -1;
    auto boolean = [](bool value) { return value ? "true" : "false"; };
    json meta = {{"index", number}, {"printer_model_id", plate.printer_model_id}, {"prediction", plate.gcode_prediction}, {"weight", plate.gcode_weight},
        {"first_layer_time", plate.first_layer_time}, {"pause_count", std::to_string(plate.pause_printing.size())}, {"outside", "false"},
        {"support_used", boolean(plate.is_support_used)}, {"label_object_enabled", boolean(plate.is_label_object_enabled)},
        {"support_material_on_wipe_tower", boolean(plate.support_material_on_wipe_tower)}, {"enable_filament_dynamic_map", boolean(dynamic)},
        {"has_filament_switcher", boolean(config.has("has_filament_switcher") && config.opt_bool("has_filament_switcher"))},
        {"timelapse_type", std::to_string(timelapse)}, {"filament_maps", joined(plate.filament_maps)}};
    for (const auto* key : {"extruder_type", "nozzle_volume_type"}) { const auto* v = config.option<ConfigOptionEnumsGeneric>(key); meta[key] = v ? joined(v->values) : ""; }
    const auto* diameters = config.option<ConfigOptionFloatsNullable>("nozzle_diameter"); meta["nozzle_diameters"] = diameters ? diameters->serialize() : "";
    // Several nozzle sizes (2.9.1): the writer names the first used filament's size here
    // (bbs_3mf.cpp, _add_slice_info_config_file_to_archive).
    if (multi_nozzle_diameter_mode_enabled(config) && diameters && !plate.slice_filaments_info.empty() &&
        plate.slice_filaments_info.front().nozzle_diameter > 0.)
        meta["nozzle_diameters"] = ConfigOptionFloatsNullable(diameters->values.size(), plate.slice_filaments_info.front().nozzle_diameter).serialize();
    if (!plate.limit_filament_maps.empty()) meta["limit_filament_maps"] = joined(plate.limit_filament_maps);
    if (const auto* ams = config.option<ConfigOptionInt>("default_ams_type"); ams && ams->value >= 0) meta["default_ams_type"] = get_ams_type_name(ams->value);
    json elements = json::object();
    for (const auto* tag : {"filament", "mixed_filament", "nozzle", "ams", "warning", "pause", "layer_filament_list"}) elements[tag] = json::array();
    for (const auto& f : plate.slice_filaments_info) elements["filament"].push_back({{"id", std::to_string(f.id + 1)}, {"tray_info_idx", f.filament_id}, {"type", f.type}, {"color", f.color},
        {"used_m", fixed(f.used_m)}, {"used_g", fixed(f.used_g)}, {"group_id", joined(f.group_id, ",")}, {"nozzle_diameter", fixed(f.nozzle_diameter)}, {"volume_type", f.nozzle_volume_type},
        {"used_for_object", boolean(f.used_for_object)}, {"used_for_support", boolean(f.used_for_support)},
        // 2.9.1: false for a filament that only prints as part of a mixed colour.
        {"directly_used", boolean(f.directly_used)}, {"total_load_time", fixed(f.total_load_time)}, {"total_unload_time", fixed(f.total_unload_time)}});
    for (const auto& f : plate.mixed_filaments_info) elements["mixed_filament"].push_back({{"id", std::to_string(f.id)}, {"type", f.type}, {"color", f.color}, {"components", f.components}});
    for (const auto& n : plate.nozzle_group_result->get_used_nozzles_in_extruder()) elements["nozzle"].push_back({{"id", std::to_string(n.group_id)}, {"extruder_id", std::to_string(n.extruder_id + 1)}, {"nozzle_diameter", n.diameter}, {"volume_type", get_nozzle_volume_type_string(n.volume_type)}});
    const auto loads = get_ams_load_times(config), unloads = get_ams_unload_times(config);
    for (int type : get_ams_time_types()) { nonnegative(loads.at(type), "AMS load assumption"); nonnegative(unloads.at(type), "AMS unload assumption"); if (loads.at(type) > 0 || unloads.at(type) > 0) elements["ams"].push_back({{"ams_type", get_ams_type_name(type)}, {"load_time", fixed(loads.at(type))}, {"unload_time", fixed(unloads.at(type))}}); }
    for (const auto& w : plate.warnings) elements["warning"].push_back({{"msg", w.msg}, {"level", std::to_string(w.level)}, {"error_code", w.error_code}});
    for (std::size_t i = 0; i < plate.pause_printing.size(); ++i) { const auto& p = plate.pause_printing[i]; elements["pause"].push_back({{"index", std::to_string(i + 1)}, {"layer", std::to_string(p.layer_id)}, {"percent", std::to_string(p.percent)}, {"remaining_time", std::to_string(p.remaining_time)}}); }
    for (const auto& [sequence, ranges] : plate.layer_filaments) { std::vector<std::string> texts; for (const auto& range : ranges) texts.push_back(std::to_string(range.first) + " " + std::to_string(range.second)); elements["layer_filament_list"].push_back({{"filament_list", joined(sequence)}, {"layer_ranges", joined(texts, ",")}}); }
    auto sequence = plate.filament_change_sequence; for (auto& id : sequence) ++id;
    // bbs_3mf.cpp:9206-9244 writes an entry for every plate record; earlier
    // unsliced plates have no nozzle-group result and empty sequences.
    json sequences = json::object();
    for (int earlier = 0; earlier < plate.plate_index; ++earlier)
        sequences["plate_" + std::to_string(earlier + 1)] = {{"sequence", json::array()}, {"nozzle_sequence", json::array()}, {"optimal_assignment", json::array()}};
    sequences["plate_" + number] = {{dynamic ? "filament_sequence" : "sequence", sequence}, {"nozzle_sequence", plate.nozzle_change_sequence}, {"optimal_assignment", plate.optimal_assignment}};
    json model_routing = json::object();
    if (const auto* mode = plate.config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")) {
        model_routing["filament_map_mode"] = mode->serialize();
        if (const auto* maps = plate.config.option<ConfigOptionInts>("filament_map")) model_routing["filament_maps"] = joined(maps->values);
        if (const auto* flows = plate.config.option<ConfigOptionInts>("filament_volume_map")) model_routing["filament_volume_maps"] = joined(flows->values);
    }
    return {{"slice_metadata", meta}, {"slice_elements", elements}, {"filament_sequence", sequences}, {"model_plate_routing", model_routing}};
}
} // namespace

std::string resolve_printer_model_id(const Slic3r::VendorMap& vendors, const Slic3r::DynamicPrintConfig& effective) {
    std::set<std::string> found;
    const auto* name = effective.option<Slic3r::ConfigOptionString>("printer_model");
    require(name && !name->value.empty(), "missing effective printer_model for vendor lookup");
    for (const auto& [vendor, profile] : vendors) for (const auto& model : profile.models)
        if (model.name == name->value && !model.model_id.empty()) found.insert(model.model_id);
    require(found.size() == 1, "printer model identity is unresolved or ambiguous in the loaded catalog");
    return *found.begin();
}

Result export_completed_slice(const CompletedSlice& slice, const Request& request) {
    auto check = [&] { if (request.canceled && request.canceled()) throw CanceledException(); require(request.current_revision && request.current_revision() == request.revision, "document revision changed during export"); };
    check(); require(request.thumbnail.revision == request.revision, "thumbnail belongs to an older document revision");
    const auto& rgba = request.thumbnail.rgba;
    require(rgba.width == 512 && rgba.height == 512 && rgba.pixels.size() == 512 * 512 * 4, "real revision-bound thumbnail must be 512x512 RGBA8");
    require(!request.printer_model_id.empty(), "catalog printer model ID is required"); xml_attribute(request.printer_model_id, "printer model ID");
    require(!request.destination.empty() && request.destination.filename().string().size() > 10 && request.destination.filename().string().substr(request.destination.filename().string().size() - 10) == ".gcode.3mf", "destination must end in .gcode.3mf");
    const auto destination = fs::absolute(request.destination);
    require(fs::is_directory(destination.parent_path()) && !fs::exists(destination), "destination parent is missing or destination already exists");
    require(fs::is_regular_file(request.gcode) && !fs::is_symlink(request.gcode) && fs::file_size(request.gcode) > 0, "completed G-code is missing or empty");
    require(!slice.processed.filename.empty() && fs::equivalent(request.gcode, slice.processed.filename), "G-code path does not belong to the completed result");
    require(slice.completed_gcode_sha256.size() == 64, "completed G-code SHA256 must be captured at export_gcode completion");
    no_host_config(slice.effective_config); no_host_config(slice.authoring_plate.config);
    // Plate N keeps its number, as a desktop export of plate N does: the printer
    // is told Metadata/plate_N.gcode. Custom layer G-code and coordinates were
    // already resolved for that plate by the caller (plate-local Print).
    const int index = slice.authoring_plate.plate_index;
    require(index >= 0 && index < 36, "package plate index is outside Bambu's 36 plates");
    if (slice.project_plates) {
        const auto& plates = *slice.project_plates;
        require(std::size_t(index) < plates.size() && plates[std::size_t(index)] == &slice.authoring_plate, "package plate is not the authoring plate at its index");
        for (int earlier = 0; earlier < index; ++earlier) {
            require(plates[std::size_t(earlier)] != nullptr && plates[std::size_t(earlier)]->plate_index == earlier, "authoring plates are not in plate order");
            no_host_config(plates[std::size_t(earlier)]->config);
        }
    } else require(index == 0, "a later plate needs the project's plate list");
    const std::string stem = "Metadata/plate_" + std::to_string(index + 1);
    const auto* scripts = slice.effective_config.option<ConfigOptionStrings>("post_process"); require(!scripts || scripts->values.empty(), "external post-processing is unsupported");
    for (const auto* preset : slice.embedded_presets) { require(preset != nullptr, "missing embedded preset"); no_host_config(preset->config); }
    CNumericLocalesSetter locales;
    PlateData plate; plate.plate_index = index; plate.plate_name = slice.authoring_plate.plate_name; plate.locked = slice.authoring_plate.locked; plate.config = slice.authoring_plate.config;
    plate.printer_model_id = request.printer_model_id;
    json object_labels = json::array(); const auto loaded_labels = labels(slice.print, slice.labeled_model, plate, object_labels);
    require(loaded_labels == request.thumbnail.loaded_labels, "thumbnail loaded IDs differ from completed slice IDs");
    populate_plate(slice, plate); auto bounds = first_layer(slice, plate, loaded_labels); check();
    auto manifest = plate_expectations(plate, slice.effective_config); manifest["object_labels"] = object_labels;
    manifest["source_sha"] = source_sha; manifest["source_version"] = SLIC3R_VERSION; manifest["revision"] = request.revision;
    manifest["package_plate_index"] = index; manifest["printer_model_id"] = request.printer_model_id; bounds.to_json(manifest["first_layer"]);
    auto config = export_config_copy(slice.effective_config); manifest["config_sha256"] = hash(archive_config(config, "project_settings", SLIC3R_VERSION).dump());
    split_nozzle_stats_for_export(config); manifest["project_settings"] = archive_config(config, "project_settings", SLIC3R_VERSION);
    // Give the exporter the exact effective config. It owns its documented
    // compatibility transformation; the expected archive form above is separate.
    config = export_config_copy(slice.effective_config);
    manifest["omissions"] = {"no_light_thumbnail", "top_thumbnail", "semantic_pick_image", "desktop_skip_object_image_parity", "physical_printer_qualification"};
    if (slice.embedded_presets.empty()) manifest["omissions"].push_back("embedded_presets_unavailable");
    Stage stage(destination.parent_path()); const auto staged_gcode = stage.path / "completed.gcode";
    const auto original_hash = hash_file(request.gcode, check);
    require(original_hash == slice.completed_gcode_sha256, "G-code bytes changed after the successful slice");
    fs::copy_file(request.gcode, staged_gcode); check();
    require(hash_file(staged_gcode, check) == original_hash && hash_file(request.gcode, check) == original_hash, "G-code changed while export was admitted");
    manifest["gcode_sha256"] = original_hash;
    { std::ifstream in(staged_gcode, std::ios::binary); Digest md5(EVP_md5()); std::array<char, 65536> bytes{}; while (in) { check(); in.read(bytes.data(), bytes.size()); md5.add(bytes.data(), std::size_t(in.gcount())); } require(in.eof(), "G-code checksum read failed"); manifest["gcode_md5"] = md5.finish(true); }
    // The upstream PNG writer flips bottom-up pixels. Declare top-down at the
    // native boundary, flip once here, and verify decoded archive pixels later.
    auto thumbnail = rgba;
    for (std::size_t row = 0; row < 512; ++row) std::copy_n(rgba.pixels.begin() + row * 512 * 4, 512 * 4, thumbnail.pixels.begin() + (511 - row) * 512 * 4);
    plate.plate_thumbnail = thumbnail; plate.pattern_bbox_file = "valid_pattern_bbox"; plate.gcode_file = staged_gcode.string();
    manifest["thumbnail_rgba_sha256"] = {{stem + ".png", hash(rgba.pixels.data(), rgba.pixels.size())}};
    std::vector<unsigned char> small(128 * 128 * 4);
    for (std::size_t y = 0; y < 128; ++y) for (std::size_t x = 0; x < 128; ++x) for (std::size_t c = 0; c < 4; ++c) {
        unsigned sum = 0; for (std::size_t dy = 0; dy < 4; ++dy) for (std::size_t dx = 0; dx < 4; ++dx) sum += rgba.pixels[4 * ((4 * y + dy) * 512 + 4 * x + dx) + c]; small[4 * (y * 128 + x) + c] = static_cast<unsigned char>(sum / 16);
    }
    manifest["thumbnail_rgba_sha256"][stem + "_small.png"] = hash(small.data(), small.size());
    PlatePreviewVariants variants;
    if (request.printer_model_id == "N6") {
        variants = {upstream_preview(request.thumbnail.variants.no_light),
                    upstream_preview(request.thumbnail.variants.top),
                    upstream_preview(request.thumbnail.variants.pick)};
        record_preview(manifest, no_light_preview, request.thumbnail.variants.no_light, index + 1);
        record_preview(manifest, top_preview, request.thumbnail.variants.top, index + 1);
        record_preview(manifest, pick_preview, request.thumbnail.variants.pick, index + 1);
    }
    Model model(slice.labeled_model); const auto backup = stage.path / "model"; fs::create_directory(backup); model.set_backup_path(backup.string());
    if (!slice.auxiliary_directory.empty()) copy_auxiliaries(slice.auxiliary_directory, model.get_auxiliary_file_temp_path(), check);
    std::vector<std::unique_ptr<Preset>> preset_copies; std::vector<Preset*> presets; std::map<Preset::Type, unsigned> counters;
    manifest["embedded_presets"] = json::object();
    for (const auto* original : slice.embedded_presets) {
        std::string stem;
        switch (original->type) { case Preset::TYPE_PRINT: stem = "process"; break; case Preset::TYPE_FILAMENT: stem = "filament"; break; case Preset::TYPE_PRINTER: stem = "machine"; break; default: throw std::runtime_error("Print package: unsupported embedded preset kind"); }
        manifest["embedded_presets"]["Metadata/" + stem + "_settings_" + std::to_string(++counters[original->type]) + ".config"] = archive_config(original->config, original->name, original->version.to_string());
        preset_copies.push_back(std::make_unique<Preset>(*original)); preset_copies.back()->config = export_config_copy(original->config); presets.push_back(preset_copies.back().get());
    }
    std::optional<BBLProject> project;
    if (slice.project) { project = *slice.project; project->profiles.clear(); } // writer reads project ID/country only
    const auto staged_package = stage.path / "package.gcode.3mf"; const auto path = staged_package.string();
    StoreParams params; params.path = path.c_str(); params.model = &model; params.config = &config;
    // Earlier plates are unsliced records (name, lock, plate settings) with no
    // image or bounds, so the writer numbers this plate's files N.
    std::vector<std::unique_ptr<PlateData>> earlier_plates;
    std::vector<ThumbnailData> blank_images(static_cast<std::size_t>(index));
    std::vector<PlateBBoxData> blank_bounds(static_cast<std::size_t>(index));
    PlateDataPtrs plate_list; std::vector<ThumbnailData*> images; std::vector<PlateBBoxData*> boxes;
    VendorPreviewSlots preview_slots;
    for (int earlier = 0; earlier < index; ++earlier) {
        const auto& source = *(*slice.project_plates)[std::size_t(earlier)];
        auto record = std::make_unique<PlateData>();
        record->plate_index = earlier; record->plate_name = source.plate_name; record->locked = source.locked; record->config = source.config;
        preview_slots.append(*record);
        plate_list.push_back(record.get()); earlier_plates.push_back(std::move(record));
        images.push_back(&blank_images[std::size_t(earlier)]); boxes.push_back(&blank_bounds[std::size_t(earlier)]);
    }
    plate_list.push_back(&plate); images.push_back(&thumbnail); boxes.push_back(&bounds);
    preview_slots.append(plate, &variants);
    params.plate_data_list = plate_list; params.export_plate_idx = index; params.project_presets = presets;
    params.thumbnail_data = images; params.id_bboxes = boxes; params.project = project ? &*project : nullptr;
    preview_slots.apply(params);
    params.strategy = SaveStrategy::Silence | SaveStrategy::SplitModel | SaveStrategy::WithGcode | SaveStrategy::SkipModel | SaveStrategy::UseLoadedId | SaveStrategy::Zip64;
    params.proFn = [&](int phase, int current, int total, bool& cancel) { if (request.canceled && request.canceled()) cancel = true; if (request.current_revision() != request.revision) cancel = true; if (request.progress) try { request.progress(phase, current, total, cancel); } catch (...) { cancel = true; } };
    check(); const bool stored = store_bbs_3mf(params); check(); require(stored, "upstream archive writer failed");
    if (plate.support_material_on_wipe_tower) reconcile_package_metadata(staged_package, {plate.plate_index + 1}, {}, check);
    auto receipt = verify_archive(staged_package, manifest, check); check();
    // Atomic no-overwrite publication on the same filesystem. A hard link avoids
    // POSIX rename's overwrite race; the staging link is removed by Stage RAII.
    receipt["path"] = destination.string(); receipt["revision"] = request.revision; receipt["physical_print_qualified"] = false;
    // The printer's project_file param must name this exact member.
    receipt["plate_index"] = index; receipt["plate_number"] = index + 1; receipt["gcode_member"] = stem + ".gcode";
    // Snapshot before Print/processed destruction; only owned value data leaves
    // this scope. The caller rebinds gcode_file after its slice transaction.
    if (request.capture) {
        // Keep the owned pixels. These vendor writer markers are not paths
        // to retained assets and must not reach the retained file-path guard.
        plate.no_light_thumbnail_file.clear();
        plate.top_file.clear();
        plate.pick_file.clear();
        *request.capture = CapturedPlate{plate, bounds, manifest, std::move(variants)};
    }
    Result result{destination, std::move(receipt), std::move(manifest)};
    check(); fs::create_hard_link(staged_package, destination);
    return result;
}

Result export_retained_slice(const CapturedPlate& capture, const DynamicPrintConfig& effective_config,
                             const PlateData& authoring_plate, const std::vector<Preset*>& originals,
                             const BBLProject* source_project, const fs::path& auxiliaries,
                             const PlateDataPtrs* project_plates, const fs::path& requested_destination,
                             std::uint64_t revision, const std::function<std::uint64_t()>& current_revision,
                             const std::function<bool()>& canceled, Export3mfProgressFn progress) {
    auto check = [&] { if (canceled && canceled()) throw CanceledException(); require(current_revision && current_revision() == revision, "document revision changed during retained export"); };
    check();
    const auto destination = fs::absolute(requested_destination);
    const auto filename = destination.filename().string();
    require(!requested_destination.empty() && filename.size() > 10 && filename.substr(filename.size() - 10) == ".gcode.3mf" &&
            fs::is_directory(destination.parent_path()) && !fs::exists(destination), "retained destination must be a new .gcode.3mf");
    const auto& source = capture.manifest;
    require(source.is_object() && source.at("source_sha") == source_sha && source.at("source_version") == SLIC3R_VERSION &&
            source.value("artifact_kind", "").empty(), "retained snapshot has an unsupported source or kind");
    require(source.at("revision").is_number_integer() && source.at("revision") >= 0 &&
            source.at("revision").get<std::uint64_t>() <= revision, "retained snapshot has an invalid or future revision");
    const int index = authoring_plate.plate_index;
    require(index >= 0 && index < 36 && capture.plate.plate_index == index && source.at("package_plate_index") == index,
            "retained snapshot belongs to another plate");
    require(capture.plate.is_sliced_valid && !capture.plate.toolpath_outside && capture.plate.nozzle_group_result.has_value(),
            "retained snapshot is not a completed supported slice");
    require(!capture.plate.printer_model_id.empty() && source.at("printer_model_id") == capture.plate.printer_model_id,
            "retained snapshot printer identity changed");
    no_host_config(effective_config); no_host_config(authoring_plate.config); no_host_config(capture.plate.config);
    const auto* scripts = effective_config.option<ConfigOptionStrings>("post_process");
    require(!scripts || scripts->values.empty(), "external post-processing is unsupported");
    if (project_plates) {
        require(std::size_t(index) < project_plates->size() && (*project_plates)[std::size_t(index)] == &authoring_plate,
                "retained package plate is not the authoring plate at its index");
        for (int earlier = 0; earlier < index; ++earlier) {
            const auto* record = (*project_plates)[std::size_t(earlier)];
            require(record && record->plate_index == earlier, "authoring plates are not in plate order");
            no_host_config(record->config);
        }
    } else require(index == 0, "a later retained plate needs the project's plate list");
    CNumericLocalesSetter locales;
    auto config = export_config_copy(effective_config);
    require(hash(archive_config(config, "project_settings", SLIC3R_VERSION).dump()) == source.at("config_sha256"),
            "retained effective slice configuration changed");
    split_nozzle_stats_for_export(config);
    require(archive_config(config, "project_settings", SLIC3R_VERSION) == source.at("project_settings"),
            "retained archive configuration changed");
    config = export_config_copy(effective_config);
    // The captured automatic route is completed output, not the original seed.
    // Reapply only its three routing fields after adopting current plate metadata.
    PlateData plate = capture.plate;
    plate.plate_name = authoring_plate.plate_name; plate.locked = authoring_plate.locked;
    plate.config = authoring_plate.config;
    const auto* mode = effective_config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
    if (mode && is_auto_filament_map_mode(mode->value)) {
        for (const auto* key : {"filament_map_mode", "filament_map", "filament_volume_map"}) {
            const auto* option = capture.plate.config.option(key); require(option != nullptr, "retained automatic route is incomplete");
            plate.config.set_key_value(key, option->clone());
        }
    }
    const auto facts = plate_expectations(plate, effective_config);
    for (auto it = facts.begin(); it != facts.end(); ++it)
        require(source.at(it.key()) == it.value(), "retained completed metadata changed: " + it.key());
    json original_bounds; capture.bounds.to_json(original_bounds);
    require(original_bounds == source.at("first_layer"), "retained first-layer bounds changed");
    const auto& thumbnail = plate.plate_thumbnail;
    require(thumbnail.width == 512 && thumbnail.height == 512 && thumbnail.pixels.size() == 512 * 512 * 4,
            "retained thumbnail must be 512x512 RGBA8");
    require(plate.thumbnail_file.empty() && plate.no_light_thumbnail_file.empty() && plate.top_file.empty() && plate.pick_file.empty(),
            "retained snapshot contains unsupported external images");
    const std::string stem = "Metadata/plate_" + std::to_string(index + 1);
    auto manifest = source; manifest["revision"] = revision;
    Stage stage(destination.parent_path());
    const fs::path input(capture.plate.gcode_file), copied = stage.path / "retained.gcode";
    require(source.at("gcode_sha256").is_string() && source.at("gcode_sha256").get<std::string>().size() == 64 &&
            fs::is_regular_file(input) && !fs::is_symlink(input) && fs::file_size(input) > 0 &&
            hash_file(input, check) == source.at("gcode_sha256"), "retained G-code changed or is missing");
    fs::copy_file(input, copied); check();
    require(hash_file(copied, check) == source.at("gcode_sha256") && hash_file(input, check) == source.at("gcode_sha256"),
            "retained G-code changed during export");
    plate.gcode_file = copied.string(); plate.pattern_bbox_file = "valid_pattern_bbox";
    // SkipModel needs only names and instance labels. Never copy model geometry.
    Model model; const auto backup = stage.path / "model"; fs::create_directory(backup); model.set_backup_path(backup.string());
    if (!auxiliaries.empty()) copy_auxiliaries(auxiliaries, model.get_auxiliary_file_temp_path(), check);
    plate.objects_and_instances.clear(); std::set<std::size_t> labels;
    require(source.at("object_labels").is_array(), "retained object labels are malformed");
    for (const auto& label : source.at("object_labels")) {
        const auto text = label.at("identify_id").get<std::string>();
        std::size_t consumed = 0; const auto id = std::stoull(text, &consumed);
        require(consumed == text.size() && std::to_string(id) == text && id > 0 && id <= 0xFFFFFF && labels.insert(id).second &&
                label.at("skipped") == "false", "invalid retained object label");
        const int object_index = int(model.objects.size()); auto* object = model.add_object(); object->name = label.at("name").get<std::string>();
        auto* instance = object->add_instance(); instance->loaded_id = id; instance->use_loaded_id_for_label = true; instance->printable = true;
        plate.objects_and_instances.emplace_back(object_index, 0);
    }
    require(!labels.empty(), "retained plate has no object labels");
    std::vector<std::unique_ptr<Preset>> preset_copies; std::vector<Preset*> presets; std::map<Preset::Type, unsigned> counters;
    manifest["embedded_presets"] = json::object();
    for (const auto* original : originals) {
        require(original != nullptr, "missing embedded preset"); no_host_config(original->config); std::string prefix;
        switch (original->type) { case Preset::TYPE_PRINT: prefix = "process"; break; case Preset::TYPE_FILAMENT: prefix = "filament"; break; case Preset::TYPE_PRINTER: prefix = "machine"; break; default: throw std::runtime_error("Print package: unsupported embedded preset kind"); }
        manifest["embedded_presets"]["Metadata/" + prefix + "_settings_" + std::to_string(++counters[original->type]) + ".config"] = archive_config(original->config, original->name, original->version.to_string());
        preset_copies.push_back(std::make_unique<Preset>(*original)); preset_copies.back()->config = export_config_copy(original->config); presets.push_back(preset_copies.back().get());
    }
    // Presets are captured slice dependencies, even when a caller has admitted
    // metadata-only document edits. A mismatched set must be sliced again.
    require(manifest.at("embedded_presets") == source.at("embedded_presets"), "retained embedded presets changed");
    std::optional<BBLProject> project; if (source_project) { project = *source_project; project->profiles.clear(); }
    std::vector<PlateData> earlier_plates(static_cast<std::size_t>(index));
    std::vector<ThumbnailData> blank_images(static_cast<std::size_t>(index));
    std::vector<PlateBBoxData> blank_bounds(static_cast<std::size_t>(index));
    PlateDataPtrs plate_list; std::vector<ThumbnailData*> images; std::vector<PlateBBoxData*> boxes;
    auto bounds = capture.bounds; auto image = thumbnail;
    auto variants = capture.variants;
    VendorPreviewSlots preview_slots;
    manifest["model_plate_records"] = json::array();
    auto metadata = [](const PlateData& record, bool sliced) {
        const auto number = std::to_string(record.plate_index + 1), part = "Metadata/plate_" + number;
        json out = {{"plater_id", number}, {"plater_name", record.plate_name}, {"locked", record.locked ? "true" : "false"},
                    {"gcode_file", sliced ? part + ".gcode" : ""}};
        if (sliced) { out["thumbnail_file"] = part + ".png"; out["pattern_bbox_file"] = part + ".json"; }
        record_preview_metadata(out, record);
        auto bound = export_config_copy(record.config);
        for (const auto* key : {"curr_bed_type", "print_sequence", "filament_map_mode"})
            if (const auto* option = bound.option(key)) out[std::string(key) == "curr_bed_type" ? "bed_type" : key] = option->serialize();
        for (const auto* key : {"first_layer_print_sequence", "other_layers_print_sequence"})
            if (const auto* option = bound.option<ConfigOptionInts>(key)) out[key] = joined(option->values);
        if (const auto* option = bound.option<ConfigOptionInt>("other_layers_print_sequence_nums")) out["other_layers_print_sequence_nums"] = std::to_string(option->value);
        if (const auto* option = bound.option<ConfigOptionBool>("spiral_mode")) out["spiral_mode"] = option->value ? "true" : "false";
        if (bound.has("filament_map_mode")) {
            if (const auto* option = bound.option<ConfigOptionInts>("filament_map")) out["filament_maps"] = joined(option->values);
            if (const auto* option = bound.option<ConfigOptionInts>("filament_volume_map")) out["filament_volume_maps"] = joined(option->values);
        }
        return out;
    };
    for (int earlier = 0; earlier < index; ++earlier) {
        const auto& author = *(*project_plates)[std::size_t(earlier)]; auto& record = earlier_plates[std::size_t(earlier)];
        record.plate_index = earlier; record.plate_name = author.plate_name; record.locked = author.locked; record.config = author.config;
        preview_slots.append(record);
        plate_list.push_back(&record); images.push_back(&blank_images[std::size_t(earlier)]); boxes.push_back(&blank_bounds[std::size_t(earlier)]);
        manifest["model_plate_records"].push_back(metadata(record, false));
    }
    plate_list.push_back(&plate); images.push_back(&image); boxes.push_back(&bounds);
    preview_slots.append(plate, &variants);
    manifest["model_plate_records"].push_back(metadata(plate, true));
    const auto staged = stage.path / "retained.gcode.3mf"; const auto path = staged.string();
    StoreParams params; params.path = path.c_str(); params.model = &model; params.config = &config;
    params.plate_data_list = plate_list; params.export_plate_idx = index; params.project_presets = presets;
    params.thumbnail_data = images; params.id_bboxes = boxes; params.project = project ? &*project : nullptr;
    preview_slots.apply(params);
    params.strategy = SaveStrategy::Silence | SaveStrategy::SplitModel | SaveStrategy::WithGcode | SaveStrategy::SkipModel | SaveStrategy::UseLoadedId | SaveStrategy::Zip64;
    params.proFn = [&](int phase, int current, int total, bool& cancel) {
        if ((canceled && canceled()) || current_revision() != revision) cancel = true;
        if (progress) try { progress(phase, current, total, cancel); } catch (...) { cancel = true; }
    };
    check(); const bool stored = store_bbs_3mf(params); check(); require(stored, "upstream retained writer failed");
    if (plate.support_material_on_wipe_tower) reconcile_package_metadata(staged, {plate.plate_index + 1}, {}, check);
    auto receipt = verify_archive(staged, manifest, check); check();
    // Recheck the original after writer/verifier callbacks before publication.
    require(hash_file(input, check) == source.at("gcode_sha256"), "retained G-code changed before publication");
    receipt["path"] = destination.string(); receipt["revision"] = revision; receipt["physical_print_qualified"] = false;
    receipt["plate_index"] = index; receipt["plate_number"] = index + 1; receipt["gcode_member"] = stem + ".gcode";
    Result result{destination, std::move(receipt), std::move(manifest)};
    check(); fs::create_hard_link(staged, destination); return result;
}

Result export_plate_collection(std::vector<CapturedPlate>& captures, const DynamicPrintConfig& authoring_config,
                               const std::vector<Preset*>& originals, const BBLProject* source_project,
                               const fs::path& auxiliaries, const fs::path& requested_destination, std::uint64_t revision,
                               const std::function<std::uint64_t()>& current_revision,
                               const std::function<bool()>& canceled, Export3mfProgressFn progress) {
    auto check = [&] { if (canceled && canceled()) throw CanceledException(); require(current_revision && current_revision() == revision, "document revision changed during collection export"); };
    check(); require(!captures.empty() && captures.size() <= 36, "collection needs 1 to 36 ordered plates");
    const auto destination = fs::absolute(requested_destination);
    const auto filename = destination.filename().string();
    require(filename.size() > 10 && filename.substr(filename.size() - 10) == ".gcode.3mf" &&
            fs::is_directory(destination.parent_path()) && !fs::exists(destination), "collection destination must be a new .gcode.3mf");
    no_host_config(authoring_config); CNumericLocalesSetter locales; Stage stage(destination.parent_path());
    auto config = export_config_copy(authoring_config);
    json manifest = {{"artifact_kind", "sliced_plate_collection"}, {"source_sha", source_sha}, {"source_version", SLIC3R_VERSION},
                     {"revision", revision}, {"plates", json::array()}, {"filament_sequence", json::object()}, {"embedded_presets", json::object()},
                     {"config_sha256", hash(archive_config(config, "project_settings", SLIC3R_VERSION).dump())},
                     {"omissions", {"no_light_thumbnail", "top_thumbnail", "semantic_pick_image", "desktop_skip_object_image_parity", "physical_printer_qualification"}}};
    split_nozzle_stats_for_export(config); manifest["project_settings"] = archive_config(config, "project_settings", SLIC3R_VERSION);
    config = export_config_copy(authoring_config);
    // SkipModel still reads names/loaded IDs for slice_info. A small label model
    // keeps those exact per-plate identities without retaining geometry or Print.
    Model model; const auto backup = stage.path / "model"; fs::create_directory(backup); model.set_backup_path(backup.string());
    std::set<std::string> invalid_covers;
    manifest["authored_covers"] = json::object();
    if (!auxiliaries.empty()) {
        const fs::path copied = model.get_auxiliary_file_temp_path();
        copy_auxiliaries(auxiliaries, copied, check);
        for (const auto& cover : cover_relationships) {
            check();
            const auto path = copied / fs::path(cover.authored).lexically_relative("Auxiliaries");
            if (!fs::is_regular_file(path)) continue;
            const auto size = fs::file_size(path);
            require(size <= 32 * 1024 * 1024, "authored cover exceeds the image member limit");
            std::ifstream stream(path, std::ios::binary);
            std::string bytes(size, '\0');
            require(bool(stream.read(bytes.data(), bytes.size())), "cannot read staged authored cover");
            if (valid_authored_cover(bytes)) manifest["authored_covers"][cover.authored] = hash(bytes);
            else invalid_covers.insert(cover.authored);
        }
    }
    std::vector<PlateData> records; records.reserve(captures.size());
    std::vector<PlateBBoxData> bounds; bounds.reserve(captures.size());
    std::vector<ThumbnailData> images; images.reserve(captures.size());
    VendorPreviewSlots preview_slots;
    bool all_no_light = true, all_top = true, all_pick = true;
    std::size_t completed = 0;
    for (std::size_t i = 0; i < captures.size(); ++i) {
        check(); auto& capture = captures[i];
        require(capture.plate.plate_index == int(i), "collection plate indices must be contiguous, including empty plates");
        no_host_config(capture.plate.config);
        records.push_back(capture.plate); auto& plate = records.back(); plate.objects_and_instances.clear();
        bounds.push_back(capture.bounds);
        const auto number = std::to_string(i + 1), stem = "Metadata/plate_" + number;
        json entry = {{"plate_index", i}, {"sliced", plate.is_sliced_valid}};
        if (plate.is_sliced_valid) {
            ++completed; entry = capture.manifest; entry["plate_index"] = i; entry["sliced"] = true;
            require(entry.at("revision") == revision && entry.at("source_sha") == source_sha && entry.at("package_plate_index") == i,
                    "completed plate snapshot belongs to another revision/source/index");
            const fs::path input(plate.gcode_file), copied = stage.path / ("plate_" + number + ".gcode");
            require(fs::is_regular_file(input) && !fs::is_symlink(input) && hash_file(input, check) == entry.at("gcode_sha256"), "completed plate G-code changed");
            fs::copy_file(input, copied); check();
            require(hash_file(copied, check) == entry.at("gcode_sha256") && hash_file(input, check) == entry.at("gcode_sha256"), "plate G-code changed during collection copy");
            plate.gcode_file = copied.string();
            std::set<std::size_t> unique;
            for (const auto& label : entry.at("object_labels")) {
                const auto id = std::stoull(label.at("identify_id").get<std::string>());
                require(id > 0 && id <= 0xFFFFFF && unique.insert(id).second && label.at("skipped") == "false", "invalid completed plate object label");
                const int object_index = int(model.objects.size()); auto* object = model.add_object(); object->name = label.at("name").get<std::string>();
                auto* instance = object->add_instance(); instance->loaded_id = id; instance->use_loaded_id_for_label = true; instance->printable = true;
                plate.objects_and_instances.emplace_back(object_index, 0);
            }
            require(!unique.empty(), "completed plate has no object labels");
            images.push_back(plate.plate_thumbnail);
            preview_slots.append(plate, &capture.variants);
            all_no_light &= capture.variants.no_light.is_valid();
            all_top &= capture.variants.top.is_valid();
            all_pick &= capture.variants.pick.is_valid();
            manifest["filament_sequence"]["plate_" + number] = entry.at("filament_sequence").at("plate_" + number);
        } else {
            require(capture.manifest.is_null() && plate.gcode_file.empty(), "unsliced plate carries a completed artifact");
            // An empty first plate still needs a valid archive cover. A blank
            // image represents that actual empty plate; never borrow another's.
            ThumbnailData blank; blank.set(512, 512); std::fill(blank.pixels.begin(), blank.pixels.end(), 0);
            images.push_back(blank); plate.plate_thumbnail = blank;
            preview_slots.append(plate);
            std::vector<unsigned char> small(128 * 128 * 4, 0);
            entry["thumbnail_rgba_sha256"] = {{stem + ".png", hash(blank.pixels.data(), blank.pixels.size())},
                                               {stem + "_small.png", hash(small.data(), small.size())}};
            manifest["filament_sequence"]["plate_" + number] = {{"sequence", json::array()}, {"nozzle_sequence", json::array()}, {"optimal_assignment", json::array()}};
        }
        // Explicitly mirror only the pinned writer's model-settings schema.
        // The independent reader compares the entire plate record, so a lost
        // bed/sequence/lock/name/routing option cannot pass on G-code alone.
        json record = {{"plater_id", number}, {"plater_name", plate.plate_name}, {"locked", plate.locked ? "true" : "false"},
                       {"gcode_file", plate.is_sliced_valid ? stem + ".gcode" : ""}, {"thumbnail_file", stem + ".png"}};
        if (plate.is_sliced_valid) record["pattern_bbox_file"] = stem + ".json";
        record_preview_metadata(record, plate);
        for (const auto* key : {"curr_bed_type", "print_sequence", "filament_map_mode"})
            if (const auto* option = plate.config.option(key)) record[std::string(key) == "curr_bed_type" ? "bed_type" : key] = option->serialize();
        for (const auto* key : {"first_layer_print_sequence", "other_layers_print_sequence"})
            if (const auto* option = plate.config.option<ConfigOptionInts>(key)) record[key] = joined(option->values);
        if (const auto* option = plate.config.option<ConfigOptionInt>("other_layers_print_sequence_nums")) record["other_layers_print_sequence_nums"] = std::to_string(option->value);
        if (const auto* option = plate.config.option<ConfigOptionBool>("spiral_mode")) record["spiral_mode"] = option->value ? "true" : "false";
        if (plate.config.has("filament_map_mode")) {
            if (const auto* option = plate.config.option<ConfigOptionInts>("filament_map")) record["filament_maps"] = joined(option->values);
            if (const auto* option = plate.config.option<ConfigOptionInts>("filament_volume_map")) record["filament_volume_maps"] = joined(option->values);
        }
        entry["model_metadata"] = std::move(record); manifest["plates"].push_back(std::move(entry));
    }
    require(completed > 0, "collection has no printable plates");
    if (all_no_light) remove_omission(manifest, no_light_preview);
    if (all_top) remove_omission(manifest, top_preview);
    if (all_pick) remove_omission(manifest, pick_preview);
    std::vector<std::unique_ptr<Preset>> preset_copies; std::vector<Preset*> presets; std::map<Preset::Type, unsigned> counters;
    for (const auto* original : originals) {
        require(original != nullptr, "missing embedded preset"); no_host_config(original->config); std::string prefix;
        switch (original->type) { case Preset::TYPE_PRINT: prefix = "process"; break; case Preset::TYPE_FILAMENT: prefix = "filament"; break; case Preset::TYPE_PRINTER: prefix = "machine"; break; default: throw std::runtime_error("Print package: unsupported embedded preset kind"); }
        manifest["embedded_presets"]["Metadata/" + prefix + "_settings_" + std::to_string(++counters[original->type]) + ".config"] = archive_config(original->config, original->name, original->version.to_string());
        preset_copies.push_back(std::make_unique<Preset>(*original)); preset_copies.back()->config = export_config_copy(original->config); presets.push_back(preset_copies.back().get());
    }
    if (presets.empty()) manifest["omissions"].push_back("embedded_presets_unavailable");
    std::optional<BBLProject> project; if (source_project) { project = *source_project; project->profiles.clear(); }
    PlateDataPtrs plate_list; std::vector<ThumbnailData*> thumbnails; std::vector<PlateBBoxData*> boxes;
    for (std::size_t i = 0; i < records.size(); ++i) { plate_list.push_back(&records[i]); thumbnails.push_back(&images[i]); boxes.push_back(&bounds[i]); }
    const auto staged = stage.path / "all-plates.gcode.3mf"; const auto path = staged.string();
    StoreParams params; params.path = path.c_str(); params.model = &model; params.config = &config;
    params.plate_data_list = plate_list; params.export_plate_idx = -1; params.thumbnail_data = thumbnails; params.id_bboxes = boxes;
    preview_slots.apply(params);
    params.project_presets = presets; params.project = project ? &*project : nullptr;
    params.strategy = SaveStrategy::Silence | SaveStrategy::SplitModel | SaveStrategy::WithGcode | SaveStrategy::SkipModel | SaveStrategy::UseLoadedId | SaveStrategy::Zip64;
    params.proFn = [&](int phase, int current, int total, bool& cancel) {
        if ((canceled && canceled()) || current_revision() != revision) cancel = true;
        if (progress) try { progress(phase, current, total, cancel); } catch (...) { cancel = true; }
    };
    check(); const bool stored = store_bbs_3mf(params); check(); require(stored, "upstream collection writer failed");
    std::set<int> wipe_tower_support;
    for (const auto& record : records)
        if (record.is_sliced_valid && record.support_material_on_wipe_tower) wipe_tower_support.insert(record.plate_index + 1);
    reconcile_package_metadata(staged, wipe_tower_support, invalid_covers, check);
    auto receipt = verify_archive(staged, manifest, check); check(); receipt["path"] = destination.string(); receipt["revision"] = revision;
    Result result{destination, std::move(receipt), std::move(manifest)};
    check(); fs::create_hard_link(staged, destination); return result;
}
} // namespace Studio::PrintPackage
