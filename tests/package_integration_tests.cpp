#include "DocumentSession.hpp"
#include "Engine.hpp"
#include "ProfileCatalog.hpp"
#include "PackageInternal.hpp"
#include "PrintPackage.hpp"
#include "ThumbnailRenderer.hpp"
#include <libslic3r/PrintBase.hpp>
#include <libslic3r/Format/STL.hpp>
#include <libslic3r/Format/bbs_3mf.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <boost/property_tree/xml_parser.hpp>
#include <png.h>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <sstream>
#include <set>
#include <tuple>
#include <iterator>

using namespace Slic3r;
using json = nlohmann::json;
namespace f = std::filesystem;
void require(bool ok, const std::string& why) { if (!ok) throw std::runtime_error(why); }
void write(const f::path& p, const std::string& text) { std::ofstream out(p); out << text; require(bool(out), "write failed: " + p.filename().string()); }
void no_staging(const f::path& parent) { for (const auto& p : f::directory_iterator(parent)) require(p.path().filename().string().rfind(".studio-slice-", 0) != 0, "owned slice staging remained"); }
const std::string auxiliary_payload = "Preserved actual project auxiliary payload";
std::string archive_member(const f::path& package, const std::string& member, std::size_t maximum = 1024 * 1024) {
    mz_zip_archive zip{}; require(open_zip_reader(&zip, package.string()), "cannot independently open package ZIP");
    struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&zip};
    const int index = mz_zip_reader_locate_file(&zip, member.c_str(), nullptr, 0);
    mz_zip_archive_file_stat info{};
    require(index >= 0 && mz_zip_reader_file_stat(&zip, mz_uint(index), &info) && info.m_uncomp_size <= maximum,
            "expected auxiliary archive member missing or excessive");
    std::string bytes(std::size_t(info.m_uncomp_size), '\0');
    require(mz_zip_reader_extract_to_mem(&zip, mz_uint(index), bytes.data(), bytes.size(), 0), "auxiliary member extraction/CRC failed");
    return bytes;
}

// Read the actual ZIP XML independently of the pre-export manifest.
std::string xml_metadata(const std::string& bytes, const std::string& key) {
    boost::property_tree::ptree tree; std::istringstream input(bytes);
    boost::property_tree::read_xml(input, tree);
    std::vector<std::string> values;
    std::function<void(const boost::property_tree::ptree&)> visit = [&](const auto& parent) {
        for (const auto& child : parent) {
            if (child.first == "metadata" && child.second.template get<std::string>("<xmlattr>.key", "") == key)
                values.push_back(child.second.template get<std::string>("<xmlattr>.value", ""));
            visit(child.second);
        }
    };
    visit(tree); require(values.size() == 1, "Missing or duplicate XML metadata: " + key); return values.front();
}

void make_project(const f::path& path, DynamicPrintConfig& config, bool mixed, const f::path& auxiliary = {}) {
    Model model;
    PlateData plate; plate.plate_index = 0; plate.plate_name = "Integration plate";
    for (int index = 0; index < (mixed ? 2 : 1); ++index) {
        auto* object = model.add_object(); object->name = index ? "Second material" : "Main part";
        object->add_volume(make_cube(10, 10, 3)); object->config.set_key_value("extruder", new ConfigOptionInt(index + 1));
        auto* instance = object->add_instance(); instance->set_offset(Vec3d(100 + 40 * index, 120, 0));
        plate.objects_and_instances.emplace_back(index, 0);
    }
    if (!auxiliary.empty()) {
        f::create_directories(auxiliary / "Auxiliaries");
        model.set_backup_path(auxiliary.string());
        write(auxiliary / "Auxiliaries" / "project-note.txt", auxiliary_payload);
    }
    const auto name = path.string(); StoreParams parameters; parameters.path = name.c_str(); parameters.model = &model;
    parameters.config = &config; parameters.plate_data_list = {&plate}; parameters.strategy = SaveStrategy::Silence | SaveStrategy::Zip64;
    require(store_bbs_3mf(parameters), "cannot create actual source-backed 3MF fixture");
}


std::vector<json> independent_plate_records(const std::string& bytes) {
    boost::property_tree::ptree tree; std::istringstream input(bytes); boost::property_tree::read_xml(input, tree);
    std::vector<json> result;
    for (const auto& child : tree.get_child("config")) if (child.first == "plate") {
        json record = json::object();
        for (const auto& value : child.second) if (value.first == "metadata") {
            const auto key = value.second.get<std::string>("<xmlattr>.key");
            require(!record.contains(key), "duplicate independent plate metadata");
            record[key] = value.second.get<std::string>("<xmlattr>.value");
        }
        result.push_back(std::move(record));
    }
    return result;
}
void replace_archive_member(const f::path& source, const f::path& destination, const std::string& member, const std::string& replacement) {
    mz_zip_archive input{}, output{}; require(open_zip_reader(&input, source.string()), "tamper fixture reader failed");
    struct Close { mz_zip_archive* zip; ~Close() { close_zip_reader(zip); } } close{&input};
    require(mz_zip_writer_init_file_v2(&output, destination.c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64), "tamper fixture writer failed");
    struct End { mz_zip_archive& zip; ~End() { mz_zip_writer_end(&zip); } } finish{output};
    bool found = false;
    for (mz_uint i = 0; i < mz_zip_reader_get_num_files(&input); ++i) {
        mz_zip_archive_file_stat stat{}; require(mz_zip_reader_file_stat(&input, i, &stat), "tamper fixture stat failed");
        if (member == stat.m_filename) {
            found = true; require(mz_zip_writer_add_mem(&output, member.c_str(), replacement.data(), replacement.size(), MZ_DEFAULT_COMPRESSION), "tamper member write failed");
        } else require(mz_zip_writer_add_from_zip_reader(&output, &input, i), "tamper fixture member copy failed");
    }
    require(found && mz_zip_writer_finalize_archive(&output), "tamper fixture incomplete");
}

void verify_x2d_usb_previews(const f::path& resources, const f::path& output, const f::path& cube,
                            Studio::ProfileCatalog& catalog, const std::function<void(const std::string&)>& pass) {
    auto profile = catalog.compose({{"printer", "Bambu Lab X2D 0.4 nozzle"}, {"process", "0.20mm Standard @BBL X2D"},
        {"filaments", {"Bambu PLA Basic @BBL X2D 0.4 nozzle", "Bambu PLA Basic @BBL X2D 0.4 nozzle"}},
        {"filament_map_mode", "Manual"}, {"filament_map", {1, 1}}, {"filament_volume_map", {0, 0}}});
    profile.config.set_key_value("filament_colour", new ConfigOptionStrings({"#F02020", "#2060F0"}));
    profile.config.set_key_value("enable_prime_tower", new ConfigOptionBool(false));
    const auto source = output / "x2d-preview-source.3mf";
    make_project(source, profile.config, true);
    Studio::DocumentSession document;
    document.configure_paths(resources.string(), (output / "x2d-preview-work").string());
    document.import_file(source.string());
    document.apply_active_plate_routing(profile.config, document.revision());

    auto verify_members = [](const Studio::DocumentSliceResult& result, int number) {
        require(result.success && !result.package_path.empty(), result.error);
        const auto records = independent_plate_records(archive_member(result.package_path, "Metadata/model_settings.config"));
        const auto& record = records.at(std::size_t(number - 1));
        const auto suffix = std::to_string(number) + ".png";
        const std::string no_light = "Metadata/plate_no_light_" + suffix;
        const std::string top = "Metadata/top_" + suffix, pick = "Metadata/pick_" + suffix;
        require(record.at("thumbnail_no_light_file") == no_light && record.at("top_file") == top && record.at("pick_file") == pick,
                "X2D plate preview references do not match the exported plate");
        const auto receipt = json::parse(result.package_receipt_json);
        for (const auto& member : {no_light, top, pick}) {
            const auto& required_members = receipt.at("required_members");
            require(std::find(required_members.begin(), required_members.end(), member) != required_members.end(),
                    "X2D receipt did not verify the preview member: " + member);
        }
        return std::array<std::string, 3>{archive_member(result.package_path, no_light),
                                          archive_member(result.package_path, top),
                                          archive_member(result.package_path, pick)};
    };
    auto decode = [](const std::string& png) {
        png_image image{};
        image.version = PNG_IMAGE_VERSION;
        struct Cleanup { png_image& image; ~Cleanup() { png_image_free(&image); } } cleanup{image};
        require(png_image_begin_read_from_memory(&image, png.data(), png.size()) && image.width == 512 && image.height == 512,
                "X2D preview is not a 512x512 PNG");
        image.format = PNG_FORMAT_RGBA;
        std::vector<unsigned char> pixels(PNG_IMAGE_SIZE(image));
        require(png_image_finish_read(&image, nullptr, pixels.data(), 0, nullptr), "X2D preview could not be decoded");
        return pixels;
    };

    document.prepare_operation();
    const auto sliced = document.slice((output / "x2d-preview-fresh").string(), 2, {}, 150000,
                                       Studio::DocumentPackageRequest{document.revision()});
    const auto images = verify_members(sliced, 1);
    const auto unlit = decode(images[0]);
    const auto top = decode(images[1]);
    const auto pick = decode(images[2]);
    std::set<unsigned char> codes;
    std::set<unsigned> pick_ids;
    std::size_t top_pixels = 0;
    for (std::size_t alpha = 3; alpha < unlit.size(); alpha += 4) {
        codes.insert(unlit[alpha]);
        top_pixels += top[alpha] != 0;
        const unsigned id = unsigned(pick[alpha - 3]) | (unsigned(pick[alpha - 2]) << 8) | (unsigned(pick[alpha - 1]) << 16);
        require(pick[alpha] == top[alpha] && (pick[alpha] ? pick[alpha] == 255 && id > 0 : id == 0),
                "X2D pick mask does not match the top image's opaque coverage");
        if (pick[alpha]) pick_ids.insert(id);
    }
    boost::property_tree::ptree slice_info;
    std::istringstream slice_xml(archive_member(sliced.package_path, "Metadata/slice_info.config"));
    boost::property_tree::read_xml(slice_xml, slice_info);
    std::set<unsigned> slice_ids;
    for (const auto& child : slice_info.get_child("config.plate"))
        if (child.first == "object") slice_ids.insert(child.second.get<unsigned>("<xmlattr>.identify_id"));
    require(slice_ids.size() == 2 && pick_ids == slice_ids, "X2D pick colors do not identify the completed instances");
    require(codes == std::set<unsigned char>{0, 254, 255},
            "X2D no-light alpha does not identify the two exact filament slots");
    require(top_pixels > 300 && top_pixels < 3000 && top != unlit,
            "X2D top view is not projected against the full build plate");
    pass("X2D fresh export writes bed-scaled top, filament-indexed no-light, and matching instance pick previews");

    const auto manifest_path = f::path(sliced.package_path).parent_path() / "package-manifest.json";
    std::ifstream manifest_input(manifest_path);
    const auto manifest = json::parse(manifest_input);
    for (const auto* target : {"plate_no_light_1.png", "pick_1.png"}) {
        const auto tampered = output / (std::string("x2d-preview-tampered-") + target + ".gcode.3mf");
        replace_archive_member(sliced.package_path, tampered, std::string("Metadata/") + target, images[1]);
        bool refused = false;
        try { (void) Studio::PrintPackage::verify_archive(tampered, manifest); }
        catch (const std::exception&) { refused = true; }
        require(refused, std::string("X2D verifier accepted a same-sized substitute preview: ") + target);
    }

    document.plate_rename(0, "Renamed after slice");
    document.prepare_operation();
    const auto retained = document.revalidate_slice(sliced.retained_slice_token, 0, document.revision(),
        (output / "x2d-preview-retained").string(), Studio::DocumentPackageRequest{document.revision()});
    require(retained.success && retained.reused, "X2D retained slice was not reused: " + retained.error);
    require(verify_members(retained, 1) == images, "X2D retained export changed the preview PNGs");
    require(archive_member(retained.package_path, "Metadata/plate_1.gcode") == archive_member(sliced.package_path, "Metadata/plate_1.gcode"),
            "X2D retained export changed the embedded G-code");
    pass("X2D retained export preserves preview and G-code bytes and verifier rejects substituted preview");

    document.plate_add();
    document.plate_add();
    document.import_file(cube.string(), false);
    document.apply_active_plate_routing(profile.config, document.revision());
    document.prepare_operation();
    const auto later = document.slice((output / "x2d-preview-later").string(), 2, {}, 150000,
                                      Studio::DocumentPackageRequest{document.revision()}, 2);
    const auto later_images = verify_members(later, 3);
    const auto later_records = independent_plate_records(archive_member(later.package_path, "Metadata/model_settings.config"));
    require(!later_records.at(0).contains("thumbnail_no_light_file") && !later_records.at(0).contains("top_file") &&
            !later_records.at(0).contains("pick_file"),
            "X2D single-plate export gave an unsliced earlier record a preview variant");
    document.prepare_operation();
    const auto collection = document.slice_all_package((output / "x2d-preview-collection").string(), 2, {},
        Studio::DocumentPackageRequest{document.revision()});
    require(verify_members(collection, 1) == images && verify_members(collection, 3) == later_images && later_images != images,
            "X2D collection reused the wrong plate previews");
    const auto records = independent_plate_records(archive_member(collection.package_path, "Metadata/model_settings.config"));
    require(!records.at(1).contains("thumbnail_no_light_file") && !records.at(1).contains("top_file") &&
            !records.at(1).contains("pick_file"),
            "X2D collection added variant references to an empty plate");
    pass("X2D later single plate and collection preserve preview numbering across an empty plate");

    const auto overlap = Studio::PrintPackage::detail::render_x2d_plate_previews(profile.config, [](const Vec3d& p) { return p; },
        Vec3d(109, 109, 0), 8, [](const auto& consume, const auto&) {
            for (const auto& [z, id] : {std::pair{4., 0x71bc42}, std::pair{2., 0x5a0f89}}) {
                const Studio::PrintPackage::detail::PreviewTriangle triangle{
                    Vec3d(100, 100, z), Vec3d(120, 100, z), Vec3d(100, 120, z)};
                consume(triangle, false, {255, 80, 50}, 1, id);
            }
        }, {});
    require(overlap.pick.is_valid(), "X2D pick raster did not render overlapping objects");
    std::size_t selected = 0;
    for (std::size_t alpha = 3; alpha < overlap.pick.pixels.size(); alpha += 4) {
        if (!overlap.pick.pixels[alpha]) continue;
        require(overlap.pick.pixels[alpha - 3] == 0x42 && overlap.pick.pixels[alpha - 2] == 0xbc &&
                overlap.pick.pixels[alpha - 1] == 0x71 && overlap.pick.pixels[alpha] == 255,
                "X2D pick raster failed RGB byte order or depth occlusion");
        ++selected;
    }
    require(selected > 0, "X2D pick raster has no hit area");
    pass("X2D pick raster preserves all 24 instance-ID bits and selects the frontmost surface");

    bool entered = false, canceled = false;
    try {
        (void) Studio::PrintPackage::detail::render_x2d_plate_previews(profile.config, [](const Vec3d& p) { return p; },
            Vec3d::Zero(), 1, [&](const auto&, const std::function<void()>& check) {
                entered = true;
                check();
            }, [] { throw CanceledException(); });
    } catch (const CanceledException&) { canceled = true; }
    require(entered && canceled, "X2D optional preview failure handling swallowed cancellation");
    pass("X2D optional preview preserves cancellation");

    profile.config.set_key_value("filament_colour", new ConfigOptionStrings({"#F0202080", "#2060F0"}));
    const auto translucent = output / "x2d-preview-translucent.3mf";
    make_project(translucent, profile.config, false);
    document.import_file(translucent.string());
    document.apply_active_plate_routing(profile.config, document.revision());
    document.prepare_operation();
    const auto fallback = document.slice((output / "x2d-preview-sliced-fallback").string(), 2, {}, 150000,
                                         Studio::DocumentPackageRequest{document.revision()});
    require(fallback.success && !fallback.package_path.empty(), fallback.error);
    const auto fallback_receipt = json::parse(fallback.package_receipt_json);
    const auto fallback_records = independent_plate_records(archive_member(fallback.package_path, "Metadata/model_settings.config"));
    const auto& omissions = fallback_receipt.at("omissions");
    require(fallback_receipt.at("thumbnail_renderer") == "verified_sliced_sections" &&
            std::find(omissions.begin(), omissions.end(), "no_light_thumbnail") != omissions.end() &&
            std::find(omissions.begin(), omissions.end(), "top_thumbnail") != omissions.end() &&
            std::find(omissions.begin(), omissions.end(), "semantic_pick_image") != omissions.end() &&
            !fallback_records.at(0).contains("top_file") && !fallback_records.at(0).contains("thumbnail_no_light_file") &&
            !fallback_records.at(0).contains("pick_file"),
            "X2D fallback did not declare omitted variants");
    pass("X2D sliced-section fallback exports with explicit variant omissions");
}

// Compares authoring snapshots. How many slices are kept for plates is cache state,
// not authoring state; it is asserted on its own where a test slices.
static bool same_authoring(json x, json y) {
    x.erase("retained_slice_count"); y.erase("retained_slice_count");
    return x == y;
}
static bool same_authoring(const std::string& a, const std::string& b) { return same_authoring(json::parse(a), json::parse(b)); }

void verify_singleton_filament_export(const f::path& resources, const f::path& output, const f::path& source) {
    Studio::DocumentSession document;
    document.configure_paths(resources.string(), (output / "singleton-work").string());
    document.import_file(source.string());
    const auto object_scopes = [](const std::string& snapshot) {
        const auto objects = json::parse(snapshot).at("objects");
        std::vector<std::pair<std::string, std::string>> slots;
        for (const auto& object : objects)
            slots.emplace_back(object.at("config").at("extruder"), object.at("volumes").at(0).at("config").value("extruder", ""));
        return slots;
    };
    const auto objects = json::parse(document.snapshot_json()).at("objects");
    for (const auto& object : objects)
        document.set_volume_filament(object.at("id"), {object.at("volumes").at(0).at("id")}, 2);
    const auto before = object_scopes(document.snapshot_json());
    require(before == decltype(before){{"1", "2"}, {"2", "2"}}, "singleton fixture did not exercise distinct and same-slot scopes");
    const auto path = (output / "singleton-filament.3mf").string();
    require(json::parse(document.save_project(path)).at("semantic_roundtrip_verified") == true, "singleton filament save did not verify");
    require(object_scopes(document.snapshot_json()) == before, "export changed live singleton filament scopes");
    document.import_file(path);
    require(object_scopes(document.snapshot_json()) == before, "native import lost singleton filament scopes");

    // Read the same output through the unmodified desktop format reader.
    Model model; DynamicPrintConfig config; PlateDataPtrs plates; std::vector<Preset*> presets;
    ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::Enable);
    struct Cleanup {
        PlateDataPtrs& plates; std::vector<Preset*>& presets;
        ~Cleanup() { for (auto* plate : plates) delete plate; for (auto* preset : presets) delete preset; }
    } cleanup{plates, presets};
    bool is_bambu = false; Semver version;
    const auto strategy = LoadStrategy::LoadModel | LoadStrategy::LoadConfig | LoadStrategy::Silence;
    require(load_bbs_3mf(path.c_str(), &config, &substitutions, &model, &plates, &presets, &is_bambu, &version,
                         nullptr, strategy) && is_bambu, "desktop reader did not reopen the editable project");
    require(model.objects.size() == 2, "desktop reader lost singleton objects");
    for (const auto* object : model.objects)
        require(object->volumes.size() == 1 && object->volumes.front()->extruder_id() == 2,
                "desktop reader changed the effective singleton material");
}

void verify_collection_export(const f::path& resources, const f::path& output, const DynamicPrintConfig& h2c,
                              const f::path& source, const f::path& cube, const std::function<void(const std::string&)>& pass) {
    Studio::DocumentSession document; document.configure_paths(resources.string(), (output / "collection-work").string());
    document.import_file(source.string());
    const auto objects = json::parse(document.snapshot_json()).at("objects");
    document.plate_add();
    for (const auto& object : objects) for (const auto& instance : object.at("instances"))
        document.move_to_plate(object.at("id"), instance.at("id"), 1);
    document.plate_add(); document.plate_add(); document.import_file(cube.string(), false);
    document.plate_rename(0, "Empty cover"); document.plate_rename(1, "Right mixed flow");
    document.plate_rename(2, "Empty gap"); document.plate_rename(3, "Left object locked");
    document.plate_settings(0, json{{"curr_bed_type", "Engineering Plate"}}.dump());
    document.plate_settings(1, json{{"curr_bed_type", "High Temp Plate"}, {"print_sequence", "by layer"}, {"first_layer_print_sequence", {1, 2}}}.dump());
    document.plate_settings(3, json{{"curr_bed_type", "Textured PEI Plate"}, {"print_sequence", "by object"}}.dump());
    auto routing = h2c; routing.set_key_value("filament_map", new ConfigOptionInts({1, 2}));
    document.apply_active_plate_routing(routing, document.revision()); document.plate_lock(3, true); document.plate_select(0);
    const auto revision = document.revision(); const auto before = document.snapshot_json(), before_config = document.config_json();
    std::map<int, std::string> actual_gcodes;
    document.prepare_operation();
    const auto result = document.slice_all_package((output / "all-plates").string(), 8, [&](const Studio::DocumentProgress& event) {
        if (event.percent != 94 || !actual_gcodes.empty()) return;
        // Independently capture the original completed bytes, before the new
        // collection writer consumes them and removes its private child outputs.
        for (const auto& directory : f::directory_iterator(output)) if (directory.is_directory() && directory.path().filename().string().rfind(".studio-slice-", 0) == 0) {
            for (int index : {1, 3}) {
                const auto file = directory.path() / ("plate_" + std::to_string(index + 1)) / "slice.gcode";
                if (f::is_regular_file(file)) { std::ifstream input(file, std::ios::binary); actual_gcodes[index] = std::string(std::istreambuf_iterator<char>(input), {}); }
            }
        }
    }, Studio::DocumentPackageRequest{revision});
    require(result.success, result.error); require(actual_gcodes.size() == 2, "collection did not retain both original completed slices until packaging");
    require(result.gcode_path.empty() && result.preview_path.empty(), "collection advertises one printable G-code/preview");
    require(same_authoring(document.snapshot_json(), before) && document.config_json() == before_config && document.revision() == revision && document.active_plate() == 0,
            "collection changed authoring settings/history/active plate");
    const auto receipt = json::parse(result.package_receipt_json);
    require(receipt.at("schema_version") == 2 && receipt.at("artifact_kind") == "sliced_plate_collection" && receipt.at("plates").size() == 4 &&
            !receipt.contains("gcode_member") && !receipt.contains("gcode_sha256") && !receipt.contains("plate_index"), "collection receipt can masquerade as one printable plate");
    const auto records = independent_plate_records(archive_member(result.package_path, "Metadata/model_settings.config"));
    const auto slices = independent_plate_records(archive_member(result.package_path, "Metadata/slice_info.config"));
    require(records.size() == 4 && slices.size() == 2 && slices[0].at("index") == "2" && slices[1].at("index") == "4", "empty/gap plates were renumbered");
    require(records[0].at("plater_name") == "Empty cover" && records[2].at("plater_name") == "Empty gap" && records[3].at("locked") == "true", "plate names/lock changed");
    require(records[0].at("gcode_file") == "" && records[2].at("gcode_file") == "", "empty plate acquired a G-code reference");
    require(records[1].at("bed_type") == "High Temp Plate" && records[3].at("bed_type") == "Textured PEI Plate" &&
            records[1].at("print_sequence") == "by layer" && records[3].at("print_sequence") == "by object" &&
            records[1].at("first_layer_print_sequence") == "1 2", "distinct plate bed/order settings were flattened");
    require(slices[0].at("filament_maps") == "2 2" && slices[1].at("filament_maps") == "1 2", "distinct plate routing was flattened");
    for (const auto& [index, bytes] : actual_gcodes) {
        const auto stem = "Metadata/plate_" + std::to_string(index + 1);
        require(archive_member(result.package_path, stem + ".gcode", 32 * 1024 * 1024) == bytes, "collection changed original completed G-code bytes");
        require(receipt.at("plates").at(index).at("gcode_sha256") == Studio::PrintPackage::detail::hash(bytes), "collection receipt names the wrong G-code hash");
    }
    require(archive_member(result.package_path, "Metadata/plate_2.png") != archive_member(result.package_path, "Metadata/plate_4.png"), "distinct geometry thumbnails collapsed");
    const auto authored = "Auxiliaries/.thumbnails/thumbnail_3mf.png";
    const auto invalid = "Auxiliaries/.thumbnails/thumbnail_middle.png";
    const auto valid_bytes = archive_member(source, authored);
    require(archive_member(result.package_path, authored) == valid_bytes &&
            archive_member(result.package_path, invalid) == archive_member(source, invalid),
            "collection altered authored artwork payloads");
    boost::property_tree::ptree relationship_tree;
    std::istringstream relationship_bytes(archive_member(result.package_path, "_rels/.rels"));
    boost::property_tree::read_xml(relationship_bytes, relationship_tree);
    std::map<std::string, std::string> covers;
    for (const auto& node : relationship_tree.get_child("Relationships"))
        if (node.first == "Relationship")
            covers.emplace(node.second.get<std::string>("<xmlattr>.Type"), node.second.get<std::string>("<xmlattr>.Target"));
    const auto& cover_types = Studio::PrintPackage::detail::cover_relationships;
    require(covers.at(cover_types[0].type) == "/" + std::string(authored) &&
            covers.at(cover_types[1].type) == "/Metadata/plate_1.png" &&
            covers.at(cover_types[2].type) == "/Metadata/plate_1_small.png",
            "collection must use the valid authored cover and real fallback thumbnails for invalid and missing covers");
    const auto sequences = json::parse(archive_member(result.package_path, "Metadata/filament_sequence.json"));
    require(sequences.size() == 4 && sequences.at("plate_1").at("sequence").empty() && sequences.at("plate_3").at("sequence").empty(), "empty plate sequence records missing");
    pass("all-plate H2C archive keeps exact G-code, labels, thumbnails, gap/empty/locked identities and per-plate bed/order/routing without authoring edits");

    // Round-trip through the pinned desktop sliced-file reader (not our own
    // manifest parser). This reader does not retain plate names; XML above does.
    std::ifstream stream(result.package_path, std::ios::binary); DynamicPrintConfig reopened_config; Model reopened_model; PlateDataPtrs reopened; Semver version;
    struct DeletePlates { PlateDataPtrs& values; ~DeletePlates() { for (auto* value : values) delete value; } } cleanup{reopened};
    require(load_gcode_3mf_from_stream(stream, &reopened_config, &reopened_model, &reopened, &version) && reopened.size() == 4,
            "desktop sliced-file reader rejected collection");
    require(reopened[1]->gcode_file == "Metadata/plate_2.gcode" && reopened[3]->gcode_file == "Metadata/plate_4.gcode" && reopened[0]->gcode_file.empty() && reopened[3]->locked,
            "desktop round-trip lost plate members/lock");
    require(reopened[1]->filament_maps == std::vector<int>({2, 2}) && reopened[3]->filament_maps == std::vector<int>({1, 2}) &&
            reopened[1]->config.option("curr_bed_type")->serialize() == "High Temp Plate", "desktop round-trip changed routing/bed metadata");
    pass("desktop sliced 3MF reader reopens every numbered plate and retains per-plate routing/settings");

    std::ifstream manifest_file(output / "all-plates/collection-manifest.json"); const auto manifest = json::parse(manifest_file);
    for (const auto& [name, member, replacement] : std::vector<std::tuple<std::string, std::string, std::string>>{
        {"gcode", "Metadata/plate_2.gcode", actual_gcodes.at(3)},
        {"thumbnail", "Metadata/plate_2.png", archive_member(result.package_path, "Metadata/plate_4.png")},
        {"bounds", "Metadata/plate_2.json", archive_member(result.package_path, "Metadata/plate_4.json")},
        {"authored-cover", authored, archive_member(result.package_path, "Metadata/plate_4_small.png")}}) {
        const auto altered = output / ("collection-tampered-" + name + ".gcode.3mf"); replace_archive_member(result.package_path, altered, member, replacement);
        bool rejected = false; try { Studio::PrintPackage::verify_archive(altered, manifest); } catch (const std::exception&) { rejected = true; }
        require(rejected, "collection verifier accepted cross-plate " + name + " substitution");
    }
    auto wrong_settings = manifest; wrong_settings["plates"][3]["model_metadata"]["bed_type"] = "High Temp Plate";
    bool rejected = false; try { Studio::PrintPackage::verify_archive(result.package_path, wrong_settings); } catch (const std::exception&) { rejected = true; }
    require(rejected, "collection verifier accepted wrong per-plate settings");
    pass("independent collection verification rejects cross-plate G-code/thumbnail/bounds and changed plate settings");
    const auto prior_hash = Studio::PrintPackage::detail::hash_file(result.package_path);
    document.prepare_operation(); const auto stale = document.slice_all_package((output / "collection-stale").string(), 2, {}, {revision + 1});
    require(stale.stale && !stale.success && !f::exists(output / "collection-stale"), "stale collection published");
    document.prepare_operation(); document.cancel(); const auto queued = document.slice_all_package((output / "collection-queued").string(), 2, {}, {revision});
    require(queued.canceled && !queued.success && !f::exists(output / "collection-queued"), "queued collection cancellation lost");
    for (const auto& phase : {std::string("Completed plate 2"), std::string("Finishing all-plate export…")}) {
        const auto destination = output / (phase == "Completed plate 2" ? "collection-cancel-after-first" : "collection-cancel-final");
        bool reached = false; document.prepare_operation();
        const auto canceled = document.slice_all_package(destination.string(), 2, [&](const Studio::DocumentProgress& event) {
            if (event.message == phase) { reached = true; document.cancel(); }
        }, {revision});
        require(reached && canceled.canceled && !canceled.success && canceled.package_path.empty() && !f::exists(destination), "collection cancellation crossed publication boundary");
        no_staging(output);
    }
    document.prepare_operation(); const auto collision_path = output / "collection-collision";
    const auto collision = document.slice_all_package(collision_path.string(), 2, [&](const Studio::DocumentProgress& event) {
        if (event.message == "Finishing all-plate export…") { f::create_directory(collision_path); write(collision_path / "prior.txt", "keep"); }
    }, {revision});
    require(!collision.success && f::is_regular_file(collision_path / "prior.txt") && collision.package_path.empty(), "collection overwrote another destination");
    require(same_authoring(document.snapshot_json(), before) && Studio::PrintPackage::detail::hash_file(result.package_path) == prior_hash, "failed collection changed project/prior export");
    no_staging(output); pass("all-plate stale/queued/inter-plate/final cancellation and destination collision publish nothing partial and preserve previous output");
    require(json::parse(document.save_project((output / "collection-editable-roundtrip.3mf").string())).at("semantic_roundtrip_verified") == true,
            "collection export damaged editable project round-trip");
    pass("editable multi-plate project still saves and reopens after collection export and cancellation");
}

int main(int argc, char** argv) {
    if (argc != 3) return 2;
    const auto resources = f::absolute(argv[1]), output = f::absolute(argv[2]); if (f::exists(output)) return 2;
    f::create_directories(output);
    json report = {{"success", false}, {"passed", json::array()}, {"physical_print_qualified", false}, {"packages", json::array()}};
    auto pass = [&](const std::string& title) { report["passed"].push_back(title); std::cout << "PASS " << title << '\n'; };
    try {
        Studio::DocumentSession document; document.configure_paths(resources.string(), (output / "work").string());
        Studio::ProfileCatalog catalog((resources / "profiles").string());
        auto basic = catalog.compose({{"printer", "Bambu Lab X1 Carbon 0.4 nozzle"}, {"process", "0.20mm Standard @BBL X1C"}, {"filaments", {"Generic PLA"}}});
        basic.config.set_key_value("enable_prime_tower", new ConfigOptionBool(false));
        basic.config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btNoBrim));
        document.apply_config(basic.config, basic.metadata.dump());
        auto cube = make_cube(10, 10, 3); const auto stl = output / "cube.stl"; require(store_stl(stl.c_str(), &cube, true), "STL fixture failed");
        document.import_file(stl.string());
        const auto before = document.snapshot_json(), before_config = document.config_json(); const auto revision = document.revision();
        require(json::parse(before).at("dirty") == true, "geometry fixture should begin unsaved");
        auto run = [&](const std::string& name, Studio::DocumentProgressCallback progress = {}) {
            document.prepare_operation();
            return document.slice((output / name).string(), 2, progress, 150000, Studio::DocumentPackageRequest{revision});
        };
        auto result = run("x1c-package"); require(result.success, result.error);
        const auto basic_plate = independent_plate_records(archive_member(result.package_path, "Metadata/model_settings.config")).at(0);
        require(!basic_plate.contains("thumbnail_no_light_file") && !basic_plate.contains("top_file") &&
                !basic_plate.contains("pick_file"),
                "X1C preview contract changed");
        const auto basic_report = json::parse(result.report_json);
        require(basic_report.at("printer_vendor") == "BBL" && basic_report.at("is_bbl_printer") == true, "known X1C did not initialize Bambu mode");
        // Authoring state must not move. The slice kept for a plate is cache state: this
        // one-plate project keeps exactly one, however often it is sliced.
        auto authoring_change = [&] {
            std::string changed;
            const auto was = json::parse(before), now = json::parse(document.snapshot_json());
            for (auto it = now.begin(); it != now.end(); ++it) {
                if (it.key() == "retained_slice_count") {
                    if (it.value() != 1) changed += " snapshot.retained_slice_count(" + it.value().dump() + ")";
                    continue;
                }
                if (!was.contains(it.key()) || was.at(it.key()) != it.value()) changed += " snapshot." + it.key();
            }
            for (auto it = was.begin(); it != was.end(); ++it) if (!now.contains(it.key())) changed += " snapshot." + it.key() + "(removed)";
            if (document.config_json() != before_config) changed += " config";
            if (document.revision() != revision) changed += " revision";
            return changed;
        };
        require(authoring_change().empty(), "package export changed authoring state/history/dirty/config:" + authoring_change());
        const auto receipt = json::parse(result.package_receipt_json);
        require(receipt.at("structurally_verified") == true && receipt.at("physical_print_qualified") == false && receipt.at("revision") == revision,
                "package receipt identity or evidence gate changed");
        require(receipt.at("path") == result.package_path && f::is_regular_file(result.package_path) && f::is_regular_file(result.gcode_path) && f::is_regular_file(result.preview_path), "committed artifact set is incomplete");
        require(receipt.at("archive_sha256") == Studio::PrintPackage::detail::hash_file(result.package_path), "committed archive bytes differ");
        require(receipt.at("gcode_sha256") == Studio::PrintPackage::detail::hash_file(result.gcode_path), "committed G-code bytes differ");
        require(!f::exists(output / "work/temporary/bamboo_model"), "no-aux export lazily created authoring backup directories");
        report["packages"].push_back(result.package_path);
        pass("production X1C full slice/thumbnail/package transaction preserves unsaved authoring state and creates no authoring backup");
        const auto prior_hash = Studio::PrintPackage::detail::hash_file(result.package_path);
        document.cancel(); require(Studio::PrintPackage::detail::hash_file(result.package_path) == prior_hash, "postcommit cancel changed output");
        const auto repeat = run("x1c-repeat"); require(repeat.success, repeat.error); report["packages"].push_back(repeat.package_path);
        require(authoring_change().empty(), "repeat export changed authoring state:" + authoring_change());
        pass("repeat export and postcommit cancellation preserve prior complete package");

        document.prepare_operation(); const auto stale = document.slice((output / "stale").string(), 2, {}, 150000, Studio::DocumentPackageRequest{revision + 1});
        require(!stale.success && stale.stale && stale.package_path.empty() && !f::exists(output / "stale"), "stale request published output");
        document.prepare_operation(); document.cancel(); const auto queued = document.slice((output / "queued-cancel").string(), 2, {}, 150000, Studio::DocumentPackageRequest{revision});
        require(!queued.success && queued.canceled && !f::exists(output / "queued-cancel"), "queued cancellation was lost");
        pass("stale revision and queued cancellation reject before publication");
        for (const int phase : {91, 94, 99}) {
            bool signaled = false;
            const auto canceled = run("cancel-" + std::to_string(phase), [&](const Studio::DocumentProgress& p) {
                if (p.percent == phase && !signaled) { signaled = true; document.cancel(); }
            });
            require(signaled && canceled.canceled && !canceled.success && canceled.package_path.empty() && canceled.gcode_path.empty() && canceled.preview_path.empty(), "package phase cancellation did not clear advertised outputs");
            require(!f::exists(output / ("cancel-" + std::to_string(phase))), "canceled package directory committed"); no_staging(output);
        }
        require(same_authoring(document.snapshot_json(), before) && Studio::PrintPackage::detail::hash_file(result.package_path) == prior_hash, "cancellation changed previous document/output");
        pass("thumbnail/archive/precommit cancellation removes only the current attempt");
        const auto collision_path = output / "late-collision";
        const auto collision = run("late-collision", [&](const Studio::DocumentProgress& p) {
            if (p.percent == 99) { f::create_directory(collision_path); write(collision_path / "prior.txt", "prior owner"); }
        });
        require(!collision.success && collision.package_path.empty() && f::exists(collision_path / "prior.txt"), "publication overwrote a concurrent destination"); no_staging(output);
        pass("final no-replace publication preserves a concurrently created destination");
        bool injected = false;
        const auto failed_write = run("failed-report", [&](const Studio::DocumentProgress& p) {
            if (p.percent == 91 && !injected) {
                for (const auto& entry : f::directory_iterator(output)) if (entry.path().filename().string().rfind(".studio-slice-", 0) == 0) {
                    f::create_directory(entry.path() / "report.json"); injected = true;
                }
            }
        });
        require(injected && !failed_write.success && failed_write.package_path.empty() && !f::exists(output / "failed-report"), "report-write failure left a committed package"); no_staging(output);
        pass("failure after private archive creation publishes no partial result");
        const auto saved = json::parse(document.save_project((output / "editable-after-packages.3mf").string()));
        require(saved.at("semantic_roundtrip_verified") == true, "editable save after packaging changed semantics");
        pass("editable project still saves and reopens semantically after successful and rejected packages");

        auto h2c = catalog.compose({{"printer", "Bambu Lab H2C 0.4 nozzle"}, {"process", "0.20mm Standard @BBL H2C"},
            {"filaments", {"Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"}}, {"filament_map_mode", "Manual"},
            {"filament_map", {2, 2}}, {"filament_volume_map", {0, 1}},
            {"nozzle_configuration", {{{{"volume_type", 0}, {"count", 1}}}, {{{"volume_type", 0}, {"count", 2}}, {{"volume_type", 1}, {"count", 4}}}}}});
        h2c.config.set_key_value("enable_prime_tower", new ConfigOptionBool(false)); h2c.config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btNoBrim));
        make_project(output / "h2c-source.3mf", h2c.config, true);
        document.import_file((output / "h2c-source.3mf").string());
        const auto h2c_before = document.snapshot_json();
        document.prepare_operation(); const auto h2c_result = document.slice((output / "h2c-package").string(), 2, {}, 150000, Studio::DocumentPackageRequest{document.revision()});
        require(h2c_result.success, h2c_result.error); require(same_authoring(document.snapshot_json(), h2c_before), "H2C package changed authoring state");
        const auto h2c_report = json::parse(h2c_result.report_json);
        const auto sequence = h2c_report.at("routing").at("filament_sequence").get<std::vector<int>>();
        require(!sequence.empty() && std::all_of(sequence.begin(), sequence.end(), [](int id) { return id == 0 || id == 1; }) &&
                std::set<int>(sequence.begin(), sequence.end()) == std::set<int>({0, 1}),
                "Mixed-material package did not retain its complete processor filament sequence");
        require(h2c_report.at("printer_vendor") == "BBL" && h2c_report.at("is_bbl_printer") == true, "known imported H2C did not initialize Bambu mode");
        require(h2c_report.at("routing").at("manual_assignments_verified") == true && h2c_report.at("routing").at("completed").size() == 2, "H2C actual mixed-flow routing was not preserved");
        for (const auto& material : h2c_report.at("routing").at("completed")) for (const auto& nozzle : material.at("nozzles"))
            require(nozzle.at("logical_extruder") == 2 && nozzle.at("volume_type") == material.at("material").get<int>() - 1, "H2C package used a different requested route");
        std::set<std::pair<int, int>> expected_changes;
        for (const auto& material : h2c_report.at("routing").at("completed")) for (const auto& nozzle : material.at("nozzles"))
            expected_changes.emplace(material.at("material").get<int>() - 1, nozzle.at("nozzle_group").get<int>());
        const auto commands = [&](const std::string& path, bool fallback) {
        std::set<std::pair<int, int>> actual_changes;
        std::ifstream h2c_gcode(path); std::string line;
        while (std::getline(h2c_gcode, line)) {
            std::istringstream tokens(line); std::string command; tokens >> command;
            if (fallback ? command != "M1020" : (command != "T0" && command != "T1")) continue;
            int material = -1, nozzle = -1; std::string token;
            if (!fallback) material = std::stoi(command.substr(1));
            while (tokens >> token) {
                if (token.front() == ';') break;
                if (token.front() == 'S') material = std::stoi(token.substr(1));
                if (token.front() == 'H') nozzle = std::stoi(token.substr(1));
            }
            actual_changes.emplace(material, nozzle);
        }
        return actual_changes;
        };
        // The actual source profile supplies T commands. Upstream deliberately
        // suppresses its writer fallback when custom_gcode_changes_tool finds
        // those commands (GCode.cpp:8393-8398); H=-1 is the template's remap.
        require(commands(h2c_result.gcode_path, false) == std::set<std::pair<int, int>>{{0, -1}, {1, -1}},
                "actual source H2C template material commands changed");
        require(commands(h2c_result.gcode_path, true).empty(), "profile unexpectedly used generated writer fallback");
        require(h2c_report.at("routing").at("working_filament_map") == json::array({2, 2}) &&
                h2c_report.at("routing").at("working_filament_volume_map") == json::array({0, 1}), "working mixed-flow config changed");
        report["packages"].push_back(h2c_result.package_path); pass("production H2C two-material Standard/High Flow actual right-nozzle groups package without authoring mutation");

        // Explicitly synthetic source-supported custom G-code configuration:
        // remove the material-change template to exercise the real writer
        // fallback, while retaining exact material, flow and nozzle config.
        auto fallback_config = h2c.config;
        fallback_config.set_key_value("change_filament_gcode", new ConfigOptionString(""));
        make_project(output / "writer-fallback.3mf", fallback_config, true);
        Studio::DocumentSession fallback; fallback.configure_paths(resources.string(), (output / "fallback-work").string());
        fallback.import_file((output / "writer-fallback.3mf").string()); fallback.prepare_operation();
        const auto fallback_slice = fallback.slice((output / "writer-fallback-slice").string(), 2);
        require(fallback_slice.success, fallback_slice.error);
        const auto fallback_report = json::parse(fallback_slice.report_json);
        require(fallback_report.at("routing").at("completed") == h2c_report.at("routing").at("completed") &&
                fallback_report.at("routing").at("manual_assignments_verified") == true &&
                fallback_report.at("routing").at("working_filament_map") == json::array({2, 2}) &&
                fallback_report.at("routing").at("working_filament_volume_map") == json::array({0, 1}),
                "synthetic fallback slice changed completed or serialized routing");
        require(commands(fallback_slice.gcode_path, true) == expected_changes,
                "generated Bambu M1020 material/nozzle commands disagree with completed groups");
        pass("synthetic empty change template exercises actual sliced M1020 fallback with exact completed material/nozzle/flow associations");

        {
            // Same source-supported Auto regrouping fixture as filament_routing_modes.py.
            // It intentionally moves a used material away from its authoring seed.
            Studio::DocumentSession automatic;
            automatic.configure_paths(resources.string(), (output / "auto-routing-work").string());
            const auto fixture = f::path(__FILE__).parent_path().parent_path() / "fixtures/painted-two-material-bridge.3mf";
            require(f::is_regular_file(fixture), "Automatic routing fixture is missing");
            automatic.import_file(fixture.string());
            auto selection = catalog.compose({{"printer", "Bambu Lab H2C 0.4 nozzle"}, {"process", "0.20mm Standard @BBL H2C"},
                {"filaments", {"Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"}}, {"filament_map_mode", "Auto For Flush"},
                {"filament_map", {2, 2}}, {"filament_volume_map", {0, 1}},
                {"nozzle_configuration", {{{{"volume_type", 0}, {"count", 1}}}, {{{"volume_type", 0}, {"count", 2}}, {{"volume_type", 1}, {"count", 4}}}}}});
            automatic.apply_config(selection.config, selection.metadata.dump());
            const auto before = automatic.snapshot_json(), config_before = automatic.config_json();
            const auto revision = automatic.revision();
            automatic.prepare_operation();
            const auto packaged = automatic.slice((output / "auto-routing-package").string(), 2, {}, 150000, Studio::DocumentPackageRequest{revision});
            require(packaged.success, packaged.error);
            const auto routing = json::parse(packaged.report_json).at("routing");
            require(routing.at("mode") == "Auto For Flush" && routing.at("dynamic") == false &&
                    routing.at("differs_from_authoring_seeds") == true && routing.at("manual_assignments_verified") == false,
                    "Automatic regression fixture did not exercise changed non-dynamic routing");
            require(routing.at("authoring_filament_map") == json::array({2, 2}), "Automatic fixture lost its authoring seeds");
            require(same_authoring(automatic.snapshot_json(), before) && automatic.config_json() == config_before && automatic.revision() == revision,
                    "Automatic package mutated authoring config, history, dirty state or revision");
            // The G-code's embedded completed config comes from Print after grouping.
            DynamicPrintConfig gcode_config;
            gcode_config.load_from_gcode_file(packaged.gcode_path, ForwardCompatibilitySubstitutionRule::EnableSilent);
            const auto maps = gcode_config.option<ConfigOptionInts>("filament_map")->values;
            const auto flows = gcode_config.option<ConfigOptionInts>("filament_volume_map")->values;
            require(maps.size() == 2 && flows.size() == 2 && maps != std::vector<int>({2, 2}), "Completed G-code did not record the resolved routing");
            for (const auto& material : routing.at("completed")) {
                const auto index = material.at("material").get<std::size_t>() - 1;
                require(index < maps.size() && !material.at("nozzles").empty(), "Completed report material is outside G-code config");
                for (const auto& nozzle : material.at("nozzles"))
                    require(nozzle.at("logical_extruder") == maps[index] && nozzle.at("volume_type") == flows[index],
                            "G-code completed config disagrees with verified layer routing");
            }
            const auto slice_xml = archive_member(packaged.package_path, "Metadata/slice_info.config");
            const auto model_xml = archive_member(packaged.package_path, "Metadata/model_settings.config");
            require(xml_metadata(slice_xml, "filament_maps") == Studio::PrintPackage::detail::joined(maps), "ZIP slice metadata retained automatic seed map");
            require(xml_metadata(model_xml, "filament_map_mode") == "Auto For Flush" &&
                    xml_metadata(model_xml, "filament_maps") == Studio::PrintPackage::detail::joined(maps) &&
                    xml_metadata(model_xml, "filament_volume_maps") == Studio::PrintPackage::detail::joined(flows),
                    "ZIP sliced plate overrides differ from completed G-code routing");
            const auto project = json::parse(archive_member(packaged.package_path, "Metadata/project_settings.config"));
            require(project.at("filament_map") == json::array({"2", "2"}) && project.at("filament_volume_map") == json::array({"0", "1"}),
                    "Package replaced authoring seeds instead of recording resolved plate overrides");
            std::ifstream source(packaged.gcode_path, std::ios::binary); std::ostringstream gcode; gcode << source.rdbuf();
            require(archive_member(packaged.package_path, "Metadata/plate_1.gcode", 32 * 1024 * 1024) == gcode.str(), "Automatic packaging changed G-code bytes");
            const auto receipt = json::parse(packaged.package_receipt_json);
            require(receipt.at("gcode_sha256") == Studio::PrintPackage::detail::hash_file(packaged.gcode_path) &&
                    receipt.at("archive_sha256") == Studio::PrintPackage::detail::hash_file(packaged.package_path) &&
                    receipt.at("structurally_verified") == true && receipt.at("physical_print_qualified") == false,
                    "Automatic package hashes/qualification are incorrect");
            // Verify the XML guard is independent: wrong expected plate routing must reject the real ZIP.
            std::ifstream manifest_file(output / "auto-routing-package/package-manifest.json"); auto manifest = json::parse(manifest_file);
            manifest["model_plate_routing"]["filament_maps"] = "2 2";
            bool rejected = false;
            try { Studio::PrintPackage::verify_archive(packaged.package_path, manifest); }
            catch (const std::exception& error) { rejected = std::string(error.what()).find("model-settings completed routing differs") != std::string::npos; }
            require(rejected, "Archive verifier accepted mismatched completed plate routing");
            require(same_authoring(automatic.snapshot_json(), before) && automatic.config_json() == config_before, "Verification changed authoring state");
            report["packages"].push_back(packaged.package_path);
            pass("Auto regrouping packages completed source routing consistently in G-code/ZIP while retaining editable authoring seeds and exact bytes");
        }

        auto custom = basic.config;
        custom.set_key_value("printer_settings_id", new ConfigOptionString("Custom inherited X1C"));
        make_project(output / "custom-known.3mf", custom, false);
        Studio::DocumentSession identity; identity.configure_paths(resources.string(), (output / "identity-work").string());
        identity.import_file((output / "custom-known.3mf").string()); identity.prepare_operation();
        const auto custom_slice = identity.slice((output / "custom-known-slice").string(), 2);
        require(custom_slice.success && json::parse(custom_slice.report_json).at("is_bbl_printer") == true, "custom imported preset with exact trusted model failed");
        custom.set_key_value("printer_model", new ConfigOptionString("Bambu Lab Unlisted Printer"));
        make_project(output / "unknown-model.3mf", custom, false);
        identity.import_file((output / "unknown-model.3mf").string());
        const auto identity_before = identity.snapshot_json(), identity_config = identity.config_json(); const auto identity_revision = identity.revision();
        for (bool package_request : {false, true}) {
            const auto destination = output / (package_request ? "unknown-package" : "unknown-slice"); identity.prepare_operation();
            const auto rejected = identity.slice(destination.string(), 2, {}, 150000,
                package_request ? std::optional<Studio::DocumentPackageRequest>(Studio::DocumentPackageRequest{identity_revision}) : std::nullopt);
            require(!rejected.success && rejected.error.find("Printer model identity") != std::string::npos && !f::exists(destination) &&
                    rejected.package_path.empty() && rejected.gcode_path.empty(), "unknown imported model published artifacts or used generic mode");
            require(same_authoring(identity.snapshot_json(), identity_before) && identity.config_json() == identity_config && identity.revision() == identity_revision,
                    "unknown-model rejection changed authoring state");
        }
        require(json::parse(identity.save_project((output / "unknown-preserved.3mf").string())).at("semantic_roundtrip_verified") == true,
                "unresolved printer identity prevented lossless project save");
        pass("custom inherited known model slices in Bambu mode; Bambu-format unknown model remains openable/saveable but both slice modes reject before publication");

        verify_singleton_filament_export(resources, output, output / "h2c-source.3mf");
        pass("verified editable save preserves distinct and matching singleton filament scopes and the desktop reader sees the effective slot");

        const auto cover_backup = output / "cover-backup";
        const auto artwork = cover_backup / "Auxiliaries/.thumbnails";
        f::create_directories(artwork);
        write(artwork / "thumbnail_3mf.png", archive_member(result.package_path, "Metadata/plate_1.png"));
        write(artwork / "thumbnail_middle.png", "Invalid PNG payload retained but never used as a cover");
        make_project(output / "collection-source.3mf", h2c.config, true, cover_backup);
        verify_collection_export(resources, output, h2c.config, output / "collection-source.3mf", stl, pass);

        Studio::DocumentSession auxiliary; auxiliary.configure_paths(resources.string(), (output / "aux-work").string());
        make_project(output / "with-aux.3mf", basic.config, false, output / "factory-backup");
        auxiliary.import_file((output / "with-aux.3mf").string()); const auto aux_before = auxiliary.snapshot_json();
        auxiliary.prepare_operation(); const auto aux_result = auxiliary.slice((output / "aux-package").string(), 2, {}, 150000, Studio::DocumentPackageRequest{auxiliary.revision()});
        require(aux_result.success, aux_result.error); require(same_authoring(auxiliary.snapshot_json(), aux_before), "auxiliary export changed authoring state");
        require(archive_member(aux_result.package_path, "Auxiliaries/project-note.txt") == auxiliary_payload,
                "positive auxiliary export did not retain exact source payload bytes");
        report["packages"].push_back(aux_result.package_path);
        pass("actual source-backed auxiliary payload is independently present with exact bytes in the committed ZIP");
        std::vector<f::path> auxiliary_dirs;
        for (const auto& entry : f::recursive_directory_iterator(output / "aux-work/temporary")) if (entry.is_directory() && entry.path().filename() == "Auxiliaries") auxiliary_dirs.push_back(entry.path());
        require(!auxiliary_dirs.empty(), "no extracted auxiliary fixture found");
        const auto aux_revision = auxiliary.revision(); const auto aux_config = auxiliary.config_json();
        auto reject_aux = [&](const std::string& name) {
            auxiliary.prepare_operation();
            const auto result = auxiliary.slice((output / name).string(), 2, {}, 150000, Studio::DocumentPackageRequest{aux_revision});
            require(!result.success && result.package_path.empty() && result.package_receipt_json.empty() &&
                    result.gcode_path.empty() && result.preview_path.empty() && !f::exists(output / name),
                    "invalid auxiliary source published or advertised output");
            require(same_authoring(auxiliary.snapshot_json(), aux_before) && auxiliary.config_json() == aux_config && auxiliary.revision() == aux_revision,
                    "auxiliary rejection changed authoring config/history/revision");
            no_staging(output); return result;
        };
        std::string tampered_payload = auxiliary_payload; tampered_payload[0] = 'X';
        for (const auto& path : auxiliary_dirs) {
            require(f::is_regular_file(path / "project-note.txt"), "known fixture auxiliary was not extracted");
            write(path / "project-note.txt", tampered_payload);
            require(f::file_size(path / "project-note.txt") == auxiliary_payload.size(), "CRC fixture accidentally changed size");
        }
        const auto bad_crc = reject_aux("changed-aux-package");
        require(bad_crc.error.find("content changed") != std::string::npos, "same-size mutation did not reach CRC integrity rejection");
        for (const auto& path : auxiliary_dirs) write(path / "project-note.txt", auxiliary_payload);
        pass("same-size auxiliary mutation rejects through CRC checking without publication or authoring changes");
        for (const auto& path : auxiliary_dirs) { require(f::remove(path / "project-note.txt"), "cannot remove isolated known fixture file"); require(f::is_directory(path), "known-file test removed the source root"); }
        const auto missing_part = reject_aux("missing-aux-part-package");
        require(missing_part.error.find("missing or changed") != std::string::npos, "missing known part was not rejected as source loss");
        for (const auto& path : auxiliary_dirs) { require(f::is_directory(path) && !f::exists(path / "project-note.txt"), "missing known part was recreated"); write(path / "project-note.txt", auxiliary_payload); }
        pass("missing known auxiliary file rejects while its root remains, without file recreation");
        for (const auto& path : auxiliary_dirs) f::remove_all(path); // Only this new fixture's isolated imported copies.
        auxiliary.prepare_operation(); const auto missing_aux = auxiliary.slice((output / "missing-aux-package").string(), 2, {}, 150000, Studio::DocumentPackageRequest{auxiliary.revision()});
        require(!missing_aux.success && missing_aux.package_path.empty() && !f::exists(output / "missing-aux-package"), "missing known auxiliaries silently produced a package");
        for (const auto& path : auxiliary_dirs) require(!f::exists(path), "missing auxiliaries were recreated");
        require(same_authoring(auxiliary.snapshot_json(), aux_before), "missing auxiliary rejection changed document state");
        pass("missing known auxiliary root rejects without recreating paths or changing state");

        // Exercise the actual JSON command boundary rather than relying only on
        // DocumentSession tests for required revision types and result fields.
        Studio::Engine engine(resources.string(), (output / "engine-work").string());
        auto command = [&](json request) { engine.prepare_operation(); return json::parse(engine.execute(request.dump())); };
        const auto opened = command({{"command", "open"}, {"path", (output / "editable-after-packages.3mf").string()}, {"mesh", false}});
        require(opened.at("success") == true, "Engine fixture import failed");
        const auto engine_before = command({{"command", "snapshot"}, {"mesh", false}}).at("document");
        const auto engine_revision = engine_before.at("revision").get<std::uint64_t>();
        const std::vector<std::pair<std::string, json>> invalid_revisions = {
            {"missing", nullptr}, {"negative", -1}, {"string", std::to_string(engine_revision)}, {"float", double(engine_revision)}
        };
        for (const auto& [name, invalid] : invalid_revisions) {
            const auto destination = output / ("engine-invalid-" + name);
            json request{{"command", "slice_package"}, {"output_directory", destination.string()}, {"workers", 2}, {"mesh", false}};
            if (name != "missing") request["expected_revision"] = invalid;
            bool rejected = false;
            try { (void) command(request); }
            catch (const std::invalid_argument& error) { rejected = std::string(error.what()).find("revision") != std::string::npos; }
            require(rejected && !f::exists(destination), "Engine accepted invalid revision or created output");
            require(same_authoring(command({{"command", "snapshot"}, {"mesh", false}}).at("document"), engine_before), "invalid Engine request changed document state");
            no_staging(output); pass("Engine rejects " + name + " expected_revision before export");
        }
        for (const auto& [name, invalid] : invalid_revisions) {
            const auto destination = output / ("engine-collection-invalid-" + name);
            json request{{"command", "slice_all_package"}, {"output_directory", destination.string()}, {"workers", 2}, {"mesh", false}};
            if (name != "missing") request["expected_revision"] = invalid;
            bool rejected = false;
            try { (void) command(request); } catch (const std::invalid_argument& error) { rejected = std::string(error.what()).find("revision") != std::string::npos; }
            require(rejected && !f::exists(destination), "collection Engine accepted an invalid revision");
        }
        pass("Engine collection command rejects missing/negative/string/floating revision before output");
        const auto engine_stale = command({{"command", "slice_package"}, {"output_directory", (output / "engine-stale").string()},
                                           {"workers", 2}, {"mesh", false}, {"expected_revision", engine_revision + 1}});
        require(engine_stale.at("success") == false && engine_stale.at("stale") == true &&
                !engine_stale.contains("package_path") && !engine_stale.contains("package_receipt") && !f::exists(output / "engine-stale"),
                "Engine stale response advertised a package");
        pass("Engine stale revision returns no package path or receipt");
        const auto engine_result = command({{"command", "slice_package"}, {"output_directory", (output / "engine-package").string()},
                                            {"workers", 2}, {"mesh", false}, {"expected_revision", engine_revision}});
        require(engine_result.at("success") == true && engine_result.at("revision") == engine_revision, "Engine package failed or changed revision");
        const auto engine_path = engine_result.at("package_path").get<std::string>();
        const auto& engine_receipt = engine_result.at("package_receipt");
        require(engine_path == (output / "engine-package/slice.gcode.3mf").string() && f::is_regular_file(engine_path) &&
                engine_receipt.at("path") == engine_path && engine_receipt.at("revision") == engine_revision &&
                engine_receipt.at("source_sha") == engine_result.at("source_commit") && engine_receipt.at("structurally_verified") == true &&
                engine_receipt.at("physical_print_qualified") == false, "Engine response package identity/evidence mismatch");
        require(engine_result.at("report").at("package") == engine_receipt && engine_result.at("report").at("revision") == engine_revision &&
                engine_receipt.at("archive_sha256") == Studio::PrintPackage::detail::hash_file(engine_path), "Engine receipt differs from report or archive bytes");
        require(f::is_regular_file(engine_result.at("gcode_path").get<std::string>()) && f::is_regular_file(engine_result.at("preview_path").get<std::string>()) &&
                same_authoring(command({{"command", "snapshot"}, {"mesh", false}}).at("document"), engine_before), "Engine package lost artifacts or changed authoring state");
        report["packages"].push_back(engine_path);
        pass("Engine slice_package returns current-revision verified path/receipt only after whole-artifact success");
        verify_x2d_usb_previews(resources, output, stl, catalog, pass);
        no_staging(output);
        report["success"] = true;
    } catch (const std::exception& e) { report["error"] = e.what(); std::cerr << e.what() << '\n'; }
    write(output / "package-integration-tests.json", report.dump(2));
    return report["success"] == true ? 0 : 1;
}
