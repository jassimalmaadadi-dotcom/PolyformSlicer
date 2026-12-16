#include "DocumentSession.hpp"
#include "DocumentTriangleBudget.hpp"
#include "Engine.hpp"
#include "SnapshotResponse.hpp"
#include "SliceStatistics.hpp"
#include "PackageInternal.hpp"
#include "ProfileCatalog.hpp"
#include "PaintSection.hpp"
#include <libslic3r/ExtrusionEntity.hpp>
#include <libslic3r/Format/bbs_3mf.hpp>
#include <libslic3r/Format/STL.hpp>
#include <libslic3r/GCode/GCodeProcessor.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <libslic3r/Preset.hpp>
#include <openssl/evp.h>
#include <cstring>
#include <filesystem>
#include <algorithm>
#include <boost/property_tree/ptree.hpp>
#include <boost/property_tree/xml_parser.hpp>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdlib>
#include <iterator>
#include <functional>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <set>
#include <map>
#include <sstream>
#include <stdexcept>

namespace document_fs = std::filesystem;
using json = nlohmann::json;
namespace {
void require(bool ok,const std::string& reason){if(!ok)throw std::runtime_error(reason);}
void verify_slice_phase_times(const json& report) {
    const auto& timing=report.at("pipeline_wall_seconds");
    double sum=0;
    for(const auto* key:{"setup","apply_validate","process","export_gcode_and_checks","preview_and_report_data","package","finalize_before_report"}) {
        const auto seconds=timing.at(key).get<double>();
        require(std::isfinite(seconds)&&seconds>=0,std::string("Invalid slice phase duration: ")+key);
        sum+=seconds;
    }
    const auto total=timing.at("total_before_report").get<double>();
    require(std::isfinite(total)&&total>=0&&std::abs(total-sum)<1e-6,"Slice phase durations do not add to the measured total");
}
void write(const document_fs::path& p,const std::string& text){std::ofstream f(p);f<<text;if(!f)throw std::runtime_error("Cannot write test evidence");}
template<class F> void reject(F fn,const std::string& name){bool failed=false;try{fn();}catch(const std::exception&){failed=true;}require(failed,"Expected rejection: "+name);}

void write_model_package(const document_fs::path& path,const std::string& xml,const std::string& part="3D/3dmodel.model",const std::string& target="/3D/3dmodel.model",
                         const std::string& settings=R"({"layer_height":"9"})",const std::map<std::string,std::string>& extra={}) {
    mz_zip_archive zip{};require(Slic3r::open_zip_writer(&zip,path.string()),"Cannot write 3MF fixture");
    const std::string rels="<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"model\" Type=\"http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel\" Target=\""+target+"\"/></Relationships>";
    const std::string types="<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"model\" ContentType=\"application/vnd.ms-package.3dmanufacturing-3dmodel+xml\"/></Types>";
    bool ok=true;
    // These foreign vendor files deliberately overlap names read by the Bambu
    // reader even under LoadModel. They must never alter imported geometry or
    // active print settings.
    for(const auto& entry:std::vector<std::pair<std::string,std::string>>{{part,xml},{"_rels/.rels",rels},{"[Content_Types].xml",types},
        {"Metadata/model_settings.config","<config><object id=\"1\"><metadata key=\"extruder\" value=\"99\"/></object></config>"},
        {"Metadata/project_settings.config",settings},{"Metadata/foreign-slicer.settings","printer=foreign;layer_height=9"}})
        ok=mz_zip_writer_add_mem(&zip,entry.first.c_str(),entry.second.data(),entry.second.size(),MZ_DEFAULT_COMPRESSION)&&ok;
    for (const auto& [name, data] : extra)
        ok=mz_zip_writer_add_mem(&zip,name.c_str(),data.data(),data.size(),MZ_DEFAULT_COMPRESSION)&&ok;
    const bool finalized=mz_zip_writer_finalize_archive(&zip),closed=Slic3r::close_zip_writer(&zip);
    require(ok&&finalized&&closed,"Cannot finish 3MF fixture");
}
std::string generic_cube_xml(const std::string& application="Other CAD",const std::string& prefix="") {
    const std::string p=prefix.empty()?"":prefix+":";
    std::ostringstream xml;xml<<"<"<<p<<"model xmlns"<<(prefix.empty()?"":":"+prefix)<<"=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\" unit=\"centimeter\">"
        <<"<"<<p<<"metadata name=\"Application\">"<<application<<"</"<<p<<"metadata><"<<p<<"resources>";
    for(int id=1;id<=2;++id) {
        xml<<"<"<<p<<"object id=\""<<id<<"\" name=\"Cube "<<id<<"\" type=\"model\"><"<<p<<"mesh><"<<p<<"vertices>";
        for(const auto& v:std::vector<std::array<int,3>>{{0,0,0},{1,0,0},{1,1,0},{0,1,0},{0,0,1},{1,0,1},{1,1,1},{0,1,1}})
            xml<<"<"<<p<<"vertex x=\""<<v[0]<<"\" y=\""<<v[1]<<"\" z=\""<<v[2]<<"\"/>";
        xml<<"</"<<p<<"vertices><"<<p<<"triangles>";
        for(const auto& t:std::vector<std::array<int,3>>{{0,2,1},{0,3,2},{4,5,6},{4,6,7},{0,1,5},{0,5,4},{1,2,6},{1,6,5},{2,3,7},{2,7,6},{3,0,4},{3,4,7}})
            xml<<"<"<<p<<"triangle v1=\""<<t[0]<<"\" v2=\""<<t[1]<<"\" v3=\""<<t[2]<<"\"/>";
        xml<<"</"<<p<<"triangles></"<<p<<"mesh></"<<p<<"object>";
    }
    xml<<"<"<<p<<"object id=\"3\" name=\"Two parts\"><"<<p<<"components>"
       <<"<"<<p<<"component objectid=\"1\" transform=\"0 1 0 -1 0 0 0 0 1 2 0 0\"/>"
       <<"<"<<p<<"component objectid=\"2\" transform=\"1 0 0 0 1 0 0 0 1 0 3 0\"/>"
       <<"</"<<p<<"components></"<<p<<"object><"<<p<<"object id=\"4\" name=\"Assembly\"><"<<p<<"components>"
       <<"<"<<p<<"component objectid=\"3\" transform=\"1 0 0 0 1 0 0 0 1 1 0 0\"/>"
       <<"</"<<p<<"components></"<<p<<"object></"<<p<<"resources><"<<p<<"build>"
       <<"<"<<p<<"item objectid=\"4\" transform=\"1 0 0 0 1 0 0 0 1 10 10 0\"/>"
       <<"<"<<p<<"item objectid=\"4\" transform=\"1 0 0 0 1 0 0 0 1 20 10 0\"/>"
       <<"</"<<p<<"build></"<<p<<"model>";
    return xml.str();
}
void verify_generic_3mf(const document_fs::path& resources,const document_fs::path& output,const Slic3r::DynamicPrintConfig& config,
                        const json& provenance,const std::function<void(const std::string&)>& passed,bool slice) {
    {
        Studio::Engine engine(resources.string(), (output/"recovery-work").string());
        auto run = [&](const json& request) { return json::parse(engine.execute(request.dump())); };
        const auto base = run({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
        const auto before = run({{"command","config"}}).at("config");
        const auto path = (output/"invalid-settings.3mf").string();
        auto xml = generic_cube_xml("BambuStudio-02.09.01.70");
        xml.insert(xml.find("<triangle ") + 10, R"(paint_color="8" )");
        write_model_package(path, xml, "3D/3dmodel.model", "/3D/3dmodel.model", "{",
                            {{"Metadata/plate_1.gcode","untrusted"},{"Metadata/plate_1.png","untrusted"}});
        for (const auto* command : {"open","append","validate_3mf_append"}) {
            const auto refused = run({{"command",command},{"path",path},{"offer_geometry_recovery",true},{"mesh",false}});
            require(!refused.at("success").get<bool>() && refused.at("geometry_recovery_available") == true &&
                    !refused.contains("open_token"), "Invalid settings did not require explicit recovery");
        }
        auto snapshot = [&] { return run({{"command","snapshot"},{"mesh",false}}).at("document"); };
        require(snapshot().at("revision") == base.at("revision") && snapshot().at("objects") == base.at("objects"),
                "Offering recovery changed the existing project");
        json request = {{"command","open"},{"path",path},{"options",{{"geometry_only",true}}},{"defer_commit",true},{"mesh",false}};
        const auto staged = run(request);
        require(staged.at("import").at("geometry_only") == true && staged.at("document").at("source_triangle_count") == 48 &&
                staged.at("document").at("dirty") == true && staged.at("document").at("project_loaded") == false &&
                snapshot().at("revision") == base.at("revision"), "Recovery did not stage just the geometry");
        run({{"command","open_discard"}});
        require(snapshot().at("objects") == base.at("objects"), "Discarding a recovered open changed the original project");
        request["command"] = "append"; request.erase("defer_commit");
        require(run(request).at("document").at("objects").size() == 2 && run({{"command","config"}}).at("config") == before,
                "Recovery changed active settings or did not append the assembly");
        require(run({{"command","undo"},{"mesh",false}}).at("document").at("objects") == base.at("objects"),
                "Recovery append did not undo in a single step");

        const auto after_undo = snapshot();
        for (const auto* bad : {R"({"prime_volume":"12","wiping_volume":"18"})", R"({"prime_volume":"not-a-number"})",
                                R"({"wiping_volume":"-1"})", R"({"prime_volume":"0"})", R"({"wiping_volume":["1e999"]})"}) {
            write_model_package(path, xml, "3D/3dmodel.model", "/3D/3dmodel.model", bad);
            for (const auto* command : {"open", "append", "validate_3mf_append"}) {
                const auto refused = run({{"command",command},{"path",path},{"offer_geometry_recovery",true},{"mesh",false}});
                require(refused.at("success") == false && refused.at("geometry_recovery_available") == true &&
                        !refused.contains("open_token") && snapshot() == after_undo && run({{"command","config"}}).at("config") == before,
                        "Legacy prime-volume error bypassed recovery or changed the project");
            }
        }
        const std::string header = R"(<model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06" requiredextensions="p" unit="centimeter">)";
        const auto mesh = xml.substr(xml.find("<object "), xml.find("</object>") + 9 - xml.find("<object "));
        const auto linked = header + "<resources>" + mesh + "</resources><build/></model>";
        const std::string rels = R"(<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="r1" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" Target="/3D/Objects/a.model"/></Relationships>)";
        auto linked_project = [&](const std::string& target, int id) {
            const auto main = header + R"(<metadata name="Application">BambuStudio-02.09.01.70</metadata><resources><object id="1"><components><component p:path=")" +
                target + "\" objectid=\"" + std::to_string(id) + R"("/></components></object></resources><build><item objectid="1"/></build></model>)";
            write_model_package(path, main, "3D/3dmodel.model", "/3D/3dmodel.model", R"({"layer_height":{}})",
                                {{"3D/Objects/a.model",linked},{"3D/_rels/3dmodel.model.rels",rels}});
        };
        request["command"] = "open";
        const auto previous = snapshot();
        for (const auto* target : {"https://invalid.test/a.model","/3D/Objects/../a.model","/3D/Objects/missing.model","/3D/Objects/a.model"}) {
            linked_project(target, 2);
            reject([&] { run(request); }, "unsafe or missing linked mesh");
            require(snapshot().at("revision") == previous.at("revision"), "Failed recovery changed the document");
        }
        linked_project("/3D/Objects/a.model", 1);
        const auto recovered = run(request).at("document");
        require(recovered.at("source_triangle_count") == 12 && recovered.at("objects").size() == 1 &&
                run({{"command","config"}}).at("config") == before, "A linked object ID collided with the build object's ID");
        passed("3MF explicit recovery: invalid settings, deferred discard, append and undo, local scoped mesh links, stale preview discarded");
    }
    Studio::DocumentSession model;model.configure_paths(resources.string(),(output/"generic-work").string());model.apply_config(config,provenance.dump());
    const auto original_config=model.config_json();
    auto xml=generic_cube_xml("PrusaSlicer-2.9.0","core");
    write_model_package(output/"generic-components.3mf",xml,"Models/Assembly Part.MODEL","/models/assembly%20part.model");
    const auto opened=json::parse(model.import_file((output/"generic-components.3mf").string()));
    require(opened["profile"]["kind"]=="generic_3mf"&&opened["dirty"]==true&&opened["project_loaded"]==false,"generic model incorrectly treated as saved Bambu project");
    require(model.config_json()==original_config,"foreign 3MF changed active profile settings");
    require(!opened["warnings"].empty(),"foreign settings notice absent");
    require(opened["source_triangle_count"]==48,"generic component geometry or build instances lost");
    require(opened["objects"].size()==1&&opened["objects"][0]["volumes"].size()==2&&opened["objects"][0]["instances"].size()==2,"nested assembly parts/instances were not retained");
    require(opened["objects"][0]["bounds"]["min"]==json::array({110.0,100.0,0.0})&&opened["objects"][0]["bounds"]["max"]==json::array({230.0,140.0,10.0}),"generic units or nested/build placement changed");
    // A staged/Engine caller can avoid the duplicate snapshot without changing
    // import metadata or the committed document; direct callers retain snapshots.
    const auto metadata=json::parse(model.import_file((output/"generic-components.3mf").string(),true,{}, {}, false));
    require(metadata.at("import")==opened.at("import") && !metadata.contains("objects") && !metadata.contains("geometry_token"),
            "metadata-only import unexpectedly includes a snapshot or changes its summary");
    const auto committed=json::parse(model.snapshot_json(false));
    require(committed["source_triangle_count"]==opened["source_triangle_count"] &&
            committed["objects"].size()==opened["objects"].size() &&
            committed["objects"][0]["bounds"]==opened["objects"][0]["bounds"] && model.config_json()==original_config,
            "metadata-only import changed the committed geometry or config");
    write(output/"generic-before.json",opened.dump(2));passed("generic 3MF units, nested component rotation, multipart assembly, repeated build items and package paths");
    // Default namespace, conventional path, and a common CAD application label
    // exercise a second producer style without interpreting producer settings.
    auto cad_xml=generic_cube_xml("Microsoft 3D Builder");std::size_t id_position=0;
    while((id_position=cad_xml.find("id=\"4\"",id_position))!=std::string::npos){cad_xml.replace(id_position,6,"id=\"2147483647\"");id_position+=15;}
    write_model_package(output/"generic-cad.3mf",cad_xml);
    const auto cad=json::parse(model.import_file((output/"generic-cad.3mf").string()));
    require(cad["objects"][0]["bounds"]==opened["objects"][0]["bounds"]&&model.config_json()==original_config,"CAD-style generic import differs");
    Studio::DocumentSession precise;precise.configure_paths(resources.string(),(output/"generic-precision-work").string());precise.apply_config(config,provenance.dump());
    auto precision_xml=generic_cube_xml();std::size_t position=0;
    while((position=precision_xml.find("x=\"1\"",position))!=std::string::npos){precision_xml.replace(position,5,"x=\"1.00005\"");position+=11;}
    precision_xml.insert(precision_xml.rfind("<item ")+6,"printable=\"false\" ");
    write_model_package(output/"generic-precision.3mf",precision_xml);
    const auto precision=json::parse(precise.import_file((output/"generic-precision.3mf").string()));
    require(precision["source_triangle_count"]==48&&precision["objects"][0]["instances"][1]["printable"]==false,"float precision boundary or non-printable build item lost");
    passed("generic producer styles retain active profile, precision, printability, settings notice and unsaved state");
    const auto before=model.snapshot_json();const auto revision=model.revision();
    const auto invalid=[&](const std::string& name,std::string text){write_model_package(output/(name+".3mf"),text);reject([&]{model.import_file((output/(name+".3mf")).string());},name);require(model.revision()==revision&&model.snapshot_json()==before,"failed generic import mutated previous document: "+name);};
    auto bad=generic_cube_xml();bad.replace(bad.find("v1=\"0\""),6,"v1=\"999\"");invalid("generic-bad-index",bad);
    bad=generic_cube_xml();bad.replace(bad.find("objectid=\"3\""),12,"objectid=\"4\"");invalid("generic-cycle",bad);
    bad=generic_cube_xml();bad.replace(bad.find("0 1 0 -1 0 0 0 0 1 2 0 0"),24,"0 1");invalid("generic-bad-transform",bad);
    {
        // Colour/material references and production UUIDs (Shapr3D, CAD tools)
        // are ignored like desktop does; the geometry is the plain cube's.
        auto coloured=generic_cube_xml();coloured.insert(coloured.find("<triangle ")+10,"pid=\"9\" p1=\"0\" ");
        coloured.insert(coloured.find("<object ")+8,"p:UUID=\"a5d143f7-27d4-4ed0-c912-82170cc2d622\" ");
        coloured.insert(coloured.find("<model ")+7,"xmlns:p=\"http://schemas.microsoft.com/3dmanufacturing/production/2015/06\" ");
        write_model_package(output/"generic-color-material.3mf",coloured);
        Studio::DocumentSession tolerant;tolerant.configure_paths(resources.string(),(output/"generic-color-work").string());tolerant.apply_config(config,provenance.dump());
        const auto imported=json::parse(tolerant.import_file((output/"generic-color-material.3mf").string()));
        require(imported["source_triangle_count"]==opened["source_triangle_count"]&&imported["objects"][0]["bounds"]==opened["objects"][0]["bounds"],
                "colour references changed the imported geometry");
        passed("generic 3MF: colour/material references and production UUIDs are ignored, geometry kept");
    }
    {
        auto bare = generic_cube_xml("JSCAD");
        const std::string xmlns = " xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\"";
        bare.erase(bare.find(xmlns), xmlns.size());
        bare.insert(bare.find("<object "), "<basematerials id=\"0\"><base name=\"mat0\" displaycolor=\"#FFA000FF\"/></basematerials>");
        bare.insert(bare.find("<object ") + 8, "pid=\"0\" pindex=\"0\" ");
        const auto path = output / "generic-jscad.3mf";
        write_model_package(path, bare);
        Studio::DocumentSession jscad;
        jscad.configure_paths(resources.string(), (output / "generic-jscad-work").string());
        jscad.apply_config(config, provenance.dump());
        const auto imported = json::parse(jscad.import_file(path.string()));
        require(imported["profile"]["kind"] == "generic_3mf" && jscad.config_json() == original_config,
                "Namespace-free 3MF changed the project's slicing setup");
        require(imported["source_triangle_count"] == opened["source_triangle_count"] &&
                imported["objects"][0]["bounds"] == opened["objects"][0]["bounds"],
                "Namespace-free 3MF lost mesh geometry or placement");
        auto foreign = bare;
        foreign.insert(foreign.find("<model") + 6, " xmlns=\"https://foreign.example/model\"");
        invalid("generic-unsupported-root-namespace", foreign);
        auto required_extension = bare;
        required_extension.insert(required_extension.find("<model") + 6, " xmlns:p=\"https://foreign.example/extension\" requiredextensions=\"p\"");
        invalid("generic-bare-required-extension", required_extension);
        auto wrong_geometry = bare;
        wrong_geometry.insert(wrong_geometry.find("<vertices") + 9, " xmlns=\"https://foreign.example/model\"");
        invalid("generic-bare-nested-namespace", wrong_geometry);
        passed("namespace-free JSCAD 3MF imports mesh and placement, with namespace and extension validation intact");
    }
    bad=generic_cube_xml();bad.replace(bad.find("<vertices>"),10,"<vertices xmlns=\"https://foreign.example/model\">");invalid("generic-foreign-namespace",bad);
    bad=generic_cube_xml();bad.insert(bad.find("<triangle ")+10,"v1=\"7\" ");invalid("generic-duplicate-attribute",bad);
    bad=generic_cube_xml();bad.insert(bad.find("<resources>"),"<metadata name=\"deep\">");
    const auto deep_position=bad.find("<resources>");std::string nested;for(int i=0;i<65;++i)nested+="<deep>";for(int i=0;i<65;++i)nested+="</deep>";nested+="</metadata>";bad.insert(deep_position,nested);invalid("generic-excessive-depth",bad);
    invalid("generic-entity-declaration","<!DOCTYPE model [<!ENTITY value \"9\">]>"+generic_cube_xml());
    write_model_package(output/"generic-unsafe-path.3mf",generic_cube_xml(),"3D/3dmodel.model","/%2e%2e/3D/3dmodel.model");
    reject([&]{model.import_file((output/"generic-unsafe-path.3mf").string());},"encoded archive traversal");
    require(model.revision()==revision&&model.snapshot_json()==before,"unsafe model path mutated previous document");
    invalid("generic-malformed-xml","<model>");
    passed("generic malformed XML, vertex reference, cycle, transform, namespace and unsupported material reject atomically");
    const auto saved=json::parse(model.save_project((output/"generic-native.3mf").string()));require(saved["semantic_roundtrip_verified"]==true,"generic export failed semantic reopen");
    Studio::DocumentSession reopened;reopened.configure_paths(resources.string(),(output/"generic-reopen-work").string());const auto native=json::parse(reopened.import_file((output/"generic-native.3mf").string()));
    require(native["profile"]["kind"]=="bambu_3mf"&&native["dirty"]==false&&native["objects"][0]["bounds"]==cad["objects"][0]["bounds"],"generic native project reopen changed geometry/state");
    require(native["plates"][0]["objects_and_instances"].size()==2,"generic repeated-instance plate membership lost on save/reopen");
    passed("generic model saves and reopens as a verified Bambu project");
    // One translated component per object reaches the pinned reader's
    // single-volume origin normalization. Include two instances and a scaled,
    // rotated second build transform so adding offsets in world axes is wrong.
    auto single_xml=generic_cube_xml();
    const std::string second_component="<component objectid=\"2\" transform=\"1 0 0 0 1 0 0 0 1 0 3 0\"/>";
    const auto second_position=single_xml.find(second_component);require(second_position!=std::string::npos,"Single-volume fixture component is absent");
    single_xml.erase(second_position,second_component.size());
    const std::string second_build="1 0 0 0 1 0 0 0 1 20 10 0";
    const auto build_position=single_xml.find(second_build);require(build_position!=std::string::npos,"Single-volume fixture build item is absent");
    single_xml.replace(build_position,second_build.size(),"0 2 0 -1 0 0 0 0 1 20 10 0");
    const auto single_path=output/"generic-single-volume.3mf";write_model_package(single_path,single_xml);
    Studio::DocumentSession single;single.configure_paths(resources.string(),(output/"generic-single-work").string());single.apply_config(config,provenance.dump());
    const auto single_before=json::parse(single.import_file(single_path.string()));
    require(single_before["objects"].size()==1&&single_before["objects"][0]["volumes"].size()==1&&single_before["objects"][0]["instances"].size()==2,
            "Single-volume component fixture lost structure");
    require(single_before["objects"][0]["bounds"]["min"]==json::array({120.0,100.0,0.0})&&single_before["objects"][0]["bounds"]["max"]==json::array({200.0,160.0,10.0}),
            "Single-volume normalization changed generic world placement");
    require(single_before["objects"][0]["instances"][0]["offset_mm"]==json::array({125.0,105.0,5.0})&&
            single_before["objects"][0]["instances"][1]["offset_mm"]==json::array({195.0,150.0,5.0}),"Single-volume normalization did not compose each instance transform");
    require(single.config_json()==original_config,"Single-volume normalization changed active settings");
    const auto single_native=output/"generic-single-native.3mf";
    require(json::parse(single.save_project(single_native.string()))["semantic_roundtrip_verified"]==true,"Single-volume generic model failed strict transform/geometry round trip");
    Studio::DocumentSession single_reopened;single_reopened.configure_paths(resources.string(),(output/"generic-single-reopen-work").string());
    const auto single_after=json::parse(single_reopened.import_file(single_native.string()));
    require(single_after["objects"][0]["bounds"]==single_before["objects"][0]["bounds"],"Single-volume reopen changed world bounds");
    for(std::size_t instance=0;instance<2;++instance)for(const auto* field:{"offset_mm","rotation_degrees","scale"}) {
        const auto a=single_after["objects"][0]["instances"][instance][field].get<std::array<double,3>>();
        const auto b=single_before["objects"][0]["instances"][instance][field].get<std::array<double,3>>();
        for(int axis=0;axis<3;++axis)require(std::abs(a[axis]-b[axis])<1e-8,"Single-volume reopen changed instance transform decomposition");
    }
    passed("generic single-volume component origin canonicalization preserves rotated/scaled instances and strict save/reopen");
    if(slice){reopened.prepare_operation();const auto result=reopened.slice((output/"generic-slice").string(),2);write(output/"generic-slice-result.json",result.report_json);require(result.success,"generic model slice failed: "+result.error);require(document_fs::file_size(result.gcode_path)>0,"generic slice produced no G-code");passed("generic imported model slices and exports real local G-code after save/reopen");}
}

// Independent upstream archive inspection verifies exact annotation payloads
// and part identity, beyond the native snapshot's painted/not-painted flags.
struct ArchiveModel {
    Slic3r::Model model;
    Slic3r::DynamicPrintConfig config;
    Slic3r::PlateDataPtrs plates;
    std::vector<Slic3r::Preset*> presets;
    Slic3r::BBLProject project;
    explicit ArchiveModel(const document_fs::path& path) {
        Slic3r::ConfigSubstitutionContext substitutions(Slic3r::ForwardCompatibilitySubstitutionRule::Disable);
        bool bambu = false; Slic3r::Semver version;
        const auto strategy = Slic3r::LoadStrategy::LoadModel | Slic3r::LoadStrategy::LoadConfig |
                              Slic3r::LoadStrategy::LoadAuxiliary | Slic3r::LoadStrategy::AddDefaultInstances |
                              Slic3r::LoadStrategy::CheckVersion | Slic3r::LoadStrategy::Silence;
        try {
            require(Slic3r::load_bbs_3mf(path.string().c_str(), &config, &substitutions, &model, &plates,
                    &presets, &bambu, &version, nullptr, strategy, &project) && bambu, "Cannot inspect Bambu archive");
        } catch (...) { clear_owned(); throw; }
    }
    void clear_owned() {
        Slic3r::release_PlateData_list(plates);
        for(auto* p:presets)delete p;presets.clear();
        for(auto* p:project.profiles)delete p;project.profiles.clear();
    }
    ~ArchiveModel(){clear_owned();}
    ArchiveModel(const ArchiveModel&)=delete;
    void save(const document_fs::path& path, bool cached_preview = false) {
        Slic3r::StoreParams params;const auto filename=path.string();params.path=filename.c_str();
        Slic3r::ThumbnailData preview;
        Slic3r::PlateBBoxData bounds;
        if(cached_preview) {
            require(plates.size()==1,"Cached preview fixture needs one plate");
            // The pinned writer downsamples main thumbnails to 128x128.
            preview.set(128,128);std::fill(preview.pixels.begin(),preview.pixels.end(),160);
            plates[0]->plate_thumbnail=preview;
            plates[0]->no_light_thumbnail_file="cached-preview";
            plates[0]->top_file="cached-preview";plates[0]->pick_file="cached-preview";
            plates[0]->pattern_bbox_file="cached-bounds";
            params.thumbnail_data={&preview};params.no_light_thumbnail_data={&preview};
            params.top_thumbnail_data={&preview};params.pick_thumbnail_data={&preview};
            bounds.bbox_all={0,0,10,10};bounds.first_layer_time=123;
            bounds.bbox_objs.push_back({1,{0,0,10,10},100.0f,0.2f,"Old geometry"});
            params.id_bboxes={&bounds};
        }
        params.model=&model;params.config=&config;params.plate_data_list=plates;
        params.project_presets=presets;params.project=&project;
        params.strategy=Slic3r::SaveStrategy::Zip64|Slic3r::SaveStrategy::Silence;
        require(Slic3r::store_bbs_3mf(params),"Cannot write duplicate regression fixture");
    }
};

void verify_variable_device_rows(const document_fs::path& resources, const document_fs::path& output,
                                 const document_fs::path& original, Studio::ProfileCatalog& catalog,
                                 const std::function<void(const std::string&)>& passed) {
    using namespace Slic3r;
    constexpr auto key = "filament_dev_ams_drying_temperature";
    const std::string pla = "Bambu PLA Matte @BBL P2S 0.6 nozzle";
    const std::string nylon = "Bambu PA6-CF @BBL P2S 0.6 nozzle";
    json selection = {{"printer", "Bambu Lab P2S 0.6 nozzle"}, {"process", "0.30mm Standard @BBL P2S 0.6 nozzle"},
                      {"filaments", {pla, nylon}}};
    ArchiveModel fixture(original);
    fixture.config = catalog.compose(selection, false).config;
    auto& temperatures = fixture.config.option<ConfigOptionFloats>(key)->values;
    require(temperatures.size() == 12, "Expected eight PLA and four nylon device settings");
    temperatures[6] = 37;
    temperatures[7] = 39;
    const auto authored = temperatures;
    const auto source = output / "mixed-device-widths.3mf";
    fixture.save(source);

    Studio::DocumentSession document;
    document.configure_paths(resources.string(), (output / "mixed-device-work").string());
    document.import_file(source.string(), true, {}, {}, false);
    auto edit = [&](const json& next) {
        const auto profile = catalog.compose(next);
        document.apply_profile_edit(profile.config, profile.metadata.dump(), nullptr, false, document.revision());
    };
    selection["filaments"] = {pla, pla};
    edit(selection);
    const auto expected = catalog.compose(selection, false).config;
    auto expected_temperatures = expected.option<ConfigOptionFloats>(key)->values;
    std::copy_n(authored.begin(), 8, expected_temperatures.begin());
    require(document.config_copy().option<ConfigOptionFloats>(key)->values == expected_temperatures,
            "Replacing the short preset lost the retained PLA's last two device settings");
    require(document.undo() && document.config_copy().option<ConfigOptionFloats>(key)->values == authored,
            "Undo did not restore the original twelve cells");

    selection["filaments"] = {pla, nylon, pla};
    edit(selection);
    expected_temperatures = catalog.compose(selection, false).config.option<ConfigOptionFloats>(key)->values;
    std::copy(authored.begin(), authored.end(), expected_temperatures.begin());
    const auto saved = output / "three-mixed-device-widths.3mf";
    require(json::parse(document.save_project(saved.string())).at("semantic_roundtrip_verified") == true,
            "Mixed-length device settings failed editable export");
    document.import_file(saved.string(), true, {}, {}, false);
    require(document.config_copy().option<ConfigOptionFloats>(key)->values == expected_temperatures,
            "Three-slot edit or reopen changed the eight/four/eight named preset rows");
    (void)document.presentation_config_json();
    // Ten cells could be split evenly into five and five, but neither
    // selected preset nor their legacy schema has five entries.
    fixture.config.option<ConfigOptionFloats>(key)->values.resize(10);
    const auto ambiguous = output / "unidentified-device-widths.3mf";
    fixture.save(ambiguous);
    const auto revision = document.revision();
    bool rejected = false;
    try { document.import_file(ambiguous.string(), true, {}, {}, false); }
    catch (const std::exception& error) {
        rejected = std::string(error.what()).find("match the saved drying settings") != std::string::npos;
    }
    require(rejected && document.revision() == revision &&
            document.config_copy().option<ConfigOptionFloats>(key)->values == expected_temperatures,
            "An unidentifiable drying table was guessed or replaced the open project");
    passed("Variable device rows preserve exact per-slot overrides, undo and editable reopen");

    // The resolved config supplies full device settings for a single preset
    // and one cell per preset when adding a second material.
    const std::string generic = "Generic PLA @BBL H2C 0.4 nozzle";
    const std::string basic = "Bambu PLA Basic @BBL H2C";
    json h2c = {{"printer", "Bambu Lab H2C 0.4 nozzle"}, {"process", "0.20mm Standard @BBL H2C"},
                {"filaments", {generic}}};
    auto one = catalog.compose(h2c);
    auto* saved_temperatures = one.config.option<ConfigOptionFloats>(key);
    require(saved_temperatures->size() == 8, "Expected full device settings on the initial material");
    saved_temperatures->values[6] = 37;

    Studio::DocumentSession fresh;
    fresh.configure_paths(resources.string(), (output / "added-device-row-work").string());
    fresh.apply_config(one.config, one.metadata.dump());
    h2c["filaments"] = {generic, basic};
    const auto added = catalog.compose(h2c);
    fresh.apply_profile_edit(added.config, added.metadata.dump(), nullptr, false, fresh.revision());
    auto expected_added = catalog.compose(h2c, false).config.option<ConfigOptionFloats>(key)->values;
    expected_added[6] = 37;
    require(fresh.config_copy().option<ConfigOptionFloats>(key)->values == expected_added,
            "Adding a material compacted its dryer settings alongside the retained full row");

    h2c["filaments"] = {basic, basic};
    const auto current = fresh.config_copy();
    const auto untouched_color = current.option<ConfigOptionStrings>("filament_colour")->values[1];
    h2c["overrides"] = {{"filament_colour", "#218959;" + untouched_color}};
    const auto synced = catalog.compose(h2c);
    fresh.apply_profile_edit(synced.config, synced.metadata.dump(), nullptr, false, fresh.revision(), true, 0, 0, 0, {1});
    h2c.erase("overrides");
    const auto expected_synced = catalog.compose(h2c, false).config;
    require(fresh.config_copy().option<ConfigOptionFloats>(key)->values ==
            expected_synced.option<ConfigOptionFloats>(key)->values,
            "AMS Sync could not replace the first material after appending the second");
    passed("Adding and syncing materials preserves identifiable full device rows");

    selection["filaments"] = {pla, nylon};
    fixture.config = catalog.compose(selection, false).config;
    require(fixture.config.option<ConfigOptionStrings>("filament_extruder_variant")->size() > 2,
            "Compact device fixture requires expanded authoring variants");
    const std::vector<double> compact{37, 79};
    fixture.config.option<ConfigOptionFloats>(key)->values = compact;
    const auto compact_source = output / "compact-device-rows.3mf";
    fixture.save(compact_source);

    Studio::DocumentSession compact_document;
    compact_document.configure_paths(resources.string(), (output / "compact-device-work").string());
    compact_document.import_file(compact_source.string(), true, {}, {}, false);
    require(compact_document.config_copy().option<ConfigOptionFloats>(key)->values == compact,
            "Opening the compact device rows changed their values");
    selection["filaments"] = {pla, nylon, pla};
    const auto compact_edit = catalog.compose(selection);
    compact_document.apply_profile_edit(compact_edit.config, compact_edit.metadata.dump(), nullptr, false, compact_document.revision());
    auto compact_expected = compact_edit.config.option<ConfigOptionFloats>(key)->values;
    require(compact_expected.size() == 3, "Expected one resolved device cell per new material");
    std::copy(compact.begin(), compact.end(), compact_expected.begin());
    const auto compact_after = compact_document.config_copy().option<ConfigOptionFloats>(key)->values;
    require(compact_after == compact_expected,
            "Adding a material to compact device settings yielded " + std::to_string(compact_after.size()) +
            " cells instead of three");
    (void)compact_document.presentation_config_json();
    const auto compact_saved = output / "compact-device-rows-saved.3mf";
    require(json::parse(compact_document.save_project(compact_saved.string())).at("semantic_roundtrip_verified") == true,
            "Compact device rows failed editable export");
    compact_document.import_file(compact_saved.string(), true, {}, {}, false);
    require(compact_document.config_copy().option<ConfigOptionFloats>(key)->values == compact_expected,
            "Reopening the compact device rows changed their values");
    passed("Compact device rows remain compact across append, save, and reopen");
}

void verify_inactive_fast_purge_default(const document_fs::path& resources, const document_fs::path& output,
                                        const document_fs::path& original, Studio::ProfileCatalog& catalog,
                                        const std::function<void(const std::string&)>& passed) {
    using namespace Slic3r;
    const json selection = {{"printer", "Bambu Lab X2D 0.4 nozzle"}, {"process", "0.20mm Standard @BBL X2D"},
                            {"filaments", {"Generic PLA @BBL X2D 0.4 nozzle", "Generic PETG @BBL X2D 0.4 nozzle"}}};
    ArchiveModel fixture(original);
    fixture.config = catalog.compose(selection, false).config;
    require(fixture.config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->size() == 2 &&
            fixture.config.option<ConfigOptionStrings>("filament_extruder_variant")->size() > 2,
            "Fast purge fixture requires two nozzles and unresolved variant rows");
    fixture.config.set_key_value("support_fast_purge_mode", new ConfigOptionBool(false));
    fixture.config.set_key_value("prime_volume_mode", new ConfigOptionEnum<PrimeVolumeMode>(pvmDefault));

    const auto archive = [&](const char* name, std::vector<double> multiplier, bool supported, PrimeVolumeMode mode) {
        fixture.config.option<ConfigOptionBool>("support_fast_purge_mode")->value = supported;
        fixture.config.option<ConfigOptionEnum<PrimeVolumeMode>>("prime_volume_mode")->value = mode;
        fixture.config.set_key_value("flush_multiplier_fast", new ConfigOptionFloats(std::move(multiplier)));
        const auto path = output / name;
        fixture.save(path);
        return path;
    };
    const auto compact = archive("inactive-fast-purge.3mf", {1.2}, false, pvmDefault);
    const auto nondefault = archive("nondefault-fast-purge.3mf", {1.0}, false, pvmDefault);
    const auto enabled = archive("enabled-fast-purge.3mf", {1.2}, true, pvmDefault);
    const auto active = archive("active-fast-purge.3mf", {1.2}, false, pvmFast);
    const auto explicit_slots = archive("explicit-fast-purge.3mf", {0.85, 1.35}, false, pvmDefault);

    Studio::DocumentSession document;
    document.configure_paths(resources.string(), (output / "inactive-fast-purge-work").string());
    document.import_file(compact.string());
    const auto working_multiplier = [&] {
        return json::parse(document.presentation_config_json()).at("config").at("flush_multiplier_fast");
    };
    require(working_multiplier() == "1.2,1.2", "Compact inactive default did not expand in the working view");
    const auto saved = output / "retained-compact-fast-purge.3mf";
    require(json::parse(document.save_project(saved.string())).at("semantic_roundtrip_verified") == true,
            "Compact inactive default could not be saved with original settings");
    require(ArchiveModel(saved).config.option<ConfigOptionFloats>("flush_multiplier_fast")->values == std::vector<double>{1.2},
            "An editable project must keep the authored fast purge singleton");
    document.import_file(saved.string());
    require(working_multiplier() == "1.2,1.2", "Compact inactive default could not reopen");
    const auto stable = json::parse(document.snapshot_json());
    for (const auto& rejected : {nondefault, enabled, active}) {
        bool refused_purge_extent = false;
        try { document.import_file(rejected.string()); }
        catch (const std::exception& error) {
            refused_purge_extent = std::string(error.what()).find("purge nozzle cardinality for flush_multiplier_fast") != std::string::npos;
        }
        require(refused_purge_extent && json::parse(document.snapshot_json()) == stable,
                "Ambiguous fast purge data must still be refused atomically");
    }
    document.import_file(explicit_slots.string());
    require(working_multiplier() == "0.85,1.35", "Explicit per-nozzle fast purge values changed");
    passed("Inactive compact fast purge default preserves exact authored data and strict active nozzle extents");
}

void verify_solid_display_mesh(const document_fs::path& resources,const document_fs::path& output,
                              const Slic3r::DynamicPrintConfig& config,const json& provenance,
                              const std::function<void(const std::string&)>& passed) {
    Studio::DocumentSession model;model.configure_paths(resources.string(),(output/"display-work").string());
    model.apply_config(config,provenance.dump());model.import_file((resources/"model/3DBenchy.stl").string(),false);
    model.save_project((output/"display-before.3mf").string());
    const auto original=json::parse(model.snapshot_json());
    const auto display=json::parse(model.snapshot_json(true,120000));
    require(display["source_triangle_count"]==225154,"Real Benchy fixture changed");
    require(display["display_triangle_count"].get<std::size_t>()<=120000,"Display exceeds its triangle budget");
    require(display["meshes"].size()==1,"Display omitted a Benchy part");
    const auto& vertices=display["meshes"][0]["vertices"];
    using Point=std::array<double,3>;using Edge=std::pair<Point,Point>;
    std::map<Edge,std::size_t> edges;double signed_volume=0;
    Point low={1e100,1e100,1e100},high={-1e100,-1e100,-1e100};
    for(std::size_t index=0;index<vertices.size();index+=18) {
        Point p[3];
        for(int c=0;c<3;++c)for(int axis=0;axis<3;++axis) {
            const auto coordinate=vertices[index+c*6+axis].get<double>();
            require(std::isfinite(coordinate),"Display contains non-finite geometry");p[c][axis]=coordinate;
            low[axis]=std::min(low[axis],coordinate);high[axis]=std::max(high[axis],coordinate);
        }
        for(int c=0;c<3;++c) {
            const auto a=p[c],b=p[(c+1)%3];++edges[a<b?Edge{a,b}:Edge{b,a}];
        }
        signed_volume+=(p[0][0]*(p[1][1]*p[2][2]-p[1][2]*p[2][1])+p[0][1]*(p[1][2]*p[2][0]-p[1][0]*p[2][2])+p[0][2]*(p[1][0]*p[2][1]-p[1][1]*p[2][0]))/6;
    }
    std::map<std::size_t,std::size_t> edge_counts;
    for(const auto& edge:edges)++edge_counts[edge.second];
    write(output/"display-edge-counts.json",json(edge_counts).dump(2));
    write(output/"display-mesh.json",display.dump());
    // Removing zero-area triangles can leave collinear T-junctions without
    // removing any surface. Split those boundaries at their existing vertices
    // and require every resulting segment to pair; a real gap still fails.
    std::set<Point> boundary_points;std::map<Edge,std::size_t> boundary_segments;
    for(const auto& edge:edges) {
        require(edge.second==1 || edge.second==2,"Simplified display has a non-manifold edge");
        if(edge.second==1) { boundary_points.insert(edge.first.first);boundary_points.insert(edge.first.second); }
    }
    for(const auto& edge:edges)if(edge.second==1) {
        const auto& a=edge.first.first;const auto& b=edge.first.second;
        const Slic3r::Vec3d ab(b[0]-a[0],b[1]-a[1],b[2]-a[2]);
        require(ab.squaredNorm()>0,"Display has a collapsed boundary edge");
        std::vector<std::pair<double,Point>> cuts={{0,a},{1,b}};
        for(const auto& p:boundary_points) {
            const Slic3r::Vec3d ap(p[0]-a[0],p[1]-a[1],p[2]-a[2]);const auto t=ap.dot(ab)/ab.squaredNorm();
            if(t>0 && t<1 && (ap-ab*t).norm()<1e-9)cuts.push_back({t,p});
        }
        std::sort(cuts.begin(),cuts.end());
        for(std::size_t i=1;i<cuts.size();++i) {
            const auto& p=cuts[i-1].second;const auto& q=cuts[i].second;
            if(p!=q)++boundary_segments[p<q?Edge{p,q}:Edge{q,p}];
        }
    }
    for(const auto& segment:boundary_segments)require(segment.second==2,"Simplified Benchy display has an uncovered boundary segment");
    require(json::parse(model.snapshot_json())==original,"Display generation changed document/history/settings");
    model.save_project((output/"display-after.3mf").string());
    ArchiveModel before(output/"display-before.3mf"),after(output/"display-after.3mf");
    const auto& a=before.model.objects.at(0)->volumes.at(0)->mesh().its;
    const auto& b=after.model.objects.at(0)->volumes.at(0)->mesh().its;
    require(a.vertices.size()==b.vertices.size() && a.indices.size()==b.indices.size(),"Display changed saved source geometry counts");
    for(std::size_t i=0;i<a.vertices.size();++i)for(int axis=0;axis<3;++axis)
        require(a.vertices[i][axis]==b.vertices[i][axis],"Display changed a saved source vertex");
    for(std::size_t i=0;i<a.indices.size();++i)for(int c=0;c<3;++c)
        require(a.indices[i][c]==b.indices[i][c],"Display changed a saved source face");
    const auto source_volume=std::abs(Slic3r::its_volume(a));
    require(source_volume>0 && std::abs(std::abs(signed_volume)-source_volume)/source_volume<0.001,"Display lost Benchy volume accuracy");
    for(int axis=0;axis<3;++axis) {
        require(std::abs(low[axis]-original["objects"][0]["bounds"]["min"][axis].get<double>())<0.2,"Display lost model minimum bounds");
        require(std::abs(high[axis]-original["objects"][0]["bounds"]["max"][axis].get<double>())<0.2,"Display lost model maximum bounds");
    }
    write(output/"display-mesh-evidence.json",json({{"source_triangles",a.indices.size()},
        {"display_triangles",display["display_triangle_count"]},{"all_display_edges_paired",true},
        {"source_vertices_and_faces_identical",true},{"relative_volume_error",std::abs(std::abs(signed_volume)-source_volume)/source_volume}}).dump(2));
    passed("real Benchy solid display is closed/bounded/accurate and preserves every original saved vertex and face");
}

void require_same_parts(const Slic3r::ModelObject& source,const Slic3r::ModelObject& copy, bool fresh_guids = true) {
    require(source.volumes.size()==copy.volumes.size(),"Duplicate changed volume count");
    require(Studio::ProfileCatalog::serialized_options(source.config.get())==Studio::ProfileCatalog::serialized_options(copy.config.get()),"Duplicate changed object configuration");
    require(source.layer_height_profile.get()==copy.layer_height_profile.get(),"Duplicate changed adaptive layers");
    require(source.layer_config_ranges.size()==copy.layer_config_ranges.size(),"Duplicate changed height-range settings");
    auto right=copy.layer_config_ranges.begin();
    for(const auto& left:source.layer_config_ranges){require(left.first==right->first&&Studio::ProfileCatalog::serialized_options(left.second.get())==Studio::ProfileCatalog::serialized_options(right->second.get()),"Duplicate changed height-range settings");++right;}
    require(source.printable==copy.printable,"Duplicate changed object printability");
    std::set<std::string> guids;
    for(const auto* volume:source.volumes)if(!volume->part_guid().empty())guids.insert(volume->part_guid());
    for(std::size_t v=0;v<source.volumes.size();++v){
        const auto& a=*source.volumes[v];const auto& b=*copy.volumes[v];
        require(a.type()==b.type()&&a.name==b.name&&a.extruder_id()==b.extruder_id(),"Duplicate changed part role/name/material");
        require(Studio::ProfileCatalog::serialized_options(a.config.get())==Studio::ProfileCatalog::serialized_options(b.config.get()),"Duplicate changed part configuration");
        require(a.get_matrix().matrix().isApprox(b.get_matrix().matrix(),1e-10),"Duplicate changed part transform");
        const auto& am=a.mesh().its;const auto& bm=b.mesh().its;
        require(am.vertices.size()==bm.vertices.size()&&am.indices.size()==bm.indices.size(),"Duplicate changed source geometry size");
        for(std::size_t i=0;i<am.vertices.size();++i)require(am.vertices[i].isApprox(bm.vertices[i],1e-6),"Duplicate changed source vertex");
        for(std::size_t i=0;i<am.indices.size();++i){
            require((am.indices[i].array()==bm.indices[i].array()).all(),"Duplicate changed source triangle");
            require(a.supported_facets.get_triangle_as_string(int(i))==b.supported_facets.get_triangle_as_string(int(i)),"Duplicate changed support paint");
            require(a.seam_facets.get_triangle_as_string(int(i))==b.seam_facets.get_triangle_as_string(int(i)),"Duplicate changed seam paint");
            require(a.mmu_segmentation_facets.get_triangle_as_string(int(i))==b.mmu_segmentation_facets.get_triangle_as_string(int(i)),"Duplicate changed material paint");
            require(a.fuzzy_skin_facets.get_triangle_as_string(int(i))==b.fuzzy_skin_facets.get_triangle_as_string(int(i)),"Duplicate changed fuzzy paint");
        }
        if(a.is_model_part()) {
            if(fresh_guids)require(!b.part_guid().empty()&&guids.insert(b.part_guid()).second,"Duplicate reused a model-part GUID");
            else require(a.part_guid()==b.part_guid(),"Append changed an existing model-part GUID");
        }
    }
}

void require_unique_snapshot_ids(const json& snapshot) {
    std::set<std::string> ids;
    auto check=[&](const json& value){const auto id=value.get<std::string>();require(!id.empty()&&id!="0"&&id.find_first_not_of("0123456789")==std::string::npos&&ids.insert(id).second,"Duplicate produced invalid or reused IDs");};
    for(const auto& o:snapshot.at("objects")){check(o.at("id"));for(const auto& v:o.at("volumes"))check(v.at("id"));for(const auto& i:o.at("instances"))check(i.at("id"));}
}

void verify_duplicate(const document_fs::path& resources,const document_fs::path& output,const document_fs::path& original,
                      const std::function<void(const std::string&)>& passed) {
    const auto input=output/"duplicate-multi-instance-input.3mf";
    {
        ArchiveModel prepared(original);
        auto* object=prepared.model.objects.at(0);
        object->volumes.at(2)->fuzzy_skin_facets.set_triangle_from_string(3,"4");
        object->layer_config_ranges[{3.0,5.0}].set_key_value("sparse_infill_density",new Slic3r::ConfigOptionPercent(35));
        for(auto type:{Slic3r::ModelVolumeType::NEGATIVE_VOLUME,Slic3r::ModelVolumeType::SUPPORT_BLOCKER,Slic3r::ModelVolumeType::SUPPORT_ENFORCER}){
            auto* volume=object->add_volume(Slic3r::make_cube(2,2,2),type,false);
            volume->name="Retained role "+std::to_string(int(type));volume->set_offset(Slic3r::Vec3d(10,5,5));
        }
        auto* second=object->add_instance(*object->instances.front());
        second->set_offset(Slic3r::Vec3d(160,125,0));second->set_rotation(Slic3r::Vec3d(0,0,0.25));
        second->set_scaling_factor(Slic3r::Vec3d(1.1,0.9,1));second->printable=false;
        object->instances.front()->set_assemble_offset(Slic3r::Vec3d(9,5,3));
        second->set_assemble_offset(Slic3r::Vec3d(15,8,4));
        second->set_offset_to_assembly(Slic3r::Vec3d(1,2,3));
        object->volumes.front()->set_assemble_offset(Slic3r::Vec3d(1,3,5));
        require(prepared.plates.size()==1,"Unexpected input plate count");
        prepared.plates[0]->objects_and_instances={{0,0}};
        prepared.plates[0]->plate_name="Original plate";prepared.plates[0]->locked=true;
        auto other=std::make_unique<Slic3r::PlateData>();other->plate_index=1;other->plate_name="Selected instance plate";
        other->objects_and_instances={{0,1}};prepared.plates.push_back(other.get());other.release();
        const auto aux=document_fs::path(prepared.model.get_auxiliary_file_temp_path());document_fs::create_directories(aux);
        write(aux/"duplicate-payload.txt","Auxiliary payload must survive duplicate and history.\n");
        prepared.save(input);
    }
    Studio::Engine engine(resources.string(),(output/"duplicate-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto before=execute({{"command","open"},{"path",input.string()},{"mesh",true}}).at("document");
    require(before.at("objects").size()==1&&before["objects"][0]["instances"].size()==2,"Multi-instance fixture lost instances");
    const auto oid=before["objects"][0]["id"].get<std::string>();
    const auto iid=before["objects"][0]["instances"][1]["id"].get<std::string>();
    const json request={{"command","duplicate"},{"object_id",oid},{"instance_id",iid},{"translation_mm",{15,-8,0}},{"mesh",true}};
    const auto response=execute(request);const auto after=response.at("document");const auto result=response.at("duplicate");
    require(after["revision"].get<std::uint64_t>()==before["revision"].get<std::uint64_t>()+1,"Duplicate did not commit exactly one revision");
    require(after["dirty"]==true&&after["can_undo"]==true,"Duplicate was not recorded as an edit");
    require(after["objects"].size()==2&&after["objects"][0]==before["objects"][0],"Duplicate mutated the source object/instances");
    const auto& copy=after["objects"][1];const auto& chosen=before["objects"][0]["instances"][1];
    require(copy["id"]==result["object_id"]&&copy["instances"].size()==1&&copy["instances"][0]["id"]==result["instance_id"],"Duplicate response IDs do not select the new object");
    require(result["source_object_id"]==oid&&result["source_instance_id"]==iid,"Duplicate response lost its source identity");
    require(copy["instances"][0]["offset_mm"]==json::array({175.0,117.0,0.0}),"Duplicate did not apply explicit relative translation");
    require(copy["instances"][0]["rotation_degrees"]==chosen["rotation_degrees"]&&copy["instances"][0]["scale"]==chosen["scale"]&&copy["instances"][0]["printable"]==chosen["printable"],"Duplicate did not preserve the selected instance");
    require(after["plates"][0]==before["plates"][0],"Duplicate modified an unrelated locked plate");
    auto expected_plate=before["plates"][1];expected_plate["objects_and_instances"].push_back({1,0});
    require(after["plates"][1]==expected_plate,"Duplicate lost plate metadata or membership");
    require_unique_snapshot_ids(after);
    passed("duplicate command selects one instance as a separate object with fresh IDs and explicit translation");

    const auto undone=execute({{"command","undo"},{"mesh",true}}).at("document");
    require(undone["objects"]==before["objects"]&&undone["plates"]==before["plates"]&&undone["dirty"]==false,"Undo did not restore object, plates and saved token");
    auto rejects_without_change=[&](json invalid){
        const auto prior=execute({{"command","snapshot"},{"mesh",true}}).at("document");
        reject([&]{execute(invalid);},"invalid duplicate command");
        require(execute({{"command","snapshot"},{"mesh",true}}).at("document")==prior,"Rejected duplicate changed model, revision, dirty state or redo history");
    };
    for(const auto& translation:{json::array({1,2}),json::array({1,2,3,4}),json::array({1,"2",3}),json::array({1,nullptr,3})}){
        auto invalid=request;invalid["translation_mm"]=translation;rejects_without_change(invalid);
    }
    {auto invalid=request;invalid.erase("translation_mm");rejects_without_change(invalid);}
    {auto invalid=request;invalid["object_id"]="0";rejects_without_change(invalid);}
    {auto invalid=request;invalid["instance_id"]="0";rejects_without_change(invalid);}
    {auto invalid=request;invalid["mesh"]="not a boolean";rejects_without_change(invalid);}
    {auto invalid=request;invalid["instance_id"]=before["objects"][0]["instances"][0]["id"];rejects_without_change(invalid);}
    const auto redone=execute({{"command","redo"},{"mesh",true}}).at("document");
    require(redone["objects"]==after["objects"]&&redone["plates"]==after["plates"]&&redone["dirty"]==true,"Redo did not restore duplicate and deep plate snapshot");
    passed("duplicate undo/redo restores deep plate membership; malformed, stale and locked requests preserve history");

    const auto save_path=output/"duplicate-parts-roundtrip.3mf";
    require(execute({{"command","save"},{"path",save_path.string()},{"mesh",false}})["save"]["semantic_roundtrip_verified"]==true,"Duplicated document did not pass semantic save/reopen");
    {
        ArchiveModel verified(save_path);
        require(verified.model.objects.size()==2,"Saved duplicate lost an object");
        require_same_parts(*verified.model.objects[0],*verified.model.objects[1]);
        const auto* original_instance = verified.model.objects[0]->instances[1];
        auto* duplicate_instance = verified.model.objects[1]->instances[0];
        require(duplicate_instance->is_assemble_initialized() &&
                duplicate_instance->get_assemble_transformation().get_matrix().matrix().isApprox(
                    original_instance->get_assemble_transformation().get_matrix().matrix()) &&
                duplicate_instance->get_offset_to_assembly().isApprox(original_instance->get_offset_to_assembly()),
                "Duplicate altered the independent assembly pose");
        require(verified.model.objects[1]->volumes[0]->is_assemble_initialized() &&
                verified.model.objects[1]->volumes[0]->get_assemble_transformation().get_matrix().matrix().isApprox(
                    verified.model.objects[0]->volumes[0]->get_assemble_transformation().get_matrix().matrix()),
                "Duplicate lost an independent part assembly pose");
        std::ifstream payload(document_fs::path(verified.model.get_auxiliary_file_temp_path())/"duplicate-payload.txt");
        const std::string text((std::istreambuf_iterator<char>(payload)),{});
        require(text=="Auxiliary payload must survive duplicate and history.\n","Duplicate/history lost auxiliary file content");
    }
    const auto after_save=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    require(after_save["dirty"]==false,"Save did not mark the duplicate revision saved");
    require(execute({{"command","undo"},{"mesh",false}})["document"]["dirty"]==true,"Undo after save should be dirty");
    require(execute({{"command","redo"},{"mesh",false}})["document"]["dirty"]==false,"Redo to saved duplicate should be clean");
    auto transform=json{{"command","transform"},{"object_id",result["object_id"]},{"instance_id",result["instance_id"]},
                        {"offset_mm",{190,117,0}},{"rotation_degrees",chosen["rotation_degrees"]},{"scale",chosen["scale"]},{"mesh",false}};
    const auto moved=execute(transform).at("document");
    require(moved["objects"][0]==after["objects"][0],"Editing duplicate changed the source instances");
    require(execute({{"command","undo"},{"mesh",false}})["document"]["objects"]==after["objects"],"Duplicate transform undo changed retained state");
    passed("duplicate round-trip preserves exact paint, part roles, standalone assembly poses, new part GUIDs and auxiliary payloads");

    {
        Studio::Engine clipboard(resources.string(), (output/"standalone-assembly-clipboard-work").string());
        auto run = [&](json request) { return json::parse(clipboard.execute(request.dump())); };
        const auto opened = run({{"command","open"},{"path",input.string()},{"mesh",false}}).at("document");
        const auto copied = run({{"command","copy_objects"},{"object_ids",{opened["objects"][0]["id"]}}});
        require(copied.at("copied").at("count")==1,"Copy could not keep a standalone assembly pose");
        run({{"command","plate_select"},{"plate",1},{"mesh",false}});
        const auto origin = opened["plate_view"]["plates"][1]["origin_mm"];
        const auto pasted = run({{"command","paste_objects"},
            {"centers",{{origin[0].get<double>()+100.,origin[1].get<double>()+100.}}},{"mesh",false}}).at("document");
        require(pasted["objects"].size()==2 && pasted["objects"][0]==opened["objects"][0],"Paste changed the source assembly object");
        const auto clipboard_save = output/"standalone-assembly-clipboard.3mf";
        require(run({{"command","save"},{"path",clipboard_save.string()},{"mesh",false}})["save"]["semantic_roundtrip_verified"]==true,
                "Paste standalone assembly round trip failed");
        ArchiveModel verified(clipboard_save);
        auto* source = verified.model.objects[0]->instances[0];
        auto* clone = verified.model.objects[1]->instances[0];
        require(source->is_assemble_initialized() && clone->is_assemble_initialized() &&
                clone->get_assemble_transformation().get_matrix().matrix().isApprox(source->get_assemble_transformation().get_matrix().matrix()),
                "Copy/Paste lost the instance assembly pose");
    }
    passed("copy/paste preserves standalone assembly poses and keeps the source object intact");

    Studio::DocumentSession direct;direct.configure_paths(resources.string(),(output/"duplicate-direct-work").string());
    // The open's "import" summary is not part of the document snapshot.
    auto direct_before=json::parse(direct.import_file(input.string()));direct_before.erase("import");
    reject([&]{direct.duplicate(direct_before["objects"][0]["id"],direct_before["objects"][0]["instances"][1]["id"],
                               {std::numeric_limits<double>::infinity(),0,0});},"non-finite direct duplicate");
    require(json::parse(direct.snapshot_json())==direct_before,"Non-finite duplicate changed the document");
    const auto assembly_path=output/"duplicate-assembly-input.3mf";
    const auto ambiguous_path=output/"duplicate-ambiguous-input.3mf";
    {
        ArchiveModel variant(original);variant.plates[0]->objects_and_instances={{0,0}};
        variant.model.set_assembly_model_json_str("{\"schema_version\":1,\"objects\":[]}");variant.save(assembly_path);
    }
    {
        ArchiveModel variant(original);variant.plates[0]->objects_and_instances={{0,0}};
        auto extra=std::make_unique<Slic3r::PlateData>();extra->plate_index=1;extra->plate_name="Ambiguous membership";
        extra->objects_and_instances={{0,0}};variant.plates.push_back(extra.get());extra.release();variant.save(ambiguous_path);
    }
    for(const auto& path:{assembly_path,ambiguous_path}){
        auto prior=json::parse(direct.import_file(path.string()));prior.erase("import");
        reject([&]{direct.duplicate(prior["objects"][0]["id"],prior["objects"][0]["instances"][0]["id"],{10,0,0});},"unsupported assembly or ambiguous membership");
        require(json::parse(direct.snapshot_json())==prior,"Unsupported duplication changed the document or history");
    }
    passed("duplicate rejects non-finite displacement, assembly documents and ambiguous plate membership atomically");
}

struct InspectPackage {
    mz_zip_archive zip{};
    explicit InspectPackage(const document_fs::path& path) {require(Slic3r::open_zip_reader(&zip,path.string()),"Cannot inspect saved append package");}
    ~InspectPackage(){Slic3r::close_zip_reader(&zip);}
    bool contains(const std::string& name) {return mz_zip_reader_locate_file(&zip,name.c_str(),nullptr,0)>=0;}
    std::string read(const std::string& name) {
        const int index=mz_zip_reader_locate_file(&zip,name.c_str(),nullptr,0);mz_zip_archive_file_stat stat{};
        require(index>=0&&mz_zip_reader_file_stat(&zip,mz_uint(index),&stat),"Missing package part: "+name);
        std::string text(std::size_t(stat.m_uncomp_size),'\0');
        require(mz_zip_reader_extract_to_mem(&zip,mz_uint(index),text.data(),text.size(),0),"Cannot read package part: "+name);
        return text;
    }
};

void copy_fixture_as_zip64(const document_fs::path& source,const document_fs::path& destination,
                           const std::map<std::string,std::string>& extra = {}) {
    InspectPackage package(source);mz_zip_archive writer{};
    require(mz_zip_writer_init_file_v2(&writer,destination.string().c_str(),0,MZ_ZIP_FLAG_WRITE_ZIP64),"Cannot create ZIP64 fixture");
    bool open=true;
    try {
        for(mz_uint index=0;index<mz_zip_reader_get_num_files(&package.zip);++index)
            require(mz_zip_writer_add_from_zip_reader(&writer,&package.zip,index),"Cannot copy ZIP64 fixture payload");
        for (const auto& entry : extra)
            require(mz_zip_writer_add_mem(&writer,entry.first.c_str(),entry.second.data(),entry.second.size(),MZ_DEFAULT_COMPRESSION),
                    "Cannot add ZIP64 fixture metadata");
        require(mz_zip_writer_finalize_archive(&writer),"Cannot finalize ZIP64 fixture");
        const bool closed=mz_zip_writer_end(&writer);open=false;require(closed,"Cannot close ZIP64 fixture");
    } catch(...) {if(open)mz_zip_writer_end(&writer);throw;}
}

void verify_saved_ams_slots(const document_fs::path& resources, const document_fs::path& output,
                            const document_fs::path& input, const std::function<void(const std::string&)>& passed) {
    const std::string member = "Metadata/mapped_ams_slots.json";
    const std::string mapping = "{\n  \"slots\": [ {\"filament_id\": 1, \"future_field\": \"untouched\"} ]\n}\n";
    const auto original = output/"ams-map-source.3mf";
    const auto saved = output/"ams-map-saved.3mf";
    copy_fixture_as_zip64(input, original, {{member, mapping}});
    Studio::DocumentSession session;
    session.configure_paths(resources.string(),(output/"ams-map-work").string());
    session.import_file(original.string());
    require(json::parse(session.save_project(saved.string())).at("semantic_roundtrip_verified")==true,
            "Editable AMS map failed semantic verification");
    require(InspectPackage(saved).read(member)==mapping,"Saved AMS map changed bytes");
    session.import_file(saved.string());
    const auto revision=session.revision();
    const auto malformed=output/"ams-map-malformed.3mf";
    copy_fixture_as_zip64(input, malformed, {{member, R"({"slots":"invalid"})"}});
    reject([&]{session.import_file(malformed.string());},"malformed optional AMS slot map");
    require(session.revision()==revision,"Rejected AMS map changed the current document");
    passed("optional AMS metadata opens, round-trips byte-for-byte and rejects malformed replacements atomically");
}

void verify_no_cached_append_previews(const document_fs::path& path) {
    InspectPackage package(path);
    require(mz_zip_is_zip64(&package.zip),"Relationship cleanup lost native ZIP64 output");
    for(const auto* part:{"Metadata/plate_1.png","Metadata/plate_1_small.png","Metadata/plate_no_light_1.png",
                          "Metadata/top_1.png","Metadata/pick_1.png","Metadata/plate_1.json"})
        require(!package.contains(part),std::string("Append exported stale cached preview: ")+part);
    const auto settings=package.read("Metadata/model_settings.config");
    for(const auto* key:{"thumbnail_file","thumbnail_no_light_file","top_file","pick_file","pattern_bbox_file","gcode_file"})
        require(settings.find(std::string("key=\"")+key+"\"")==std::string::npos,std::string("Append exported cached artifact metadata: ")+key);
    boost::property_tree::ptree relationships;std::istringstream xml(package.read("_rels/.rels"));boost::property_tree::read_xml(xml,relationships);
    bool kept_auxiliary_cover=false;
    for(const auto& relationship:relationships.get_child("Relationships"))if(relationship.first=="Relationship") {
        if(relationship.second.get<std::string>("<xmlattr>.TargetMode","")=="External")continue;
        auto target=relationship.second.get<std::string>("<xmlattr>.Target");if(!target.empty()&&target.front()=='/')target.erase(0,1);
        require(package.contains(target),"Append exported a dangling root relationship: "+target);
        if(target=="Auxiliaries/.thumbnails/thumbnail_3mf.png")kept_auxiliary_cover=true;
    }
    require(kept_auxiliary_cover,"Append removed a valid user-provided auxiliary cover relationship");
    ArchiveModel reopened(path);
    for(const auto* plate:reopened.plates)require(plate->thumbnail_file.empty()&&plate->no_light_thumbnail_file.empty()&&
        plate->top_file.empty()&&plate->pick_file.empty()&&plate->pattern_bbox_file.empty()&&!plate->plate_thumbnail.is_valid(),
        "Reopened appended project still claims a cached plate preview");
}

void verify_single_volume_mesh_imports(const document_fs::path& resources,const document_fs::path& output,
                                       const Slic3r::DynamicPrintConfig& config,const json& provenance,
                                       const std::function<void(const std::string&)>& passed) {
    auto cube=Slic3r::make_cube(10,10,10);const auto stl=output/"cube.stl";
    require(Slic3r::store_stl(stl.string().c_str(),&cube,true),"Cannot create STL origin fixture");
    for(const auto* extension:{"obj","stl"}) {
        const auto prefix=std::string("single-volume-")+extension;
        Studio::DocumentSession model;model.configure_paths(resources.string(),(output/(prefix+"-work")).string());model.apply_config(config,provenance.dump());
        const auto before=json::parse(model.import_file((output/(std::string("cube.")+extension)).string()));
        require(before["objects"].size()==1&&before["objects"][0]["volumes"].size()==1,"Mesh-origin fixture is not a single volume");
        require(before["objects"][0]["bounds"]["min"]==json::array({123.0,123.0,0.0})&&before["objects"][0]["bounds"]["max"]==json::array({133.0,133.0,10.0}),
                "Mesh origin normalization changed centering or placed the model off the bed");
        require(before["objects"][0]["instances"][0]["offset_mm"]==json::array({128.0,128.0,5.0}),"Mesh origin does not match pinned Bambu single-volume representation");
        const auto saved=output/(prefix+".3mf");require(json::parse(model.save_project(saved.string()))["semantic_roundtrip_verified"]==true,"Mesh import failed strict save/reopen");
        Studio::DocumentSession reopened;reopened.configure_paths(resources.string(),(output/(prefix+"-reopen-work")).string());
        const auto after=json::parse(reopened.import_file(saved.string()));
        require(after["objects"][0]["bounds"]==before["objects"][0]["bounds"]&&
                after["objects"][0]["instances"][0]["offset_mm"]==before["objects"][0]["instances"][0]["offset_mm"],"Mesh import changed world placement or instance origin on reopen");
    }
    passed("single-volume OBJ and STL imports retain centered on-bed world geometry and canonical origins through strict save/reopen");

    // Decimal-coordinate geometry exposes the residual local origin hidden by
    // integer cubes. These bounds come from the pinned Benchy STL; the small
    // closed box isolates placement without depending on slicer move counts.
    indexed_triangle_set decimal;
    const float x0=103.59953308105469f,x1=163.60052490234375f;
    const float y0=53.3247184753418f,y1=84.32872009277344f;
    decimal.vertices={{x0,y0,24},{x1,y0,24},{x1,y1,24},{x0,y1,24},
                      {x0,y0,72},{x1,y0,72},{x1,y1,72},{x0,y1,72}};
    decimal.indices={{0,2,1},{0,3,2},{4,5,6},{4,6,7},{0,1,5},{0,5,4},
                     {1,2,6},{1,6,5},{2,3,7},{2,7,6},{3,0,4},{3,4,7}};
    std::ostringstream obj;obj<<std::setprecision(std::numeric_limits<float>::max_digits10);
    for(const auto& v:decimal.vertices)obj<<"v "<<v.x()<<" "<<v.y()<<" "<<v.z()<<"\n";
    for(const auto& t:decimal.indices)obj<<"f "<<t.x()+1<<" "<<t.y()+1<<" "<<t.z()+1<<"\n";
    write(output/"decimal-origin.obj",obj.str());
    Slic3r::TriangleMesh decimal_mesh(std::move(decimal));
    require(Slic3r::store_stl((output/"decimal-origin.stl").string().c_str(),&decimal_mesh,true),"Cannot create decimal STL origin fixture");
    for(const auto* extension:{"obj","stl"}) {
        const auto prefix=std::string("decimal-origin-")+extension;
        Studio::DocumentSession model;model.configure_paths(resources.string(),(output/(prefix+"-work")).string());model.apply_config(config,provenance.dump());
        const auto before=json::parse(model.import_file((output/(std::string("decimal-origin.")+extension)).string()));
        require(before["source_triangle_count"]==12,"Decimal origin fixture lost geometry");
        require(before["objects"][0]["instances"][0]["offset_mm"]==json::array({128.0,128.0,24.0}),"Decimal mesh import differs from desktop's centered volume/instance representation");
        const auto saved=output/(prefix+".3mf");
        require(json::parse(model.save_project(saved.string()))["semantic_roundtrip_verified"]==true,"Desktop-centered decimal import failed strict save/reopen");
        Studio::DocumentSession reopened;reopened.configure_paths(resources.string(),(output/(prefix+"-reopen-work")).string());
        const auto after=json::parse(reopened.import_file(saved.string()));
        require(after["objects"][0]["bounds"]==before["objects"][0]["bounds"]&&
                after["objects"][0]["instances"][0]["offset_mm"]==before["objects"][0]["instances"][0]["offset_mm"],"Decimal import changed world bounds or instance placement on reopen");
    }
    passed("decimal-coordinate STL and OBJ imports retain desktop placement through strict save/reopen");
}

// Every model file desktop Bambu Studio opens (Plater::priv::load_files):
// each format's loader, then desktop's zero-volume, units, STEP merge,
// colour, filament and placement steps, one undo step per append, and a
// cancel that leaves the project as it was.
std::string base64(const std::string& bytes) {
    static const char* digits="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;std::size_t i=0;
    for(;i+2<bytes.size();i+=3){const unsigned v=(unsigned char)bytes[i]<<16|(unsigned char)bytes[i+1]<<8|(unsigned char)bytes[i+2];
        out+=digits[v>>18&63];out+=digits[v>>12&63];out+=digits[v>>6&63];out+=digits[v&63];}
    if(i+1==bytes.size()){const unsigned v=(unsigned char)bytes[i]<<16;out+=digits[v>>18&63];out+=digits[v>>12&63];out+="==";}
    else if(i+2==bytes.size()){const unsigned v=(unsigned char)bytes[i]<<16|(unsigned char)bytes[i+1]<<8;out+=digits[v>>18&63];out+=digits[v>>12&63];out+=digits[v>>6&63];out+='=';}
    return out;
}
void verify_model_file_imports(const document_fs::path& resources,const document_fs::path& output,
                               const std::function<void(const std::string&)>& passed) {
    const auto folder=output/"formats";document_fs::create_directories(folder);
    Studio::Engine engine(resources.string(),(output/"formats-engine-work").string());
    auto execute=[&](json request){engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    const json two={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Generic PLA","Generic PETG"}}};
    execute({{"command","profiles"},{"selection",two},{"mesh",false}});
    // The cube's corners and outward triangles (cube.obj), scaled.
    const std::vector<std::array<double,3>> corners={{0,0,0},{1,0,0},{1,1,0},{0,1,0},{0,0,1},{1,0,1},{1,1,1},{0,1,1}};
    const std::vector<std::array<int,3>> faces={{0,2,1},{0,3,2},{4,5,6},{4,6,7},{0,1,5},{0,5,4},{1,2,6},{1,6,5},{2,3,7},{2,7,6},{3,0,4},{3,4,7}};
    auto size=[](const json& box,int axis){return box["max"][axis].get<double>()-box["min"][axis].get<double>();};
    auto object_box=[](const json& object){return object["instances"][0]["bounds"];};

    // PLY through Apple ModelIO (desktop's macOS branch), already in mm.
    // ModelIO writes a binary STL with zero normals that admesh would read as
    // ASCII when its first facets have only small positive coordinates, as
    // this cube in [0,10]³ has; the object is named after the file.
    {
        std::ostringstream ply;ply<<"ply\nformat ascii 1.0\nelement vertex 8\nproperty float x\nproperty float y\nproperty float z\n"
                                  <<"element face 12\nproperty list uchar int vertex_indices\nend_header\n";
        for(const auto& c:corners)ply<<c[0]*10<<" "<<c[1]*10<<" "<<c[2]*10<<"\n";
        for(const auto& f:faces)ply<<"3 "<<f[0]<<" "<<f[1]<<" "<<f[2]<<"\n";
        write(folder/"cube.ply",ply.str());
        const auto opened=execute({{"command","open"},{"path",(folder/"cube.ply").string()},{"mesh",false}});
        const auto& document=opened.at("document");
        require(document["objects"].size()==1&&document["source_triangle_count"]==12&&std::abs(size(object_box(document["objects"][0]),2)-10)<0.01,
                "The PLY cube opens 10 mm tall: "+document.dump().substr(0,300));
        require(opened.at("import").at("objects")==1&&!opened.at("import").contains("units_converted"),"A 10 mm PLY isn't rescaled");
        const auto& object=document["objects"][0];
        require(object["name"]=="cube"&&object["volumes"][0]["name"]=="cube"&&object["volumes"][0]["source_file"]==(folder/"cube.ply").string(),
                "The PLY object and part are named after the file: "+object.dump().substr(0,300));
        passed("PLY opens through ModelIO as one 10 mm object named after the file");
    }
    // OLTP: a binary STL with a 256-byte header (Model::read_from_file).
    {
        std::string oltp(256,' ');const std::uint32_t count=12;oltp.append(reinterpret_cast<const char*>(&count),4);
        for(const auto& f:faces){for(int i=0;i<3;++i){const float zero=0;oltp.append(reinterpret_cast<const char*>(&zero),4);}
            for(const auto v:f)for(const auto c:corners[v]){const float value=float(c*10-5);oltp.append(reinterpret_cast<const char*>(&value),4);}
            oltp.append(2,'\0');}
        write(folder/"cube.oltp",oltp);
        const auto opened=execute({{"command","open"},{"path",(folder/"cube.oltp").string()},{"mesh",false}}).at("document");
        require(opened["objects"].size()==1&&opened["source_triangle_count"]==12&&std::abs(size(object_box(opened["objects"][0]),2)-10)<0.01,
                "The OLTP cube opens 10 mm tall");
        passed("OLTP opens as an STL with a 256-byte header");
    }
    // glTF with its buffer inside (Assimp). glTF is in metres: desktop's
    // meter guess makes the 1 cm cube 10 mm.
    {
        std::string buffer;
        for(const auto& c:corners)for(const auto v:c){const float f=float(v*0.01);buffer.append(reinterpret_cast<const char*>(&f),4);}
        for(const auto& f:faces)for(const auto v:f){const std::uint16_t i=std::uint16_t(v);buffer.append(reinterpret_cast<const char*>(&i),2);}
        const json gltf={{"asset",{{"version","2.0"}}},{"scene",0},{"scenes",{{{"nodes",{0}}}}},{"nodes",{{{"mesh",0}}}},
            {"meshes",{{{"primitives",{{{"attributes",{{"POSITION",0}}},{"indices",1}}}}}}},
            {"buffers",{{{"byteLength",buffer.size()},{"uri","data:application/octet-stream;base64,"+base64(buffer)}}}},
            {"bufferViews",{{{"buffer",0},{"byteOffset",0},{"byteLength",96}},{{"buffer",0},{"byteOffset",96},{"byteLength",72}}}},
            {"accessors",{{{"bufferView",0},{"componentType",5126},{"count",8},{"type","VEC3"},{"min",{0,0,0}},{"max",{0.01,0.01,0.01}}},
                          {{"bufferView",1},{"componentType",5123},{"count",36},{"type","SCALAR"}}}}};
        write(folder/"cube.gltf",gltf.dump());
        const auto opened=execute({{"command","open"},{"path",(folder/"cube.gltf").string()},{"mesh",false}});
        const auto& object=opened.at("document")["objects"][0];
        require(opened.at("import").at("units_converted")=="meter"&&std::abs(size(object_box(object),0)-10)<0.01&&
                object["volumes"][0]["units"]=="meter","The glTF cube is converted from metres to 10 mm: "+opened.at("import").dump());
        require(execute({{"command","import_colors"},{"path",(folder/"cube.gltf").string()}}).at("colors").at("palette").empty(),
                "A glTF without colours or textures has no palette");
        passed("glTF with an embedded buffer opens through Assimp, converted from metres");

        // The same geometry can be imported with a separate file selected
        // alongside the model. Keep dimensions and the color preview consistent.
        document_fs::create_directory(folder / "assets");
        write(folder / "assets" / "cube vertices.bin", buffer);
        json with_sidecar = gltf;
        with_sidecar["buffers"][0]["uri"] = "assets/cube%20vertices.bin";
        const auto sidecar_path = folder / "cube with sidecar.gltf";
        write(sidecar_path, with_sidecar.dump());
        const auto from_sidecar = execute({{"command","open"},{"path",sidecar_path.string()},{"mesh",false}}).at("document");
        require(from_sidecar["objects"].size() == 1 && from_sidecar["source_triangle_count"] == 12 &&
                std::abs(size(object_box(from_sidecar["objects"][0]), 0) - 10) < 0.01,
                "glTF can still read a nested geometry file that belongs to the model");
        require(execute({{"command","import_colors"},{"path",sidecar_path.string()}}).at("colors").at("palette").empty(),
                "The normal glTF sidecar has no palette");
        passed("glTF opens with a nested percent-encoded sidecar inside the model folder");
    }
    // AMF: plain XML in inches, the same as .xml and .amf.xml, a zip, and a
    // file with two named objects (the pinned reader keeps only names).
    auto amf_object=[&](int id,double scale,double x,const std::string& metadata){
        std::ostringstream xml;xml<<"<object id=\""<<id<<"\">"<<metadata<<"<mesh><vertices>";
        for(const auto& c:corners)xml<<"<vertex><coordinates><x>"<<c[0]*scale+x<<"</x><y>"<<c[1]*scale<<"</y><z>"<<c[2]*scale<<"</z></coordinates></vertex>";
        xml<<"</vertices><volume>";
        for(const auto& f:faces)xml<<"<triangle><v1>"<<f[0]<<"</v1><v2>"<<f[1]<<"</v2><v3>"<<f[2]<<"</v3></triangle>";
        xml<<"</volume></mesh></object>";return xml.str();};
    {
        const auto inch="<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<amf unit=\"inch\">"+amf_object(0,1,0,"")+"</amf>\n";
        for(const auto* name:{"inch.amf","inch.xml","inch.amf.xml"}){
            write(folder/name,inch);
            const auto opened=execute({{"command","open"},{"path",(folder/name).string()},{"mesh",false}});
            const auto& object=opened.at("document")["objects"][0];
            require(opened.at("import").at("units_converted")=="inch"&&std::abs(size(object_box(object),2)-25.4)<0.01,
                    std::string("An inch AMF is 25.4 mm: ")+name+" "+opened.at("import").dump());
        }
        require(!document_fs::exists(output/"formats-engine-work"/"temporary")||
                std::none_of(document_fs::directory_iterator(output/"formats-engine-work"/"temporary"),document_fs::directory_iterator(),
                             [](const auto& entry){return entry.path().extension()==".amf";}),"The temporary .amf copy is removed");
        const auto mm="<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<amf unit=\"millimeter\">"+amf_object(0,10,0,"")+"</amf>\n";
        mz_zip_archive zip{};require(Slic3r::open_zip_writer(&zip,(folder/"cube.zip.amf").string()),"Cannot write zip.amf fixture");
        const bool added=mz_zip_writer_add_mem(&zip,"cube.amf",mm.data(),mm.size(),MZ_DEFAULT_COMPRESSION);
        require(added&&mz_zip_writer_finalize_archive(&zip)&&Slic3r::close_zip_writer(&zip),"Cannot finish zip.amf fixture");
        const auto zipped=execute({{"command","open"},{"path",(folder/"cube.zip.amf").string()},{"mesh",false}}).at("document");
        require(zipped["objects"].size()==1&&std::abs(size(object_box(zipped["objects"][0]),0)-10)<0.01,"The zipped AMF opens as a 10 mm cube");
        const auto pair="<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<amf unit=\"millimeter\">"+amf_object(0,10,0,"<metadata type=\"name\">Left</metadata>")+
                        amf_object(1,10,20,"<metadata type=\"name\">Right</metadata>")+"</amf>\n";
        write(folder/"pair.amf",pair);
        const auto opened=execute({{"command","open"},{"path",(folder/"pair.amf").string()},{"mesh",false}});
        const auto& objects=opened.at("document")["objects"];
        require(objects.size()==2&&objects[0]["name"]=="Left"&&objects[1]["name"]=="Right"&&opened.at("import").at("objects")==2&&
                !opened.at("import").contains("filament_remap"),"The AMF's two objects keep their names: "+opened.at("import").dump());
        const auto a=object_box(objects[0]),b=object_box(objects[1]);
        require(std::abs(b["min"][0].get<double>()-a["min"][0].get<double>()-20)<0.01&&std::abs(a["min"][2].get<double>())<0.01&&
                std::abs((a["min"][0].get<double>()+b["max"][0].get<double>())/2-128)<0.01,
                "Two AMF objects keep their 20 mm spacing, rest on the bed and are centred together: "+a.dump()+" "+b.dump());
        // Desktop drops objects without volume and says so.
        std::string flat=amf_object(1,10,20,"");
        for(std::size_t at=0;(at=flat.find("<z>10</z>",at))!=std::string::npos;)flat.replace(at,9,"<z>0</z>");
        write(folder/"flat.amf","<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<amf>"+amf_object(0,10,0,"")+flat+"</amf>\n");
        const auto flat_open=execute({{"command","open"},{"path",(folder/"flat.amf").string()},{"mesh",false}});
        require(flat_open.at("document")["objects"].size()==1&&flat_open.at("import").at("warnings").size()==1,
                "The flat object is left out with a warning: "+flat_open.at("import").dump());
        passed("AMF: inches (.amf, .xml, .amf.xml), zip.amf, two named objects keep their layout, and a flat object is left out");
    }
    // OBJ colours: vertex colours and MTL Kd become paint (desktop's
    // TextureImportDialog), a filament per import_colors palette entry.
    {
        std::ostringstream obj;
        for(std::size_t i=0;i<corners.size();++i)obj<<"v "<<corners[i][0]*20<<" "<<corners[i][1]*20<<" "<<corners[i][2]*20<<(i<4?" 1 0 0":" 0 0 1")<<"\n";
        for(const auto& f:faces)obj<<"f "<<f[0]+1<<" "<<f[1]+1<<" "<<f[2]+1<<"\n";
        write(folder/"vertex-colors.obj",obj.str());
        const auto before=execute({{"command","snapshot"},{"mesh",false}}).at("document");
        const auto asked=execute({{"command","import_colors"},{"path",(folder/"vertex-colors.obj").string()},{"count",2}});
        const auto& colors=asked.at("colors");
        require(colors.at("palette").size()==2&&colors.at("count")==2&&!asked.contains("document"),"Two colours from the vertex-coloured OBJ: "+colors.dump());
        require(execute({{"command","snapshot"},{"mesh",false}}).at("document")==before,"import_colors changes nothing");
        const auto painted=execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},{"mesh",false},
                                    {"options",{{"colors",{{"filaments",{2,1}},{"count",2}}}}}});
        const auto& volume=painted.at("document")["objects"][0]["volumes"][0];
        require(volume["material_painted"]==true&&volume["extruder"]==1&&painted.at("import").at("colors_applied")==2,
                "The vertex colours paint filaments 1 and 2, the part on filament 1: "+volume.dump().substr(0,200)+painted.at("import").dump());
        // The app's flow: import_colors without a count, then open with the
        // count and palette it returned; the colours are the same.
        const auto offered=execute({{"command","import_colors"},{"path",(folder/"vertex-colors.obj").string()}}).at("colors");
        require(offered.at("palette").size()==2,"The vertex-coloured OBJ offers two colours: "+offered.dump());
        const auto chosen=execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},{"mesh",false},
            {"options",{{"colors",{{"filaments",{1,2}},{"count",offered.at("count")},{"palette",offered.at("palette")}}}}}});
        require(chosen.at("import").at("colors_applied")==2&&chosen.at("document")["objects"][0]["volumes"][0]["material_painted"]==true,
                "Opening with import_colors' count and palette paints both colours: "+chosen.at("import").dump());
        // A cancel while the colours are read changes nothing.
        {
            const auto kept=execute({{"command","snapshot"},{"mesh",false}}).at("document");
            engine.prepare_operation();bool asked=false;
            const auto stopped=json::parse(engine.execute(json{{"command","append"},{"path",(folder/"vertex-colors.obj").string()},{"mesh",false},
                {"options",{{"colors",{{"filaments",{1,2}},{"count",offered.at("count")}}}}}}.dump(),
                [&](int,const std::string& message){if(!asked&&message.find("colors")!=std::string::npos){asked=true;engine.cancel();}}));
            require(asked&&stopped["success"]==false&&stopped["canceled"]==true,"A cancel while painting says so: "+stopped.dump().substr(0,200));
            const auto after=execute({{"command","snapshot"},{"mesh",false}}).at("document");
            require(after["revision"]==kept["revision"]&&after["objects"]==kept["objects"],"A cancel while painting changes nothing");
        }
        // Colours chosen for another palette are refused, not painted wrongly.
        bool changed=false;
        try{execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},
            {"options",{{"colors",{{"filaments",{1,2}},{"count",offered.at("count")},{"palette",{"#123456","#654321"}}}}}}});}
        catch(const std::exception& e){changed=std::string(e.what()).find("colors changed")!=std::string::npos;}
        require(changed,"A palette that no longer matches is refused");
        bool plain=false;
        try{execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},{"options",{{"colors",json::object()}}}});}
        catch(const std::exception& e){plain=std::string(e.what())=="Choose a project filament for each color";}
        require(plain,"Colours without filaments get a plain error");
        reject([&]{execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},{"options",{{"colors",{{"filaments",{1,3}},{"count",2}}}}}});},
               "a filament the project doesn't have");
        reject([&]{execute({{"command","open"},{"path",(folder/"vertex-colors.obj").string()},{"options",{{"colors",{{"filaments",{1,2,1}},{"count",2}}}}}});},
               "a filament list that doesn't match the palette");
    }
    {
        std::ostringstream obj;obj<<"mtllib colors.mtl\n";
        for(const auto& c:corners)obj<<"v "<<c[0]*20<<" "<<c[1]*20<<" "<<c[2]*20<<"\n";
        obj<<"usemtl Red\n";for(std::size_t i=0;i<4;++i)obj<<"f "<<faces[i][0]+1<<" "<<faces[i][1]+1<<" "<<faces[i][2]+1<<"\n";
        obj<<"usemtl Blue\n";for(std::size_t i=4;i<faces.size();++i)obj<<"f "<<faces[i][0]+1<<" "<<faces[i][1]+1<<" "<<faces[i][2]+1<<"\n";
        write(folder/"material-colors.obj",obj.str());
        write(folder/"colors.mtl","newmtl Red\nKd 1 0 0\nnewmtl Blue\nKd 0 0 1\n");
        const auto colors=execute({{"command","import_colors"},{"path",(folder/"material-colors.obj").string()}}).at("colors");
        auto palette=colors.at("palette").get<std::vector<std::string>>();std::sort(palette.begin(),palette.end());
        require(palette==std::vector<std::string>({"#0000FF","#FF0000"})&&colors.at("count")==2,"The MTL's red and blue: "+colors.dump());
        const int red=colors.at("palette")[0]=="#FF0000"?0:1;
        std::vector<int> filaments(2);filaments[red]=2;filaments[1-red]=1;
        const auto painted=execute({{"command","open"},{"path",(folder/"material-colors.obj").string()},{"mesh",false},
                                    {"options",{{"colors",{{"filaments",filaments}}}}}});
        const auto& volume=painted.at("document")["objects"][0]["volumes"][0];
        require(volume["material_painted"]==true&&volume["extruder"]==1&&painted.at("import").at("colors_applied")==2,
                "The MTL colours paint red on filament 2: "+painted.at("import").dump());
        const auto plain=execute({{"command","open"},{"path",(folder/"material-colors.obj").string()},{"mesh",false},{"options",{{"colors","skip"}}}});
        require(plain.at("document")["objects"][0]["volumes"][0]["material_painted"]==false,"\"skip\" imports the geometry only");
        // The MTL left behind: geometry only, and the app is told why.
        document_fs::create_directories(folder/"alone");document_fs::copy_file(folder/"material-colors.obj",folder/"alone"/"material-colors.obj");
        require(execute({{"command","import_colors"},{"path",(folder/"alone"/"material-colors.obj").string()}}).at("colors").at("palette").empty(),
                "No MTL, no palette");
        const auto alone=execute({{"command","open"},{"path",(folder/"alone"/"material-colors.obj").string()},{"mesh",false},
                                  {"options",{{"colors",{{"filaments",{1,2}}}}}}});
        require(alone.at("document")["objects"][0]["volumes"][0]["material_painted"]==false&&!alone.at("import").at("warnings").empty(),
                "Colours asked for a file without them: geometry and a warning");
        // A JPEG texture can't be decoded here: one colour, and the app is told why.
        document_fs::create_directories(folder/"jpeg");
        std::ostringstream textured;textured<<"mtllib photo.mtl\n";
        for(const auto& c:corners)textured<<"v "<<c[0]*20<<" "<<c[1]*20<<" "<<c[2]*20<<"\n";
        textured<<"vt 0 0\nvt 1 0\nvt 1 1\nusemtl Photo\n";
        for(const auto& f:faces)textured<<"f "<<f[0]+1<<"/1 "<<f[1]+1<<"/2 "<<f[2]+1<<"/3\n";
        write(folder/"jpeg"/"photo.obj",textured.str());
        write(folder/"jpeg"/"photo.mtl","newmtl Photo\nKd 1 1 1\nmap_Kd photo.jpg\n");
        write(folder/"jpeg"/"photo.jpg",std::string("\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xD9",22));
        const auto photo=execute({{"command","open"},{"path",(folder/"jpeg"/"photo.obj").string()},{"mesh",false},{"options",{{"colors","skip"}}}});
        const auto photo_warnings=photo.at("import").at("warnings");
        require(std::find(photo_warnings.begin(),photo_warnings.end(),json("Its JPEG textures can't be read, so it was added in one color."))!=photo_warnings.end(),
                "A JPEG-textured OBJ says why it has one colour: "+photo.at("import").dump());
        passed("coloured OBJ: vertex colours and MTL Kd give import_colors' palette and paint the chosen filaments; the app's count and palette are checked; skip, a missing MTL and a JPEG texture import geometry");
    }
    // Units: a 1 mm cube looks like inches (desktop's < 8 mm³ guess).
    {
        std::ostringstream stl;stl<<"solid tiny\n";
        for(const auto& f:faces){stl<<"facet normal 0 0 0\nouter loop\n";for(const auto v:f)stl<<"vertex "<<corners[v][0]<<" "<<corners[v][1]<<" "<<corners[v][2]<<"\n";stl<<"endloop\nendfacet\n";}
        stl<<"endsolid tiny\n";write(folder/"tiny.stl",stl.str());
        const auto opened=execute({{"command","open"},{"path",(folder/"tiny.stl").string()},{"mesh",false}});
        require(opened.at("import").at("units_converted")=="inch"&&std::abs(size(object_box(opened.at("document")["objects"][0]),2)-25.4)<0.01&&
                opened.at("document")["objects"][0]["volumes"][0]["units"]=="inch","A 1 mm cube is read as inches");
        const auto oid=opened.at("document")["objects"][0]["id"];
        const auto restored=execute({{"command","convert_units"},{"object_id",oid},{"type","to_inch"},{"mesh",false}}).at("document");
        require(std::abs(size(object_box(restored["objects"][0]),2)-1)<0.01,"Restore to inch undoes it");
        passed("units: a tiny STL is converted from inches and Restore to inch undoes it");
    }
    // SVG on its own: a new 10 mm raised object at the drawing's own size.
    {
        write(folder/"Sign.svg","<svg xmlns='http://www.w3.org/2000/svg' width='40mm' height='20mm' viewBox='0 0 40 20'><rect x='0' y='0' width='40' height='20' fill='black'/></svg>");
        write(folder/"huge.svg","<svg xmlns='http://www.w3.org/2000/svg' width='1000mm' height='100mm' viewBox='0 0 1000 100'><rect x='0' y='0' width='1000' height='100' fill='black'/></svg>");
        execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}});
        const auto sign=execute({{"command","append"},{"path",(folder/"Sign.svg").string()},{"mesh",false}}).at("document");
        const auto& object=sign["objects"].back();
        require(sign["objects"].size()==2&&object["name"]=="Sign"&&object["volumes"].size()==1&&object["volumes"][0]["svg"]["name"]=="Sign"&&
                std::abs(object["volumes"][0]["svg"]["depth_mm"].get<double>()-10)<1e-9&&std::abs(size(object_box(object),0)-40)<0.05&&
                std::abs(size(object_box(object),1)-20)<0.05&&std::abs(object_box(object)["min"][2].get<double>())<0.01,
                "The SVG is a 40 x 20 mm object, 10 mm deep, on the bed: "+object.dump().substr(0,400));
        execute({{"command","undo"},{"mesh",false}});
        const auto huge=execute({{"command","append"},{"path",(folder/"huge.svg").string()},{"mesh",false}}).at("document");
        require(std::abs(size(object_box(huge["objects"].back()),0)-300)<0.05&&std::abs(size(object_box(huge["objects"].back()),1)-30)<0.05,
                "A 1 m drawing is kept to 300 mm wide, in proportion");
        passed("SVG: a new object at the drawing's size (at most 300 mm), 10 mm deep, with its drawing kept");
    }
    // STEP (OpenCascade), desktop's Standard detail: the calibration wall.
    {
        const auto file=resources/"calib"/"volumetric_speed"/"SpeedTestStructure.step";
        require(document_fs::exists(file),"The STEP fixture is missing: "+file.string());
        const auto base=execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}).at("document");
        // A cancel during the read leaves the project as it was.
        engine.prepare_operation();bool asked=false;
        const auto canceled=json::parse(engine.execute(json{{"command","append"},{"path",file.string()},{"mesh",false}}.dump(),
            [&](int,const std::string&){if(!asked){asked=true;engine.cancel();}}));
        require(asked&&canceled["success"]==false&&canceled["canceled"]==true,"A canceled STEP import says so: "+canceled.dump().substr(0,200));
        const auto after_cancel=execute({{"command","snapshot"},{"mesh",false}}).at("document");
        require(after_cancel["revision"]==base["revision"]&&after_cancel["objects"]==base["objects"]&&after_cancel["can_undo"]==base["can_undo"],
                "A canceled import changes nothing");
        reject([&]{execute({{"command","append"},{"path",file.string()},{"options",{{"step",{{"linear_deflection",0.5}}}}}});},"a STEP detail out of range");
        const auto appended=execute({{"command","append"},{"path",file.string()},{"mesh",false},
                                     {"options",{{"step",{{"linear_deflection",0.003},{"angle_deflection",0.5},{"split_compound",false}}}}}});
        const auto& document=appended.at("document");
        require(document["objects"].size()==2&&appended.at("import").at("objects")==1&&document["can_undo"]==true,
                "The STEP adds one object: "+appended.at("import").dump());
        const auto wall=output/"formats-step.stl";
        execute({{"command","export_stl"},{"object_id",document["objects"][1]["id"]},{"path",wall.string()}});
        auto wall_model=Slic3r::Model::read_from_file(wall.string());
        const double volume=Slic3r::its_volume(wall_model.objects.at(0)->volumes.at(0)->mesh().its);
        require(volume>253000&&volume<255500,"The STEP wall's volume: "+std::to_string(volume));
        require(std::abs(object_box(document["objects"][1])["min"][2].get<double>())<0.01,"The STEP object rests on the bed");
        const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
        require(undone["objects"]==base["objects"],"One undo removes the STEP object");
        passed("STEP: one object with the wall's volume, one undo step; a cancel and an out-of-range detail change nothing");
    }
    // STEP with several top-level shapes (OpenCascade's screw.step, found
    // beside the dependencies): two screws 40 mm apart, which desktop merges
    // into one object of two parts, or keeps as two objects when split.
    {
        document_fs::path occt;
        for(const auto* build:{"build-macos","build-simulator","build-device"}){
            const auto candidate=resources.parent_path().parent_path()/"dependencies"/build/"dep_OCCT-prefix"/"src"/"dep_OCCT"/"data"/"step";
            if(document_fs::exists(candidate/"screw.step")){occt=candidate;break;}
        }
        if(occt.empty())std::cout<<"note: OpenCascade's screw.step not found; STEP merge and split checks skipped\n";
        else{
            // A second screw: entity numbers moved past the first's, its own
            // name, every point 40 mm along X. Line breaks are dropped first:
            // the file wraps lines inside numbers and names.
            std::ifstream screw_in(occt/"screw.step",std::ios::binary);std::string screw((std::istreambuf_iterator<char>(screw_in)),{});
            const auto data=screw.find("DATA;")+5,end=screw.find("ENDSEC;",data);
            std::string body;for(auto i=data;i<end;++i)if(screw[i]!='\n'&&screw[i]!='\r')body+=screw[i];
            std::string copy;
            for(std::size_t i=0;i<body.size();){
                if(body[i]=='#'&&i+1<body.size()&&std::isdigit((unsigned char)body[i+1])){
                    std::size_t j=i+1;while(j<body.size()&&std::isdigit((unsigned char)body[j]))++j;
                    copy+="#"+std::to_string(std::stoul(body.substr(i+1,j-i-1))+100000);i=j;
                }else copy+=body[i++];
            }
            for(std::size_t at=0;(at=copy.find("'the product name'",at))!=std::string::npos;)copy.replace(at,18,"'second screw'");
            for(std::size_t at=0;(at=copy.find("CARTESIAN_POINT(",at))!=std::string::npos;){
                const auto open=copy.find("(",copy.find("',",at));char* stop=nullptr;
                const double x=std::strtod(copy.c_str()+open+1,&stop);
                std::ostringstream moved;moved<<std::setprecision(15)<<x+40;
                copy.replace(open+1,std::size_t(stop-(copy.c_str()+open+1)),moved.str());at=open;
            }
            auto spaced=[](std::string entities){std::string out;for(const char c:entities){out+=c;if(c==';')out+='\n';}return out;};
            write(folder/"screw-pair.step",screw.substr(0,data)+"\n"+spaced(body)+spaced(copy)+screw.substr(end));
            const json draft={{"linear_deflection",0.01},{"angle_deflection",0.8}};
            json merge_options=draft;merge_options["split_compound"]=false;
            json split_options=draft;split_options["split_compound"]=true;
            auto min_x=[](const json& box){return box["min"][0].get<double>();};
            const auto base=execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}).at("document");
            const auto merged=execute({{"command","append"},{"path",(folder/"screw-pair.step").string()},{"mesh",false},{"options",{{"step",merge_options}}}});
            const auto& merged_objects=merged.at("document")["objects"];
            require(merged_objects.size()==2&&merged.at("import").at("objects")==1,"The two screws add one object: "+merged.at("import").dump());
            const auto& pair=merged_objects[1];
            require(pair["name"]=="screw-pair"&&pair["volumes"].size()==2&&std::abs(object_box(pair)["min"][2].get<double>())<0.01,
                    "One object named after the file, a part per screw, on the bed: "+pair.dump().substr(0,300));
            require(std::abs(std::abs(min_x(pair["volumes"][1]["local_bounds"])-min_x(pair["volumes"][0]["local_bounds"]))-40)<0.01,
                    "The merged screws stay 40 mm apart");
            require(execute({{"command","undo"},{"mesh",false}}).at("document")["objects"]==base["objects"],"One undo removes the merged screws");
            const auto split=execute({{"command","open"},{"path",(folder/"screw-pair.step").string()},{"mesh",false},{"options",{{"step",split_options}}}});
            const auto& screws=split.at("document")["objects"];
            require(screws.size()==2&&split.at("import").at("objects")==2,"Split keeps two screws: "+split.at("import").dump());
            const auto left=object_box(screws[0]),right=object_box(screws[1]);
            require(std::abs(left["min"][2].get<double>())<0.01&&std::abs(right["min"][2].get<double>())<0.01&&
                    std::abs(std::abs(min_x(right)-min_x(left))-40)<0.01&&
                    std::abs((std::min(min_x(left),min_x(right))+std::max(left["max"][0].get<double>(),right["max"][0].get<double>()))/2-128)<0.05,
                    "The split screws rest on the bed, 40 mm apart, centred together: "+left.dump()+" "+right.dump());
            passed("STEP: two top-level shapes merge into one object of two parts named after the file (one undo), or stay two objects when split, on the bed and centred together");
        }
    }
    // Refusals: a sliced 3MF, G-code and unknown files.
    {
        const auto before=execute({{"command","snapshot"},{"mesh",false}}).at("document");
        write(folder/"print.gcode.3mf","PK");write(folder/"print.gcode","G28\n");write(folder/"notes.txt","text");
        bool sliced=false;try{execute({{"command","open"},{"path",(folder/"print.gcode.3mf").string()}});}
        catch(const std::exception& e){sliced=std::string(e.what()).find("sliced print file")!=std::string::npos;}
        require(sliced,"A .gcode.3mf is sent to Open G-code");
        reject([&]{execute({{"command","append"},{"path",(folder/"print.gcode").string()}});},"G-code");
        bool unknown=false;try{execute({{"command","open"},{"path",(folder/"notes.txt").string()}});}
        catch(const std::exception& e){unknown=std::string(e.what()).find("Studio opens 3MF, STL, STEP")!=std::string::npos;}
        require(unknown,"Other files list what Studio opens");
        require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["revision"]==before["revision"],"Refused files change nothing");
        bool no_plate=false;try{execute({{"command","gcode_preview"},{"path",(output/"generic-components.3mf").string()},{"output_directory",(folder/"no-plate").string()}});}
        catch(const std::exception& e){no_plate=std::string(e.what()).find("no sliced plate")!=std::string::npos;}
        require(no_plate,"An unsliced 3MF has no G-code to show");
        passed("open refuses a sliced 3MF, G-code and unknown files; gcode_preview refuses an unsliced 3MF");
    }
    // Parts load with the same readers: a PLY part and a STEP-free AMF replace.
    {
        const auto base=execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}).at("document");
        const auto oid=base["objects"][0]["id"];
        const auto part=execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","file"},{"path",(folder/"cube.ply").string()},{"mesh",false}});
        require(part.at("document")["objects"][0]["volumes"].size()==2,"A PLY loads as a part");
        const auto replaced=execute({{"command","replace_volume"},{"object_id",oid},{"volume_id",part.at("added").at("volume_id")},
                                     {"path",(folder/"cube.zip.amf").string()},{"mesh",false}});
        require(replaced.at("document")["objects"][0]["volumes"].size()==2,"An AMF replaces a part");
        reject([&]{execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","file"},{"path",(folder/"Sign.svg").string()}});},"an SVG as a file part");
        passed("parts: add_volume and replace_volume read the same model files");
    }
}

// These use the production count helper, not a smaller test-only core limit.
// A small real append exercises the path; boundary/overflow arithmetic is tested
// separately without allocating a multi-million-triangle fixture.
void verify_append_triangle_budget(const std::function<void(const std::string&)>& passed) {
    using Studio::detail::checked_triangle_total;
    const auto maximum = Studio::detail::max_source_triangles;
    require(checked_triangle_total(0,0)==0,"Empty triangle count failed");
    require(checked_triangle_total(maximum-12,12)==maximum,"Exact combined triangle ceiling rejected");
    require(checked_triangle_total(maximum,0)==maximum,"Existing exact-limit document rejected");
    reject([&]{checked_triangle_total(maximum-11,12);},"combined document exceeds triangle ceiling");
    reject([&]{checked_triangle_total(maximum+1,0);},"existing document already above triangle ceiling");
    reject([&]{checked_triangle_total(std::numeric_limits<std::size_t>::max(),12);},"current-count overflow");
    reject([&]{checked_triangle_total(12,std::numeric_limits<std::size_t>::max());},"incoming-count overflow");
    Studio::detail::IndexedMeshBudget dense;
    dense.add_faces(3007690,1);
    dense.add_storage(85000000,1);
    dense.validate(true);
    reject([&]{dense.validate(false);},"dense meshes need sufficient available memory");
    auto repeated=dense; repeated.add_faces(1000000,2);
    reject([&]{repeated.validate(true);},"dense mesh instance expansion exceeds the bound");
    auto bloated=dense; bloated.add_storage(std::numeric_limits<std::size_t>::max(),12);
    reject([&]{bloated.validate(true);},"oversized dense mesh storage");
    auto overflow=dense; overflow.add_faces(std::numeric_limits<std::size_t>::max(),2);
    reject([&]{overflow.validate(true);},"oversized dense geometry");

    passed("append production triangle admission accepts exact limit and rejects combined overflow without wrapping");
}

void verify_append(const document_fs::path& resources,const document_fs::path& output,const document_fs::path& original,
                   const Slic3r::DynamicPrintConfig& config,const json& provenance,
                   const std::function<void(const std::string&)>& passed,bool slice) {
    const auto geometry=output/"cube.obj";
    const auto input=output/"append-preservation-input.3mf";
    const auto generated_input=output/"append-preservation-generated.3mf";
    {
        ArchiveModel prepared(original);
        require(prepared.plates.size()==1,"Append fixture needs one plate");
        require(prepared.model.objects.size()==1&&prepared.model.objects[0]->instances.size()==1,
                "Append fixture needs exactly one source object and instance");
        // The raw upstream reader fills obj_inst_map, not this export list.
        // Native project open restores it separately from archive identities.
        prepared.plates[0]->objects_and_instances={{0,0}};
        prepared.plates[0]->plate_name="Retained append destination";
        Slic3r::ConfigSubstitutionContext substitutions(Slic3r::ForwardCompatibilitySubstitutionRule::Disable);
        prepared.plates[0]->config.set_deserialize("curr_bed_type","High Temp Plate",substitutions);
        require(substitutions.empty()&&substitutions.unrecogized_keys.empty(),"Append fixture substituted its plate configuration");
        prepared.plates[0]->config.set_key_value("spiral_mode",new Slic3r::ConfigOptionBool(false));
        const auto aux=document_fs::path(prepared.model.get_auxiliary_file_temp_path());document_fs::create_directories(aux);
        write(aux/"append-payload.txt","Existing auxiliary payload survives append, history and save.\n");
        document_fs::create_directories(aux/".thumbnails");
        const unsigned char rgba[]={32,120,64,255};std::size_t png_size=0;
        void* png=tdefl_write_image_to_png_file_in_memory_ex(rgba,1,1,4,&png_size,MZ_DEFAULT_COMPRESSION,1);
        require(png!=nullptr,"Cannot create auxiliary-cover fixture");
        const std::string cover(static_cast<const char*>(png),png_size);mz_free(png);
        write(aux/".thumbnails/thumbnail_3mf.png",cover);
        prepared.save(generated_input,true);
    }
    {
        InspectPackage generated(generated_input);
        write(output/"append-cache-fixture.json",json{{"upstream_export_zip64",bool(mz_zip_is_zip64(&generated.zip))},
            {"forced_zip64_input",input.filename().string()},{"reason","Exercise ZIP64 input without a large geometry or archive fixture"}}.dump(2));
    }
    copy_fixture_as_zip64(generated_input,input);
    {
        InspectPackage cached(input);
        require(mz_zip_is_zip64(&cached.zip),"Forced ZIP64 fixture was not created correctly");
        for(const auto* part:{"Metadata/plate_1.png","Metadata/plate_1_small.png","Metadata/plate_no_light_1.png",
                              "Metadata/top_1.png","Metadata/pick_1.png","Metadata/plate_1.json"})
            require(cached.contains(part),std::string("Cached-preview fixture is missing ")+part);
        ArchiveModel cached_model(input);
        require(!cached_model.plates[0]->thumbnail_file.empty()&&!cached_model.plates[0]->no_light_thumbnail_file.empty()&&
                !cached_model.plates[0]->top_file.empty()&&!cached_model.plates[0]->pick_file.empty()&&
                !cached_model.plates[0]->pattern_bbox_file.empty(),"Cached-preview fixture did not restore all derived references");
    }
    Studio::Engine engine(resources.string(),(output/"append-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto generated=execute({{"command","open"},{"path",generated_input.string()},{"mesh",false}}).at("document");
    const auto before=execute({{"command","open"},{"path",input.string()},{"mesh",true}}).at("document");
    require(generated["source_triangle_count"]==before["source_triangle_count"]&&generated["plates"]==before["plates"],
            "ZIP64 fixture conversion changed native geometry or plate metadata");
    require(before["objects"].size()==1&&before["objects"][0]["instances"].size()==1&&before["plates"].size()==1&&
            before["plates"][0]["objects_and_instances"]==json::array({{0,0}}),
            "Append fixture must uniquely assign every existing instance before editing");
    const auto oid=before["objects"][0]["id"].get<std::string>();
    const auto iid=before["objects"][0]["instances"][0]["id"].get<std::string>();
    auto offset=before["objects"][0]["instances"][0]["offset_mm"].get<std::array<double,3>>();offset[0]+=3;
    const auto moved=execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",offset},
        {"rotation_degrees",before["objects"][0]["instances"][0]["rotation_degrees"]},
        {"scale",before["objects"][0]["instances"][0]["scale"]},{"mesh",true}}).at("document");
    const auto appended=execute({{"command","append"},{"path",geometry.string()},{"mesh",true}}).at("document");
    require(appended["objects"].size()==moved["objects"].size()+1,"Append did not add exactly one object");
    for(std::size_t i=0;i<moved["objects"].size();++i)require(appended["objects"][i]==moved["objects"][i],"Append changed an existing object or selection identity");
    require(appended["source"]==moved["source"]&&appended["profile"]==moved["profile"]&&
            appended["project_loaded"]==moved["project_loaded"]&&appended["warnings"]==moved["warnings"],"Append replaced project source or metadata");
    require(appended["source_triangle_count"].get<std::size_t>()==moved["source_triangle_count"].get<std::size_t>()+12,"Append lost source triangles");
    auto expected_plate=moved["plates"][0];expected_plate["objects_and_instances"].push_back({moved["objects"].size(),0});
    require(appended["plates"]==json::array({expected_plate}),"Append changed plate name, settings or existing membership");
    require_unique_snapshot_ids(appended);
    const auto& added_object=appended["objects"].back();
    require(added_object["bounds"]["min"]==json::array({123.0,123.0,0.0})&&added_object["bounds"]["max"]==json::array({133.0,133.0,10.0})&&
            added_object["instances"][0]["offset_mm"]==json::array({128.0,128.0,5.0}),"Appended mesh changed placement while normalizing its origin");
    require(appended["dirty"]==true&&appended["can_undo"]==true,"Append is not a dirty undoable edit");
    passed("append preserves project source, existing object IDs, plate settings and exact membership");

    const auto undone=execute({{"command","undo"},{"mesh",true}}).at("document");
    require(undone["objects"]==moved["objects"]&&undone["plates"]==moved["plates"],"One undo did not remove only the appended geometry");
    require(undone["can_undo"]==true&&undone["can_redo"]==true,"Append erased the earlier edit or redo history");
    const auto original_state=execute({{"command","undo"},{"mesh",true}}).at("document");
    require(original_state["objects"]==before["objects"]&&original_state["plates"]==before["plates"]&&original_state["dirty"]==false,"Earlier edit cannot be undone after append");
    const auto redone_move=execute({{"command","redo"},{"mesh",true}}).at("document");
    require(redone_move["objects"]==moved["objects"],"Redo of pre-append edit changed the model");
    // Rejections while an append redo is available must retain that redo too.
    auto reject_unchanged=[&](json request){
        const auto prior=execute({{"command","snapshot"},{"mesh",true}}).at("document");
        reject([&]{execute(request);},"invalid append");
        require(execute({{"command","snapshot"},{"mesh",true}}).at("document")==prior,"Rejected append changed document, revision or history");
    };
    write(output/"append-invalid.obj","v broken\nf nope\n");
    reject_unchanged({{"command","append"},{"path",(output/"append-invalid.obj").string()}});
    reject_unchanged({{"command","append"},{"path",(output/"append-missing.obj").string()}});
    // A 3MF's models can be appended now (verify_filament_removal_and_3mf_append);
    // a damaged 3MF is still rejected without touching the project.
    write(output/"append-broken.3mf","not a zip");
    reject_unchanged({{"command","append"},{"path",(output/"append-broken.3mf").string()}});
    write(output/"append-model.step","ISO-10303-21;\n");
    reject_unchanged({{"command","append"},{"path",(output/"append-model.step").string()}});
    reject_unchanged({{"command","append"},{"path",geometry.string()},{"mesh","invalid"}});
    const auto redone=execute({{"command","redo"},{"mesh",true}}).at("document");
    require(redone["objects"]==appended["objects"]&&redone["plates"]==appended["plates"],"Append redo changed model or plate state");
    passed("append is one undo step, preserves earlier history and rejects invalid imports without losing redo");

    const auto saved=output/"append-preserved.3mf";
    require(execute({{"command","save"},{"path",saved.string()},{"mesh",false}})["save"]["semantic_roundtrip_verified"]==true,"Append project failed verified save");
    {
        ArchiveModel source(input),reopened(saved);
        require(reopened.model.objects.size()==source.model.objects.size()+1,"Reopened append lost an object");
        for(std::size_t i=0;i<source.model.objects.size();++i)require_same_parts(*source.model.objects[i],*reopened.model.objects[i],false);
        require(reopened.plates.size()==1&&reopened.plates[0]->plate_name==source.plates[0]->plate_name&&
                Studio::ProfileCatalog::serialized_options(reopened.plates[0]->config)==Studio::ProfileCatalog::serialized_options(source.plates[0]->config),"Append save lost original plate configuration");
        require(Studio::ProfileCatalog::serialized_options(reopened.config)==Studio::ProfileCatalog::serialized_options(source.config),"Append save changed global print settings");
        std::ifstream payload(document_fs::path(reopened.model.get_auxiliary_file_temp_path())/"append-payload.txt");
        const std::string text((std::istreambuf_iterator<char>(payload)),{});
        require(text=="Existing auxiliary payload survives append, history and save.\n","Append/history lost original auxiliary payload");
    }
    verify_no_cached_append_previews(saved);
    {
        InspectPackage source(input),reopened(saved);
        require(source.read("Auxiliaries/.thumbnails/thumbnail_3mf.png")==reopened.read("Auxiliaries/.thumbnails/thumbnail_3mf.png"),
                "Append or relationship rewrite changed the true auxiliary cover bytes");
    }
    passed("append save removes cached plate images, bounds and dangling relationships while retaining auxiliary cover bytes");
    require(execute({{"command","undo"},{"mesh",false}})["document"]["dirty"]==true,"Undo of saved append should be dirty");
    require(execute({{"command","redo"},{"mesh",false}})["document"]["dirty"]==false,"Redo of saved append should restore clean token");
    passed("append verified save/reopen retains exact paint, part GUIDs, adaptive layers, plate config and auxiliary payload");

    for(const auto& kind:{"locked","multiple","unassigned"}) {
        const auto rejected_path=output/(std::string("append-")+kind+"-input.3mf");
        {
            ArchiveModel variant(input);
            if(std::string(kind)=="locked")variant.plates[0]->locked=true;
            else if(std::string(kind)=="multiple") {
                auto extra=std::make_unique<Slic3r::PlateData>();extra->plate_index=1;extra->plate_name="No implicit destination";
                extra->objects_and_instances={{0,0}};variant.plates.push_back(extra.get());extra.release();
            } else variant.plates[0]->objects_and_instances.clear();
            variant.save(rejected_path);
        }
        execute({{"command","open"},{"path",rejected_path.string()},{"mesh",false}});
        if(std::string(kind)=="multiple") {
            // Multi-plate projects append onto the active plate; every other
            // plate keeps its exact membership and settings.
            const auto prior=execute({{"command","snapshot"},{"mesh",false}}).at("document");
            const auto active=prior.at("plate_view").at("active").get<std::size_t>();
            const auto added=execute({{"command","append"},{"path",geometry.string()},{"mesh",false}}).at("document");
            require(added["objects"].size()==prior["objects"].size()+1,"Multi-plate append did not add exactly one object");
            for(std::size_t plate=0;plate<prior["plates"].size();++plate)if(plate!=active)
                require(added["plates"][plate]==prior["plates"][plate],"Multi-plate append changed another plate");
            auto expected=prior["plates"][active];expected["objects_and_instances"].push_back({prior["objects"].size(),0});
            require(added["plates"][active]==expected,"Multi-plate append did not land on the active plate");
            continue;
        }
        reject_unchanged({{"command","append"},{"path",geometry.string()},{"mesh",true}});
    }
    passed("append rejects locked and unassigned destination plates and appends multi-plate projects to the active plate");

    Studio::DocumentSession empty;empty.configure_paths(resources.string(),(output/"append-empty-work").string());empty.apply_config(config,provenance.dump());
    const auto empty_before=json::parse(empty.snapshot_json());
    require(empty_before["objects"].empty()&&empty_before["plates"].empty(),"Initial append fixture is not genuinely empty");
    const auto first=json::parse(empty.import_file(geometry.string(),false));
    require(first["objects"].size()==1&&first["plates"].size()==1&&first["plates"][0]["objects_and_instances"]==json::array({{0,0}}),"First append did not create one valid plate");
    require(first["source"]==empty_before["source"]&&first["profile"]==empty_before["profile"],"First append replaced current document identity");
    require(empty.undo(),"First append was not undoable");
    const auto empty_undo=json::parse(empty.snapshot_json());require(empty_undo["objects"].empty()&&empty_undo["plates"].empty(),"Undo of first append did not restore empty state");
    require(empty.redo(),"First append redo is absent");
    require(json::parse(empty.snapshot_json())["plates"]==first["plates"],"First append redo changed plate assignment");
    passed("first append into a genuinely empty document creates a default plate and supports undo/redo");
    if(slice) {
        empty.prepare_operation();const auto result=empty.slice((output/"append-first-slice").string(),2);
        write(output/"append-first-slice-result.json",result.report_json);require(result.success,"First appended model cannot slice: "+result.error);
        require(document_fs::file_size(result.gcode_path)>0,"First appended model produced no G-code");
        passed("first appended geometry slices and exports real G-code with retained active profiles");
    }
}

// Desktop delete filament (Sidebar::delete_filament, no "Merge with"):
// objects, parts and paint on the removed filament move to filament 1 in one
// undo step. A 3MF's models append to the open project as one group with the
// project's settings; filaments the project lacks print with filament 1.
// "batch": several edits as one undo step, all or nothing; and a 50-step history.
// Measure tool (desktop GLGizmoMeasure): picks on the full mesh and the
// distances between features; read-only, and stale after any edit.
void verify_measure(const document_fs::path& resources,const document_fs::path& output,
                    const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(),(output/"measure-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}});
    const auto placed=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}}).at("document");
    require(placed["objects"].size()==2,"Measure needs two cubes");
    {
        // Desktop puts a new shape in the nearest free spot to the plate centre.
        const auto a=placed["objects"][0]["instances"][0]["offset_mm"],b=placed["objects"][1]["instances"][0]["offset_mm"];
        const double apart=std::hypot(a[0].get<double>()-b[0].get<double>(),a[1].get<double>()-b[1].get<double>());
        require(apart>=15.5-1e-6&&apart<=23,"The second cube goes beside the first, not on it: "+std::to_string(apart));
    }
    // Move the small one a further 40 mm aside.
    const auto small=placed["objects"][1]; auto aside=small["instances"][0]["offset_mm"]; aside[0]=aside[0].get<double>()+40;
    const auto two=execute({{"command","transform"},{"object_id",small["id"]},{"instance_id",small["instances"][0]["id"]},{"offset_mm",aside},
                            {"rotation_degrees",small["instances"][0]["rotation_degrees"]},{"scale",small["instances"][0]["scale"]},{"mesh",false}}).at("document");
    auto centre=[&](int index){const auto offset=two["objects"][index]["instances"][0]["offset_mm"];
        return std::pair<double,double>{offset[0].get<double>(),offset[1].get<double>()};};
    auto pick=[&](double x,double y,const std::string& mode){
        return execute({{"command","measure_pick"},{"origin",{x,y,100.0}},{"direction",{0.0,0.0,-1.0}},{"mode",mode}}).at("measure_pick");};
    const auto [x0,y0]=centre(0); const auto [x1,y1]=centre(1);
    const auto top20=pick(x0,y0,"plane"), top10=pick(x1,y1,"plane");
    require(top20.at("hit")==true&&top20.at("feature").at("type")=="plane"&&top10.at("feature").at("type")=="plane","Plane picks missed the cubes: "+top20.dump()+" "+top10.dump());
    require(std::abs(top20.at("hit_point")[2].get<double>()-20)<1e-3&&std::abs(top10.at("hit_point")[2].get<double>()-10)<1e-3,"Plane picks hit the wrong height");
    require(std::abs(top20.at("feature").at("normal")[2].get<double>()-1)<1e-6,"A top face's normal must point up");
    const auto between=execute({{"command","measure_between"},{"first",top20.at("id")},{"second",top10.at("id")}}).at("measure_between");
    require(between.contains("distance")&&std::abs(between.at("distance").get<double>()-10)<1e-3,"Two parallel tops 10 mm apart: "+between.dump());
    passed("measure: picks a cube's top face on the full mesh and finds 10 mm between parallel tops");
    const auto edge=pick(x0+9.9,y0,"feature");
    require(edge.at("hit")==true&&edge.at("feature").at("type")=="edge"&&std::abs(edge.at("feature").at("length").get<double>()-20)<1e-3,
            "A tap beside a top edge picks the 20 mm edge: "+edge.dump());
    const auto point=pick(x0+3,y0+2,"point");
    require(point.at("feature").at("type")=="point"&&std::abs(point.at("feature").at("point")[2].get<double>()-20)<1e-3,"Point mode picks the exact surface point");
    const auto to_point=execute({{"command","measure_between"},{"first",edge.at("id")},{"second",point.at("id")},{"first_center",true}}).at("measure_between");
    // Two points have only a direct distance (desktop shows "Direct distance").
    require(std::abs(to_point.value("direct_distance",-1.0)-std::hypot(10-3.0,0-2.0))<1e-2&&to_point.contains("xyz"),
            "An edge's centre to a point: "+to_point.dump());
    require(execute({{"command","measure_pick"},{"origin",{x0,y0,100.0}},{"direction",{0.0,0.0,1.0}}}).at("measure_pick").at("hit")==false,"A ray pointing away hits nothing");
    passed("measure: edges, points and centres measure like desktop; a miss says so");
    {
        // Desktop's Measure assembly: the small cube's +X face put 5 mm from the big cube's
        // +X face (along its normal), then the small cube's side centred on the big top.
        auto small_centre=[&](const json& document){const auto box=document["objects"][1]["instances"][0]["bounds"];
            return std::array<double,3>{(box["min"][0].get<double>()+box["max"][0].get<double>())/2,(box["min"][1].get<double>()+box["max"][1].get<double>())/2,
                                        box["min"][2].get<double>()};};
        auto ray=[&](double x,double y,double z,double dx){return execute({{"command","measure_pick"},{"origin",{x,y,z}},{"direction",{dx,0.0,0.0}},
                                                                             {"mode","plane"}}).at("measure_pick");};
        const auto big_side=ray(x0+80,y0,15,-1),small_side=ray(x1+50,y1,5,-1);
        require(big_side.at("feature").at("normal")[0].get<double>()>0.99&&small_side.at("feature").at("normal")[0].get<double>()>0.99,
                "Both +X faces: "+big_side.dump().substr(0,160));
        const auto apart=execute({{"command","measure_assemble"},{"first",big_side.at("id")},{"second",small_side.at("id")},{"action","distance"},
                                  {"distance_mm",5.0},{"mesh",false}});
        require(apart.at("measure_assemble").at("changed")==true&&std::abs(small_centre(apart.at("document"))[0]-(x0+10))<0.01,
                "The small cube's face sits 5 mm out from the big one's: "+std::to_string(small_centre(apart.at("document"))[0]-x0));
        execute({{"command","undo"},{"mesh",false}});
        const auto top=pick(x0,y0,"plane"),side=ray(x1+50,y1,5,-1);
        const auto centred=execute({{"command","measure_assemble"},{"first",top.at("id")},{"second",side.at("id")},{"action","center"},{"mesh",false}});
        const auto at=small_centre(centred.at("document"));
        require(std::abs(at[0]-x0)<0.01&&std::abs(at[1]-y0)<0.01&&std::abs(at[2])<1e-6,
                "Centre coincidence puts the cube over the big top, and objects stay on the bed");
        execute({{"command","undo"},{"mesh",false}});
        const auto again=pick(x0,y0,"plane");
        reject([&]{execute({{"command","measure_assemble"},{"first",again.at("id")},{"second",again.at("id")},{"action","parallel"}});},"one feature twice");
        reject([&]{execute({{"command","measure_assemble"},{"first",again.at("id")},{"second",again.at("id").get<int>()+1},{"action","spin"}});},"an unknown action");
        const auto top2=pick(x0,y0,"plane"),side2=ray(x1+50,y1,5,-1);
        const auto flipped=execute({{"command","measure_assemble"},{"first",top2.at("id")},{"second",side2.at("id")},{"action","flip"},{"mesh",false}});
        require(flipped.at("measure_assemble").at("changed")==true,"Flip by Face 2 turns the small cube over");
        execute({{"command","undo"},{"mesh",false}});
        const auto top3=pick(x0,y0,"plane"),side3=ray(x1+50,y1,5,-1);
        const auto turned=execute({{"command","measure_assemble"},{"first",top3.at("id")},{"second",side3.at("id")},{"action","rotate"},
                                   {"distance_mm",45.0},{"mesh",false}});
        const auto tbox=turned.at("document")["objects"][1]["instances"][0]["bounds"];
        require(std::abs(tbox["max"][1].get<double>()-tbox["min"][1].get<double>()-10*std::sqrt(2.0))<0.05,
                "Turned 45° about its +X face's normal, the cube is a diagonal wide in Y");
        execute({{"command","undo"},{"mesh",false}});
        passed("measure assembly: distance, centre coincidence and parallel move the second object, as desktop's Assemble");
    }
    const auto first=two["objects"][0];
    execute({{"command","transform"},{"object_id",first["id"]},{"instance_id",first["instances"][0]["id"]},
             {"offset_mm",{x0+5,y0,first["instances"][0]["offset_mm"][2]}},{"rotation_degrees",first["instances"][0]["rotation_degrees"]},
             {"scale",first["instances"][0]["scale"]},{"mesh",false}});
    reject([&]{execute({{"command","measure_between"},{"first",top20.at("id")},{"second",top10.at("id")}});},"measure after an edit");
    passed("measure: picks go stale after an edit");
}

// Variable layer height (desktop LayersEditing): brush strokes preview
// without changing the project and commit as one undo step.
void verify_layer_height(const document_fs::path& resources,const document_fs::path& output,
                         const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(),(output/"layer-height-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto added=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
    const auto oid=added["objects"][0]["id"].get<std::string>();
    const auto start=execute({{"command","layer_height_profile"},{"object_id",oid}}).at("layer_height");
    require(std::abs(start.at("height").get<double>()-20)<1e-6&&start.at("profile").size()>=4&&start.at("layers").get<int>()>50,
            "The default profile covers the 20 mm cube: "+start.dump());
    const double base=start.at("base").get<double>(), smallest=start.at("min").get<double>();
    require(base>smallest&&start.at("max").get<double>()>base,"Nozzle limits bracket the base layer height");
    json samples=json::array();
    for(int tick=0;tick<40;++tick) samples.push_back({{"z",10.0},{"action",1},{"strength",0.005}});
    const auto preview=execute({{"command","layer_height_preview"},{"object_id",oid},{"samples",samples},{"band_mm",2.0}});
    require(preview.at("layer_height").at("layers").get<int>()>start.at("layers").get<int>(),"Thinner at 10 mm adds layers");
    require(!preview.contains("document"),"A preview sends no new document");
    require(execute({{"command","layer_height_profile"},{"object_id",oid}}).at("layer_height").at("profile")==start.at("profile"),
            "A preview never changes the project");
    passed("layer height: a Thinner stroke previews more layers without changing the project");
    const auto committed=execute({{"command","layer_height_stroke"},{"object_id",oid},{"samples",samples},{"band_mm",2.0},{"mesh",false}});
    require(committed.at("document").at("objects")[0].at("adaptive_layers").size()>=4&&committed.at("document").at("can_undo")==true,
            "A committed stroke stores the profile");
    const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(undone["objects"][0]["adaptive_layers"].empty(),"One undo removes the whole stroke");
    execute({{"command","redo"},{"mesh",false}});
    const auto smoothed=execute({{"command","layer_height_smooth"},{"object_id",oid},{"radius",5},{"keep_min",false},{"mesh",false}});
    require(smoothed.at("layer_height").at("profile").size()>=4,"Smooth keeps a profile");
    reject([&]{execute({{"command","layer_height_preview"},{"object_id",oid},{"samples",samples},{"band_mm",20.0}});},"band wider than 10 mm");
    reject([&]{execute({{"command","layer_height_smooth"},{"object_id",oid},{"radius",0}});},"smoothing radius 0");
    passed("layer height: a stroke commits as one undo step, Smooth works, and limits are enforced");
}

void verify_cut(const document_fs::path& resources,const document_fs::path& output,
                const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(),(output/"cut-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto added=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
    const auto before=added["objects"];
    const auto oid=before[0]["id"].get<std::string>(), iid=before[0]["instances"][0]["id"].get<std::string>();
    const auto box=before[0]["instances"][0]["bounds"];
    const double cx=(box["min"][0].get<double>()+box["max"][0].get<double>())/2, cy=(box["min"][1].get<double>()+box["max"][1].get<double>())/2;
    auto height=[](const json& object){return object["instances"][0]["bounds"]["max"][2].get<double>()-object["instances"][0]["bounds"]["min"][2].get<double>();};
    auto resting=[](const json& object){return std::abs(object["instances"][0]["bounds"]["min"][2].get<double>())<1e-4;};
    auto members=[](const json& document){std::size_t count=0;for(const auto& plate:document["plates"])count+=plate["objects_and_instances"].size();return count;};

    // Desktop defaults: keep both, the upper part placed on its cut face, the lower as it was.
    const auto cut=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"mesh",false}});
    const auto two=cut.at("document")["objects"];
    require(cut.at("cut").at("objects").size()==2&&two.size()==2,"A cut through the middle makes two objects: "+cut.at("cut").dump());
    std::vector<double> heights{height(two[0]),height(two[1])};
    std::sort(heights.begin(),heights.end());
    require(std::abs(heights[0]-8)<1e-3&&std::abs(heights[1]-12)<1e-3,"The parts are 8 and 12 mm tall");
    require(resting(two[0])&&resting(two[1]),"Both parts rest on the bed");
    require(members(cut.at("document"))==2,"Both parts are on the plate");
    require(cut.at("document")["can_undo"]==true,"A cut can be undone");
    const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(undone["objects"]==before,"One undo brings the whole object back");
    passed("cut: a plane through a cube makes two resting parts on the plate, undone in one step");

    const auto parts=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"cut_to_parts",true},{"mesh",false}});
    const auto one=parts.at("document")["objects"];
    require(one.size()==1&&one[0]["volumes"].size()==2&&std::abs(height(one[0])-20)<1e-3,"Cut to parts keeps one object with two parts");
    execute({{"command","undo"},{"mesh",false}});
    const auto lower=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"keep_upper",false},{"mesh",false}});
    require(lower.at("document")["objects"].size()==1&&std::abs(height(lower.at("document")["objects"][0])-8)<1e-3,"Keeping only the lower part");
    execute({{"command","undo"},{"mesh",false}});
    const auto flipped=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,5.0}},{"upper","flip"},{"lower","keep"},{"mesh",false}});
    require(flipped.at("document")["objects"].size()==2,"Flip keeps both parts");
    execute({{"command","undo"},{"mesh",false}});
    const auto sideways=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,10.0}},{"rotation",{90.0,0.0,0.0}},
                                 {"upper","keep"},{"mesh",false}});
    const auto halves=sideways.at("document")["objects"];
    require(halves.size()==2&&std::abs(height(halves[0])-20)<1e-3&&std::abs(height(halves[1])-20)<1e-3,"A vertical plane splits the cube into two full-height halves");
    execute({{"command","undo"},{"mesh",false}});
    passed("cut: cut to parts, keep one side, flip and a rotated plane follow desktop");

    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,30.0}}});},"a plane above the object");
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"keep_upper",false},{"keep_lower",false}});},"keeping nothing");
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"upper","sideways"}});},"an unknown after-cut choice");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"]==before,"Refused cuts change nothing");
    passed("cut: a plane that misses, keeping nothing and unknown choices are refused without a change");

    // Desktop's connectors: a plug is a peg on one part and a hole in the other;
    // a dowel makes holes in both and a pin of its own.
    auto connector=[&](const char* type,double x,double y){return json{{"position",{x,y,8.0}},{"type",type},{"shape","circle"},{"size_mm",4.0},{"depth_mm",3.0}};};
    auto kinds=[](const json& objects){std::vector<int> types;for(const auto& o:objects)for(const auto& v:o["volumes"])types.push_back(v["type"].get<int>());return types;};
    const auto plugged=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                                {"connectors",json::array({connector("plug",cx,cy)})},{"mesh",false}});
    const auto plug_parts=plugged.at("document")["objects"];
    const auto plug_types=kinds(plug_parts);
    require(plug_parts.size()==2&&std::count(plug_types.begin(),plug_types.end(),1)==1&&std::count(plug_types.begin(),plug_types.end(),0)==3,
            "A plug is a hole in one part and a peg on the other: "+json(plug_types).dump());
    {
        // Desktop's Invalidate cut info: both halves become ordinary objects, so Clone works again.
        require(plug_parts[0]["cut_linked"]==true&&plug_parts[1]["cut_linked"]==true,"The halves are linked by their cut");
        const auto half=plug_parts[0]["id"].get<std::string>(), half_instance=plug_parts[0]["instances"][0]["id"].get<std::string>();
        bool refused=false;try{execute({{"command","duplicate"},{"object_id",half},{"instance_id",half_instance},{"translation_mm",{30.0,0.0,0.0}}});}catch(...){refused=true;}
        require(refused,"A linked cut part can't be cloned");
        const auto unlinked=execute({{"command","invalidate_cut"},{"object_id",half},{"mesh",false}}).at("document")["objects"];
        require(unlinked[0]["cut_linked"]==false&&unlinked[1]["cut_linked"]==false,"Both halves are ordinary objects now");
        const auto cloned=execute({{"command","duplicate"},{"object_id",half},{"instance_id",half_instance},{"translation_mm",{30.0,0.0,0.0}},{"mesh",false}});
        require(cloned.at("document")["objects"].size()==3,"Clone works after unlinking");
        bool again=false;try{execute({{"command","invalidate_cut"},{"object_id",half}});}catch(...){again=true;}
        require(again,"An ordinary object has no cut to unlink");
        execute({{"command","undo"},{"mesh",false}});
        const auto relinked=execute({{"command","undo"},{"mesh",false}}).at("document")["objects"];
        require(relinked.size()==2&&relinked[0]["cut_linked"]==true,"Undo links them again");
        passed("cut: Invalidate cut info unlinks every half of a cut in one undo step");
    }
    execute({{"command","undo"},{"mesh",false}});
    {
        // Desktop's Convert from inch / Restore to inch (ModelObject::convert_units).
        const auto small=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}}).at("document")["objects"].back();
        const auto small_id=small["id"].get<std::string>();
        const auto inches=execute({{"command","convert_units"},{"object_id",small_id},{"type","from_inch"},{"mesh",false}});
        const auto grown=inches.at("document")["objects"].back();
        require(grown["id"]==inches.at("converted").at("object_id")&&grown["volumes"][0]["units"]=="inch"&&std::abs(height(grown)-254)<0.01&&resting(grown),
                "From inch makes the 10 mm cube 254 mm and keeps it on the bed: "+std::to_string(height(grown)));
        bool twice=false;try{execute({{"command","convert_units"},{"object_id",grown["id"]},{"type","from_inch"}});}catch(...){twice=true;}
        bool meters=false;try{execute({{"command","convert_units"},{"object_id",grown["id"]},{"type","to_meter"}});}catch(...){meters=true;}
        require(twice&&meters,"An inch part can't convert from inch again or restore to meter");
        const auto back=execute({{"command","convert_units"},{"object_id",grown["id"]},{"type","to_inch"},{"mesh",false}}).at("document")["objects"].back();
        require(back["volumes"][0]["units"]==""&&std::abs(height(back)-10)<0.01,"Restore to inch brings it back to 10 mm");
        const auto from_meter=execute({{"command","convert_units"},{"object_id",back["id"]},{"type","from_meter"},{"mesh",false}}).at("document")["objects"].back();
        require(from_meter["volumes"][0]["units"]=="meter"&&std::abs(height(from_meter)-10000)<0.5,"From meter scales by 1000");
        const auto restored=execute({{"command","convert_units"},{"object_id",from_meter["id"]},{"type","to_meter"},{"mesh",false}}).at("document")["objects"].back();
        require(restored["volumes"][0]["units"]==""&&std::abs(height(restored)-10)<0.01&&resting(restored),"Restore to meter returns the original cube");
        for(int i=0;i<5;++i)execute({{"command","undo"},{"mesh",false}});
        require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size()==1,"Undo takes every step back");
        passed("units: Convert from inch / meter and Restore, each one undo step");
    }
    const auto doweled=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                                {"connectors",json::array({connector("dowel",cx-4,cy),connector("dowel",cx+4,cy)})},{"mesh",false}});
    const auto dowel_parts=doweled.at("document")["objects"];
    const auto dowel_types=kinds(dowel_parts);
    require(dowel_parts.size()==4&&std::count(dowel_types.begin(),dowel_types.end(),1)==4,
            "Two dowels: two pins of their own and two holes in each part: "+json(dowel_types).dump()+" in "+std::to_string(dowel_parts.size()));
    std::size_t placed=0;for(const auto& plate:doweled.at("document")["plates"])placed+=plate["objects_and_instances"].size();
    require(placed==4,"The pins are on the plate too");
    execute({{"command","undo"},{"mesh",false}});
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                        {"connectors",json::array({connector("plug",cx+40,cy)})}});},"a connector outside the cut face");
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},{"cut_to_parts",true},
                        {"connectors",json::array({connector("plug",cx,cy)})}});},"connectors with cut to parts");
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                        {"connectors",json::array({connector("glue",cx,cy)})}});},"an unknown connector");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"]==before,"Refused connector cuts change nothing");
    passed("cut: plug and dowel connectors follow desktop, and connectors off the cut face are refused");

    // Snap (with desktop's gap and bulge) and thread: a hole in one part and
    // the connector on the other; frustum plugs and tolerances in mm.
    auto snap=connector("snap",cx,cy);snap["snap_gap"]=0.4;snap["snap_bulge"]=0.2;snap["size_mm"]=6.0;snap["depth_mm"]=5.0;
    auto thread=connector("thread",cx-5,cy);thread["shape"]="square";thread["size_mm"]=5.0;
    auto frustum=connector("plug",cx+5,cy);frustum["style"]="frustum";frustum["size_tolerance"]=0.4;frustum["depth_tolerance"]=1.5;
    const auto mixed=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                              {"connectors",json::array({snap})},{"mesh",false}});
    const auto snap_types=kinds(mixed.at("document")["objects"]);
    require(mixed.at("document")["objects"].size()==2&&std::count(snap_types.begin(),snap_types.end(),1)==1,
            "A snap is a hole in one part and the snap on the other: "+json(snap_types).dump());
    execute({{"command","undo"},{"mesh",false}});
    const auto threaded=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                                 {"connectors",json::array({thread,frustum})},{"mesh",false}});
    const auto thread_types=kinds(threaded.at("document")["objects"]);
    require(threaded.at("document")["objects"].size()==2&&std::count(thread_types.begin(),thread_types.end(),1)==2,
            "A thread and a frustum plug: two holes in one part: "+json(thread_types).dump());
    execute({{"command","undo"},{"mesh",false}});
    auto loose=connector("plug",cx,cy);loose["size_tolerance"]=2.5;
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                        {"connectors",json::array({loose})}});},"a tolerance over desktop's 2 mm");
    auto bulging=snap;bulging["snap_bulge"]=0.45;
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}},
                        {"connectors",json::array({bulging})}});},"a snap bulge larger than its gap");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"]==before,"Snap and thread checks change nothing");
    passed("cut: snap and thread connectors, frustum plugs and tolerances follow desktop's limits");

    // The cut face for the connector checks: a 20 mm square in the plane's own frame.
    auto section=[&](json center,json rotation){
        return execute({{"command","cut_section"},{"object_id",oid},{"instance_id",iid},{"center",center},{"rotation",rotation}}).at("cut_section")["polygons"];
    };
    auto extent=[](const json& outline){
        double lx=1e9,ly=1e9,hx=-1e9,hy=-1e9;
        for(const auto& p:outline){lx=std::min(lx,p[0].get<double>());hx=std::max(hx,p[0].get<double>());
                                   ly=std::min(ly,p[1].get<double>());hy=std::max(hy,p[1].get<double>());}
        return std::array<double,4>{lx,ly,hx,hy};
    };
    const auto flat=section({cx,cy,8.0},{0.0,0.0,0.0});
    require(flat.size()==1&&flat[0]["holes"].empty(),"One island across the cube: "+flat.dump());
    const auto square=extent(flat[0]["outline"]);
    require(std::abs(square[0]+10)<1e-3&&std::abs(square[1]+10)<1e-3&&std::abs(square[2]-10)<1e-3&&std::abs(square[3]-10)<1e-3,
            "The section is the cube's 20 mm square round the plane's centre");
    const auto upright=section({cx,cy,10.0},{90.0,0.0,0.0});
    const auto side=extent(upright.at(0)["outline"]);
    require(std::abs(side[0]+10)<1e-3&&std::abs(side[1]+10)<1e-3&&std::abs(side[3]-10)<1e-3,"A vertical plane's section is in its own frame");
    require(section({cx,cy,40.0},{0.0,0.0,0.0}).empty(),"A plane above the cube has no section");
    passed("cut_section: the cut face in the plane's own frame, empty off the object");

    // Desktop's Dovetail: a tongue on one part fits a groove in the other.
    const auto dovetail=execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,10.0}},{"dovetail",true},
                                 {"upper","keep"},{"groove",{{"depth_mm",3.0},{"width_mm",8.0}}},{"mesh",false}});
    const auto tongue_and_groove=dovetail.at("document")["objects"];
    require(tongue_and_groove.size()==2,"A dovetail cut makes two objects: "+dovetail.at("cut").dump());
    const double total=height(tongue_and_groove[0])+height(tongue_and_groove[1]);
    require(total>21.5&&total<24,"The tongue reaches into the other part: heights add to "+std::to_string(total));
    execute({{"command","undo"},{"mesh",false}});
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,10.0}},{"dovetail",true},
                        {"groove",{{"flap_angle_deg",10.0}}}});},"a 10° flap angle");
    reject([&]{execute({{"command","cut"},{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,10.0}},{"dovetail",true},{"cut_to_parts",true}});},
           "a dovetail cut to parts");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"]==before,"Refused dovetail cuts change nothing");
    passed("cut: a dovetail cut makes two parts whose tongue and groove overlap, with desktop's limits");

    // Desktop's "Assign the part to the other side": a 10 mm cube part beside
    // the 20 mm one; a cut at 8 mm leaves four pieces. Moving the small cube's
    // top below keeps that cube whole in the lower object.
    execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","cube"},{"size_mm",10},{"mesh",false}});
    const json plane={{"object_id",oid},{"instance_id",iid},{"center",{cx,cy,8.0}}};
    json ask=plane;ask["command"]="cut_pieces";
    const auto pieces=execute(ask).at("cut_pieces").at("pieces");
    require(pieces.size()==4,"Two parts cut through make four pieces: "+std::to_string(pieces.size()));
    std::size_t small_top=pieces.size();double smallest=1e9;std::size_t above=0;
    for(std::size_t i=0;i<pieces.size();++i){
        require(pieces[i]["vertices"].size()==pieces[i]["triangles"].get<std::size_t>()*9,"Each small piece comes with its triangles");
        if(pieces[i]["upper"]==true){++above;const double size=pieces[i]["volume_mm3"].get<double>();if(size<smallest){smallest=size;small_top=i;}}
    }
    require(above==2&&std::abs(smallest-200)<1,"Two pieces above, the small cube's 2 mm top is 200 mm³: "+std::to_string(smallest));
    json sides=json::array();for(std::size_t i=0;i<pieces.size();++i)sides.push_back(i==small_top?false:pieces[i]["upper"].get<bool>());
    json moved=plane;moved["command"]="cut";moved["pieces"]=sides;moved["upper"]="keep";moved["mesh"]=false;
    const auto assigned=execute(moved).at("document")["objects"];
    std::vector<double> assigned_heights;for(const auto& object:assigned)if(object["id"]!=oid)assigned_heights.push_back(height(object));
    std::sort(assigned_heights.begin(),assigned_heights.end());
    require(assigned.size()==2&&assigned_heights.size()==2&&std::abs(assigned_heights[0]-10)<1e-3&&std::abs(assigned_heights[1]-12)<1e-3,
            "The lower object keeps the small cube whole (10 mm), the upper is 12 mm");
    execute({{"command","undo"},{"mesh",false}});
    json everything=plane;everything["command"]="cut";everything["pieces"]=json::array({true,true,true,true});
    reject([&]{execute(everything);},"every piece on one side");
    json miscounted=plane;miscounted["command"]="cut";miscounted["pieces"]=json::array({true,false});
    reject([&]{execute(miscounted);},"a piece list that doesn't match the cut");
    json with_parts=moved;with_parts["cut_to_parts"]=true;
    reject([&]{execute(with_parts);},"moved pieces with Cut to parts");
    passed("cut: pieces can move to the other side (desktop's part selection), whole and in one undo step");
    {
        // The last object can be deleted (desktop's Delete all) and Undo brings it back.
        // (Last here: New project replaces the document.)
        auto all=execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"];
        while(all.size()>1){execute({{"command","delete"},{"object_id",all.back()["id"]},{"instance_id",all.back()["instances"][0]["id"]},{"mesh",false}});
            all=execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"];}
        const auto only=all;
        require(only.size()==1,"One object before deleting it");
        const auto emptied=execute({{"command","delete"},{"object_id",only[0]["id"]},{"instance_id",only[0]["instances"][0]["id"]},{"mesh",false}}).at("document");
        require(emptied["objects"].empty()&&emptied["can_undo"]==true,"The last object goes, and Undo can bring it back");
        require(execute({{"command","undo"},{"mesh",false}}).at("document")["objects"].size()==1,"Undo brings the last object back");
        // Desktop's New Project: an empty plate, the same presets, no undo.
        const auto layer=execute({{"command","snapshot"},{"mesh",false}});
        execute({{"command","plate_add"},{"mesh",false}});
        const auto fresh=json::parse(engine.execute(json{{"command","new_project"},{"mesh",false}}.dump())).at("document");
        require(fresh["objects"].empty()&&fresh["plates"].size()==1&&fresh["can_undo"]==false&&fresh["dirty"]==false,
                "New project is one empty plate with no undo: "+fresh["plates"].dump().substr(0,200));
        require(fresh["profile"]==layer.at("document")["profile"],"New project keeps the presets in use");
        passed("project: the last object can be deleted and undone; New project starts an empty plate with the same presets");
    }
}

void verify_object_booleans(const document_fs::path& resources,const document_fs::path& output,
                            const std::function<void(const std::string&)>& passed) {
    // Desktop's Mesh Boolean, object mode: two 20 mm cubes overlapping by half.
    Studio::Engine engine(resources.string(),(output/"object-boolean-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}});
    const auto placed=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document")["objects"];
    const auto first=placed[0],second=placed[1];
    auto offset=first["instances"][0]["offset_mm"];offset[0]=offset[0].get<double>()+10;
    execute({{"command","transform"},{"object_id",second["id"]},{"instance_id",second["instances"][0]["id"]},{"offset_mm",offset},
             {"rotation_degrees",second["instances"][0]["rotation_degrees"]},{"scale",second["instances"][0]["scale"]},{"mesh",false}});
    const std::string a=first["id"],b=second["id"];
    auto size_of=[&](const json& document,const std::string& id){for(const auto& object:document["objects"])if(object["id"]==id){
        const auto box=object["instances"][0]["bounds"];return std::array<double,3>{box["max"][0].get<double>()-box["min"][0].get<double>(),
            box["max"][1].get<double>()-box["min"][1].get<double>(),box["max"][2].get<double>()-box["min"][2].get<double>()};}
        return std::array<double,3>{0,0,0};};
    const auto united=execute({{"command","mesh_boolean_objects"},{"a",{a,b}},{"operation","union"},{"mesh",false}});
    const auto united_id=united.at("boolean").at("object_id").get<std::string>();
    const auto joined=size_of(united.at("document"),united_id);
    require(united.at("document")["objects"].size()==1&&std::abs(joined[0]-30)<1e-3&&std::abs(joined[2]-20)<1e-3,
            "The union is one 30 mm long object in place of both: "+std::to_string(joined[0]));
    require(united.at("boolean").at("name")=="Cube_Boolean","Named after the first object");
    execute({{"command","undo"},{"mesh",false}});
    const auto shared=execute({{"command","mesh_boolean_objects"},{"a",{a,b}},{"operation","intersection"},{"keep_originals",true},{"mesh",false}});
    const auto overlap=size_of(shared.at("document"),shared.at("boolean").at("object_id").get<std::string>());
    require(shared.at("document")["objects"].size()==3&&std::abs(overlap[0]-10)<1e-3,"Keep originals: the 10 mm overlap joins both cubes");
    execute({{"command","undo"},{"mesh",false}});
    const auto cut=execute({{"command","mesh_boolean_objects"},{"a",{a}},{"b",{b}},{"operation","difference"},{"keep_originals",true},{"mesh",false}});
    const auto left=size_of(cut.at("document"),cut.at("boolean").at("object_id").get<std::string>());
    require(cut.at("document")["objects"].size()==2&&std::abs(left[0]-10)<1e-3,"A minus B leaves 10 mm, and B stays: "+std::to_string(left[0]));
    execute({{"command","undo"},{"mesh",false}});
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size()==2,"One undo brings both cubes back");
    reject([&]{execute({{"command","mesh_boolean_objects"},{"a",{a}},{"operation","intersection"}});},"an intersection of one object");
    reject([&]{execute({{"command","mesh_boolean_objects"},{"a",{a}},{"b",{a}},{"operation","difference"}});},"an object on both sides");
    reject([&]{execute({{"command","mesh_boolean_objects"},{"a",{a,b}},{"operation","shake"}});},"an unknown operation");
    offset[0]=first["instances"][0]["offset_mm"][0].get<double>()+20;
    const auto touching=execute({{"command","transform"},{"object_id",b},{"instance_id",second["instances"][0]["id"]},{"offset_mm",offset},
             {"rotation_degrees",second["instances"][0]["rotation_degrees"]},{"scale",second["instances"][0]["scale"]},{"mesh",false}}).at("document");
    for (const auto* operation : {"union","difference"}) {
        const bool subtract=std::string(operation)=="difference";
        const auto result=execute({{"command","mesh_boolean_objects"},{"a",subtract?json::array({a}):json::array({a,b})},
                                   {"b",subtract?json::array({b}):json::array()},{"operation",operation},{"mesh",false}});
        const auto extent=size_of(result.at("document"),result.at("boolean").at("object_id").get<std::string>());
        require(std::abs(extent[0]-(subtract?20:40))<1e-3,"Wrong result on a shared coplanar face");
        require(execute({{"command","undo"},{"mesh",false}}).at("document").at("objects")==touching.at("objects"),
                "Undo did not restore both touching objects");
    }
    const auto prior=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    reject([&]{execute({{"command","mesh_boolean_objects"},{"a",{a,b}},{"operation","intersection"}});},"zero-volume contact");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document").at("revision")==prior.at("revision"),
            "An empty intersection changed history");
    for (bool open : {true,false}) {
        auto xml=generic_cube_xml();
        xml.replace(xml.find("<build>"),std::string::npos,R"(<build><item objectid="1"/></build></model>)");
        const auto first_face=xml.find("<triangle "), length=xml.find("/>",first_face)+2-first_face;
        if (open) xml.erase(first_face,length);
        else xml.insert(first_face,xml.substr(first_face,length));
        const auto fixture=output/(open?"open-operand.3mf":"nonmanifold-operand.3mf");
        write_model_package(fixture,xml);
        const auto added=execute({{"command","append"},{"path",fixture.string()},{"mesh",false}}).at("document");
        const auto invalid=added.at("objects").back().at("id");
        for (const auto* op : {"union","intersection","difference"}) {
            const bool diff=std::string(op)=="difference";
            bool refused=false;
            try { execute({{"command","mesh_boolean_objects"},{"a",diff?json::array({a}):json::array({a,invalid})},
                           {"b",diff?json::array({invalid}):json::array()},{"operation",op},{"mesh",false}}); }
            catch (const std::exception& e) { refused=std::string(e.what()).find("manifold")!=std::string::npos; }
            require(refused && execute({{"command","snapshot"},{"mesh",false}}).at("document").at("revision")==added.at("revision"),
                    "Open or non-manifold operand reached a Boolean edit");
        }
        execute({{"command","undo"},{"mesh",false}});
    }
    passed("mesh boolean: objects unite, intersect and subtract into one new object (desktop's object mode), one undo step");
}

void verify_parts(const document_fs::path& resources,const document_fs::path& output,
                  const std::function<void(const std::string&)>& passed,bool slice) {
    Studio::Engine engine(resources.string(),(output/"parts-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto added=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
    const auto oid=added["objects"][0]["id"].get<std::string>(), iid=added["objects"][0]["instances"][0]["id"].get<std::string>();
    const auto box=added["objects"][0]["instances"][0]["bounds"];
    auto volume=[&](const json& document,const std::string& vid){for(const auto& v:document["objects"][0]["volumes"])if(v["id"]==vid)return v;return json();};
    const auto modifier=execute({{"command","add_volume"},{"object_id",oid},{"type","modifier"},{"shape","cube"},{"mesh",false}});
    const auto mid=modifier.at("added").at("volume_id").get<std::string>();
    const auto mod=volume(modifier.at("document"),mid);
    require(modifier.at("document")["objects"][0]["volumes"].size()==2,"A modifier is added inside the object");
    require(mod["type"]==2&&mod["name"]=="Cube modifier"&&mod["local_bounds"]["max"][0].get<double>()-mod["local_bounds"]["min"][0].get<double>()>10,
            "It is the spec's 'Cube modifier', sized from the bed: "+mod.dump());
    // Centred on the object (spec 2.3), so its box centre is the object's local centre.
    require(std::abs(mod["offset_mm"][0].get<double>())<1e-6&&std::abs(mod["offset_mm"][1].get<double>())<1e-6,"A modifier sits centred in the object: "+mod.dump());
    require(modifier.at("document")["can_undo"]==true,"Adding a part can be undone");
    require(execute({{"command","undo"},{"mesh",false}}).at("document")["objects"][0]["volumes"].size()==1,"One undo removes the modifier");
    execute({{"command","redo"},{"mesh",false}});
    passed("parts: a modifier is added centred in the object, undone in one step");

    // Repeated snapshots must retain exact local bounds.
    const auto original_local=volume(execute({{"command","snapshot"},{"mesh",false}}).at("document"),mid)["local_bounds"];
    require(volume(execute({{"command","snapshot"},{"mesh",false}}).at("document"),mid)["local_bounds"]==original_local,
            "Repeated snapshot changed local bounds");
    auto instance=added["objects"][0]["instances"][0];
    auto position=instance["offset_mm"].get<std::array<double,3>>(); position[0]+=5;
    const auto posed=execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},
                              {"offset_mm",position},{"rotation_degrees",instance["rotation_degrees"]},
                              {"scale",instance["scale"]},{"mesh",false}}).at("document");
    require(volume(posed,mid)["local_bounds"]==original_local,"Instance move changed local bounds");
    const auto posed_box=posed["objects"][0]["instances"][0]["bounds"];
    for (const auto* edge : {"min", "max"}) {
        require(std::abs(posed_box[edge][0].get<double>() - box[edge][0].get<double>() - 5.0)<1e-5 &&
                std::abs(posed_box[edge][1].get<double>() - box[edge][1].get<double>())<1e-5 &&
                std::abs(posed_box[edge][2].get<double>() - box[edge][2].get<double>())<1e-5,
                "Instance translation used stale exact bounds");
    }
    const auto unposed=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(unposed["objects"][0]["instances"][0]["bounds"]==box,"Instance undo used stale bounds");
    const auto reposed=execute({{"command","redo"},{"mesh",false}}).at("document");
    require(reposed["objects"][0]["instances"][0]["bounds"]==posed_box,"Instance redo used stale bounds");
    execute({{"command","undo"},{"mesh",false}});
    execute({{"command","volume_transform"},{"object_id",oid},{"volume_id",mid},{"offset_mm",{1.0,2.0,3.0}},{"rotation_degrees",{0,0,45}},{"scale",{1,1,2}},{"mesh",false}});
    auto now=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    auto moved=volume(now,mid);
    require(std::abs(moved["offset_mm"][2].get<double>()-3)<1e-6&&std::abs(moved["rotation_degrees"][2].get<double>()-45)<1e-6&&std::abs(moved["scale"][2].get<double>()-2)<1e-6,
            "A part moves, turns and scales inside its object: "+moved.dump());
    require(now["objects"][0]["instances"][0]["bounds"]==box,"A modifier never moves its object");
    const auto transformed_local=moved["local_bounds"];
    const double old_width=original_local["max"][0].get<double>()-original_local["min"][0].get<double>();
    const double new_width=transformed_local["max"][0].get<double>()-transformed_local["min"][0].get<double>();
    require(std::abs(new_width-old_width*std::sqrt(2.0))<1e-4 &&
            std::abs(transformed_local["min"][2].get<double>()-(original_local["min"][2].get<double>()*2+3))<1e-4 &&
            std::abs(transformed_local["max"][2].get<double>()-(original_local["max"][2].get<double>()*2+3))<1e-4,
            "Volume rotation/scale used stale local bounds");
    const auto undo_transform=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(volume(undo_transform,mid)["local_bounds"]==original_local,"Undo volume transform used stale local bounds");
    const auto redo_transform=execute({{"command","redo"},{"mesh",false}}).at("document");
    require(volume(redo_transform,mid)["local_bounds"]==transformed_local,"Redo volume transform used stale local bounds");

    execute({{"command","model_settings"},{"targets",json::array({{{"object_id",oid},{"volume_id",mid}}})},{"set",{{"sparse_infill_density","50%"}}},{"mesh",false}});
    moved=volume(execute({{"command","snapshot"},{"mesh",false}}).at("document"),mid);
    require(moved["config"].contains("sparse_infill_density")&&moved["override_count"]==1,"A modifier keeps its own setting: "+moved.dump());
    reject([&]{execute({{"command","model_settings"},{"targets",json::array({{{"object_id",oid},{"volume_id",mid}}})},{"set",{{"layer_height","0.12"}}}});},"a modifier's layer height");
    execute({{"command","volume_filament"},{"object_id",oid},{"volume_ids",{mid}},{"filament",1},{"mesh",false}});
    execute({{"command","rename_volume"},{"object_id",oid},{"volume_id",mid},{"name","Dense core"},{"mesh",false}});
    require(volume(execute({{"command","snapshot"},{"mesh",false}}).at("document"),mid)["name"]=="Dense core","A part can be renamed");
    passed("parts: transform, per-part settings, filament and name, with desktop's rules");

    const auto blocker=execute({{"command","add_volume"},{"object_id",oid},{"instance_id",iid},{"type","support_blocker"},{"shape","sphere"},{"mesh",false}});
    const auto bid=blocker.at("added").at("volume_id").get<std::string>();
    reject([&]{execute({{"command","model_settings"},{"targets",json::array({{{"object_id",oid},{"volume_id",bid}}})},{"set",{{"wall_loops","3"}}}});},"settings on a blocker");
    reject([&]{execute({{"command","volume_filament"},{"object_id",oid},{"volume_ids",{bid}},{"filament",1}});},"a filament for a blocker");
    const auto part=execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","cylinder"},{"mesh",false}});
    const auto pid=part.at("added").at("volume_id").get<std::string>();
    const auto beside=volume(part.at("document"),pid);
    require(beside["offset_mm"][0].get<double>()>5,"A solid part goes beside the object, as on desktop: "+beside.dump());
    std::string cube;
    for(const auto& v:part.at("document")["objects"][0]["volumes"]) if(v["type"]==0&&v["id"]!=pid) cube=v["id"].get<std::string>();
    require(execute({{"command","volume_type"},{"object_id",oid},{"volume_ids",{pid}},{"type","negative"},{"mesh",false}}).at("changed")==true,"A part can become a hole");
    reject([&]{execute({{"command","delete_volume"},{"object_id",oid},{"volume_ids",{cube}}});},"deleting the last solid part");
    reject([&]{execute({{"command","volume_type"},{"object_id",oid},{"volume_ids",{cube}},{"type","modifier"}});},"turning the last solid part into a modifier");
    const auto deleted=execute({{"command","delete_volume"},{"object_id",oid},{"volume_ids",{pid,bid}},{"mesh",false}});
    require(deleted.at("deleted")==2&&deleted.at("document")["objects"][0]["volumes"].size()==2,"Two parts go in one step");
    reject([&]{execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","teapot"}});},"an unknown shape");
    reject([&]{execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","cube"},{"size_mm",500}});},"a 500 mm part");
    passed("parts: blockers have no settings, solid parts go beside, types change, and the last solid part stays");

    // Desktop's Load…: a file's geometry becomes one part named after it.
    const auto stl=output/"wedge-modifier.stl";
    write(stl,"solid wedge\n"
              "facet normal 0 0 -1\nouter loop\nvertex 0 0 0\nvertex 10 0 0\nvertex 0 10 0\nendloop\nendfacet\n"
              "facet normal 0 -1 0\nouter loop\nvertex 0 0 0\nvertex 0 0 10\nvertex 10 0 0\nendloop\nendfacet\n"
              "facet normal -1 0 0\nouter loop\nvertex 0 0 0\nvertex 0 10 0\nvertex 0 0 10\nendloop\nendfacet\n"
              "facet normal 1 1 1\nouter loop\nvertex 10 0 0\nvertex 0 0 10\nvertex 0 10 0\nendloop\nendfacet\n"
              "endsolid wedge\n");
    const auto before_file=execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["volumes"].size();
    const auto from_file=execute({{"command","add_volume"},{"object_id",oid},{"type","modifier"},{"shape","file"},{"path",stl.string()},{"mesh",false}});
    const auto fid=from_file.at("added").at("volume_id").get<std::string>();
    const auto loaded=volume(from_file.at("document"),fid);
    require(from_file.at("document")["objects"][0]["volumes"].size()==before_file+1&&loaded["type"]==2&&loaded["name"]=="wedge-modifier.stl"
            &&loaded["triangle_count"]==4,"A file's geometry is added as a modifier named after the file: "+loaded.dump().substr(0,300));
    require(std::abs(loaded["local_bounds"]["max"][2].get<double>()-loaded["local_bounds"]["min"][2].get<double>()-10)<0.01,"The file keeps its size");
    execute({{"command","undo"},{"mesh",false}});
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["volumes"].size()==before_file,"One undo removes it");
    reject([&]{execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","file"},{"path",(output/"missing.stl").string()}});},"a missing file");
    reject([&]{execute({{"command","add_volume"},{"object_id",oid},{"type","part"},{"shape","file"},{"path",(output/"notes.txt").string()}});},"a file that isn't a model");
    passed("parts: a modifier loads from an STL file as one part named after it, and undoes");

    // Desktop's Split and Assemble.
    Studio::Engine split_engine(resources.string(),(output/"split-engine-work").string());
    auto run=[&](json request){return json::parse(split_engine.execute(request.dump()));};
    auto tetra=[](double x){
        auto v=[&](double a,double b,double c){return "vertex "+std::to_string(a+x)+" "+std::to_string(b)+" "+std::to_string(c)+"\n";};
        auto f=[&](std::string a,std::string b,std::string c){return "facet normal 0 0 0\nouter loop\n"+a+b+c+"endloop\nendfacet\n";};
        return f(v(0,0,0),v(0,10,0),v(10,0,0))+f(v(0,0,0),v(10,0,0),v(0,0,10))+f(v(0,0,0),v(0,0,10),v(0,10,0))+f(v(10,0,0),v(0,10,0),v(0,0,10));
    };
    const auto pair_stl=output/"two-pieces.stl";
    write(pair_stl,"solid pair\n"+tetra(0)+tetra(30)+"endsolid pair\n");
    const auto opened=run({{"command","open"},{"path",pair_stl.string()},{"mesh",false}}).at("document");
    const auto pair=opened["objects"][0]["id"].get<std::string>();
    require(opened["objects"].size()==1&&opened["objects"][0]["volumes"].size()==1,"The STL opens as one object of one part");
    {
        run({{"command","model_settings"},{"targets",json::array({{{"object_id",pair}}})},{"set",{{"wall_loops","4"}}},{"mesh",false}});
        const auto box=opened["objects"][0]["bounds"];
        const double x=box["min"][0].get<double>(),y=box["min"][1].get<double>();
        for (double dx : {0.,30.})
            run({{"command","brim_ears"},{"object_id",pair},{"action","add"},{"position",{x+dx,y}},{"diameter_mm",6.},{"mesh",false}});
        const auto eared=run({{"command","snapshot"},{"mesh",false}}).at("document").at("objects");
        for (const auto* mode : {"parts","objects"}) {
            const auto result=run({{"command","split"},{"object_id",pair},{"to",mode},{"mesh",false}}).at("document").at("objects");
            require(result.size()==(std::string(mode)=="parts"?1:2),"Split lost a piece");
            for (const auto& item : result) {
                require(item.at("config").at("wall_loops")=="4" && item.at("brim_ears").size()==2/result.size(),
                        "Split lost object settings or duplicated brim ears");
                require(std::abs(item.at("brim_ears")[0].at("position")[0].get<double>()-item.at("bounds").at("min")[0].get<double>())<0.001,
                        "Brim ear shifted away from its part");
            }
            require(run({{"command","undo"},{"mesh",false}}).at("document").at("objects")==eared,"Split undo changed brim ears or settings");
        }
        for (int i=0;i<3;++i) run({{"command","undo"},{"mesh",false}});
    }
    const auto parts=run({{"command","split"},{"object_id",pair},{"to","parts"},{"mesh",false}});
    require(parts.at("split").at("parts")==2&&parts.at("document")["objects"][0]["volumes"].size()==2,"Split to parts makes a part per piece");
    run({{"command","undo"},{"mesh",false}});
    const auto split=run({{"command","split"},{"object_id",pair},{"to","objects"},{"mesh",false}});
    const auto& pieces=split.at("split").at("objects");
    require(pieces.size()==2&&split.at("document")["objects"].size()==2,"Split to objects makes an object per piece: "+split.at("split").dump());
    std::size_t on_plate=0;for(const auto& plate:split.at("document")["plates"])on_plate+=plate["objects_and_instances"].size();
    require(on_plate==2,"Both pieces stay on the plate");
    const double gap=std::abs(split.at("document")["objects"][1]["bounds"]["min"][0].get<double>()-split.at("document")["objects"][0]["bounds"]["min"][0].get<double>());
    require(std::abs(gap-30)<0.01,"The pieces stay where they were: "+std::to_string(gap));
    const auto assembled=run({{"command","assemble"},{"object_ids",{pieces[0]["object_id"],pieces[1]["object_id"]}},{"mesh",false}});
    const auto& one=assembled.at("document")["objects"];
    require(one.size()==1&&one[0]["name"]=="Assembly"&&one[0]["volumes"].size()==2,"Assemble makes one object with both parts");
    const double width=one[0]["bounds"]["max"][0].get<double>()-one[0]["bounds"]["min"][0].get<double>();
    require(std::abs(width-40)<0.01,"…where they were: "+std::to_string(width));
    std::size_t members=0;for(const auto& plate:assembled.at("document")["plates"])members+=plate["objects_and_instances"].size();
    require(members==1,"The assembly is on the plate once");
    const auto pose_oid=one[0]["id"].get<std::string>();
    const auto pose_before=run({{"command","snapshot"},{"mesh",false}}).at("document");
    reject([&]{run({{"command","merge_parts"},{"object_id",pose_oid},{"mesh",false}});}, "merging without assembly pose confirmation");
    reject([&]{run({{"command","merge_parts"},{"object_id",pose_oid},{"discard_part_assembly_poses",false},{"mesh",false}});}, "merging with false confirmation");
    require(run({{"command","snapshot"},{"mesh",false}}).at("document")["revision"]==pose_before["revision"], "Refusing pose loss makes no edit");
    const auto original_pose_path=output/"merge-poses-original.3mf";
    require(run({{"command","save"},{"path",original_pose_path.string()},{"mesh",false}})["success"]==true, "Save original poses");
    const auto pose_merge=run({{"command","merge_parts"},{"object_id",pose_oid},{"discard_part_assembly_poses",true},{"mesh",false}});
    require(pose_merge["success"]==true && pose_merge["merged_parts"]["discarded_part_assembly_poses"]==true, "Confirmed pose collapse reports its effect");
    require(run({{"command","save"},{"path",(output/"merge-poses-result.3mf").string()},{"mesh",false}})["success"]==true, "Collapsed pose project roundtrips");
    run({{"command","undo"},{"mesh",false}});
    const auto restored_pose_path=output/"merge-poses-restored.3mf";
    require(run({{"command","save"},{"path",restored_pose_path.string()},{"mesh",false}})["success"]==true, "Undo poses project roundtrips");
    auto pose_entries=[](const document_fs::path& file) {
        InspectPackage package(file); std::istringstream xml(package.read("Metadata/model_settings.config"));
        std::string line, result; while(std::getline(xml,line)) if(line.find("<assemble_item ")!=std::string::npos) result += line+"\n";
        return result;
    };
    require(!pose_entries(original_pose_path).empty() && pose_entries(original_pose_path)==pose_entries(restored_pose_path),
            "Undo restores every independent assembly position in the saved project");
    // One solid volume, without a boolean union, preserving every placed vertex.
    Studio::Engine merge_engine(resources.string(),(output/"merge-parts-work").string());
    auto merge_run=[&](json request){return json::parse(merge_engine.execute(request.dump()));};
    const auto merge_base=merge_run({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}}).at("document");
    const auto first_id=merge_base["objects"][0]["id"].get<std::string>();
    const auto second_object=merge_run({{"command","add_primitive"},{"kind","cube"},{"size_mm",5},{"mesh",false}}).at("document");
    const auto other_id=second_object["objects"].back()["id"].get<std::string>();
    const auto combined=merge_run({{"command","assemble"},{"object_ids",{first_id,other_id}},{"mesh",false}}).at("document");
    const auto assembly_id=combined["objects"][0]["id"].get<std::string>();
    const auto second_id=combined["objects"][0]["volumes"][1]["id"].get<std::string>();
    require(merge_run({{"command","volume_transform"},{"object_id",assembly_id},{"volume_id",second_id},
                 {"offset_mm",{12.0,5.0,4.0}},{"rotation_degrees",{15.0,20.0,35.0}},
                 {"scale",{1.5,0.75,1.25}},{"mesh",false}})["success"]==true,"Part transform for merge");
    require(merge_run({{"command","model_settings"},{"targets",json::array({{{"object_id",assembly_id},{"volume_id",second_id}}})},
                 {"set",{{"wall_loops","4"}}},{"mesh",false}})["success"]==true,"Part setting for merge");
    auto vertices=[](const json& document) {
        std::vector<std::array<long long,3>> points;
        for(const auto& mesh:document.at("meshes")) {
            const auto& data=mesh.at("vertices");
            for(std::size_t i=0;i+5<data.size();i+=6)
                points.push_back({std::llround(data[i].get<double>()*10000),std::llround(data[i+1].get<double>()*10000),std::llround(data[i+2].get<double>()*10000)});
        }
        std::sort(points.begin(),points.end()); return points;
    };
    require(merge_run({{"command","plate_lock"},{"plate",0},{"locked",true},{"mesh",false}})["success"]==true, "Lock test plate");
    const auto locked=merge_run({{"command","snapshot"},{"mesh",false}}).at("document");
    reject([&]{merge_run({{"command","merge_parts"},{"object_id",assembly_id},{"mesh",false}});}, "merging on a locked plate");
    const auto still_locked=merge_run({{"command","snapshot"},{"mesh",false}}).at("document");
    require(still_locked["revision"]==locked["revision"] && still_locked["objects"]==locked["objects"],
            "Locked plate rejection leaves document unchanged");
    require(merge_run({{"command","plate_lock"},{"plate",0},{"locked",false},{"mesh",false}})["success"]==true, "Unlock test plate");
    const auto add_blocker=merge_run({{"command","add_volume"},{"object_id",assembly_id},{"type","support_blocker"},
                                {"shape","cube"},{"size_mm",5},{"mesh",false}});
    require(add_blocker["success"]==true, "Create unsupported blocker");
    const auto before_blocked=merge_run({{"command","snapshot"},{"mesh",false}}).at("document");
    reject([&]{merge_run({{"command","merge_parts"},{"object_id",assembly_id},{"mesh",false}});}, "merging a support blocker");
    const auto after_blocked=merge_run({{"command","snapshot"},{"mesh",false}}).at("document");
    require(before_blocked["revision"]==after_blocked["revision"] && before_blocked["objects"]==after_blocked["objects"],
            "Modifier rejection leaves document unchanged");
    merge_run({{"command","undo"},{"mesh",false}}); // blocker
    // Drop lock/unlock history so the assembly remains the next structural undo.
    merge_run({{"command","undo"},{"mesh",false}}); // unlock
    merge_run({{"command","undo"},{"mesh",false}}); // lock
    const auto before_merge=merge_run({{"command","snapshot"},{"mesh",true}}).at("document");
    const auto merged=merge_run({{"command","merge_parts"},{"object_id",assembly_id},{"mesh",true}});
    require(merged["success"]==true && merged["merged_parts"]["source_parts"]==2 && merged["merged_parts"]["settings_policy"]=="last_part",
            "Multipart merge response: "+merged.dump().substr(0,300));
    const auto after_merge=merged.at("document");
    require(after_merge["objects"][0]["volumes"].size()==1 && vertices(before_merge)==vertices(after_merge),
            "Merge retains all transformed world vertices, with no boolean");
    require(after_merge["objects"][0]["volumes"][0]["config"]["wall_loops"]=="4", "Last part settings are retained");
    const auto merge_file=output/"merged-parts-roundtrip.3mf";
    require(merge_run({{"command","save"},{"path",merge_file.string()},{"mesh",false}})["success"]==true,
            "Merged parts export preserves project semantics");
    Studio::Engine merge_reopen(resources.string(),(output/"merged-parts-reopen-work").string());
    const auto reopened=json::parse(merge_reopen.execute(json{{"command","open"},{"path",merge_file.string()},{"mesh",true}}.dump()));
    require(reopened["success"]==true && vertices(reopened.at("document"))==vertices(before_merge),
            "Saved and reopened merged geometry retains world coordinates");
    merge_run({{"command","undo"},{"mesh",false}});
    require(merge_run({{"command","snapshot"},{"mesh",true}}).at("document")["objects"][0]["volumes"].size()==2,
            "One undo restores distinct parts");
    merge_run({{"command","redo"},{"mesh",false}});
    const auto redone=merge_run({{"command","snapshot"},{"mesh",true}}).at("document");
    require(redone["objects"][0]["volumes"].size()==1 && vertices(redone)==vertices(before_merge), "Redo restores the same world geometry");
    reject([&]{merge_run({{"command","merge_parts"},{"object_id",assembly_id},{"mesh",false}});}, "merging a single part");
    const auto after_rejection=merge_run({{"command","snapshot"},{"mesh",false}}).at("document");
    require(after_rejection["revision"]==redone["revision"] && after_rejection["objects"]==redone["objects"], "Failure leaves revision and objects intact");
    merge_run({{"command","undo"},{"mesh",false}}); // merge
    merge_run({{"command","undo"},{"mesh",false}}); // setting
    merge_run({{"command","undo"},{"mesh",false}}); // transform
    run({{"command","undo"},{"mesh",false}});
    require(run({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size()==2,"One undo separates them again");
    reject([&]{run({{"command","assemble"},{"object_ids",{pieces[0]["object_id"]}}});},"assembling one object");
    const auto single=run({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}}).at("document");
    reject([&]{run({{"command","split"},{"object_id",single["objects"].back()["id"]},{"to","objects"}});},"splitting a one-piece cube");
    passed("parts: split to objects and parts, and assemble, keep positions and plates, one undo step each");

    // Desktop's Simplify model.
    const auto ball=run({{"command","add_primitive"},{"kind","sphere"},{"size_mm",20},{"mesh",false}}).at("document")["objects"].back();
    const auto ball_id=ball["id"].get<std::string>();
    const auto full=ball["volumes"][0]["triangle_count"].get<std::size_t>();
    const auto simpler=run({{"command","simplify"},{"object_id",ball_id},{"keep",0.5},{"mesh",false}});
    const auto after=simpler.at("simplified").at("after").get<std::size_t>();
    require(simpler.at("simplified").at("before")==full&&after<=full/2+2&&after>full/4,
            "Simplify keeps about half the triangles: "+simpler.at("simplified").dump());
    std::size_t counted=0;for(const auto& object:simpler.at("document")["objects"])if(object["id"]==ball_id)counted=object["volumes"][0]["triangle_count"];
    require(counted==after,"The part has the simpler mesh");
    run({{"command","undo"},{"mesh",false}});
    const auto undone_simplify=run({{"command","snapshot"},{"mesh",false}});
    std::size_t restored=0;for(const auto& object:undone_simplify.at("document")["objects"])if(object["id"]==ball_id)restored=object["volumes"][0]["triangle_count"];
    require(restored==full,"One undo brings the full mesh back");
    reject([&]{run({{"command","simplify"},{"object_id",ball_id},{"keep",1.5}});},"keeping more than all triangles");
    passed("parts: Simplify keeps the chosen share of triangles in one undo step");

    // Desktop's Export as STL: a binary STL of the object as placed; no change.
    const auto stl_out=output/"exported-ball.stl";
    const auto depth_before=run({{"command","snapshot"},{"mesh",false}}).at("document").at("undo_depth");
    const auto exported=run({{"command","export_stl"},{"object_id",ball_id},{"path",stl_out.string()}});
    const auto triangles=exported.at("triangles").get<std::size_t>();
    require(triangles==full&&document_fs::exists(stl_out)&&document_fs::file_size(stl_out)==84+50*triangles,
            "Export as STL writes every triangle as binary STL: "+exported.dump().substr(0,200));
    require(!exported.contains("document")&&run({{"command","snapshot"},{"mesh",false}}).at("document").at("undo_depth")==depth_before,
            "Exporting changes nothing");
    passed("parts: Export as STL writes the object's triangles as a binary STL and changes nothing");
    {
        // Desktop's Export all objects as one STL / as STLs.
        const auto one=output/"all-objects.stl";
        const auto merged=run({{"command","export_stl_all"},{"path",one.string()}}).at("stl");
        const auto merged_triangles=merged.at("triangles").get<std::size_t>();
        require(merged.at("files").size()==1&&document_fs::file_size(one)==84+50*merged_triangles&&merged_triangles>triangles,
                "One STL holds every object: "+merged.dump());
        const auto folder=output/"all-objects";document_fs::create_directories(folder);
        const auto split=run({{"command","export_stl_all"},{"path",folder.string()},{"separate",true}}).at("stl");
        std::size_t files=0;for(const auto& entry:document_fs::directory_iterator(folder)){(void)entry;++files;}
        const auto objects=run({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size();
        require(split.at("triangles").get<std::size_t>()==merged_triangles&&files==split.at("files").size()&&files>=2&&files<=objects,
                "One STL per object, the same triangles: "+split.dump().substr(0,300));
        std::set<std::string> names;for(const auto& f:split.at("files"))names.insert(f.get<std::string>());
        require(names.size()==split.at("files").size()&&std::all_of(names.begin(),names.end(),[](const std::string& n){return n.size()>4&&n.substr(n.size()-4)==".stl"&&n.find(".stl.stl")==std::string::npos;}),
                "File names are unique STL names: "+split.at("files").dump());
        // A hole (negative part) is subtracted only when asked.
        run({{"command","add_volume"},{"object_id",ball_id},{"type","negative"},{"shape","cube"},{"size_mm",4.0},{"mesh",false}});
        const auto plain=run({{"command","export_stl_all"},{"path",(output/"holes-kept.stl").string()}}).at("stl");
        const auto cut=run({{"command","export_stl_all"},{"path",(output/"holes-cut.stl").string()},{"boolean",true}}).at("stl");
        require(plain.at("triangles")==merged.at("triangles")&&cut.at("triangles").get<std::size_t>()>merged_triangles&&cut.at("fallbacks").empty(),
                "Mesh boolean takes the hole out of the ball: "+plain.dump()+" "+cut.dump());
        run({{"command","undo"},{"mesh",false}});
        bool refused=false;try{run({{"command","export_stl_all"},{"path",(output/"no-such-folder"/"x.stl").string()}});}catch(...){refused=true;}
        require(refused,"A missing folder is refused");
        passed("parts: Export all objects as one STL or one STL each, with negative parts subtracted when asked");
    }
    {
        // Desktop's Copy and Paste: Copy changes nothing; Paste is one undo
        // step at the asked place, and the clipboard outlives the project.
        const auto before=run({{"command","snapshot"},{"mesh",false}}).at("document");
        const auto count=before["objects"].size();
        const auto copied=run({{"command","copy_objects"},{"object_ids",json::array({ball_id})}}).at("copied");
        require(copied.at("count")==1&&copied.at("footprints")[0][0].get<double>()>1,"Copy takes the ball: "+copied.dump());
        require(run({{"command","snapshot"},{"mesh",false}}).at("document").at("undo_depth")==before.at("undo_depth"),"Copy changes nothing");
        auto centre_of=[](const json& object){const auto& b=object["instances"][0]["bounds"];
            return std::array<double,2>{(b["min"][0].get<double>()+b["max"][0].get<double>())/2,(b["min"][1].get<double>()+b["max"][1].get<double>())/2};};
        const auto pasted=run({{"command","paste_objects"},{"centers",json::array({json::array({60.0,70.0})})},{"mesh",false}});
        const auto& after=pasted.at("document")["objects"];
        const auto centre=centre_of(after.back());
        require(after.size()==count+1&&std::abs(centre[0]-60)<0.01&&std::abs(centre[1]-70)<0.01,
                "Paste adds the ball centred where asked: "+after.back()["instances"][0]["bounds"].dump());
        require(pasted.at("pasted").at("pasted").size()==1&&after.back()["id"]!=ball_id,"The copy is a new object");
        run({{"command","undo"},{"mesh",false}});
        require(run({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size()==count,"One undo takes the paste back");
        bool wrong=false;try{run({{"command","paste_objects"},{"centers",json::array()}});}catch(...){wrong=true;}
        require(wrong,"Paste needs a place for each copied object");
        passed("parts: Copy and Paste whole objects, one undo step");
    }

    // Desktop's Subdivision mesh: each triangle becomes four; one undo step.
    const auto dice=run({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}}).at("document")["objects"].back();
    const auto dice_id=dice["id"].get<std::string>();
    const auto dice_triangles=dice["volumes"][0]["triangle_count"].get<std::size_t>();
    const auto smoother=run({{"command","subdivide"},{"object_id",dice_id},{"mesh",false}});
    require(smoother.at("subdivided").at("before")==dice_triangles&&smoother.at("subdivided").at("after")==dice_triangles*4,
            "Subdivision makes four triangles of each: "+smoother.at("subdivided").dump());
    run({{"command","undo"},{"mesh",false}});
    const auto unsmoothed=run({{"command","snapshot"},{"mesh",false}});
    std::size_t back_to=0;for(const auto& object:unsmoothed.at("document")["objects"])if(object["id"]==dice_id)back_to=object["volumes"][0]["triangle_count"];
    require(back_to==dice_triangles,"One undo brings the original mesh back");
    passed("parts: Subdivision mesh quadruples the triangles in one undo step");

    // Desktop's Replace with STL: the ball's exported mesh replaces the dice's part, in its place.
    const auto dice_part=dice["volumes"][0]["id"].get<std::string>();
    const auto replaced=run({{"command","replace_volume"},{"object_id",dice_id},{"volume_id",dice_part},{"path",stl_out.string()},{"mesh",false}});
    require(replaced.at("replaced").at("triangles")==full&&replaced.at("replaced").at("name")=="exported-ball","The part is the file's mesh, named after it: "+replaced.at("replaced").dump());
    std::size_t parts_after=0,triangles_after=0;std::string name_after;
    for(const auto& object:replaced.at("document")["objects"])if(object["id"]==dice_id){parts_after=object["volumes"].size();triangles_after=object["volumes"][0]["triangle_count"];name_after=object["name"];}
    require(parts_after==1&&triangles_after==full&&name_after=="exported-ball","One part, the new mesh, and the object takes its name");
    auto localFor=[&](const json& doc){for(const auto& object:doc["objects"])if(object["id"]==dice_id)return object["volumes"][0]["local_bounds"];return json();};
    const auto replacementBounds=localFor(replaced.at("document"));
    auto instanceFor=[&](const json& doc){for(const auto& object:doc["objects"])if(object["id"]==dice_id)return object["instances"][0]["bounds"];return json();};
    const auto replacementInstance=instanceFor(replaced.at("document"));
    require(replacementBounds!=dice["volumes"][0]["local_bounds"] && replacementInstance!=dice["instances"][0]["bounds"],
            "Replacement fixture must change exact local and instance bounds");
    const auto restoredBounds=run({{"command","undo"},{"mesh",false}}).at("document");
    require(localFor(restoredBounds)==dice["volumes"][0]["local_bounds"] && instanceFor(restoredBounds)==dice["instances"][0]["bounds"], "Replacement undo used stale bounds");
    const auto replacementAgain=run({{"command","redo"},{"mesh",false}}).at("document");
    require(localFor(replacementAgain)==replacementBounds && instanceFor(replacementAgain)==replacementInstance, "Replacement redo used stale bounds");
    run({{"command","undo"},{"mesh",false}});
    reject([&]{run({{"command","replace_volume"},{"object_id",dice_id},{"volume_id",dice_part},{"path",(output/"missing.stl").string()}});},"a missing file");
    reject([&]{run({{"command","replace_volume"},{"object_id",dice_id},{"volume_id",dice_part},{"path",(output/"model.3mf").string()}});},"a 3MF file");
    passed("parts: Replace with STL swaps a part's mesh in place, one undo step, and refuses other files");
    // A different project cannot inherit a prior project's retained bounds.
    {
        Studio::Engine fresh(resources.string(),(output/"bounds-fresh-work").string());
        auto fresh_open=json::parse(fresh.execute(json{{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}.dump())).at("document");
        Studio::Engine replaced_engine(resources.string(),(output/"bounds-replaced-work").string());
        replaced_engine.execute(json{{"command","add_primitive"},{"kind","cube"},{"size_mm",42},{"mesh",false}}.dump());
        auto replaced_project=json::parse(replaced_engine.execute(json{{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}.dump())).at("document");
        require(replaced_project["objects"][0]["volumes"][0]["local_bounds"]==fresh_open["objects"][0]["volumes"][0]["local_bounds"],
                "Project replacement reused another project's local bounds");
    }


    // Desktop's Calibration menu: each test is a new project with its model and settings.
    {
        Studio::Engine calibration_engine(resources.string(),(output/"calibration-engine-work").string());
        auto calib=[&](json request){calibration_engine.prepare_operation();return json::parse(calibration_engine.execute(request.dump()));};
        const auto tower=calib({{"command","calibrate"},{"mode","temperature"},{"start",230},{"end",200},{"step",5},{"mesh",false}});
        const auto& objects=tower.at("document")["objects"];
        require(objects.size()==1,"The temperature tower is one object");
        const auto& box=objects[0]["bounds"];
        const double tall=box["max"][2].get<double>()-box["min"][2].get<double>();
        require(tall>65&&tall<75,"230 down to 200 °C is seven 10 mm blocks: "+std::to_string(tall));
        require(tower.at("document")["can_undo"]==false,"A calibration starts a new project");
        const auto settings=calib({{"command","config"}}).at("config");
        require(settings["nozzle_temperature"].dump().find("230")!=std::string::npos,"The filament starts at 230 °C: "+settings["nozzle_temperature"].dump());
        const auto flow=calib({{"command","calibrate"},{"mode","flow_rate"},{"pass",1},{"mesh",false}});
        require(flow.at("document")["objects"].size()>=5,"Flow rate pass 1 is a row of test blocks");
        const auto retraction=calib({{"command","calibrate"},{"mode","retraction"},{"start",0},{"end",2},{"step",0.1},{"mesh",false}});
        require(retraction.at("document")["objects"].size()==1,"The retraction tower is one object");
        for(const char* each:{"pa_tower","pa_line","vfa"}){
            const auto made=calib({{"command","calibrate"},{"mode",each},{"start",std::string(each)=="vfa"?40.0:0.0},
                                 {"end",std::string(each)=="vfa"?200.0:0.1},{"step",std::string(each)=="vfa"?20.0:0.002},{"mesh",false}});
            require(!made.at("document")["objects"].empty(),std::string("The ")+each+" test has its model");
        }
        // Desktop's PA pattern: a handle cube; the pattern is the plate's custom G-code.
        const auto pattern=calib({{"command","calibrate"},{"mode","pa_pattern"},{"start",0},{"end",0.08},{"step",0.005},{"mesh",false}});
        require(pattern.at("document")["objects"].size()==1,"The PA pattern has its handle");
        const auto markers=calib({{"command","custom_gcode"}});
        require(markers.dump().find("pressure advance pattern")!=std::string::npos,"The pattern is written as the plate's custom G-code: "+markers.dump().substr(0,300));
        // Desktop's max volumetric speed wall, rebuilt from its STEP model's dimensions.
        const auto speed=calib({{"command","calibrate"},{"mode","vol_speed"},{"start",5},{"end",20},{"step",0.5},{"mesh",false}});
        const auto& walls=speed.at("document")["objects"];
        require(walls.size()==1&&!speed.at("calibrated").at("calibration").contains("warning"),"The speed test is one wall that fits: "+speed.at("calibrated").at("calibration").dump());
        const auto& wall_box=walls[0]["bounds"];
        const double wall_tall=wall_box["max"][2].get<double>()-wall_box["min"][2].get<double>();
        const double wall_wide=wall_box["max"][0].get<double>()-wall_box["min"][0].get<double>();
        require(std::abs(wall_tall-32)<0.01&&std::abs(wall_wide-180)<0.01,"5 to 20 mm³/s in 0.5 steps is 32 mm of the 180 mm wall: "+std::to_string(wall_tall)+" x "+std::to_string(wall_wide));
        const auto vase=calib({{"command","config"}}).at("config");
        require(vase["spiral_mode"].dump().find("1")!=std::string::npos&&vase["wall_loops"].dump().find("1")!=std::string::npos&&
                vase["filament_max_volumetric_speed"].dump().find("200")!=std::string::npos,"The wall prints in vase mode with the speed limit lifted: "+vase["spiral_mode"].dump());
        const auto full_wall=calib({{"command","calibrate"},{"mode","vol_speed"},{"start",1},{"end",200},{"step",0.5},{"mesh",false}});
        require(full_wall.at("calibrated").at("calibration").contains("warning"),"A range taller than the wall keeps the whole wall and says so");
        const auto wall_stl=output/"speed-test-structure.stl";
        calib({{"command","export_stl"},{"object_id",full_wall.at("document")["objects"][0]["id"]},{"path",wall_stl.string()}});
        auto wall_model=Slic3r::Model::read_from_file(wall_stl.string());
        const auto& wall_mesh=wall_model.objects.at(0)->volumes.at(0)->mesh().its;
        const double wall_volume=Slic3r::its_volume(wall_mesh);
        require(Slic3r::its_num_open_edges(wall_mesh)==0,"The rebuilt wall is closed");
        // The STEP's band is 909.9 mm² of floor, 280 mm tall, less 139 grooves (about 0.07 mm² by 65 mm each).
        require(wall_volume>253000&&wall_volume<255500,"The rebuilt wall has the STEP model's volume: "+std::to_string(wall_volume));
        reject([&]{calib({{"command","calibrate"},{"mode","vol_speed"},{"start",5},{"end",5.2},{"step",0.5}});},"a speed range shorter than one step");
        reject([&]{calib({{"command","calibrate"},{"mode","vfa"},{"start",5},{"end",200},{"step",20}});},"a VFA start at or below 10 mm/s (desktop's limit)");
        reject([&]{calib({{"command","calibrate"},{"mode","temperature"},{"start",180},{"end",230},{"step",5}});},"a temperature tower that climbs");
        reject([&]{calib({{"command","calibrate"},{"mode","shake"}});},"an unknown calibration");
        passed("calibration: desktop's temperature, flow rate, pressure advance, retraction, VFA and max volumetric speed tests set up a project");
    }

    // The flow dynamics wizard (desktop CalibrationWizard and CalibUtils): the
    // automatic test is Bambu's auto_pa_line model with one line per filament;
    // the by-eye tests print on a chosen nozzle and filament with their values.
    {
        Studio::Engine flow_engine(resources.string(),(output/"flow-dynamics-work").string());
        auto flow=[&](json request){request["mesh"]=false;flow_engine.prepare_operation();return json::parse(flow_engine.execute(request.dump()));};
        // A refusal is a plain sentence for the app's notice bar (std::invalid_argument):
        // no catalog reason, no brackets, no setting names.
        auto plain_refusal=[](const std::string& text){
            require(text.find("ProfileCatalog")==std::string::npos&&text.find('(')==std::string::npos&&text.find('_')==std::string::npos,
                    "A refusal is a plain sentence: "+text);
            return text;};
        auto refused=[&](json request){
            try{flow(request);}catch(const std::invalid_argument& error){return plain_refusal(error.what());}
            catch(const std::exception& error){throw std::runtime_error("Not a plain refusal: "+std::string(error.what()));}
            throw std::runtime_error("Expected a refusal: "+request.dump());};
        const json h2c={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},{"filaments",{"Generic PLA @BBL H2C 0.4 nozzle"}},
            {"overrides",{{"curr_bed_type","Cool Plate"}}}};
        require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the flow dynamics tests failed");
        // `pos`: the hotend (desktop's nozzle_pos_id: 0 right, 1 left, 0x10 + n rack hotend n); -1 = none given.
        auto spool=[](const std::string& preset,const std::string& color,int extruder,const std::string& type="Standard",int pos=-1){
            json value{{"preset",preset},{"color",color},{"extruder",extruder},{"nozzle_volume_type",type}};
            if(pos>=0)value["nozzle_pos"]=pos;
            return value;};
        auto auto_pa=[&](const json& filaments){
            return flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",filaments}});};
        const std::string pla="Bambu PLA Basic @BBL H2C",petg="Bambu PETG HF @BBL H2C";
        // Each object's printable flag and filament; filament 0 = not printed.
        auto lines_are=[&](const json& made,const std::vector<int>& filaments,const std::string& what){
            const auto& objects=made.at("document").at("objects");
            require(objects.size()==filaments.size(),what+": the test model has "+std::to_string(objects.size())+" lines");
            for(std::size_t i=0;i<objects.size();++i){
                const bool printed=filaments[i]>0;
                require(objects[i].at("printable")==printed&&objects[i].at("config").at("extruder")==std::to_string(printed?filaments[i]:1),
                        what+": line "+std::to_string(i)+" is "+objects[i].at("config").dump()+" printable "+objects[i].at("printable").dump());
                require(objects[i].at("config").contains("outer_wall_speed")==printed,what+": only printed lines carry their wall speed");
                for(const auto& part:objects[i].at("volumes"))require(!part.at("config").contains("extruder"),what+": a part keeps its own filament");
            }
            const auto& calibration=made.at("calibrated").at("calibration");
            require(calibration.at("title")=="auto_pa_line_calib_mode"&&calibration.at("subtask_name")=="auto_pa_line_calib_mode",
                    what+": the job is Bambu's auto_pa_line_calib_mode: "+calibration.dump());
            require(made.at("document").at("can_undo")==false,what+": a calibration starts a new project");
        };
        auto settings=[&]{return flow({{"command","config"}}).at("config");};
        auto common=[&](const json& config,const std::string& what){
            require(config.at("enable_prime_tower")=="0"&&config.at("enable_wrapping_detection")=="0"&&config.at("wall_generator")=="arachne"&&
                    config.at("curr_bed_type")=="Textured PEI Plate"&&config.at("filament_map_mode")=="Nozzle Manual"&&config.at("brim_type")=="no_brim"&&
                    config.at("layer_height")=="0.2"&&config.at("initial_layer_print_height")=="0.25"&&config.at("line_width")=="0.45"&&
                    config.at("skirt_loops")=="0"&&config.at("wall_loops")=="3",what+": desktop's auto PA settings: "+config.dump().substr(0,200));
            require(config.at("printer_settings_id")=="Bambu Lab H2C 0.4 nozzle"&&config.at("print_settings_id")=="0.20mm Standard @BBL H2C",
                    what+": the printer's system process for the nozzle");
        };

        // One filament on the right nozzle: the right half's first line.
        const auto one=auto_pa(json::array({spool(pla,"#ff0000",1)}));
        lines_are(one,{0,0,0,0,1,0,0,0},"one filament");
        const auto one_config=settings();
        common(one_config,"one filament");
        require(one_config.at("filament_map")=="2"&&one_config.at("filament_settings_id")=="\""+pla+"\""&&one_config.at("filament_colour")=="#FF0000",
                "One filament prints on the right nozzle in its colour: "+one_config.at("filament_map").dump()+" "+one_config.at("filament_colour").dump());
        // Desktop's hotend plan on a rack printer (calib_generic_auto_pa_cali): the filament is pinned
        // to the hotend on its nozzle, the right nozzle's hotend 0 (sync_calib_per_slot_nozzle_options).
        require(one_config.at("filament_nozzle_map")=="0"&&one_config.at("extruder_nozzle_count")=="0,1"&&one_config.at("extruder_nozzle_slot")=="0"&&
                one_config.at("extruder_nozzle_volume_type")=="Standard"&&one.at("calibrated").at("calibration").at("filaments")[0].at("nozzle_pos")==0,
                "The right nozzle's filament is on its own hotend: "+one_config.at("filament_nozzle_map").dump()+" "+one_config.at("extruder_nozzle_slot").dump());
        require(one.at("calibrated").at("calibration").at("model")=="auto_pa_line_dual.3mf","A two-nozzle printer uses the dual model");
        // The left nozzle's lines are the dual model's left half.
        const auto& dual=one.at("document").at("objects");
        const double split=(dual[0]["bounds"]["max"][0].get<double>()+dual[4]["bounds"]["min"][0].get<double>())/2;
        for(std::size_t i=0;i<8;++i)
            require((i<4)==(dual[i]["bounds"]["max"][0].get<double>()<=split),"Lines 0-3 are on the left, 4-7 on the right: "+dual[i]["bounds"].dump());
        // The model's modifiers keep their 80 mm/s for each Standard nozzle.
        for(const auto& part:dual[4].at("volumes"))
            if(part.at("type")==2)require(part.at("config").value("outer_wall_speed","")=="80,80","The modifier's speeds follow this printer's nozzles: "+part.at("config").dump());

        // Two filaments, right then left: numbered in line order, left first.
        const auto two=auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",0)}));
        lines_are(two,{1,0,0,0,2,0,0,0},"two filaments");
        const auto two_config=settings();
        common(two_config,"two filaments");
        require(two_config.at("filament_map")=="1,2"&&two_config.at("filament_settings_id")=="\""+petg+"\";\""+pla+"\""&&
                two_config.at("filament_colour")=="#00FF00;#FF0000"&&two_config.at("nozzle_volume_type")=="Standard,Standard",
                "Two filaments, one per nozzle, in line order: "+two_config.at("filament_settings_id").dump());
        const auto& placed=two.at("calibrated").at("calibration").at("filaments");
        require(placed.size()==2&&placed[0].at("request_index")==1&&placed[0].at("extruder")==0&&placed[0].at("object_index")==0&&
                placed[1].at("request_index")==0&&placed[1].at("extruder")==1&&placed[1].at("object_index")==4,
                "The result says which request each project filament is: "+placed.dump());
        // Each on its nozzle's hotend, as the printer numbers them (left 1, right 0): the print's nozzle_mapping.
        require(placed[0].at("nozzle_pos")==1&&placed[1].at("nozzle_pos")==0&&two_config.at("filament_nozzle_map")=="1,0"&&
                two_config.at("extruder_nozzle_count")=="1,1"&&two_config.at("extruder_nozzle_slot")=="1,0",
                "Each nozzle's filament is on that nozzle's hotend: "+placed.dump()+" "+two_config.at("filament_nozzle_map").dump());

        // Two filaments on the right nozzle share its hotend (desktop: both on the hotend on the
        // nozzle), so the slice plans no hotend change between them; the stats count one per filament.
        const auto pair=auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",1)}));
        lines_are(pair,{0,0,0,0,1,2,0,0},"two filaments on the right");
        const auto pair_config=settings();
        require(pair_config.at("filament_map")=="2,2"&&pair_config.at("filament_nozzle_map")=="0,0"&&pair_config.at("extruder_nozzle_count")=="0,1"&&
                pair_config.at("extruder_nozzle_slot")=="0"&&pair_config.at("extruder_nozzle_stats")=="Standard#1;Standard#2",
                "Two right-nozzle filaments share its hotend: "+pair_config.at("filament_nozzle_map").dump()+" "+pair_config.at("extruder_nozzle_count").dump());
        for(const auto& each:pair.at("calibrated").at("calibration").at("filaments"))
            require(each.at("nozzle_pos")==0,"Both are on the right nozzle's hotend: "+each.dump());
        // A rack hotend chosen for one of them: two hotends, each in its slot (rack hotend 1 is key 3).
        const auto racked=auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",1,"Standard",0x11)}));
        const auto racked_config=settings();
        require(racked_config.at("filament_nozzle_map")=="0,3"&&racked_config.at("extruder_nozzle_count")=="0,2"&&racked_config.at("extruder_nozzle_slot")=="0,3"&&
                racked.at("calibrated").at("calibration").at("filaments")[1].at("nozzle_pos")==0x11,
                "A chosen rack hotend is its own: "+racked_config.at("filament_nozzle_map").dump()+" "+racked_config.at("extruder_nozzle_slot").dump());
        require(two_config.at("flush_volumes_matrix").get<std::string>().find_first_of("123456789")!=std::string::npos,
                "The flushing volumes are calculated for the two colours: "+two_config.at("flush_volumes_matrix").dump());

        // Eight filaments, four per nozzle: every line prints.
        json eight=json::array();
        const char* colors[]={"#FF0000","#00FF00","#0000FF","#FFFF00","#FF00FF","#00FFFF","#000000","#FFFFFF"};
        for(int i=0;i<8;++i)eight.push_back(spool(i%2?petg:pla,colors[i],i<4?0:1));
        const auto all=auto_pa(eight);
        lines_are(all,{1,2,3,4,5,6,7,8},"eight filaments");
        const auto all_config=settings();
        common(all_config,"eight filaments");
        require(all_config.at("filament_map")=="1,1,1,1,2,2,2,2","Four filaments per nozzle: "+all_config.at("filament_map").dump());
        require(all_config.at("filament_colour")=="#FF0000;#00FF00;#0000FF;#FFFF00;#FF00FF;#00FFFF;#000000;#FFFFFF","Each line in its spool's colour");
        const auto purge=all_config.at("flush_volumes_matrix").get<std::string>();
        require(std::count(purge.begin(),purge.end(),',')==2*64-1,"A purge table for both nozzles and eight filaments: "+purge.substr(0,80));

        // Desktop's limits, refused in plain words.
        json five=json::array();for(int i=0;i<5;++i)five.push_back(spool(pla,"#FF0000",0));
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",five}})==
                "The left nozzle calibrates up to 4 filaments at a time","Five filaments on one nozzle are refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array()}})==
                "Choose 1 to 8 filaments to calibrate","No filament is refused");
        json nine=eight;nine.push_back(spool(pla,"#FF0000",1));
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",nine}})==
                "Choose 1 to 8 filaments to calibrate","Nine filaments are refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Default Plate"},{"filaments",json::array({spool(pla,"#FF0000",0)})}})
                .rfind("Choose the build plate",0)==0,"A missing plate is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"red",0)})}})==
                "Each filament needs its color as #RRGGBB","A color name is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"#FF0000",2)})}})==
                "Choose the left or right nozzle for each filament","A third nozzle is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"#FF0000",0,"Turbo")})}})
                .rfind("Choose each filament's nozzle type",0)==0,"An unknown nozzle type is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool("No Such PLA","#FF0000",0)})}})==
                "Studio has no filament preset named No Such PLA","An unknown preset is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool("Bambu PLA Basic @BBL X1C","#FF0000",0)})}})
                .find("is not a preset for the Bambu Lab H2C 0.4 nozzle")!=std::string::npos,"Another printer's preset is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.3},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"#FF0000",0)})}})==
                "Studio has no Bambu Lab H2C profile for a 0.3 mm nozzle","A nozzle size with no profile is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.2},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"#FF0000",0)})}})==
                "A 0.2 mm nozzle can't calibrate flow dynamics automatically","Desktop refuses a 0.2 mm nozzle");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},{"filaments",json::array({spool(pla,"#FF0000",1,"TPU High Flow")})}})==
                "A TPU nozzle can't calibrate flow dynamics automatically","Desktop refuses a TPU nozzle");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool(pla,"#FF0000",0,"High Flow"),spool(pla,"#00FF00",0)})}})==
                "The left nozzle has one hotend, so its filaments need the same nozzle type","Two nozzle types on a one-hotend nozzle are refused");
        require(flow({{"command","snapshot"}}).at("document").at("objects").size()==8,"A refused calibration leaves the open project as it was");
        // Without a hotend each, they would share the right nozzle's hotend, which has one type.
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool(pla,"#FF0000",1,"High Flow"),spool(pla,"#00FF00",1)})}})==
                "Filaments that share a hotend need the same nozzle type","Two nozzle types on one hotend are refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool(pla,"#FF0000",0,"Standard",0x10)})}})==
                "The left nozzle has no hotend rack. Calibrate its filaments on its own hotend","A rack hotend on the left nozzle is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool(pla,"#FF0000",0,"Standard",0)})}})==
                "Calibrate each filament on a hotend of its own nozzle","The right nozzle's hotend for a left filament is refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool(pla,"#FF0000",1,"Standard",0x10+6)})}})==
                "Choose one of this printer's hotends for each filament","A rack hotend past the rack is refused");
        // The rack nozzle takes a High Flow (rack hotend 0, key 2) and a Standard hotend: each line's wall speed is in its own hotend's row.
        const auto mixed=auto_pa(json::array({spool(pla,"#FF0000",1,"High Flow",0x10),spool(pla,"#00FF00",1)}));
        lines_are(mixed,{0,0,0,0,1,2,0,0},"two hotend types on the right");
        const auto mixed_config=settings();
        require(mixed_config.at("nozzle_volume_type")=="Standard,Hybrid"&&mixed_config.at("filament_volume_map")=="1,0"&&
                mixed_config.at("print_extruder_variant")=="\"Direct Drive Standard\";\"Direct Drive Standard\";\"Direct Drive High Flow\"",
                "The right nozzle is Hybrid with each filament on its hotend: "+mixed_config.at("nozzle_volume_type").dump());
        require(mixed_config.at("filament_nozzle_map")=="2,0"&&mixed_config.at("extruder_nozzle_slot")=="0,2"&&
                mixed_config.at("extruder_nozzle_volume_type")=="Standard,High Flow",
                "The High Flow filament is on its rack hotend, the Standard one on the nozzle's: "+mixed_config.at("filament_nozzle_map").dump());
        const auto& mixed_lines=mixed.at("document").at("objects");
        const auto row_of=[](const json& object,std::size_t row){
            std::stringstream values(object.at("config").at("outer_wall_speed").get<std::string>());std::string value;
            for(std::size_t i=0;i<=row;++i)std::getline(values,value,',');return std::stod(value);};
        require(row_of(mixed_lines[4],2)>row_of(mixed_lines[4],1)&&row_of(mixed_lines[5],1)==200&&row_of(mixed_lines[5],2)==500,
                "Each line's PA speed is set in its own hotend's row: "+mixed_lines[4].at("config").dump()+" "+mixed_lines[5].at("config").dump());

        // A one-nozzle printer uses the single model (four lines from the left).
        const json x1c={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Generic PLA"}}};
        require(flow({{"command","profiles"},{"selection",x1c}}).at("success")==true,"The X1C project for the flow dynamics tests failed");
        const auto single=flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Cool Plate"},
                                {"filaments",json::array({spool("Bambu PLA Basic @BBL X1C","#123456",0),spool("Bambu PETG HF @BBL X1C","#654321",0)})}});
        lines_are(single,{1,2,0,0},"one nozzle");
        require(single.at("calibrated").at("calibration").at("model")=="auto_pa_line_single.3mf"&&settings().at("curr_bed_type")=="Cool Plate",
                "A one-nozzle printer uses the single model on its plate");
        json crowded=json::array();for(int i=0;i<5;++i)crowded.push_back(spool("Bambu PLA Basic @BBL X1C","#FF0000",0));
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Cool Plate"},{"filaments",crowded}})==
                "This printer calibrates up to 4 filaments at a time","Five filaments on a four-line model are refused");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Cool Plate"},
                         {"filaments",json::array({spool("Bambu PLA Basic @BBL X1C","#FF0000",1)})}})=="This printer has one nozzle. Choose it for every filament",
                "A right nozzle on a one-nozzle printer is refused");
        // One nozzle with a hotend rack: the single_all model, each filament on the rack hotend chosen
        // for it (desktop asks for one; key = rack hotend), the stats one per filament (ExtruderNozzleStat).
        const json h3c={{"printer","Bambu Lab H3C 0.4 nozzle"},{"process","0.20mm Standard @BBL H3C"},{"filaments",{"Bambu PLA Basic @BBL H3C"}}};
        require(flow({{"command","profiles"},{"selection",h3c}}).at("success")==true,"The H3C project for the flow dynamics tests failed");
        const auto rack=flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                              {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0,"Standard",0x10),
                                                        spool("Bambu PETG HF @BBL H3C","#00FF00",0,"Standard",0x11),
                                                        spool("Bambu PLA Basic @BBL H3C","#0000FF",0,"Standard",0x12)})}});
        std::vector<int> rack_lines(34,0);rack_lines[0]=1;rack_lines[1]=2;rack_lines[2]=3;
        lines_are(rack,rack_lines,"a hotend rack");
        const auto rack_config=settings();
        require(rack.at("calibrated").at("calibration").at("model")=="auto_pa_line_single_all.3mf"&&rack_config.at("extruder_nozzle_stats")=="Standard#3"&&
                rack_config.at("filament_map_mode")=="Nozzle Manual"&&rack_config.at("filament_nozzle_map")=="0,1,2"&&
                rack_config.at("extruder_nozzle_count")=="3"&&rack_config.at("extruder_nozzle_slot")=="0,1,2",
                "A hotend rack uses the single_all model with each filament on its hotend: "+rack_config.at("extruder_nozzle_stats").dump()+" "+
                rack_config.at("filament_nozzle_map").dump());
        // Two filaments on one rack hotend share it.
        const auto one_hotend=flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                                    {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0,"Standard",0x13),
                                                              spool("Bambu PLA Basic @BBL H3C","#0000FF",0,"Standard",0x13)})}});
        const auto one_hotend_config=settings();
        require(one_hotend_config.at("filament_nozzle_map")=="3,3"&&one_hotend_config.at("extruder_nozzle_count")=="1"&&
                one_hotend_config.at("extruder_nozzle_slot")=="3"&&one_hotend_config.at("extruder_nozzle_stats")=="Standard#2"&&
                one_hotend.at("calibrated").at("calibration").at("filaments")[1].at("nozzle_pos")==0x13,
                "Two filaments on one rack hotend share it: "+one_hotend_config.at("filament_nozzle_map").dump());
        // The rack has no hotend on the nozzle to default to, so a hotend is required, and it must be on the rack.
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0)})}})=="Choose the hotend for each filament",
                "A rack printer needs each filament's hotend");
        require(refused({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                         {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0,"Standard",0x10+9)})}})==
                "Choose one of this printer's hotends for each filament","A hotend past the rack is refused");

        // By eye: a PA line on the right nozzle with its values printed, and a
        // pattern pinned to the right nozzle with the project's filament.
        require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the by-eye tests failed");
        const auto line=flow({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",0.05},{"step",0.005},{"print_numbers",true},
                              {"filament",spool(pla,"#112233",1)},{"plate_type","Textured PEI Plate"}});
        const auto& line_info=line.at("calibrated").at("calibration");
        require(line_info.at("title")=="pa_line_calib_mode"&&line_info.at("subtask_name")=="pa_line_calib_mode"&&line_info.at("print_numbers")==true&&
                line_info.at("extruder")==1&&line_info.at("nozzle_pos")==0,"The by-eye line is Bambu's pa_line_calib_mode with its values: "+line_info.dump());
        const auto line_config=settings();
        // calib_generic_PA on a rack printer: the filament on its nozzle's hotend (Nozzle Manual).
        require(line_config.at("filament_nozzle_map")=="0"&&line_config.at("extruder_nozzle_count")=="0,1"&&line_config.at("extruder_nozzle_slot")=="0",
                "The by-eye line is on the right nozzle's hotend: "+line_config.at("filament_nozzle_map").dump());
        require(line_config.at("filament_map")=="2"&&line_config.at("filament_map_mode")=="Nozzle Manual"&&line_config.at("filament_settings_id")=="\""+pla+"\""&&
                line_config.at("curr_bed_type")=="Textured PEI Plate"&&line_config.at("filament_colour")=="#112233"&&line_config.at("enable_wrapping_detection")=="0",
                "The line prints the chosen filament on the right nozzle: "+line_config.at("filament_map").dump());
        require(refused({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",1},{"step",0.005},{"print_numbers",true},{"filament",spool(pla,"#112233",1)}})
                .rfind("That range needs more lines than fit on the plate",0)==0,"Desktop's line count for the plate is kept");
        require(refused({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",0.0008},{"step",0.0004},{"print_numbers",true}})
                .rfind("Use a start of 0 or more",0)==0,"Desktop's smallest step is kept");
        require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the pattern failed");
        const auto pattern=flow({{"command","calibrate"},{"mode","pa_pattern"},{"start",0},{"end",0.05},{"step",0.005},{"extruder",1}});
        require(pattern.at("calibrated").at("calibration").at("title")=="pa_pattern_calib_mode"&&
                pattern.at("calibrated").at("calibration").at("preset")=="Generic PLA @BBL H2C 0.4 nozzle","The pattern uses the project's filament");
        const auto pattern_config=settings();
        require(pattern_config.at("filament_map")=="2"&&pattern_config.at("curr_bed_type")=="Cool Plate","The pattern is on the right nozzle and the project's plate");
        require(flow({{"command","custom_gcode"}}).dump().find("pressure advance pattern")!=std::string::npos,"The pattern is the plate's custom G-code");

        // Old callers are unchanged: the project's own presets, desktop's menu title.
        require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the menu test failed");
        const auto menu=flow({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",1},{"step",0.005}});
        const auto& menu_info=menu.at("calibrated").at("calibration");
        require(menu_info.at("title")=="Pressure Advance Test"&&!menu_info.contains("subtask_name")&&!menu_info.contains("print_numbers"),
                "The menu's PA line keeps its title and range: "+menu_info.dump());
        const auto menu_config=settings();
        require(menu_config.at("filament_settings_id")=="\"Generic PLA @BBL H2C 0.4 nozzle\""&&menu_config.at("filament_map")=="1"&&
                menu_config.at("curr_bed_type")=="Cool Plate","The menu's test keeps the project's presets");
        passed("flow dynamics: auto_pa_line sets up 1, 2 and 8 filaments on both nozzles, by-eye tests pin the nozzle and print values, menu tests unchanged");

        // The test is made for the connected printer the request names ("printer"), whatever
        // project is open: that model's system printer preset for the nozzle, as desktop does.
        Studio::Engine connected_engine(resources.string(),(output/"flow-dynamics-printer-work").string());
        auto on=[&](json request){request["mesh"]=false;connected_engine.prepare_operation();return json::parse(connected_engine.execute(request.dump()));};
        auto refused_on=[&](json request){
            try{on(request);}catch(const std::invalid_argument& error){return plain_refusal(error.what());}
            catch(const std::exception& error){throw std::runtime_error("Not a plain refusal: "+std::string(error.what()));}
            throw std::runtime_error("Expected a refusal: "+request.dump());};
        const std::string h2c_printer="Bambu Lab H2C 0.4 nozzle";
        auto for_printer=[&](const std::string& printer){
            return json{{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                        {"filaments",json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",0)})},{"printer",printer}};};
        auto connected_settings=[&]{return on({{"command","config"}}).at("config");};
        // Nothing open: an older caller has no printer to fall back to; the connected one is enough.
        json unnamed=for_printer(h2c_printer);unnamed.erase("printer");
        require(refused_on(unnamed)=="Choose your printer first","Without a printer or a project there is nothing to calibrate for");
        const auto fresh=on(for_printer(h2c_printer));
        lines_are(fresh,{1,0,0,0,2,0,0,0},"the connected H2C with nothing open");
        require(fresh.at("calibrated").at("calibration").at("printer")==h2c_printer&&connected_settings().at("printer_settings_id")==h2c_printer,
                "With nothing open the test is for the connected H2C: "+fresh.at("calibrated").at("calibration").dump().substr(0,200));
        // Another printer's project open (an X1C): still the H2C's test, on its own presets.
        const json x1c_open={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Generic PLA"}},
                             {"overrides",{{"curr_bed_type","Cool Plate"}}}};
        require(on({{"command","profiles"},{"selection",x1c_open}}).at("success")==true,"The X1C project for the connected tests failed");
        const auto over_x1c=on(for_printer(h2c_printer));
        lines_are(over_x1c,{1,0,0,0,2,0,0,0},"the connected H2C over an X1C project");
        const auto over_config=connected_settings();
        require(over_config.at("printer_settings_id")==h2c_printer&&over_config.at("print_settings_id")=="0.20mm Standard @BBL H2C"&&
                over_config.at("filament_map")=="1,2"&&over_config.at("curr_bed_type")=="Textured PEI Plate"&&
                over_config.at("filament_settings_id")=="\""+petg+"\";\""+pla+"\""&&over_config.at("filament_map_mode")=="Nozzle Manual",
                "An X1C project open, the test is the H2C's: "+over_config.at("printer_settings_id").dump()+" "+over_config.at("filament_map").dump());
        require(over_x1c.at("calibrated").at("calibration").at("model")=="auto_pa_line_dual.3mf","The connected H2C uses the dual model");
        // The owner's own H2C preset: the system H2C preset for the nozzle, as desktop uses.
        const auto owner_presets=output/"flow-dynamics-user-presets";
        document_fs::create_directories(owner_presets/"machine");
        std::ofstream(owner_presets/"machine"/"My H2C.json") <<
            R"({"version":"2.5.0.5","name":"My H2C","from":"User","inherits":"Bambu Lab H2C 0.4 nozzle","printer_settings_id":"My H2C","nozzle_height":["4.2"]})";
        std::ofstream(owner_presets/"machine"/"My H2C.info") << "sync_info = \nuser_id = \nsetting_id = \nbase_id = GM041\nupdated_time = 1\n";
        require(on({{"command","presets_load"},{"directory",owner_presets.string()}}).at("presets_load").at("loaded").get<int>()==1,"The owner's H2C preset must load");
        const auto owned=on(for_printer("My H2C"));
        require(owned.at("calibrated").at("calibration").at("printer")==h2c_printer&&connected_settings().at("printer_settings_id")==h2c_printer,
                "The owner's H2C preset makes the system H2C's test: "+owned.at("calibrated").at("calibration").at("printer").dump());
        require(refused_on(for_printer("No Such Printer"))=="Studio has no printer profile named No Such Printer","An unknown printer is refused");
        require(refused_on(for_printer(""))=="Choose your printer first","An empty printer name is refused");
        json small=for_printer(h2c_printer);small["nozzle_diameter"]=0.3;
        require(refused_on(small)=="Studio has no Bambu Lab H2C profile for a 0.3 mm nozzle","A nozzle size the connected printer has no profile for is refused");
        // By eye over the X1C project: the H2C's line on the wizard's plate and size, not the project's.
        require(on({{"command","profiles"},{"selection",x1c_open}}).at("success")==true,"The X1C project for the connected by-eye test failed");
        const auto eye=on({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",0.05},{"step",0.005},{"print_numbers",true},
                           {"filament",spool(pla,"#112233",1)},{"plate_type","Engineering Plate"},{"nozzle_diameter",0.4},{"printer",h2c_printer}});
        const auto& eye_info=eye.at("calibrated").at("calibration");
        require(eye_info.at("printer")==h2c_printer&&eye_info.at("plate_type")=="Engineering Plate"&&eye_info.at("nozzle_diameter")==0.4&&
                eye_info.at("extruder")==1&&eye_info.at("nozzle_pos")==0&&eye_info.at("title")=="pa_line_calib_mode",
                "The by-eye line is the connected H2C's on the chosen plate: "+eye_info.dump());
        const auto eye_config=connected_settings();
        require(eye_config.at("printer_settings_id")==h2c_printer&&eye_config.at("curr_bed_type")=="Engineering Plate"&&eye_config.at("filament_map")=="2",
                "The by-eye line heats for the chosen plate on the right nozzle: "+eye_config.at("curr_bed_type").dump());
        // Without a size, the connected printer's nozzle; the left nozzle's hotend is 1.
        const auto eye_pattern=on({{"command","calibrate"},{"mode","pa_pattern"},{"start",0},{"end",0.05},{"step",0.005},
                                   {"filament",spool(pla,"#112233",0)},{"plate_type","Cool Plate"},{"printer",h2c_printer}});
        const auto& eye_pattern_info=eye_pattern.at("calibrated").at("calibration");
        require(eye_pattern_info.at("printer")==h2c_printer&&eye_pattern_info.at("nozzle_diameter")==0.4&&eye_pattern_info.at("nozzle_pos")==1&&
                connected_settings().at("filament_map")=="1","The by-eye pattern uses the connected printer's nozzle: "+eye_pattern_info.dump());
        passed("flow dynamics: the tests are made for the connected printer, with the wizard's plate and nozzle size, whatever project is open");

        if(slice){
            // Sliced on this engine: the chosen lines print on the chosen nozzles.
            auto routed=[&](const json& sliced,const std::vector<int>& extruders,const std::string& what){
                require(sliced.at("success")==true,what+" failed to slice: "+sliced.value("error",std::string()));
                require(document_fs::file_size(sliced.at("gcode_path").get<std::string>())>0,what+": no G-code");
                const auto& completed=sliced.at("report").at("routing").at("completed");
                require(completed.size()==extruders.size(),what+": "+completed.dump());
                for(std::size_t i=0;i<extruders.size();++i)
                    require(completed[i].at("material")==int(i+1)&&completed[i].at("nozzles").size()==1&&
                            completed[i].at("nozzles")[0].at("logical_extruder")==extruders[i],what+" used another nozzle: "+completed.dump());
                return sliced.at("report").at("routing").at("checked_extrusion_moves").get<std::size_t>();
            };
            auto slice_to=[&](const std::string& name){return flow({{"command","slice"},{"output_directory",(output/name).string()},{"workers",2}});};
            require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for slicing failed");
            auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",0)}));
            const auto two_sliced=slice_to("flow-dynamics-two");
            routed(two_sliced,{1,2},"The two-filament test");
            std::ifstream gcode_in(two_sliced.at("gcode_path").get<std::string>(),std::ios::binary);
            const std::string gcode((std::istreambuf_iterator<char>(gcode_in)),{});
            require(gcode.find("; OBJECT_ID: 1\n")!=std::string::npos&&gcode.find("; OBJECT_ID: 5\n")!=std::string::npos&&
                    gcode.find("; OBJECT_ID: 2\n")==std::string::npos,"Only the chosen lines print");
            auto_pa(eight);
            routed(slice_to("flow-dynamics-eight"),{1,1,1,1,2,2,2,2},"The eight-filament test");
            require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the by-eye slice failed");
            flow({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",0.05},{"step",0.005},{"print_numbers",true},{"filament",spool(pla,"#112233",1)}});
            const auto numbered=routed(slice_to("flow-dynamics-line-numbers"),{2},"The by-eye line");
            flow({{"command","calibrate"},{"mode","pa_line"},{"start",0},{"end",0.05},{"step",0.005},{"print_numbers",false},{"filament",spool(pla,"#112233",1)}});
            const auto plain=routed(slice_to("flow-dynamics-line-plain"),{2},"The by-eye line without values");
            require(numbered>plain,"The values are printed beside the lines: "+std::to_string(numbered)+" vs "+std::to_string(plain));
            flow({{"command","calibrate"},{"mode","pa_pattern"},{"start",0},{"end",0.05},{"step",0.005},{"extruder",1}});
            routed(slice_to("flow-dynamics-pattern"),{2},"The by-eye pattern");

            // The hotend plan reaches the G-code (review finding 14): filaments sharing a hotend
            // purge between them; filaments on two hotends don't (a hotend change).
            auto hotend_groups=[](const json& sliced){
                std::vector<int> groups;
                for(const auto& each:sliced.at("report").at("routing").at("completed"))groups.push_back(each.at("nozzles")[0].at("nozzle_group").get<int>());
                return groups;};
            // The purge length on the change to filament 2 (the M620.10 A1 line before T1).
            auto second_purge=[](const json& sliced){
                std::ifstream in(sliced.at("gcode_path").get<std::string>(),std::ios::binary);
                const std::string text((std::istreambuf_iterator<char>(in)),{});
                std::size_t change=text.find("\nT1");
                while(change!=std::string::npos&&change+3<text.size()&&std::isdigit(static_cast<unsigned char>(text[change+3])))change=text.find("\nT1",change+1);
                require(change!=std::string::npos,"The test changes to its second filament");
                const auto purge=text.rfind("\nM620.10 A1 ",change);
                require(purge!=std::string::npos,"The change to the second filament has its purge line");
                const auto line=text.substr(purge+1,text.find('\n',purge+1)-purge-1);
                const auto at=line.find(" L");
                require(at!=std::string::npos,"The purge line has its length: "+line);
                return std::stod(line.substr(at+2));};
            require(flow({{"command","profiles"},{"selection",h2c}}).at("success")==true,"The H2C project for the hotend slices failed");
            auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",1)}));
            flow({{"command","settings"},{"values",{{"prime_volume_mode","Fast"},{"flush_multiplier","1,1"},
                {"flush_multiplier_fast","1,1.5"},{"flush_volumes_matrix","0,100,100,0,0,900,900,0"}}},{"mesh",false}});
            const auto fast_table = flow({{"command","flush_matrix"}}).at("flush_matrix");
            require(fast_table.at("multiplier_key")=="flush_multiplier_fast" && fast_table.at("multipliers")[1]==1.5,
                    "Fast purge editor is showing the normal multiplier");
            const auto shared_sliced=slice_to("flow-dynamics-right-shared");
            routed(shared_sliced,{2,2},"Two filaments on the right nozzle's hotend");
            const auto shared_groups=hotend_groups(shared_sliced);
            require(shared_groups[0]==shared_groups[1]&&second_purge(shared_sliced)>0,
                    "Two right-nozzle filaments share its hotend and purge between them: "+shared_sliced.at("report").at("routing").at("completed").dump());
            require(shared_sliced.at("report").at("routing").at("peak_flush_mm3")==1350. &&
                    shared_sliced.at("report").at("routing").at("flush_review").at("effective_mm3")[5]==1350.,
                    "Fast purge must use the active right-hand multiplier on the actual 900 mm3 change");
            flow({{"command","undo"},{"mesh",false}});
            auto_pa(json::array({spool(pla,"#FF0000",1),spool(petg,"#00FF00",1,"Standard",0x11)}));
            const auto split_sliced=slice_to("flow-dynamics-right-two-hotends");
            routed(split_sliced,{2,2},"Two filaments on two right hotends");
            const auto split_groups=hotend_groups(split_sliced);
            require(split_groups[0]!=split_groups[1]&&second_purge(split_sliced)==0,
                    "A chosen rack hotend is a hotend change, not a purge: "+split_sliced.at("report").at("routing").at("completed").dump());
            require(split_sliced.at("report").at("routing").at("peak_flush_mm3")==0.,
                    "Unused matrix cells must not block a change between separate hotends");
            require(flow({{"command","profiles"},{"selection",h3c}}).at("success")==true,"The H3C project for the hotend slices failed");
            flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                  {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0,"Standard",0x13),spool("Bambu PLA Basic @BBL H3C","#0000FF",0,"Standard",0x13)})}});
            const auto rack_shared=slice_to("flow-dynamics-rack-shared");
            routed(rack_shared,{1,1},"Two filaments on one rack hotend");
            const auto rack_shared_groups=hotend_groups(rack_shared);
            require(rack_shared_groups[0]==rack_shared_groups[1]&&second_purge(rack_shared)>0,"Two filaments on one rack hotend share it: "+
                    rack_shared.at("report").at("routing").at("completed").dump());
            flow({{"command","calibrate"},{"mode","auto_pa_line"},{"nozzle_diameter",0.4},{"plate_type","Textured PEI Plate"},
                  {"filaments",json::array({spool("Bambu PLA Basic @BBL H3C","#FF0000",0,"Standard",0x10),spool("Bambu PLA Basic @BBL H3C","#0000FF",0,"Standard",0x12)})}});
            const auto rack_split=slice_to("flow-dynamics-rack-two-hotends");
            routed(rack_split,{1,1},"Two filaments on two rack hotends");
            const auto rack_split_groups=hotend_groups(rack_split);
            require(rack_split_groups[0]!=rack_split_groups[1]&&second_purge(rack_split)==0,"Two rack hotends are a hotend change: "+
                    rack_split.at("report").at("routing").at("completed").dump());
            // The connected printer's test over another printer's project slices on its nozzles.
            require(on({{"command","profiles"},{"selection",x1c_open}}).at("success")==true,"The X1C project for the connected slice failed");
            on(for_printer(h2c_printer));
            routed(on({{"command","slice"},{"output_directory",(output/"flow-dynamics-connected").string()},{"workers",2}}),{1,2},
                   "The connected H2C's test over an X1C project");
            passed("flow dynamics: the automatic and by-eye tests slice on the chosen nozzles and hotends");
        }
    }


    // Desktop's Height range modifier.
    auto ranges_of=[&](const json& document){for(const auto& object:document["objects"])if(object["id"]==ball_id)return object["layer_ranges"];return json::array();};
    const auto first_range=run({{"command","layer_range"},{"object_id",ball_id},{"action","add"},{"mesh",false}});
    require(first_range.at("layer_ranges")==json::array({{0.0,2.0}}),"The first height range is 0-2 mm: "+first_range.at("layer_ranges").dump());
    const auto first_config=ranges_of(first_range.at("document"))[0]["config"];
    require(first_config.contains("layer_height"),"A new range has the object's layer height: "+first_config.dump());
    const auto second_range=run({{"command","layer_range"},{"object_id",ball_id},{"action","add"},{"mesh",false}});
    require(second_range.at("layer_ranges")==json::array({{0.0,2.0},{2.0,4.0}}),"The next range follows the last");
    const auto ranged=run({{"command","model_settings"},{"targets",{{{"object_id",ball_id},{"range",{2.0,4.0}}}}},
                           {"set",{{"sparse_infill_density","80%"},{"layer_height","0.12"}}},{"mesh",false}});
    const auto ranged_config=ranges_of(ranged.at("document"))[1]["config"];
    require(ranged_config.value("sparse_infill_density","")=="80%"&&ranged_config.value("layer_height","")=="0.12",
            "A height range takes its own settings: "+ranged_config.dump());
    const auto range_target=json::array({{{"object_id",ball_id},{"range",{2.0,4.0}}}});
    const auto inherited_height=first_config.at("layer_height");
    const auto reset_height=run({{"command","model_settings"},{"targets",range_target},{"erase",{"layer_height"}},{"mesh",false}});
    require(ranges_of(reset_height.at("document"))[1]["config"].at("layer_height")==inherited_height&&
            ranges_of(reset_height.at("document"))[1]["config"].value("sparse_infill_density","")=="80%",
            "Reset height must retain the parent's mandatory value and unrelated overrides");
    const auto no_op_height=run({{"command","model_settings"},{"targets",range_target},{"erase",{"layer_height"}},{"mesh",false}});
    require(!no_op_height.value("changed",true),"Resetting an already inherited mandatory height must be a no-op");
    require(ranges_of(run({{"command","undo"},{"mesh",false}}).at("document"))[1]["config"]==ranged_config,
            "One Undo restores the range height without losing other work");
    const auto reset_range=run({{"command","model_settings"},{"targets",range_target},{"reset",true},{"mesh",false}});
    const auto reset_config=ranges_of(reset_range.at("document"))[1]["config"];
    require(reset_config.at("layer_height")==inherited_height&&!reset_config.contains("sparse_infill_density"),
            "Reset all range settings must retain mandatory layer height");
    require(ranges_of(run({{"command","undo"},{"mesh",false}}).at("document"))[1]["config"]==ranged_config,
            "Undo range reset restores every prior setting");
    reject([&]{run({{"command","model_settings"},{"targets",{{{"object_id",ball_id},{"range",{2.0,4.0}}}}},{"set",{{"enable_support","1"}}}});},
           "an object-only setting on a height range");
    const auto moved_range=run({{"command","layer_range"},{"object_id",ball_id},{"action","edit"},{"range",{2.0,4.0}},{"to",{5.0,9.0}},{"mesh",false}});
    require(moved_range.at("layer_ranges")==json::array({{0.0,2.0},{5.0,9.0}})&&ranges_of(moved_range.at("document"))[1]["config"].value("sparse_infill_density","")=="80%",
            "Editing a range keeps its settings");
    reject([&]{run({{"command","layer_range"},{"object_id",ball_id},{"action","edit"},{"range",{5.0,9.0}},{"to",{1.0,6.0}}});},"overlapping ranges");
    const auto removed=run({{"command","layer_range"},{"object_id",ball_id},{"action","delete"},{"range",{0.0,2.0}},{"mesh",false}});
    require(removed.at("layer_ranges")==json::array({{5.0,9.0}}),"Delete removes one range");
    run({{"command","undo"},{"mesh",false}});
    const auto restored_ranges=run({{"command","snapshot"},{"mesh",false}});
    require(ranges_of(restored_ranges.at("document")).size()==2,"One undo brings it back");
    passed("parts: height ranges add, take settings, move and delete like desktop's Height range modifier");

    // Desktop's Mesh boolean: a 10 mm cube inside a 20 mm one.
    const auto block=run({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document")["objects"].back();
    const auto block_id=block["id"].get<std::string>(), outer=block["volumes"][0]["id"].get<std::string>();
    const auto inner=run({{"command","add_volume"},{"object_id",block_id},{"type","part"},{"shape","cube"},{"size_mm",10},
                          {"placement","center"},{"mesh",false}}).at("added").at("volume_id").get<std::string>();
    auto part_of=[&](const json& response,const std::string& vid){for(const auto& object:response["document"]["objects"])if(object["id"]==block_id)
        for(const auto& volume:object["volumes"])if(volume["id"]==vid)return volume;return json();};
    auto parts_of=[&](const json& response){for(const auto& object:response["document"]["objects"])if(object["id"]==block_id)return object["volumes"].size();return std::size_t(0);};
    const auto hollow=run({{"command","mesh_boolean"},{"object_id",block_id},{"a",outer},{"b",inner},{"operation","difference"},{"mesh",false}});
    const auto hollow_part=part_of(hollow,hollow.at("combined").at("volume_id").get<std::string>());
    require(parts_of(hollow)==1&&hollow_part["triangle_count"]==24,"Subtracting the inner cube leaves one part with a cavity: "+hollow_part.dump().substr(0,200));
    run({{"command","undo"},{"mesh",false}});
    const auto shared=run({{"command","mesh_boolean"},{"object_id",block_id},{"a",outer},{"b",inner},{"operation","intersection"},{"mesh",false}});
    const auto shared_part=part_of(shared,shared.at("combined").at("volume_id").get<std::string>());
    const double shared_width=shared_part["local_bounds"]["max"][0].get<double>()-shared_part["local_bounds"]["min"][0].get<double>();
    require(parts_of(shared)==1&&std::abs(shared_width-10)<0.01,"Intersecting keeps only the inner cube: "+std::to_string(shared_width));
    run({{"command","undo"},{"mesh",false}});
    require(parts_of(run({{"command","snapshot"},{"mesh",false}}))==2,"One undo brings both parts back");
    reject([&]{run({{"command","mesh_boolean"},{"object_id",block_id},{"a",outer},{"b",outer},{"operation","union"}});},"a part with itself");
    reject([&]{run({{"command","mesh_boolean"},{"object_id",block_id},{"a",outer},{"b",inner},{"operation","xor"}});},"an unknown operation");
    passed("parts: Mesh boolean subtracts and intersects two parts with desktop's mcut, one undo step");
    // Desktop's part mode with lists: a third part, then A minus B keeping B, and a union of three.
    const auto third=run({{"command","add_volume"},{"object_id",block_id},{"type","part"},{"shape","cube"},{"size_mm",8},
                          {"placement","center"},{"mesh",false}}).at("added").at("volume_id").get<std::string>();
    const auto kept=run({{"command","mesh_boolean_parts"},{"object_id",block_id},{"a",{outer}},{"b",{inner,third}},{"operation","difference"},
                         {"keep_originals",true},{"mesh",false}});
    require(parts_of(kept)==3&&kept.at("boolean").value("volume_ids",json::array()).size()==1,
            "A minus two Bs keeps both Bs: "+std::to_string(parts_of(kept))+" "+kept.at("boolean").dump().substr(0,300));
    run({{"command","undo"},{"mesh",false}});
    const auto all_three=run({{"command","mesh_boolean_parts"},{"object_id",block_id},{"a",{outer,inner,third}},{"operation","union"},{"mesh",false}});
    require(parts_of(all_three)==1,"Three parts unite into one");
    run({{"command","undo"},{"mesh",false}});
    require(parts_of(run({{"command","snapshot"},{"mesh",false}}))==3,"One undo brings the three parts back");
    reject([&]{run({{"command","mesh_boolean_parts"},{"object_id",block_id},{"a",{outer}},{"operation","union"}});},"a union of one part");
    reject([&]{run({{"command","mesh_boolean_parts"},{"object_id",block_id},{"a",{outer}},{"b",{outer}},{"operation","difference"}});},"a part on both sides");
    run({{"command","delete_volume"},{"object_id",block_id},{"volume_ids",{third}},{"mesh",false}});
    passed("parts: Mesh boolean takes lists of parts (desktop's part mode), keeps B when asked, one undo step");

    // Desktop's Text: raised letters on the top, engraved on the front.
    const auto font=(resources/"fonts"/"NanumGothic-Regular.ttf").string();
    const auto plinth=run({{"command","add_primitive"},{"kind","cube"},{"size_mm",30},{"mesh",false}}).at("document")["objects"].back();
    const auto plinth_id=plinth["id"].get<std::string>();
    const double plinth_top=plinth["instances"][0]["bounds"]["max"][2].get<double>();
    const auto raised=run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"size_mm",10.0},{"depth_mm",2.0},
                           {"type","part"},{"placement","top"},{"mesh",false}});
    json letters;for(const auto& object:raised.at("document")["objects"])if(object["id"]==plinth_id)for(const auto& v:object["volumes"])
        if(v["id"]==raised.at("added").at("volume_id"))letters=v;
    require(!letters.is_null()&&letters["name"]=="Text Hi"&&letters["type"]==0&&letters["triangle_count"].get<int>()>20,"Text is a raised part: "+letters.dump().substr(0,240));
    const double depth=letters["local_bounds"]["max"][2].get<double>()-letters["local_bounds"]["min"][2].get<double>();
    const double wide=letters["local_bounds"]["max"][0].get<double>()-letters["local_bounds"]["min"][0].get<double>();
    require(std::abs(depth-2)<0.05&&wide>4&&wide<20,"The letters are 2 mm deep and about two letters wide: "+std::to_string(depth)+" x "+std::to_string(wide));
    double top_after=0;for(const auto& object:raised.at("document")["objects"])if(object["id"]==plinth_id)top_after=object["instances"][0]["bounds"]["max"][2];
    require(std::abs(top_after-(plinth_top+1.8))<0.05,"Raised text stands on the top, fused 0.2 mm: "+std::to_string(top_after));
    const auto engraved=run({{"command","add_text"},{"object_id",plinth_id},{"text","A"},{"font_path",font},{"size_mm",8.0},{"depth_mm",1.0},
                             {"type","negative"},{"placement","front"},{"mesh",false}});
    require(engraved.at("added").contains("volume_id"),"Engraved text on the front");
    run({{"command","undo"},{"mesh",false}});run({{"command","undo"},{"mesh",false}});
    reject([&]{run({{"command","add_text"},{"object_id",plinth_id},{"text",""},{"font_path",font}});},"empty text");
    reject([&]{run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",(output/"no-font.ttf").string()}});},"a missing font");
    reject([&]{run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"placement","inside"}});},"an unknown placement");
    passed("parts: Text makes raised or engraved letters on the top or front, with desktop's emboss");

    // Desktop's text extras: the text info, turning, letter spacing, a surface point, and editing.
    auto part_named=[&](const json& response,const std::string& vid){for(const auto& object:response.at("document")["objects"])if(object["id"]==plinth_id)
        for(const auto& v:object["volumes"])if(v["id"]==vid)return v;return json();};
    auto extent=[](const json& v,int axis){return v["local_bounds"]["max"][axis].get<double>()-v["local_bounds"]["min"][axis].get<double>();};
    const auto plain=run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"size_mm",10.0},{"depth_mm",2.0},{"mesh",false}});
    const auto plain_part=part_named(plain,plain.at("added").at("volume_id").get<std::string>());
    require(plain_part["text"]["text"]=="Hi"&&std::abs(plain_part["text"]["size_mm"].get<double>()-10)<1e-6&&plain_part["text"]["surface"]==false,
            "The part keeps desktop's text info: "+plain_part["text"].dump());
    run({{"command","undo"},{"mesh",false}});
    const auto turned=run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"size_mm",10.0},{"depth_mm",2.0},
                           {"rotation_deg",90.0},{"mesh",false}});
    const auto turned_part=part_named(turned,turned.at("added").at("volume_id").get<std::string>());
    require(std::abs(extent(turned_part,0)-extent(plain_part,1))<0.05&&std::abs(extent(turned_part,1)-extent(plain_part,0))<0.05,
            "Turned 90°, the letters' width and height swap");
    run({{"command","undo"},{"mesh",false}});
    const auto spaced=run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"size_mm",10.0},{"depth_mm",2.0},
                           {"char_gap_mm",3.0},{"mesh",false}});
    require(extent(part_named(spaced,spaced.at("added").at("volume_id").get<std::string>()),0)>extent(plain_part,0)+2,"Letter spacing widens the text");
    run({{"command","undo"},{"mesh",false}});
    const auto plinth_box=plinth["instances"][0]["bounds"];
    const double front_y=plinth_box["min"][1].get<double>(),mid_x=(plinth_box["min"][0].get<double>()+plinth_box["max"][0].get<double>())/2,
                 mid_z=(plinth_box["min"][2].get<double>()+plinth_box["max"][2].get<double>())/2;
    const auto onto=run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"size_mm",10.0},{"depth_mm",2.0},
                         {"position",{mid_x,front_y,mid_z}},{"normal",{0.0,-1.0,0.0}},{"mesh",false}});
    const auto onto_part=part_named(onto,onto.at("added").at("volume_id").get<std::string>());
    require(onto_part["text"]["surface"]==true&&std::abs(extent(onto_part,1)-2)<0.05&&std::abs(extent(onto_part,0)-extent(plain_part,0))<0.05,
            "On a front point the letters stand out of the face, 2 mm deep: "+onto_part["local_bounds"].dump());
    const auto edited=run({{"command","edit_text"},{"object_id",plinth_id},{"volume_id",onto_part["id"]},{"text","Hello"},{"font_path",font},
                           {"size_mm",10.0},{"depth_mm",2.0},{"mesh",false}});
    const auto edited_part=part_named(edited,edited.at("edited").at("volume_id").get<std::string>());
    require(edited_part["text"]["text"]=="Hello"&&edited_part["name"]=="Text Hello"&&extent(edited_part,0)>extent(onto_part,0)+5&&std::abs(extent(edited_part,1)-2)<0.05,
            "Editing makes the new letters in the same place");
    run({{"command","undo"},{"mesh",false}});
    require(part_named(run({{"command","snapshot"},{"mesh",false}}),onto_part["id"].get<std::string>())["text"]["text"]=="Hi","One undo brings the old text back");
    run({{"command","undo"},{"mesh",false}});
    reject([&]{run({{"command","edit_text"},{"object_id",plinth_id},{"volume_id",plinth["volumes"][0]["id"]},{"text","X"},{"font_path",font}});},"editing a part that isn't text");
    reject([&]{run({{"command","add_text"},{"object_id",plinth_id},{"text","Hi"},{"font_path",font},{"position",{0.0,0.0,0.0}}});},"a surface point without its normal");
    passed("parts: text keeps desktop's text info, turns, spaces, sits on a tapped face and can be edited in place");

    // Desktop's SVG: a square and a circle, 20 mm wide.
    const auto svg_file=output/"badge.svg";
    write(svg_file,"<svg xmlns='http://www.w3.org/2000/svg' width='40mm' height='20mm' viewBox='0 0 40 20'>"
                   "<rect x='0' y='0' width='20' height='20' fill='black'/><circle cx='30' cy='10' r='10' fill='black'/></svg>");
    const auto badge=run({{"command","add_svg"},{"object_id",plinth_id},{"path",svg_file.string()},{"width_mm",20.0},{"depth_mm",1.0},
                          {"type","part"},{"placement","top"},{"name","badge.svg"},{"mesh",false}});
    json badge_part;for(const auto& object:badge.at("document")["objects"])if(object["id"]==plinth_id)for(const auto& v:object["volumes"])
        if(v["id"]==badge.at("added").at("volume_id"))badge_part=v;
    const double badge_width=badge_part["local_bounds"]["max"][0].get<double>()-badge_part["local_bounds"]["min"][0].get<double>();
    const double badge_depth=badge_part["local_bounds"]["max"][1].get<double>()-badge_part["local_bounds"]["min"][1].get<double>();
    require(badge_part["name"]=="badge.svg"&&std::abs(badge_width-20)<0.05&&std::abs(badge_depth-10)<0.1,
            "The SVG is 20 mm wide and keeps its proportions: "+std::to_string(badge_width)+" x "+std::to_string(badge_depth));
    require(badge_part["svg"]["name"]=="badge.svg"&&std::abs(badge_part["svg"]["width_mm"].get<double>()-20)<0.05,
            "The part keeps desktop's SVG shape: "+badge_part["svg"].dump());
    // Desktop's SVG edit: the kept drawing at a new width, in place.
    const auto wider=run({{"command","edit_svg"},{"object_id",plinth_id},{"volume_id",badge_part["id"]},{"width_mm",40.0},{"depth_mm",1.0},{"mesh",false}});
    json wider_part;for(const auto& object:wider.at("document")["objects"])if(object["id"]==plinth_id)for(const auto& v:object["volumes"])
        if(v["id"]==wider.at("edited").at("volume_id"))wider_part=v;
    const double wider_width=wider_part["local_bounds"]["max"][0].get<double>()-wider_part["local_bounds"]["min"][0].get<double>();
    require(std::abs(wider_width-40)<0.05&&std::abs(wider_part["svg"]["width_mm"].get<double>()-40)<0.05,"Edited to 40 mm wide: "+std::to_string(wider_width));
    run({{"command","undo"},{"mesh",false}});
    run({{"command","undo"},{"mesh",false}});
    const auto turned_svg=run({{"command","add_svg"},{"object_id",plinth_id},{"path",svg_file.string()},{"width_mm",20.0},{"depth_mm",1.0},
                               {"rotation_deg",90.0},{"name","badge.svg"},{"mesh",false}});
    json turned_badge;for(const auto& object:turned_svg.at("document")["objects"])if(object["id"]==plinth_id)for(const auto& v:object["volumes"])
        if(v["id"]==turned_svg.at("added").at("volume_id"))turned_badge=v;
    require(std::abs(turned_badge["local_bounds"]["max"][1].get<double>()-turned_badge["local_bounds"]["min"][1].get<double>()-20)<0.05,
            "Turned 90°, the drawing runs front to back");
    reject([&]{run({{"command","edit_svg"},{"object_id",plinth_id},{"volume_id",plinth["volumes"][0]["id"]},{"width_mm",10.0}});},"editing a part that isn't an SVG");
    const auto empty_svg=output/"empty.svg";
    write(empty_svg,"<svg xmlns='http://www.w3.org/2000/svg' width='10mm' height='10mm'></svg>");
    reject([&]{run({{"command","add_svg"},{"object_id",plinth_id},{"path",empty_svg.string()}});},"an SVG with no shapes");
    passed("parts: an SVG's shapes are embossed at the chosen width, with desktop's NanoSVG");

    // Desktop's Brim ears: four at a cube's corners, one by tap, remove and clear.
    const auto eared=run({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document")["objects"].back();
    const auto eared_id=eared["id"].get<std::string>();
    auto ears_of=[&](const json& response){for(const auto& object:response["document"]["objects"])if(object["id"]==eared_id)return object;return json();};
    const auto generated=run({{"command","brim_ears"},{"object_id",eared_id},{"action","auto"},{"diameter_mm",8.0},{"mesh",false}});
    const auto with_ears=ears_of(generated);
    require(with_ears["brim_ears"].size()==4&&with_ears["config"].value("brim_type","")=="brim_ears",
            "Auto-generate puts an ear on each of a cube's four corners and paints the brim: "+with_ears["brim_ears"].dump().substr(0,200));
    const double corner_x=with_ears["brim_ears"][0]["position"][0].get<double>();
    const auto box_ears=with_ears["instances"][0]["bounds"];
    require(std::abs(corner_x-box_ears["min"][0].get<double>())<0.3||std::abs(corner_x-box_ears["max"][0].get<double>())<0.3,"Ears sit on the corners");
    const auto tapped=run({{"command","brim_ears"},{"object_id",eared_id},{"action","add"},{"position",{1.0,2.0}},{"diameter_mm",6.0},{"mesh",false}});
    const auto fifth=ears_of(tapped)["brim_ears"][4];
    require(std::abs(fifth["position"][0].get<double>()-1)<1e-3&&std::abs(fifth["radius"].get<double>()-3)<1e-6,"A tap adds an ear where it was");
    require(ears_of(run({{"command","brim_ears"},{"object_id",eared_id},{"action","remove"},{"index",4},{"mesh",false}}))["brim_ears"].size()==4,"Remove takes one away");
    require(ears_of(run({{"command","brim_ears"},{"object_id",eared_id},{"action","clear"},{"mesh",false}}))["brim_ears"].empty(),"Remove all clears them");
    run({{"command","undo"},{"mesh",false}});
    const auto ears_back=run({{"command","snapshot"},{"mesh",false}});
    require(ears_of(ears_back)["brim_ears"].size()==4,"One undo brings them back");
    reject([&]{run({{"command","brim_ears"},{"object_id",eared_id},{"action","remove"},{"index",9}});},"removing an ear that isn't there");
    passed("parts: brim ears auto-generate at sharp corners, add by tap, remove and undo like desktop");
    {
        // Desktop's clipboard outlives the project (last here: opening gives new IDs).
        const auto count=run({{"command","snapshot"},{"mesh",false}}).at("document")["objects"].size();
        const auto saved=output/"clipboard-source.3mf";
        run({{"command","save"},{"path",saved.string()}});
        run({{"command","open"},{"path",saved.string()},{"mesh",false}});
        const auto again=run({{"command","paste_objects"},{"centers",json::array({json::array({100.0,100.0})})},{"mesh",false}});
        require(again.at("document")["objects"].size()==count+1,"The clipboard outlives opening a project");
        passed("parts: the clipboard outlives opening another project");
    }
}

void verify_painting(const document_fs::path& resources,const document_fs::path& output,
                     const std::function<void(const std::string&)>& passed) {
    {
        // A closed square tube: the section must keep the hole after a
        // mirrored, nonuniform, oblique world transform. No sampled display mesh.
        using namespace Slic3r;
        indexed_triangle_set tube;
        for (float z : {0.f, 20.f}) for (const Vec2f p : {Vec2f(-10,-10),Vec2f(10,-10),Vec2f(10,10),Vec2f(-10,10)})
            tube.vertices.emplace_back(p.x(),p.y(),z);
        for (float z : {0.f, 20.f}) for (const Vec2f p : {Vec2f(-5,-5),Vec2f(5,-5),Vec2f(5,5),Vec2f(-5,5)})
            tube.vertices.emplace_back(p.x(),p.y(),z);
        const auto quad=[&](int a,int b,int c,int d){tube.indices.emplace_back(a,b,c);tube.indices.emplace_back(a,c,d);};
        for(int i=0;i<4;++i){const int j=(i+1)%4;
            quad(i,j,j+4,i+4);           // outward outer wall
            quad(i+8,i+12,j+12,j+8);     // inward hole wall
            quad(i,i+8,j+8,j);           // bottom annulus
            quad(i+4,j+4,j+12,i+12);     // top annulus
        }
        const auto mesh=std::make_shared<TriangleMesh>(std::move(tube));
        const auto check=[&](const Transform3d& transform,double expected_area){
            Studio::paint::Session session;
            Studio::paint::Part part;part.mesh=mesh;part.world=transform;session.parts.push_back(std::move(part));
            const Vec3d normal=(transform.linear().inverse().transpose()*Vec3d::UnitZ()).normalized();
            const Vec3d center=transform*Vec3d(0,0,10);
            // Non-unit input plane deliberately exercises normal/offset normalization.
            const auto section=Studio::paint::section_geometry(session,{normal.x()*3,normal.y()*3,normal.z()*3,normal.dot(center)*3});
            const auto values=section.at("triangles").get<std::vector<double>>();
            require(!values.empty()&&values.size()%9==0,"Hollow transformed section has no complete triangles");
            require(section.at("bed_contour").empty(),"Above-bed tube incorrectly gets a sinking outline");
            const auto inverse=transform.inverse();double area=0;
            const auto cross=[](const Vec2d& a,const Vec2d& b){return a.x()*b.y()-a.y()*b.x();};
            for(std::size_t i=0;i<values.size();i+=9){
                std::array<Vec3d,3> world,local;
                for(int k=0;k<3;++k){
                    world[k]=Vec3d(values[i+3*k],values[i+3*k+1],values[i+3*k+2]);
                    require(std::abs(normal.dot(world[k])-normal.dot(center)-0.001)<0.001,"Oblique section left its plane");
                    local[k]=inverse*(world[k]-normal*0.001);
                    require(std::abs(local[k].z()-10)<0.002,"Mirrored/nonuniform section lost its local plane");
                }
                area+=(world[1]-world[0]).cross(world[2]-world[0]).norm()/2;
                const Vec2d a=local[0].head<2>(),b=local[1].head<2>(),c=local[2].head<2>();
                const double ab=cross(b-a,-a),bc=cross(c-b,-b),ca=cross(a-c,-c);
                require(!((ab>=-1e-5&&bc>=-1e-5&&ca>=-1e-5)||(ab<=1e-5&&bc<=1e-5&&ca<=1e-5)),
                        "A cap triangle filled the tube's central hole");
            }
            require(std::abs(area-expected_area)<0.1,"Hollow section area differs from transformed annulus");
        };
        check(Transform3d::Identity(),300.);
        Transform3d mirrored=Transform3d::Identity();mirrored.translate(Vec3d(60,70,30));
        mirrored.rotate(Eigen::AngleAxisd(0.55,Vec3d(1,2,3).normalized()));mirrored.scale(Vec3d(-1.5,0.75,1.25));
        check(mirrored,300.*1.5*0.75);
        passed("Paint section: hole topology survives mirrored/nonuniform/oblique transforms and non-unit planes");
    }
    Studio::Engine engine(resources.string(),(output/"paint-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto added=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
    const auto oid=added["objects"][0]["id"].get<std::string>(), iid=added["objects"][0]["instances"][0]["id"].get<std::string>();
    const auto box=added["objects"][0]["instances"][0]["bounds"];
    const double cx=(box["min"][0].get<double>()+box["max"][0].get<double>())/2, cy=(box["min"][1].get<double>()+box["max"][1].get<double>())/2;
    const json down={{"origin",{cx,cy,100.0}},{"direction",{0.0,0.0,-1.0}}};
    const json camera={cx,cy,100.0};
    const auto begun=execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","supports"}});
    require(begun.at("paint").at("overlay").empty()&&!begun.contains("document"),"A fresh cube has no paint and begin changes nothing");
    const auto section_before=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    const auto section=execute({{"command","paint_section"},{"object_id",oid},{"instance_id",iid},{"section",{0,0,1,10}}}).at("section_geometry");
    require(!section.at("triangles").empty()&&section.at("triangles").size()%9==0&&section.at("bed_contour").empty(),"Section cap missing or resting model incorrectly outlined");
    double section_area=0;
    const auto vertices=section.at("triangles").get<std::vector<double>>();
    for(std::size_t i=0;i<vertices.size();i+=9){
        const Slic3r::Vec3d a(vertices[i],vertices[i+1],vertices[i+2]),b(vertices[i+3],vertices[i+4],vertices[i+5]),c(vertices[i+6],vertices[i+7],vertices[i+8]);
        require(std::abs(a.z()-10.001)<0.001,"Section cap not on the requested plane");
        section_area+=(b-a).cross(c-a).norm()/2;
    }
    require(std::abs(section_area-400)<0.1,"Cube section area differs from desktop mesh slice");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")==section_before,"Section view mutated the project");
    reject([&]{execute({{"command","paint_section"},{"object_id",oid},{"instance_id","stale"},{"section",{0,0,1,10}}});},"section geometry for an obsolete instance");
    reject([&]{execute({{"command","paint_section"},{"object_id",oid},{"instance_id",iid},{"section",{0,0,0,10}}});},"section geometry without a normal");
    passed("Paint section: full-resolution cap has correct area/plane and read-only session binding");
    const auto stroke=execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","circle"},
                               {"radius_mm",3.0},{"state",1},{"stroke_start",true}});
    const auto paint=stroke.at("paint");
    require(paint.at("hits")==1&&!paint.at("overlay").empty()&&paint.at("overlay")[0]["state"]==1,"A dab on top paints an enforcer: "+paint.dump().substr(0,300));
    require(paint.at("areas").at("1").get<double>()>0.1&&paint.at("areas").at("1").get<double>()<1.0,"About a 3 mm circle is painted: "+paint.at("areas").dump());
    require(paint.at("can_undo")==true,"A stroke can be undone inside painting");
    const auto undone=execute({{"command","paint_undo"}}).at("paint");
    require(undone.at("overlay").empty()&&undone.at("can_redo")==true,"Undo inside painting removes the stroke");
    execute({{"command","paint_redo"}});
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["volumes"][0]["support_painted"]==false,
            "Nothing is in the project until Done");
    const auto done=execute({{"command","paint_end"},{"commit",true},{"mesh",false}});
    require(done.at("changed")==true&&done.at("document")["objects"][0]["volumes"][0]["support_painted"]==true&&done.at("document")["can_undo"]==true,
            "Done keeps the paint as one undo step");
    require(execute({{"command","add_volume"},{"object_id",oid},{"instance_id",iid},{"type","part"},
                     {"shape","cube"},{"size_mm",5},{"mesh",false}})["success"]==true, "Add part to painted object");
    const auto merged_paint=execute({{"command","merge_parts"},{"object_id",oid},{"mesh",false}});
    require(merged_paint["success"]==true && merged_paint["document"]["objects"][0]["volumes"].size()==1 &&
            merged_paint["document"]["objects"][0]["volumes"][0]["support_painted"]==true,
            "Merged part retains the painted support facets");
    const auto undo_merge_paint=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(undo_merge_paint["objects"][0]["volumes"].size()==2 && undo_merge_paint["objects"][0]["volumes"][0]["support_painted"]==true,
            "Undo restores the original painted volume");
    execute({{"command","undo"},{"mesh",false}}); // added part
    require(execute({{"command","undo"},{"mesh",false}}).at("document")["objects"][0]["volumes"][0]["support_painted"]==false,"One undo removes the session's paint");
    passed("painting: a supports stroke previews, undoes inside the session, and Done is one project undo step");

    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","colour"}});
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"state",9},{"stroke_start",true}});},"a filament the project doesn't have");
    execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","sphere"},{"radius_mm",4.0},{"state",1},{"stroke_start",true}});
    const auto cancelled=execute({{"command","paint_end"},{"commit",false}});
    require(cancelled.at("changed")==false&&execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["volumes"][0]["material_painted"]==false,
            "Cancel keeps nothing");

    // Colour paint shows outside paint mode: the triangles come only when the
    // app's token differs, a move sends nothing again, and undo clears them.
    const auto plain=execute({{"command","snapshot"},{"mesh",false},{"known_colour_paint",""}}).at("document");
    require(plain.at("colour_paint_token")==""&&!plain.contains("colour_paint"),"An unpainted project sends no colour paint");
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","colour"}});
    execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","circle"},{"radius_mm",3.0},{"state",1},{"stroke_start",true}});
    const auto coloured=execute({{"command","paint_end"},{"commit",true},{"mesh",false},{"known_colour_paint",""}}).at("document");
    const auto token=coloured.at("colour_paint_token").get<std::string>();
    require(!token.empty()&&coloured.at("colour_paint").size()==1&&coloured["colour_paint"][0]["object_id"]==oid,
            "Committed colour paint is sent with its object: "+coloured.value("colour_paint",json::array()).dump().substr(0,200));
    const auto& group=coloured["colour_paint"][0]["groups"][0];
    require(group["state"]==1&&!group["vertices"].empty()&&group["vertices"].size()%9==0,"Colour paint is whole triangles per filament");
    double top=-1e9;for(std::size_t i=2;i<group["vertices"].size();i+=3)top=std::max(top,group["vertices"][i].get<double>());
    require(std::abs(top-(box["max"][2].get<double>()-box["min"][2].get<double>())/2)<0.6||std::abs(top-box["max"][2].get<double>())<0.6,
            "The paint is on the cube's top in object coordinates: "+std::to_string(top));
    require(!execute({{"command","snapshot"},{"mesh",false},{"known_colour_paint",token}}).at("document").contains("colour_paint"),
            "Unchanged colour paint is not sent again");
    const auto instance=coloured["objects"][0]["instances"][0];
    auto aside=instance["offset_mm"];aside[0]=aside[0].get<double>()+15;
    const auto moved=execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",aside},{"rotation_degrees",instance["rotation_degrees"]},
                              {"scale",instance["scale"]},{"mesh",false},{"known_colour_paint",token}}).at("document");
    require(moved.at("colour_paint_token")==token&&!moved.contains("colour_paint"),"Moving a painted object sends no paint again");
    execute({{"command","undo"},{"mesh",false}});
    const auto cleared=execute({{"command","undo"},{"mesh",false},{"known_colour_paint",token}}).at("document");
    require(cleared.at("colour_paint_token")==""&&cleared.at("colour_paint").empty(),"Undo takes the colour paint away");
    passed("painting: colour paint is sent for the canvas only when it changes, and follows undo");

    // Desktop's other tools: Fill, Triangle, Height range, overhangs only.
    auto tool_area=[&](const char* kind,json stroke,const char* state_key){
        execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind",kind}});
        stroke["command"]="paint_stroke";stroke["camera"]=camera;stroke["stroke_start"]=true;
        if(!stroke.contains("rays"))stroke["rays"]=json::array({down});
        if(!stroke.contains("state"))stroke["state"]=1;
        const auto reply=execute(stroke).at("paint");
        execute({{"command","paint_end"},{"commit",false}});
        return reply.at("areas").value(state_key,0.0);
    };
    const double zmid=(box["min"][2].get<double>()+box["max"][2].get<double>())/2;
    const json side={{"origin",{cx,cy-100.0,zmid}},{"direction",{0.0,1.0,0.0}}};
    const double filled=tool_area("colour",{{"tool","fill"},{"angle_deg",30.0}},"1");
    require(std::abs(filled-4.0)<0.05,"Fill paints the whole 20 mm top face: "+std::to_string(filled));
    const double triangle=tool_area("colour",{{"tool","triangle"}},"1");
    require(std::abs(triangle-2.0)<0.05,"Triangle paints one facet: "+std::to_string(triangle));
    const double everything=tool_area("colour",{{"tool","fill"},{"angle_deg",-1.0}},"1");
    require(std::abs(everything-24.0)<0.1,"Fill without edges paints the whole touched colour: "+std::to_string(everything));
    const double band=tool_area("colour",{{"tool","height"},{"height_mm",2.0},{"rays",json::array({side})}},"1");
    require(band>1.4&&band<1.9,"Height range paints a 2 mm band around the cube: "+std::to_string(band));
    const double support_fill=tool_area("supports",{{"tool","fill"},{"angle_deg",30.0}},"1");
    require(std::abs(support_fill-4.0)<0.05,"Supports Fill stops at the top face's edges: "+std::to_string(support_fill));
    const double overhangs_only=tool_area("supports",{{"tool","circle"},{"radius_mm",3.0},{"overhang_deg",45.0}},"1");
    require(overhangs_only==0.0,"Overhangs only leaves the upward top unpainted: "+std::to_string(overhangs_only));
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","seam"}});
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","fill"},{"state",1},{"stroke_start",true}});},"seam fill");
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","circle"},{"angle_deg",120.0},{"state",1},{"stroke_start",true}});},"a 120° fill angle");
    execute({{"command","paint_end"},{"commit",false}});
    passed("painting: Fill, Triangle, Height range and overhangs-only paint what desktop's tools paint");

    // Desktop's Gap fill: a tiny unpainted island inside paint takes the paint.
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","supports"}});
    execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","fill"},{"state",1},{"stroke_start",true}});
    const auto island=execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","circle"},{"radius_mm",0.4},{"state",0},{"stroke_start",true}}).at("paint");
    const double holed=island.at("areas").value("1",0.0);
    require(holed<4.0-0.001,"The eraser leaves a small hole: "+std::to_string(holed));
    const auto gap_filled=execute({{"command","paint_gap_fill"},{"area_mm2",1.0}}).at("paint");
    require(std::abs(gap_filled.at("areas").value("1",0.0)-4.0)<0.01,"Gap fill closes the hole: "+gap_filled.at("areas").dump());
    const auto refilled=execute({{"command","paint_undo"}}).at("paint");
    require(std::abs(refilled.at("areas").value("1",0.0)-holed)<1e-6,"Undo inside painting brings the hole back");
    execute({{"command","paint_end"},{"commit",false}});
    reject([&]{execute({{"command","paint_gap_fill"},{"area_mm2",1.0}});},"gap fill without a session");
    passed("painting: Gap fill closes small unpainted islands and undoes inside the session");

    // Desktop's fuzzy skin painting: one state (add), and no height range.
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","fuzzy"}});
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"state",2},{"stroke_start",true}});},"a second fuzzy state");
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","height"},{"state",1},{"stroke_start",true}});},"fuzzy height range");
    const auto fuzzy=execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","fill"},{"state",1},{"stroke_start",true}});
    require(std::abs(fuzzy.at("paint").at("areas").value("1",0.0)-4.0)<0.05,"Fill adds fuzzy skin to the top: "+fuzzy.at("paint").at("areas").dump());
    const auto fuzzed=execute({{"command","paint_end"},{"commit",true},{"mesh",false}});
    require(fuzzed.at("document")["objects"][0]["volumes"][0]["fuzzy_painted"]==true,"Done keeps the fuzzy skin");
    execute({{"command","undo"},{"mesh",false}});
    passed("painting: fuzzy skin paints with desktop's tools and one state, and Done keeps it");

    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","seam"}});
    execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"radius_mm",2.0},{"state",2},{"stroke_start",true}});
    execute({{"command","paint_erase_all"}});
    const auto erased=execute({{"command","paint_end"},{"commit",true},{"mesh",false}});
    require(erased.at("document")["objects"][0]["volumes"][0]["seam_painted"]==false,"Erase All leaves no seam paint");
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"state",1}});},"a stroke with no session");
    passed("painting: colour checks filaments, Cancel keeps nothing, Erase All clears, strokes need a session");

    // Desktop's Section view: with the top half cut away, a dab from above
    // goes on through the cut and paints the inside of the bottom.
    const double bottom_z=box["min"][2].get<double>(), top_z=box["max"][2].get<double>();
    auto z_span=[](const json& paint){double low=1e9,high=-1e9;
        for(const auto& g:paint.at("overlay"))for(std::size_t i=2;i<g.at("vertices").size();i+=3){const double z=g["vertices"][i].get<double>();low=std::min(low,z);high=std::max(high,z);}
        return std::make_pair(low,high);};
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","supports"}});
    const auto inside=execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"tool","circle"},{"radius_mm",3.0},{"state",1},
                               {"stroke_start",true},{"section",{0.0,0.0,1.0,(bottom_z+top_z)/2}}}).at("paint");
    const auto [inside_low,inside_high]=z_span(inside);
    require(inside.at("hits")==1&&!inside.at("overlay").empty()&&inside_high<bottom_z+0.01,
            "Through the section the bottom is painted, not the cut-away top: z "+std::to_string(inside_low)+".."+std::to_string(inside_high));
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"state",1},{"section",{0.0,0.0,0.0,5.0}}});},"a section with no direction");
    reject([&]{execute({{"command","paint_stroke"},{"rays",json::array({down})},{"camera",camera},{"state",1},{"section",{0.0,0.0,1.0}}});},"a section without its distance");
    execute({{"command","paint_end"},{"commit",false}});
    // Below the plate nothing is painted: a cube sunk 5 mm takes a dab at
    // Z +2 on its side, never one at Z -2.
    const auto sunk_instance=added["objects"][0]["instances"][0];
    auto sunk_offset=sunk_instance["offset_mm"].get<std::array<double,3>>();sunk_offset[2]-=5;
    const auto sunk=execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",sunk_offset},
        {"rotation_degrees",sunk_instance["rotation_degrees"]},{"scale",sunk_instance["scale"]},{"mesh",false}}).at("document");
    require(sunk["objects"][0]["instances"][0]["bounds"]["min"][2].get<double>()<-4.9,"The cube sinks 5 mm: "+sunk["objects"][0]["instances"][0]["bounds"].dump());
    execute({{"command","paint_begin"},{"object_id",oid},{"instance_id",iid},{"kind","supports"}});
    auto side_ray=[&](double z){return json{{"origin",{cx-100.0,cy,z}},{"direction",{1.0,0.0,0.0}}};};
    const auto bed_section=execute({{"command","paint_section"},{"object_id",oid},{"instance_id",iid},{"section",{1,0,0,cx}}}).at("section_geometry");
    require(!bed_section.at("bed_contour").empty(),"Sinking object has no plate intersection outline");
    const auto bed_points=bed_section.at("bed_contour").get<std::vector<double>>();
    for(std::size_t i=0;i<bed_points.size();i+=3)require(bed_points[i]<=cx+0.001&&std::abs(bed_points[i+2]-0.02)<0.001,"Bed outline ignores section or Z=0");
    const auto cap_points=bed_section.at("triangles").get<std::vector<double>>();
    for(std::size_t i=2;i<cap_points.size();i+=3)require(cap_points[i]>=-0.001,"Section cap extends below the bed");
    const auto below=execute({{"command","paint_stroke"},{"rays",json::array({side_ray(-2.0)})},{"camera",{cx-100.0,cy,-2.0}},{"tool","circle"},{"radius_mm",1.0},{"state",1},{"stroke_start",true}}).at("paint");
    require(below.at("hits")==0&&below.at("overlay").empty(),"A dab below the plate paints nothing: "+below.dump().substr(0,200));
    const auto above=execute({{"command","paint_stroke"},{"rays",json::array({side_ray(2.0)})},{"camera",{cx-100.0,cy,2.0}},{"tool","circle"},{"radius_mm",1.0},{"state",1},{"stroke_start",true}}).at("paint");
    require(above.at("hits")==1&&!above.at("overlay").empty(),"A dab above the plate paints");
    execute({{"command","paint_end"},{"commit",false}});
    execute({{"command","undo"},{"mesh",false}});
    passed("painting: Section view paints through the cut, and nothing below the plate is painted");
}

void verify_batch_edits(const document_fs::path& resources,const document_fs::path& output,const document_fs::path& painted,
                        const std::function<void(const std::string&)>& passed) {
    {
        Studio::DocumentSession doc;
        doc.configure_paths(resources.string(), (output/"config-undo-work").string());
        doc.import_file(painted.string());
        auto snapshot = [&] { return json::parse(doc.snapshot_json(false)); };
        auto config = [&] { return json::parse(doc.config_json()); };
        const auto before=snapshot(); const auto base_config=config();
        const auto oid=before["objects"][0]["id"].get<std::string>();
        const auto instance=before["objects"][0]["instances"][0];
        const auto iid=instance["id"].get<std::string>();
        auto offset=instance["offset_mm"].get<std::array<double,3>>();
        const auto rotation=instance["rotation_degrees"].get<std::array<double,3>>();
        const auto scale=instance["scale"].get<std::array<double,3>>();
        offset[0]+=7;
        doc.set_config_json(json{{"wall_loops","4"}}.dump());
        const auto edited_config=config();
        require(edited_config!=base_config, "Config fixture must actually change");
        doc.transform(oid,iid,offset,rotation,scale);
        const auto moved=snapshot();
        require(doc.undo() && snapshot()["objects"]==before["objects"] && config()==edited_config,
                "Undo geometry after config lost the config or geometry");
        require(doc.undo() && snapshot()["objects"]==before["objects"] && config()==base_config,
                "Undo config changed geometry or failed to restore config");
        require(doc.redo() && config()==edited_config && snapshot()["objects"]==before["objects"],
                "Redo config changed geometry or failed to restore config");
        require(doc.redo() && config()==edited_config && snapshot()["objects"]==moved["objects"],
                "Redo geometry after config failed");
        require(doc.undo() && doc.undo(), "Reset mixed edit sequence");
        doc.begin_edit_group();
        doc.set_config_json(json{{"wall_loops","4"}}.dump());
        doc.transform(oid,iid,offset,rotation,scale);
        require(doc.end_edit_group(true), "Mixed group did not commit");
        require(doc.undo() && config()==base_config && snapshot()["objects"]==before["objects"],
                "Mixed config-first group undo lost geometry or config");
        require(doc.redo() && config()==edited_config && snapshot()["objects"]==moved["objects"],
                "Mixed config-first group redo lost geometry or config");
        require(doc.undo(), "Reset mixed group");
        doc.begin_edit_group();
        doc.set_config_json(json{{"wall_loops","4"}}.dump());
        doc.transform(oid,iid,offset,rotation,scale);
        require(!doc.end_edit_group(false) && config()==base_config && snapshot()["objects"]==before["objects"],
                "Mixed group rollback lost geometry or config");
        passed("config-only undo interleaved with geometry and grouped commit/rollback preserves both");
    }
    Studio::Engine engine(resources.string(),(output/"batch-engine-work").string());
    auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
    const auto before=execute({{"command","open"},{"path",painted.string()},{"mesh",false}}).at("document");
    const auto oid=before["objects"][0]["id"].get<std::string>();
    const auto iid=before["objects"][0]["instances"][0]["id"].get<std::string>();
    json ops=json::array();
    for(int index=1;index<=3;++index) ops.push_back({{"command","duplicate"},{"object_id",oid},{"instance_id",iid},{"translation_mm",{20.0*index,0,0}}});
    const auto cloned=execute({{"command","batch"},{"ops",ops},{"mesh",false}});
    require(cloned.at("batch").at("changed")==true&&cloned.at("batch").at("results").size()==3,"Batch did not report its three edits");
    require(cloned.at("document").at("objects").size()==before["objects"].size()+3,"Batch did not add three copies");
    const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(undone["objects"]==before["objects"],"One undo did not remove all three copies");
    const auto redone=execute({{"command","redo"},{"mesh",false}}).at("document");
    require(redone["objects"].size()==before["objects"].size()+3,"Redo did not bring the three copies back");
    execute({{"command","undo"},{"mesh",false}});
    passed("batch: three clones are one undo step, and redo restores them");

    const auto prior=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    json failing=json::array({{{"command","duplicate"},{"object_id",oid},{"instance_id",iid},{"translation_mm",{40,0,0}}},
                              {{"command","rename"},{"object_id",oid},{"name","Not allowed in a batch"}}});
    reject([&]{execute({{"command","batch"},{"ops",failing}});},"batch with an unsupported edit");
    const auto after=execute({{"command","snapshot"},{"mesh",false}}).at("document");
    require(after["objects"]==prior["objects"]&&after["plates"]==prior["plates"]&&after["can_undo"]==prior["can_undo"]
            &&after["can_redo"]==prior["can_redo"],"A failed batch left a change behind");
    passed("batch: a rejected edit rolls the whole batch back, history included");

    const auto start=execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["instances"][0];
    for(int step=1;step<=30;++step){
        auto offset=start["offset_mm"];offset[0]=offset[0].get<double>()+step;
        execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",offset},
                 {"rotation_degrees",start["rotation_degrees"]},{"scale",start["scale"]},{"mesh",false}});
    }
    for(int step=0;step<30;++step) execute({{"command","undo"},{"mesh",false}});
    const auto back=execute({{"command","snapshot"},{"mesh",false}}).at("document")["objects"][0]["instances"][0];
    require(back["offset_mm"]==start["offset_mm"],"Thirty moves could not all be undone");
    passed("undo history keeps more than 20 steps (30 moves undone)");

    // Lay on face: a box's side becomes its bottom, in one undo step.
    const auto added=execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}});
    const auto cube_object=added.at("added").at("object_id").get<std::string>();
    const auto cube_instance=added.at("added").at("instance_id").get<std::string>();
    auto cube=[&](const json& document){for(const auto& o:document["objects"])if(o["id"]==cube_object)return o["instances"][0];throw std::runtime_error("cube missing");};
    const auto flat=cube(added.at("document"));
    const auto laid=execute({{"command","lay_on_face"},{"object_id",cube_object},{"instance_id",cube_instance},{"normal",{1.0,0.02,0.0}},{"mesh",false}});
    require(laid.at("lay_on_face").at("changed")==true&&laid.at("lay_on_face").at("snapped")==true,"Lay on face did not snap to the box side");
    require(laid.at("lay_on_face").at("angle_degrees").get<double>()<3,"Lay on face snapped too far");
    const auto turned=cube(laid.at("document"));
    require(turned["linear"]!=flat["linear"],"Lay on face did not turn the box");
    const auto again=execute({{"command","lay_on_face"},{"object_id",cube_object},{"instance_id",cube_instance},{"normal",{0,0,-1}},{"mesh",false}});
    require(again.at("lay_on_face").at("changed")==false,"A face already on the plate was turned again");
    const auto undone_lay=execute({{"command","undo"},{"mesh",false}}).at("document");
    require(cube(undone_lay)["linear"]==flat["linear"],"One undo did not put the box back");
    reject([&]{execute({{"command","lay_on_face"},{"object_id",cube_object},{"instance_id",cube_instance},{"normal",{0,0,0}}});},"lay on face without a direction");
    passed("lay on face: snaps to the hull face, turns about the origin onto the plate, one undo step");

    const auto rotated=execute({{"command","arrange"},{"scope","all"},{"rotate",true},{"mesh",false}});
    require(rotated.contains("arrange")&&rotated.at("document")["can_undo"]==true,"Arrange with rotation did not run");
    passed("arrange accepts desktop's auto-rotate option");

    // Layer markers: pause and custom G-code per plate, each one undo step; a
    // filament change is refused while the plate prints with two filaments.
    const auto paused=execute({{"command","custom_gcode_set"},{"z",2.0},{"type","pause"},{"mesh",false}});
    require(paused.at("custom_gcode").at("items").size()==1&&paused["custom_gcode"]["items"][0]["type"]=="pause","Pause marker not added");
    const auto custom=execute({{"command","custom_gcode_set"},{"z",3.0},{"type","custom"},{"gcode","M117 Hello  \n"},{"mesh",false}});
    const auto& markers=custom.at("custom_gcode").at("items");
    require(markers.size()==2&&markers[1]["gcode"]=="M117 Hello","Custom G-code not added in order with its text trimmed");
    reject([&]{execute({{"command","custom_gcode_set"},{"z",3.0},{"type","custom"},{"gcode","M117 Again"}});},"second marker on one layer");
    const auto edited=execute({{"command","custom_gcode_set"},{"z",3.0},{"type","custom"},{"gcode","M117 Again"},{"replace",true},{"mesh",false}});
    require(edited["custom_gcode"]["items"][1]["gcode"]=="M117 Again","Custom G-code text not replaced");
    reject([&]{execute({{"command","custom_gcode_set"},{"z",4.0},{"type","filament_change"},{"filament",2}});},"filament change on a two-filament plate");
    require(execute({{"command","snapshot"},{"mesh",false}}).at("document").at("custom_gcode").size()==1,"Snapshot lacks the plate's markers");
    const auto read=execute({{"command","custom_gcode"}}).at("custom_gcode").at("plates");
    require(!read.empty()&&!read[0]["blocked"]["filament_change"].is_null(),"Read command lacks the filament-change reason");
    const auto removed=execute({{"command","custom_gcode_delete"},{"z",2.0},{"mesh",false}});
    require(removed.at("changed")==true,"Pause marker not deleted");
    require(execute({{"command","custom_gcode_delete"},{"z",2.0},{"mesh",false}}).at("changed")==false,"Deleting nothing reported a change");
    const auto restored=execute({{"command","undo"},{"mesh",false}}).at("document").at("custom_gcode");
    require(restored.size()==1&&restored[0]["items"].size()==2,"Undo did not restore the deleted pause");
    const auto markers_saved=output/"layer-markers.3mf";
    execute({{"command","save"},{"path",markers_saved.string()}});
    Studio::DocumentSession reread;reread.configure_paths(resources.string(),(output/"layer-markers-reopen").string());
    const auto reopened=json::parse(reread.import_file(markers_saved.string()));
    require(reopened.at("custom_gcode").size()==1&&reopened["custom_gcode"][0]["items"].size()==2,"Markers did not survive save and reopen");
    require(execute({{"command","custom_gcode_clear"},{"mesh",false}}).at("changed")==true,"Clear did not remove the markers");
    passed("layer markers: pause and custom G-code per layer, refusals, undo, and a 3MF round trip");

    const auto flush=execute({{"command","flush_matrix"}}).at("flush_matrix");
    const auto filaments=flush.at("filaments").get<std::size_t>();
    require(filaments>=2&&flush.at("matrices").size()==flush.at("nozzles").get<std::size_t>()&&flush["auto"].size()==flush["matrices"].size(),"Flush table has the wrong shape");
    const auto& suggested=flush["auto"][0];
    require(suggested.size()==filaments*filaments&&suggested[0]==0&&suggested[1].get<int>()>0,"Auto flush volumes are not filled");
    require(flush.at("max_volume")==900,"Flush maximum changed");
    require(flush.at("manual_max_volume")==2000,"Manual flush limit is missing");
    for (const auto& plane : flush.at("auto")) for (const auto& value : plane)
        require(value.get<int>()>=0 && value.get<int>()<=900,"Automatic flush calculation exceeded 900 mm3");
    passed("flushing table: per-nozzle matrices with auto-calculated volumes");
}

void verify_filament_removal_and_3mf_append(const document_fs::path& resources,const document_fs::path& output,const document_fs::path& painted,
                                            const std::function<void(const std::string&)>& passed) {
    const json two={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Generic PLA","Generic PETG"}}};
    json one=two;one["filaments"]={"Generic PLA"};
    {
        Studio::Engine engine(resources.string(), (output/"staged-append-work").string());
        auto execute = [&](const json& request) {
            engine.prepare_operation();
            return json::parse(engine.execute(request.dump()));
        };
        execute({{"command","profiles"},{"selection",one},{"mesh",false}});
        execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}});
        execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}});
        execute({{"command","undo"},{"mesh",false}});
        auto snapshot = [&] { return execute({{"command","snapshot"},{"mesh",false}}).at("document"); };
        auto config = [&] { return execute({{"command","config"}}).at("config"); };
        const auto original = snapshot(), settings = config();
        const auto validation = execute({{"command","validate_3mf_append"},{"path",painted.string()},{"mesh",false}});
        require(validation.at("import").at("validated_project") == true, "Append fixture did not pass validation");
        const json append = {{"command","append"},{"path",painted.string()},{"mesh",false},{"append_selection",two},
                             {"expected_revision",original.at("revision")}};
        bool prepared = false;
        engine.prepare_operation();
        auto canceled = json::parse(engine.execute(append.dump(), [&](int, const std::string& message) {
            if (message == "Preparing the added filaments…") { prepared = true; engine.cancel(); }
        }));
        require(prepared && canceled.at("canceled") == true && snapshot() == original && config() == settings,
                "Cancellation after palette preparation changed the model, revision, history or settings");
        require(execute({{"command","redo"},{"mesh",false}}).at("document").at("objects").size() == 2, "Canceled append lost redo");
        execute({{"command","undo"},{"mesh",false}});
        auto retry = append;
        retry["expected_revision"] = snapshot().at("revision");
        require(execute(retry).at("document").at("objects").size() == 2 && config() != settings, "Append did not commit its palette");
        require(execute({{"command","undo"},{"mesh",false}}).at("document").at("objects") == original.at("objects") &&
                config() == settings, "Undo did not remove the appended model and its palette together");
        passed("3MF palette expansion and append cancel, retain redo and commit as one undo step");
    }
    {
        Studio::Engine engine(resources.string(),(output/"filament-color-metadata-work").string());
        auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
        execute({{"command","profiles"},{"selection",two},{"mesh",false}});
        execute({{"command","open"},{"path",painted.string()},{"mesh",false}});
        execute({{"command","profiles"},{"selection",two},{"preserve_routing_scope",true},{"mesh",false}});
        using Slic3r::ConfigOptionStrings;
        auto encoded=[](std::initializer_list<std::string> values){ return ConfigOptionStrings(values).serialize(); };
        auto decode=[](const json& config,const char* key){
            ConfigOptionStrings result; require(result.deserialize(config.at(key).get<std::string>()),"Invalid stored colour vector"); return result.values;
        };
        execute({{"command","settings"},{"values",{{"filament_colour",encoded({"#FF6A13","#000000"})},
            {"filament_multi_colour",encoded({"#FF6A13 #FFFFFF","#000000 #888888"})},
            {"filament_colour_type",encoded({"0","0"})}}},{"mesh",false}});
        const auto before=execute({{"command","config"}}).at("config");
        const auto original=execute({{"command","snapshot"},{"mesh",false}}).at("document");
        const auto& object=original.at("objects")[0];
        auto offset=object.at("instances")[0].at("offset_mm").get<std::array<double,3>>(); offset[0]+=5;
        const auto moved=execute({{"command","transform"},{"object_id",object.at("id")},
            {"instance_id",object.at("instances")[0].at("id")},{"offset_mm",offset},
            {"rotation_degrees",{0,0,0}},{"scale",{1,1,1}},{"mesh",false}}).at("document");
        const auto revision=moved.at("revision");
        json selected=two; selected["overrides"]["filament_colour"]=encoded({"#123456","#000000"});
        json change={{"command","profiles"},{"selection",selected},{"preserve_routing_scope",true},
            {"apply_filament_colors",true},{"expected_revision",revision},{"edit_single_filament_color",1},{"mesh",false}};
        const auto edited=execute(change).at("document");
        const auto after=execute({{"command","config"}}).at("config");
        require(decode(after,"filament_colour")==std::vector<std::string>({"#123456","#000000"}),"Primary colour was not updated");
        require(decode(after,"filament_multi_colour")==std::vector<std::string>({"#123456","#000000 #888888"}),"Explicit single colour did not replace only selected slot metadata");
        require(decode(after,"filament_colour_type")==std::vector<std::string>({"1","0"}),"Colour type changed an unrelated slot");
        require(edited.at("objects")==moved.at("objects") && edited.at("colour_paint_token")==moved.at("colour_paint_token"),
                "Colour edit changed geometry, assigned materials, or paint");
        reject([&]{execute(change);},"stale colour edit");
        execute({{"command","undo"},{"mesh",false}});
        const auto undone=execute({{"command","config"}}).at("config");
        for(const auto* key:{"filament_colour","filament_multi_colour","filament_colour_type"})
            require(undone.at(key)==before.at(key),"Undo did not restore colour metadata");
        const auto undo_move=execute({{"command","undo"},{"mesh",false}}).at("document");
        require(undo_move.at("objects")==original.at("objects"),"Mixed transform Undo was lost");
        execute({{"command","redo"},{"mesh",false}});
        const auto redo_colour=execute({{"command","redo"},{"mesh",false}}).at("document");
        require(redo_colour.at("objects")==moved.at("objects"),"Mixed transform Redo was lost");
        const auto redone=execute({{"command","config"}}).at("config");
        for(const auto* key:{"filament_colour","filament_multi_colour","filament_colour_type"})
            require(redone.at(key)==after.at(key),"Redo did not restore the selected colour");
        // AMS explicitly changes slot 1; slot 2's genuine multicolour and paint remain intact.
        auto ams=selected; ams["overrides"]["filament_colour"]=encoded({"#224466","#000000"});
        auto request=json{{"command","profiles"},{"selection",ams},{"preserve_routing_scope",true},
            {"apply_filament_colors",true},{"expected_revision",redo_colour.at("revision")},
            {"sync_filament_color_indices",{1}},{"mesh",false}};
        const auto synced=execute(request).at("document");
        const auto after_sync=execute({{"command","config"}}).at("config");
        require(decode(after_sync,"filament_colour")==std::vector<std::string>({"#224466","#000000"}),"AMS primary colours differ");
        require(decode(after_sync,"filament_multi_colour")==std::vector<std::string>({"#224466","#000000 #888888"}),"AMS changed unrelated multicolour or left a stale singleton");
        require(decode(after_sync,"filament_colour_type")==std::vector<std::string>({"1","0"}),"AMS changed unrelated colour type");
        require(synced.at("objects")==redo_colour.at("objects") && synced.at("colour_paint_token")==redo_colour.at("colour_paint_token"),"AMS changed geometry or paint");
        reject([&]{execute(request);},"stale AMS colour edit");
        execute({{"command","undo"},{"mesh",false}});
        const auto undone_sync=execute({{"command","config"}}).at("config");
        for(const auto* key:{"filament_colour","filament_multi_colour","filament_colour_type"})
            require(undone_sync.at(key)==redone.at(key),"AMS Undo did not restore metadata");
        auto second=selected; second["overrides"]["filament_colour"]=encoded({"#123456","#555555"});
        const auto rev=execute({{"command","snapshot"},{"mesh",false}}).at("document").at("revision");
        auto multi_request=json{{"command","profiles"},{"selection",second},{"preserve_routing_scope",true},
            {"apply_filament_colors",true},{"expected_revision",rev},{"sync_filament_color_indices",{2}},{"mesh",false}};
        auto invalid=multi_request; invalid["sync_filament_color_indices"]=json::array({1,1});
        reject([&]{execute(invalid);},"duplicate AMS colour slot");
        invalid=multi_request; invalid["sync_filament_color_indices"]=json::array({1});
        reject([&]{execute(invalid);},"unselected AMS colour mutation");
        execute(multi_request);
        const auto after_multi=execute({{"command","config"}}).at("config");
        require(decode(after_multi,"filament_multi_colour")==std::vector<std::string>({"#123456","#000000 #888888"}),
                "AMS single swatch destroyed a selected genuine multicolour representation");
        execute({{"command","undo"},{"mesh",false}});
        passed("reviewed AMS colours preserve other slots, undo and stale revision guards");
        passed("single project colour updates desktop metadata in one undo while preserving other multicolour and paint");
    }
    {
        Studio::Engine engine(resources.string(),(output/"filament-remove-work").string());
        auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
        const auto opened=execute({{"command","open"},{"path",painted.string()},{"mesh",false}}).at("document");
        const auto& volumes=opened["objects"][0]["volumes"];
        require(volumes[2]["extruder"]==2&&volumes[3]["extruder"]==2&&volumes[3]["material_painted"]==true,"Painted fixture lost its second filament");
        const auto before_config=json::parse(execute({{"command","config"}})["config"].dump());
        reject([&]{execute({{"command","profiles"},{"selection",one},{"preserve_routing_scope",true},{"removed_filament",3}});},"removing a filament the project lacks");
        reject([&]{execute({{"command","profiles"},{"selection",two},{"preserve_routing_scope",true},{"removed_filament",2}});},"removing without dropping one filament");
        // As the app sends it: the active plate's routing follows the new count.
        const auto removed=execute({{"command","profiles"},{"selection",one},{"preserve_routing_scope",true},{"apply_active_routing",true},
                                    {"removed_filament",2},{"mesh",false}}).at("document");
        for(const auto& volume:removed["objects"][0]["volumes"])
            if(volume["type"]==0)require(volume["extruder"]==1,"A part on the removed filament did not move to filament 1");
        require(removed["objects"][0]["volumes"][3]["material_painted"]==false,"Paint on the removed filament was not cleared to its part's filament");
        const auto config=execute({{"command","config"}})["config"];
        require(config["filament_colour"].get<std::string>().find(';')==std::string::npos,"The project still has two filaments");
        require(removed["can_undo"]==true,"Filament removal is not undoable");
        const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
        require(undone["objects"]==opened["objects"],"One undo did not restore parts and paint");
        require(execute({{"command","config"}})["config"]["filament_colour"]==before_config["filament_colour"],"Undo did not restore the removed filament");
        const auto redone=execute({{"command","redo"},{"mesh",false}}).at("document");
        require(redone["objects"]==removed["objects"],"Redo of a filament removal changed the result");
        passed("removing the last filament moves its parts and paint to filament 1 in one undo step, as desktop does");
        // Desktop's Merge with: the removed filament's paint goes to the chosen one instead of clearing.
        execute({{"command","undo"},{"mesh",false}});
        reject([&]{execute({{"command","profiles"},{"selection",one},{"preserve_routing_scope",true},{"removed_filament",2},{"replace_filament",2}});},
               "merging a filament into itself");
        reject([&]{execute({{"command","profiles"},{"selection",two},{"preserve_routing_scope",true},{"replace_filament",1}});},"a merge target without a removal");
        const auto merged=execute({{"command","profiles"},{"selection",one},{"preserve_routing_scope",true},{"apply_active_routing",true},
                                   {"removed_filament",2},{"replace_filament",1},{"mesh",false}}).at("document");
        for(const auto& volume:merged["objects"][0]["volumes"])
            if(volume["type"]==0)require(volume["extruder"]==1,"A part on the merged filament did not move to the target");
        require(merged["objects"][0]["volumes"][3]["material_painted"]==true,"Merge with keeps the paint, now in the target filament");
        execute({{"command","undo"},{"mesh",false}});
        passed("Merge with: a removed filament's parts and paint go to the chosen filament, one undo step");
    }
    for(const bool fewer:{false,true}){
        Studio::Engine engine(resources.string(),(output/(fewer?"append-3mf-one-work":"append-3mf-two-work")).string());
        auto execute=[&](json request){return json::parse(engine.execute(request.dump()));};
        execute({{"command","profiles"},{"selection",fewer?one:two},{"mesh",false}});
        const auto base=execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}).at("document");
        const auto config_before=execute({{"command","config"}})["config"];
        const auto response=execute({{"command","append"},{"path",painted.string()},{"mesh",false}});
        const auto& added=response.at("document");
        require(added["objects"].size()==base["objects"].size()+1,"3MF append did not add the file's object");
        require(added["objects"][0]==base["objects"][0],"3MF append changed the existing object");
        require(added["source"]==base["source"]&&added["project_loaded"]==base["project_loaded"],"3MF append replaced the project");
        require(execute({{"command","config"}})["config"]==config_before,"3MF append loaded the file's settings");
        require(added["plates"].size()==1&&added["plates"][0]["objects_and_instances"].size()==2,"3MF append did not land on the active plate");
        const auto& object=added["objects"].back();
        const double cx=(object["bounds"]["min"][0].get<double>()+object["bounds"]["max"][0].get<double>())/2;
        const double cy=(object["bounds"]["min"][1].get<double>()+object["bounds"]["max"][1].get<double>())/2;
        require(std::abs(cx-128)<0.01&&std::abs(cy-128)<0.01&&std::abs(object["bounds"]["min"][2].get<double>())<0.001,
                "3MF models were not centred on the plate as one group");
        const auto& remap=response.at("import");
        if(fewer){
            require(remap.contains("filament_remap")&&remap["filament_remap"]["used"]==2&&remap["filament_remap"]["available"]==1,"Missing filaments were not reported");
            for(const auto& volume:object["volumes"])require(volume["extruder"]==1,"A part on a missing filament did not move to filament 1");
            require(object["volumes"][3]["material_painted"]==false,"Paint on a missing filament was kept");
        }else{
            require(!remap.contains("filament_remap"),"A remap was reported although every filament exists");
            require(object["volumes"][2]["extruder"]==2&&object["volumes"][3]["material_painted"]==true,"3MF append lost part filaments or paint");
        }
        const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document");
        require(undone["objects"]==base["objects"]&&undone["plates"]==base["plates"],"One undo did not remove the appended 3MF models");
    }
    passed("a 3MF's models append to the open project as one group and one undo step, keeping the project's settings");
}

// Claude review regressions: real core state, including empty documents and
// a deterministic publication collision; no mocks or printer connections.
void verify_filament_slot_retention(const document_fs::path& resources,const document_fs::path& output,
                                    const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(),(output/"filament-slot-retention-work").string());
    auto run=[&](json request){engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    json three={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},
                {"filaments",{"Generic PLA","Generic PLA","Generic PLA"}}};
    run({{"command","profiles"},{"selection",three},{"mesh",false}});
    run({{"command","settings"},{"values",{{"nozzle_temperature","210,222,233"},{"filament_density","1.11,1.22,1.33"}}},{"mesh",false}});
    const auto before=run({{"command","config"}}).at("config");
    json two=three;two["filaments"]={"Generic PLA","Generic PLA"};
    run({{"command","profiles"},{"selection",two},{"preserve_routing_scope",true},{"removed_filament",1},{"mesh",false}});
    const auto after=run({{"command","config"}}).at("config");
    require(after.at("nozzle_temperature")=="222,233"&&after.at("filament_density")=="1.22,1.33",
            "Removing slot1 gave the surviving identical presets their neighbour's edits: "+after.at("nozzle_temperature").dump());
    run({{"command","undo"},{"mesh",false}});
    require(run({{"command","config"}}).at("config")==before,"Undo did not restore all three filament settings exactly");
    run({{"command","redo"},{"mesh",false}});
    require(run({{"command","config"}}).at("config")==after,"Redo did not retain the two shifted material edits");
    passed("filament removal maps old slots2/3 edits to new slots1/2, including identical presets and undo/redo");
}

void verify_empty_plate_history(const document_fs::path& resources,const document_fs::path& output,
                               const json& selection,Studio::ProfileCatalog& catalog,
                               const std::function<void(const std::string&)>& passed) {
    Studio::DocumentSession document;document.configure_paths(resources.string(),(output/"empty-plate-history-work").string());
    const auto profile=catalog.compose(selection);document.apply_config(profile.config,profile.metadata.dump());
    auto snapshot=[&](){return json::parse(document.snapshot_json());};
    document.plate_add();document.plate_rename(0,"First");document.plate_rename(1,"Second");document.plate_select(0);
    const auto before_add=snapshot();
    document.plate_add();require(document.active_plate()==2,"Third plate was not selected");
    require(document.undo()&&document.active_plate()==0,"Undo Add plate did not restore the previously active first plate");
    require(snapshot().at("plates")==before_add.at("plates"),"Undo Add plate changed earlier plate metadata");
    const auto before_noop=snapshot();
    document.begin_edit_group();require(!document.end_edit_group(false),"No-op rollback reported a commit");
    require(snapshot()==before_noop,"No-op rollback changed revision, selection or redo history");
    require(document.redo()&&document.active_plate()==2,"Redo did not restore the added active plate after a no-op rollback");
    document.plate_select(0);
    const auto before_group=snapshot();
    document.begin_edit_group();document.plate_add();document.end_edit_group(false);
    require(document.active_plate()==0&&snapshot().at("plates")==before_group.at("plates"),
            "A changed group rollback did not restore active plate and plate records");
    document.plate_move(0,1);
    auto moved=snapshot();
    require(moved.at("objects").empty()&&moved.at("plates")[1].at("name")=="First"&&document.active_plate()==1,
            "Empty plate reorder failed or lost its name/active identity");
    document.plate_delete(1);
    auto removed=snapshot();
    require(removed.at("objects").empty()&&removed.at("plates").size()==2&&document.active_plate()==0,
            "Deleting an empty plate failed or selected the wrong survivor");
    document.set_config_json(json{{"printable_area","0x0,300x0,300x300,0x300"}}.dump());
    require(snapshot().at("plate_view").at("grid").at("width")==300.0&&snapshot().at("objects").empty(),
            "Changing bed size in an empty multi-plate project failed");
    document.plate_delete(1);
    const auto final=snapshot();
    reject([&]{document.plate_delete(0);},"deleting the last empty plate");
    require(snapshot()==final,"Rejected last-plate delete changed document/history");
    passed("empty plates reorder/delete/resize; undo, redo and rollback restore active plate; no-op rollback preserves revision");
}

void verify_project_staging_cleanup(const document_fs::path& resources,const document_fs::path& output,
                                    const Slic3r::DynamicPrintConfig& config,const json& metadata,
                                    const std::function<void(const std::string&)>& passed) {
    const auto folder=output/"project-publish-collision";document_fs::create_directories(folder);
    Studio::DocumentSession document;document.configure_paths(resources.string(),(output/"project-publish-collision-work").string());
    document.apply_config(config,metadata.dump());document.import_file((output/"cube.obj").string());
    const auto before=json::parse(document.snapshot_json());
    const auto destination=folder/"protected.3mf";
    // exists() follows symlinks, so a dangling link passes the initial check.
    // Exclusive publication must still refuse it after the exporter wrote the
    // partial archive, exercising failure cleanup without a timing race.
    document_fs::create_symlink("missing-target",destination);
    require(!document_fs::exists(destination)&&document_fs::is_symlink(destination),"Collision fixture is not a dangling link");
    reject([&]{document.save_project(destination.string(),false);},"publishing over a destination symlink");
    require(document_fs::is_symlink(destination)&&document_fs::read_symlink(destination)==document_fs::path("missing-target"),
            "Project publication replaced the existing destination");
    require(json::parse(document.snapshot_json())==before,"Failed save changed dirty state, revision or history");
    for(const auto& entry:document_fs::directory_iterator(folder))
        require(entry.path()==destination,"Failed project save left a partial archive: "+entry.path().filename().string());
    const auto saved=folder/"completed.3mf";
    require(json::parse(document.save_project(saved.string(),false)).at("success")==true&&document_fs::is_regular_file(saved),
            "A valid recovery export failed after the publication collision");
    for(const auto& entry:document_fs::directory_iterator(folder))
        require(entry.path()==destination||entry.path()==saved,"Successful save left a partial archive");
    passed("project publish preserves a late destination collision, removes its partial archive and leaves document state unchanged");
}

// Multi-plate model ported from PartPlateList: grid, plate commands, active
// plate imports, per-plate settings in Bambu plate metadata, plate slicing
// and plate-numbered packages, through the real JSON command boundary.
void verify_plates(const document_fs::path& resources,const document_fs::path& output,const json& selection,
                   const std::function<void(const std::string&)>& passed,bool slice) {
    Studio::Engine engine(resources.string(),(output/"plates-work").string());
    auto execute=[&](json request){engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    auto document=[&](){return execute({{"command","snapshot"},{"mesh",false}}).at("document");};
    auto rejects=[&](json request,const std::string& name){
        request["mesh"]=false;
        const auto prior=document();
        bool failed=false;
        try{const auto result=execute(request);failed=result.value("success",true)==false;}catch(const std::exception&){failed=true;}
        require(failed,"Expected plate rejection: "+name);
        require(document()==prior,"Rejected plate command changed the document: "+name);
    };
    auto near=[](const json& a,double b){return std::abs(a.get<double>()-b)<1e-6;};
    require(execute({{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Plate fixture profile failed");
    const auto cube=output/"cube.obj";
    const auto first=execute({{"command","open"},{"path",cube.string()},{"mesh",false}}).at("document");
    auto view=first.at("plate_view");
    require(view["count"]==1&&view["active"]==0&&view["plates"].size()==1&&view["plates"][0]["display_name"]=="Plate 1","Single-plate document has an unexpected plate view");
    require(view["grid"]["width"]==256.0&&view["grid"]["depth"]==256.0&&near(view["grid"]["stride_x"],256*1.2)&&near(view["grid"]["stride_y"],256*1.2),
            "X1C plate grid differs from PartPlateList sizing");
    const double stride=256*1.2;

    const auto added=execute({{"command","plate_add"},{"mesh",false}});
    require(added["plate"]["plate"]==1,"plate_add did not return plate index 1");
    view=added["document"]["plate_view"];
    require(view["count"]==2&&view["active"]==1&&view["grid"]["cols"]==2&&view["plates"][1]["instances"].empty(),"Second plate missing, occupied or not active");
    require(near(view["plates"][1]["origin_mm"][0],stride)&&near(view["plates"][1]["origin_mm"][1],0),"Plate 2 origin differs from the desktop grid");
    require(added["document"]["dirty"]==true&&added["document"]["can_undo"]==true,"plate_add is not an undoable edit");
    const auto appended=execute({{"command","append"},{"path",cube.string()},{"mesh",false}}).at("document");
    require(appended["objects"].size()==2,"Append to plate 2 failed");
    require(near(appended["objects"][1]["instances"][0]["offset_mm"][0],stride+128)&&near(appended["objects"][1]["instances"][0]["offset_mm"][1],128),
            "Appended object is not centred on the active plate");
    require(appended["plate_view"]["plates"][1]["instances"].size()==1&&appended["plate_view"]["plates"][0]["instances"].size()==1,"Appended object is not a member of plate 2");
    const auto shape=execute({{"command","add_primitive"},{"kind","cylinder"},{"size_mm",12},{"mesh",false}}).at("document");
    {
        const auto at=shape["objects"][2]["instances"][0]["offset_mm"];
        const double dx=at[0].get<double>()-(stride+128),dy=at[1].get<double>()-128;
        require(shape["plate_view"]["plates"][1]["instances"].size()==2&&std::abs(dx)<128&&std::abs(dy)<128,
                "Primitive did not land on the active plate");
        require(std::hypot(dx,dy)>=11,"A new shape must not land on the cube already at the plate's centre");
    }
    passed("plates: add plate, desktop grid origins and active-plate imports/primitives");

    execute({{"command","plate_rename"},{"plate",1},{"name",std::string("Second\x01 plate")},{"mesh",false}});
    require(document()["plate_view"]["plates"][1]["name"]=="Second plate","Plate rename did not strip control characters");
    rejects({{"command","plate_rename"},{"plate",1},{"name","a/b"}},"illegal plate name");
    rejects({{"command","plate_rename"},{"plate",5},{"name","x"}},"missing plate");
    rejects({{"command","plate_delete"},{"plate",-1}},"negative plate");
    rejects({{"command","plate_select"},{"plate",2}},"select missing plate");
    execute({{"command","plate_lock"},{"plate",0},{"locked",true},{"mesh",false}});
    const auto before_select=document();
    const auto selected=execute({{"command","plate_select"},{"plate",0},{"mesh",false}}).at("document");
    require(selected["plate_view"]["active"]==0&&selected["revision"]==before_select["revision"]&&selected["can_undo"]==before_select["can_undo"]&&
            selected["plates"]==before_select["plates"],"plate_select changed revision, history or plates");
    rejects({{"command","append"},{"path",cube.string()}},"append onto a locked active plate");
    rejects({{"command","add_primitive"},{"kind","cube"}},"primitive onto a locked active plate");
    rejects({{"command","arrange"},{"scope","plate"}},"arrange a locked plate");
    execute({{"command","plate_select"},{"plate",1},{"mesh",false}});
    passed("plates: rename validation, lock gates import/arrange, selection is context only");
    {
        // Desktop's Move Plate: plate 2 goes first, its objects with it.
        const auto moved_plate=execute({{"command","plate_move"},{"plate",1},{"to",0},{"mesh",false}}).at("document");
        const auto& mv=moved_plate["plate_view"]["plates"];
        require(mv[0]["name"]=="Second plate"&&mv[0]["instances"].size()==2&&mv[1]["instances"].size()==1&&moved_plate["plate_view"]["active"]==0,
                "Move plate puts plate 2 first with its objects: "+mv.dump().substr(0,300));
        require(near(moved_plate["objects"][1]["instances"][0]["offset_mm"][0],128),"Its objects travel with it to the first slot");
        execute({{"command","undo"},{"mesh",false}});
        require(document()["plate_view"]["plates"][1]["name"]=="Second plate","One undo puts the plates back");
        rejects({{"command","plate_move"},{"plate",1},{"to",4}},"a missing destination");
        passed("plates: Move Plate reorders plates with their objects, one undo step");
    }

    const json other_layers=json::array({json{{"begin",5},{"end",9},{"order",{2,1}}},json{{"begin",2},{"end","end"},{"order",{1,2}}}});
    const auto configured=execute({{"command","plate_settings"},{"plate",1},{"mesh",false},{"settings",{{"curr_bed_type","Engineering Plate"},
        {"print_sequence","by object"},{"spiral_mode",false},{"first_layer_print_sequence",{2,1}},{"other_layers_print_sequence",other_layers}}}});
    require(configured["plate_settings"]["changed"]==true,"Plate settings did not change the plate");
    const auto plate2=configured["document"]["plate_view"]["plates"][1];
    require(plate2["has_overrides"]==true&&plate2["settings"]["curr_bed_type"]=="Engineering Plate"&&plate2["settings"]["print_sequence"]=="by object"&&
            plate2["settings"]["spiral_mode"]==false&&plate2["settings"]["first_layer_print_sequence"]==json::array({2,1}),"Plate settings view differs from the request");
    require(plate2["settings"]["other_layers_print_sequence"]==json::array({json{{"begin",2},{"end",2147483646},{"order",{1,2}}},json{{"begin",5},{"end",9},{"order",{2,1}}}}),
            "Other-layer sequence rows were not sorted/encoded like the desktop dialog");
    require(plate2["effective"]["curr_bed_type"]=="Engineering Plate"&&configured["document"]["plate_view"]["plates"][0]["effective"]["curr_bed_type"]=="Textured PEI Plate"&&
            configured["document"]["plate_view"]["plates"][0]["has_overrides"]==false,"Effective plate type does not resolve Same as Global");
    rejects({{"command","plate_settings"},{"plate",1},{"settings",{{"curr_bed_type","Default Plate"}}}},"Default Plate override");
    rejects({{"command","plate_settings"},{"plate",1},{"settings",{{"first_layer_print_sequence",{1,1}}}}},"duplicate first-layer order");
    rejects({{"command","plate_settings"},{"plate",1},{"settings",{{"other_layers_print_sequence",json::array({json{{"begin",1},{"end",4},{"order",{1,2}}}})}}}},"layer range below 2");
    rejects({{"command","plate_settings"},{"plate",1},{"settings",{{"print_sequence","by default"}}}},"ByDefault written explicitly");
    rejects({{"command","plate_settings"},{"plate",1},{"settings",{{"bed",1}}}},"unknown plate key");
    passed("plates: per-plate bed type, sequence, spiral and filament orders validate like the desktop dialog");

    const auto saved_path=output/"plates-roundtrip.3mf";
    require(execute({{"command","save"},{"path",saved_path.string()},{"mesh",false}})["save"]["semantic_roundtrip_verified"]==true,"Multi-plate project failed verified save");
    {
        InspectPackage package(saved_path);
        const auto settings_xml=package.read("Metadata/model_settings.config");
        for(const std::string needle:{"key=\"bed_type\" value=\"Engineering Plate\"","key=\"print_sequence\" value=\"by object\"",
                                      "key=\"first_layer_print_sequence\" value=\"2 1\"","key=\"other_layers_print_sequence\" value=\"2 2147483646 1 2 5 9 2 1\"",
                                      "key=\"other_layers_print_sequence_nums\" value=\"2\"","key=\"plater_name\" value=\"Second plate\"",
                                      "key=\"plater_id\" value=\"2\"","key=\"locked\" value=\"true\""})
            require(settings_xml.find(needle)!=std::string::npos,"Bambu plate metadata missing: "+needle);
        require(settings_xml.find("key=\"spiral_mode\" value=\"false\"")!=std::string::npos||settings_xml.find("key=\"spiral_mode\" value=\"0\"")!=std::string::npos,
                "spiral_mode plate metadata missing");
    }
    {
        Studio::Engine reopen(resources.string(),(output/"plates-reopen-work").string());
        const auto reopened=json::parse(reopen.execute(json{{"command","open"},{"path",saved_path.string()},{"mesh",false}}.dump())).at("document");
        const auto current=document();
        require(reopened["plates"]==current["plates"],"Plate records changed across save/reopen");
        for(std::size_t plate=0;plate<2;++plate){
            const auto& a=reopened["plate_view"]["plates"][plate];const auto& b=current["plate_view"]["plates"][plate];
            require(a["settings"]==b["settings"]&&a["name"]==b["name"]&&a["locked"]==b["locked"]&&a["instances"].size()==b["instances"].size()&&
                    a["origin_mm"]==b["origin_mm"],"Plate view changed across save/reopen");
        }
        for(std::size_t object=0;object<3;++object)for(int axis=0;axis<3;++axis)
            require(near(reopened["objects"][object]["instances"][0]["offset_mm"][axis],current["objects"][object]["instances"][0]["offset_mm"][axis].get<double>()),
                    "World placement on plate 2 changed across save/reopen");
    }
    passed("plates: Bambu model_settings plate metadata (names, locks, settings, membership) round-trips through save/reopen");

    {
        const auto doc=document();
        const auto oid=doc["objects"][1]["id"],iid=doc["objects"][1]["instances"][0]["id"];
        const auto moved=execute({{"command","move_to_plate"},{"object_id",oid},{"instance_id",iid},{"plate",0},{"mesh",false}});
        require(moved["move"]["moved"]==true&&near(moved["document"]["objects"][1]["instances"][0]["offset_mm"][0],128)&&
                moved["document"]["plate_view"]["plates"][0]["instances"].size()==2,"move_to_plate did not keep the plate-local position");
        auto offset=moved["document"]["objects"][1]["instances"][0]["offset_mm"];offset[0]=offset[0].get<double>()+stride;
        const auto dragged=execute({{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",offset},
            {"rotation_degrees",moved["document"]["objects"][1]["instances"][0]["rotation_degrees"]},{"scale",moved["document"]["objects"][1]["instances"][0]["scale"]},{"mesh",false}}).at("document");
        require(dragged["plate_view"]["plates"][1]["instances"].size()==2&&dragged["plate_view"]["plates"][0]["instances"].size()==1,
                "Dragging onto plate 2's bed did not reassign the plate");
    }
    passed("plates: move to plate keeps plate-local placement; dropping onto another bed reassigns membership");

    {
        const auto arranged=execute({{"command","arrange"},{"scope","plate"},{"plate",1},{"mesh",false}});
        require(arranged["arrange"]["arranged"]==2,"Plate arrange did not arrange plate 2's objects");
        for(const auto& object:arranged["document"]["objects"])for(const auto& instance:object["instances"])
            if(instance["offset_mm"][0].get<double>()>256) require(instance["bounds"]["min"][0].get<double>()>=stride-1e-6&&instance["bounds"]["max"][0].get<double>()<=stride+256+1e-6,
                "Plate arrange left an object outside plate 2");
        rejects({{"command","arrange"},{"scope","all"}},"arrange all with every plate locked or self-sequenced");
        execute({{"command","plate_lock"},{"plate",0},{"locked",false},{"mesh",false}});
        const auto all=execute({{"command","arrange"},{"scope","all"},{"mesh",false}});
        require(all["arrange"]["skipped_plates"]==json::array({2})&&all["arrange"]["plates"]==2,"Arrange all did not skip the by-object plate");
    }
    passed("plates: plate-scope arrange stays on its bed; arrange all skips locked and own-sequence plates");

    if(slice) {
        // PLA has eng_plate_temp 0: Print::validate refuses plate 2's own bed
        // type with the desktop's plate-numbered error, before any output.
        const auto refused=execute({{"command","slice"},{"plate",1},{"output_directory",(output/"plate2-refused").string()},{"workers",2},{"mesh",false}});
        require(refused["success"]==false&&refused["error"].get<std::string>().find("Plate 2: Engineering Plate does not support filament 1")!=std::string::npos,
                "Plate 2's bed type did not reach slice validation: "+refused.value("error",std::string()));
        execute({{"command","plate_settings"},{"plate",1},{"settings",{{"curr_bed_type","High Temp Plate"}}},{"mesh",false}});
        const auto doc=document();
        const auto sliced=execute({{"command","slice"},{"plate",1},{"output_directory",(output/"plate2-slice").string()},{"workers",2},{"mesh",false}});
        require(sliced["success"]==true,"Plate 2 slice failed: "+sliced.value("error",std::string()));
        require(sliced["plate"]==1&&sliced["report"]["plate"]["number"]==2,"Slice did not report plate 2");
        std::ifstream config_file(output/"plate2-slice/effective-config.json");const auto effective=json::parse(config_file);
        require(effective["curr_bed_type"]=="High Temp Plate"&&effective["print_sequence"]=="by object"&&effective["first_layer_print_sequence"]=="2,1",
                "Plate overrides did not reach the plate's Print");
        std::ifstream preview_file(sliced["preview_path"].get<std::string>());const auto preview=json::parse(preview_file);
        std::size_t extrusions=0;
        for(const auto& row:preview["segments"])if(row[9]==10){++extrusions;
            require(row[0].get<double>()>=-1&&row[0].get<double>()<=257&&row[3].get<double>()>=-1&&row[3].get<double>()<=257,"Plate 2 toolpaths are not in plate-local coordinates");
            // Desktop's Speed, Fan Speed, Temperature, Flow, Layer Time and AUX Fan Speed schemes.
            require(row.size()==20&&row[12].get<double>()>0&&row[13].get<double>()>=0&&row[13].get<double>()<=100&&
                    row[14].get<double>()>150&&row[15].get<double>()>0&&row[16].get<double>()>=0&&row[17].get<double>()>=0&&row[17].get<double>()<=100&&
                    row[18].get<double>()>=1,
                    "Preview rows lack speed, fan, temperature, flow, layer time, AUX fan or G-code line: "+row.dump());}
        require(preview["segment_schema"].size()==20&&preview["segment_schema"][15]=="flow"&&preview["segment_schema"][17]=="aux_fan"&&
                preview["segment_schema"][18]=="gcode_line","The preview schema names the new columns");
        // Desktop's option markers: retractions and unretractions at least, each on a real layer.
        std::set<int> marker_types;
        for(const auto& marker:preview.at("markers")){
            require(marker.size()==7&&marker[3].get<std::size_t>()<preview["layer_z"].size(),"A marker is x, y, z, layer, type, source move and G-code line: "+marker.dump());
            marker_types.insert(marker[4].get<int>());}
        require(marker_types.count(1)&&marker_types.count(2)&&*marker_types.rbegin()<=7,"Retract and unretract markers are exported: "+json(marker_types).dump());
        require(extrusions>0,"Plate 2 slice has no extrusion");
        passed("plates: slicing plate 2 uses its own instances in plate-local coordinates and its settings");
        const auto packaged=execute({{"command","slice_package"},{"plate",1},{"expected_revision",doc["revision"]},
            {"output_directory",(output/"plate2-package").string()},{"workers",2},{"mesh",false}});
        require(packaged["success"]==true,"Plate 2 package failed: "+packaged.value("error",std::string()));
        verify_slice_phase_times(packaged.at("report"));
        const auto& receipt=packaged["package_receipt"];
        require(receipt["plate_number"]==2&&receipt["gcode_member"]=="Metadata/plate_2.gcode"&&receipt["structurally_verified"]==true,"Plate 2 package receipt is wrong");
        InspectPackage package(packaged["package_path"].get<std::string>());
        for(const auto* part:{"Metadata/plate_2.gcode","Metadata/plate_2.gcode.md5","Metadata/plate_2.png","Metadata/plate_2_small.png","Metadata/plate_2.json"})
            require(package.contains(part),std::string("Plate 2 package is missing ")+part);
        require(!package.contains("Metadata/plate_1.gcode")&&!package.contains("Metadata/plate_1.png"),"Plate 2 package contains plate 1 output");
        const auto slice_info=package.read("Metadata/slice_info.config");
        require(slice_info.find("key=\"index\" value=\"2\"")!=std::string::npos,"slice_info does not identify plate 2");
        const auto model_settings=package.read("Metadata/model_settings.config");
        require(model_settings.find("key=\"plater_id\" value=\"1\"")!=std::string::npos&&model_settings.find("key=\"gcode_file\" value=\"Metadata/plate_2.gcode\"")!=std::string::npos,
                "Package plate records do not match a desktop plate-2 export");
        passed("plates: plate 2 package carries Metadata/plate_2.gcode, slice-info index 2 and plate records 1..2");
        {
            // Desktop opens a sliced 3MF preview-only: here it goes to the G-code viewer, never in as a project.
            const auto sliced_copy=output/"plate2.gcode.3mf";
            document_fs::copy_file(packaged["package_path"].get<std::string>(),sliced_copy);
            const auto before=document();
            bool refused=false;try{execute({{"command","open"},{"path",sliced_copy.string()},{"mesh",false}});}
            catch(const std::exception& e){refused=std::string(e.what()).find("Open G-code")!=std::string::npos;}
            require(refused&&document()["revision"]==before["revision"],"A .gcode.3mf isn't opened as a project");
            const auto viewed=execute({{"command","gcode_preview"},{"path",sliced_copy.string()},{"output_directory",(output/"plate2-gcode-view").string()}}).at("gcode_preview");
            require(viewed.at("plates")==json::array({2})&&viewed.at("plate")==2&&viewed.at("layers").get<std::size_t>()>0&&
                    document_fs::file_size(viewed.at("gcode_path").get<std::string>())==InspectPackage(sliced_copy).read("Metadata/plate_2.gcode").size(),
                    "The sliced 3MF's plate 2 G-code is shown: "+viewed.dump().substr(0,300));
            const auto chosen=execute({{"command","gcode_preview"},{"path",sliced_copy.string()},{"plate",2},{"output_directory",(output/"plate2-gcode-view-2").string()}}).at("gcode_preview");
            require(chosen.at("plate")==2&&chosen.at("layers")==viewed.at("layers"),"Plate 2 can be asked for by number");
            bool missing=false;try{execute({{"command","gcode_preview"},{"path",sliced_copy.string()},{"plate",1},{"output_directory",(output/"plate2-gcode-view-3").string()}});}
            catch(const std::exception& e){missing=std::string(e.what()).find("isn't sliced")!=std::string::npos;}
            require(missing,"A plate the 3MF didn't slice is refused");
            passed("a sliced .gcode.3mf is refused by open and shown by gcode_preview on its sliced plate");
        }
        const auto all=execute({{"command","slice_all"},{"output_directory",(output/"slice-all").string()},{"workers",2},{"mesh",false}});
        require(all["success"]==true&&all["plates"].size()==2&&all["plates"][0]["plate"]==0&&all["plates"][1]["plate"]==1,"Slice all plates failed");
        for(const auto& entry:all["plates"])require(document_fs::file_size(entry["gcode_path"].get<std::string>())>0,"Slice all produced an empty plate");
        passed("plates: slice all slices every non-empty plate into its own directory");
    }

    {
        const auto before_delete=document();
        const auto deleted=execute({{"command","plate_delete"},{"plate",0},{"mesh",false}});
        const auto after=deleted["document"];
        require(after["plate_view"]["count"]==1&&after["plate_view"]["active"]==0&&after["objects"].size()==before_delete["objects"].size()&&
                after["plate_view"]["plates"][0]["instances"].size()==3&&deleted["plate"]["moved_instances"]==1,"Deleting plate 1 lost objects or plates");
        for(const auto& object:after["objects"])require(object["bounds"]["max"][0].get<double>()<=256+1e-6,"Remaining plate's objects did not move with it to the origin");
        execute({{"command","undo"},{"mesh",false}});
        const auto restored=document();
        require(restored["plates"]==before_delete["plates"]&&restored["objects"]==before_delete["objects"],"Undo did not restore the deleted plate");
        rejects({{"command","plate_delete"},{"plate",3}},"delete missing plate");
    }
    passed("plates: delete keeps its objects on the remaining plate, relayouts the grid, and undoes");

    {
        const auto doc=document();
        const auto spiral=execute({{"command","plate_settings"},{"plate",0},{"settings",{{"spiral_mode",true}}},{"mesh",false}});
        require(spiral["plate_settings"]["spiral_adjusted_objects"].get<int>()>=1,"Spiral vase did not adjust plate objects");
        for(const auto& member:spiral["document"]["plate_view"]["plates"][0]["instances"])
            for(const auto& object:spiral["document"]["objects"])if(object["id"]==member["object_id"])
                require(object["config"]["wall_loops"]=="1"&&object["config"]["top_shell_layers"]=="0"&&object["config"]["sparse_infill_density"]=="0%","Spiral object settings differ from the desktop");
        require(spiral["document"]["plate_view"]["plates"][0]["settings"]["spiral_mode"]==true,"Spiral vase not stored on the plate");
        execute({{"command","undo"},{"mesh",false}});
        require(document()["objects"]==doc["objects"],"Undo did not restore spiral object settings");
    }
    passed("plates: enabling spiral vase applies the desktop's object and global changes as one undo step");

    {
        for(int count=2;count<36;++count)execute({{"command","plate_add"},{"mesh",false}});
        const auto full=document();
        require(full["plate_view"]["count"]==36&&full["plate_view"]["grid"]["cols"]==6,"36 plates did not form a 6-column grid");
        rejects({{"command","plate_add"}},"37th plate");
    }
    passed("plates: at most 36 plates in a ceil(sqrt(n))-column grid");
}

// Writes a real Bambu project with explicit plates (membership, configs,
// prime-tower slots, per-plate layer G-code) through the pinned exporter.
void write_plate_project(const document_fs::path& path,Slic3r::DynamicPrintConfig config,Slic3r::Model& model,Slic3r::PlateDataPtrs plates) {
    Slic3r::StoreParams params;const auto name=path.string();params.path=name.c_str();params.model=&model;params.config=&config;
    params.plate_data_list=plates;params.strategy=Slic3r::SaveStrategy::Silence|Slic3r::SaveStrategy::Zip64;
    require(Slic3r::store_bbs_3mf(params),"Cannot write plate fixture project");
}
Slic3r::ModelObject* add_cube_object(Slic3r::Model& model,const std::string& name,double size,const Slic3r::Vec3d& offset,int extruder=1) {
    auto* object=model.add_object();object->name=name;
    auto* volume=object->add_volume(Slic3r::make_cube(size,size,size));volume->name=name;
    object->config.set_key_value("extruder",new Slic3r::ConfigOptionInt(extruder));
    auto* instance=object->add_instance();instance->set_offset(offset);object->invalidate_bounding_box();
    return object;
}

// Print safety around plates: desktop's per-plate build volume, export_gcode's
// own path checks, path-conflict confirmation before a package, prime-tower
// slots and layer G-code that follow their plate, arrange keeping clear of the
// prime tower, material changes on every plate, and bed-size edits.
void verify_plate_safety(const document_fs::path& resources,const document_fs::path& output,const json& selection,
                         Studio::ProfileCatalog& catalog,const std::function<void(const std::string&)>& passed,bool slice) {
    const auto cube=output/"cube.obj";
    auto session=[&](const std::string& name){return std::make_unique<Studio::Engine>(resources.string(),(output/name).string());};
    auto run=[](Studio::Engine& engine,json request){engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    auto extrusion_x=[](const std::string& preview_path){
        std::ifstream file(preview_path);const auto preview=json::parse(file);
        double low=1e9,high=-1e9;
        for(const auto& row:preview["segments"])if(row[9]==10){low=std::min({low,row[0].get<double>(),row[3].get<double>()});high=std::max({high,row[0].get<double>(),row[3].get<double>()});}
        return std::make_pair(low,high);
    };
    const auto profile=catalog.compose(selection);
    {
        // Prepare-only metadata: per-plate overrides/origins, visibility and
        // read-only stability. No slicing, copied model or actuation required.
        Slic3r::Model model;
        auto* first=add_cube_object(model,"Two-colour part",20,Slic3r::Vec3d(60,60,0),1);
        auto* coloured=first->add_volume(Slic3r::make_cube(8,8,20));
        coloured->config.set_key_value("extruder",new Slic3r::ConfigOptionInt(2));
        coloured->set_offset(Slic3r::Vec3d(20,0,0)); first->invalidate_bounding_box();
        add_cube_object(model,"Second plate one",30,Slic3r::Vec3d(367.2,60,0),1);
        add_cube_object(model,"Second plate two",15,Slic3r::Vec3d(417.2,60,0),2);
        auto config=profile.config;
        config.set_key_value("enable_prime_tower",new Slic3r::ConfigOptionBool(true));
        config.set_key_value("prime_tower_rib_wall",new Slic3r::ConfigOptionBool(false));
        config.set_key_value("prime_tower_width",new Slic3r::ConfigOptionFloat(35));
        config.set_key_value("prime_tower_brim_width",new Slic3r::ConfigOptionFloat(3));
        config.set_key_value("wipe_tower_rotation_angle",new Slic3r::ConfigOptionFloat(30));
        config.set_key_value("wipe_tower_x",new Slic3r::ConfigOptionFloats({100,140,180}));
        config.set_key_value("wipe_tower_y",new Slic3r::ConfigOptionFloats({180,190,200}));
        config.set_key_value("print_sequence",new Slic3r::ConfigOptionEnum<Slic3r::PrintSequence>(Slic3r::PrintSequence::ByLayer));
        config.set_key_value("spiral_mode",new Slic3r::ConfigOptionBool(false));
        config.set_key_value("timelapse_type",new Slic3r::ConfigOptionEnum<Slic3r::TimelapseType>(Slic3r::tlTraditional));
        config.set_key_value("enable_wrapping_detection",new Slic3r::ConfigOptionBool(false));
        std::vector<std::unique_ptr<Slic3r::PlateData>> owned;Slic3r::PlateDataPtrs plates;
        for(int i=0;i<3;++i){owned.push_back(std::make_unique<Slic3r::PlateData>());owned.back()->plate_index=i;plates.push_back(owned.back().get());}
        plates[0]->objects_and_instances={{0,0}}; plates[1]->objects_and_instances={{1,0},{2,0}};
        const auto project=output/"prepare-tower.3mf";
        write_plate_project(project,config,model,plates);
        auto engine=session("prepare-tower-work");
        auto doc=run(*engine,{{"command","open"},{"path",project.string()},{"mesh",false}}).at("document");
        const auto before_config=run(*engine,{{"command","config"}}).at("config");
        const auto towers=doc.at("prepare_prime_towers");
        require(towers.size()==3&&towers[0]["visible"]==true&&towers[1]["visible"]==true&&towers[2]["state"]=="empty",
                "Prepare tower visibility did not follow plate membership: "+towers.dump());
        require(towers[0]["filaments"]==json::array({1,2})&&towers[0]["size_mm"][0]==35&&towers[1]["size_mm"][0]==35,
                "Prepare tower lost part materials or configured width");
        require(towers[0]["position_mm"]==json::array({100,180,0})&&towers[1]["position_mm"]==json::array({140,190,0}),
                "Prepare tower position is not the saved plate-local corner");
        for(int i=0;i<3;++i)require(towers[i]["plate_origin_mm"]==doc["plate_view"]["plates"][i]["origin_mm"],"Prepare tower world origin differs from its plate");
        require(towers[0]["rotation_degrees"]==30&&towers[0]["brim_width_mm"]==3&&towers[0]["clearance_growth_mm"]==6,
                "Prepare tower lost rotation or brim/clearance distinction");
        for(int read=0;read<3;++read)require(run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document")==doc,"Reading tower metadata changed the document/cache output");
        require(run(*engine,{{"command","config"}}).at("config")==before_config,"Prepare tower estimate authored settings");
        const auto moved_tower=run(*engine,{{"command","prime_tower_transform"},{"plate",1},{"position_mm",{150.,170.}},
            {"rotation_degrees",30.},{"mesh",false}}).at("document");
        require(moved_tower["prepare_prime_towers"][1]["position_mm"]==json::array({150.,170.,0.})&&
                moved_tower["prepare_prime_towers"][0]==towers[0],"Prime tower move changed another plate or ignored its local position");
        // Like desktop (wipe_tower_pullback_then_avoid), a tower dropped past the
        // edge is pulled back to the nearest allowed position, not refused.
        const auto pulled=run(*engine,{{"command","prime_tower_transform"},{"plate",1},{"position_mm",{-20.,170.}},
            {"rotation_degrees",90.},{"mesh",false}}).at("document");
        {
            const auto& tower=pulled["prepare_prime_towers"][1];
            require(tower["rotation_degrees"]==90,"The pulled-back tower lost its rotation: "+tower.dump());
            // Every corner of the footprint, with its clearance, is back on the plate.
            for(const auto& polygon:tower.at("checked_clearance_polygons_mm"))for(const auto& point:polygon)
                require(point[0].get<double>()>=-1e-6&&point[1].get<double>()>=-1e-6,"An off-bed tower drop was not pulled back onto the plate: "+tower.dump());
            require(tower["position_mm"][0].get<double>()>-20.,"The off-bed position was kept: "+tower.dump());
        }
        run(*engine,{{"command","undo"},{"mesh",false}});
        require(run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document")["prepare_prime_towers"]==moved_tower["prepare_prime_towers"],
                "Undo did not return the tower to where it was before the pulled-back drop");
        run(*engine,{{"command","undo"},{"mesh",false}});
        require(run(*engine,{{"command","config"}}).at("config")==before_config,"Undo did not restore all tower settings");
        run(*engine,{{"command","plate_lock"},{"plate",1},{"locked",true},{"mesh",false}});
        reject([&]{run(*engine,{{"command","prime_tower_transform"},{"plate",0},{"position_mm",{100.,180.}},
            {"rotation_degrees",45.},{"mesh",false}});},"global tower rotation with a locked sibling plate");
        run(*engine,{{"command","undo"},{"mesh",false}});
        passed("Prime tower authoring: plate-local move, off-bed drop pulled back like desktop, locked global rotation and one-step Undo");
        auto changed=run(*engine,{{"command","plate_settings"},{"plate",1},{"settings",{{"print_sequence","by object"}}},{"mesh",false}}).at("document");
        require(changed["prepare_prime_towers"][1]["state"]=="by_object"&&changed["prepare_prime_towers"][0]["visible"]==true,"By-object tower suppression leaked between plates");
        run(*engine,{{"command","undo"},{"mesh",false}});
        changed=run(*engine,{{"command","plate_settings"},{"plate",0},{"settings",{{"print_sequence","by object"}}},{"mesh",false}}).at("document");
        require(changed["prepare_prime_towers"][0]["visible"]==true,"One multicolour instance lost its by-object tower");
        run(*engine,{{"command","undo"},{"mesh",false}});
        changed=run(*engine,{{"command","plate_settings"},{"plate",1},{"settings",{{"spiral_mode",true}}},{"mesh",false}}).at("document");
        require(changed["prepare_prime_towers"][1]["state"]=="spiral","Spiral plate retained a normal multi-material tower");
        run(*engine,{{"command","undo"},{"mesh",false}});
        changed=run(*engine,{{"command","printable"},{"object_id",doc["objects"][2]["id"]},{"instance_id",doc["objects"][2]["instances"][0]["id"]},{"printable",false},{"mesh",false}}).at("document");
        require(changed["prepare_prime_towers"][1]["state"]=="single_filament","Non-printable part still contributed a tower material");
        changed=run(*engine,{{"command","settings"},{"values",{{"timelapse_type","1"}}},{"mesh",false}}).at("document");
        require(changed["prepare_prime_towers"][1]["visible"]==true,"Smooth timelapse did not keep a single-material tower");
        run(*engine,{{"command","undo"},{"mesh",false}});
        run(*engine,{{"command","undo"},{"mesh",false}});
        require(run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document")["prepare_prime_towers"]==towers,"Undo did not restore cached tower metadata");
        changed=run(*engine,{{"command","settings"},{"values",{{"enable_prime_tower","0"}}},{"mesh",false}}).at("document");
        for(const auto& tower:changed["prepare_prime_towers"])require(tower["visible"]==false&&tower["state"]=="disabled","Disabled tower stayed visible");
        passed("Prepare prime tower: plate-local geometry, rotation/brim, visibility, undo and mutation-free reads");
    }
    {
        // The object uses one filament. The second is contributed by a
        // layer-level ToolChange, which must reserve the same tower as Prepare.
        Slic3r::Model model;
        add_cube_object(model, "Layer-change part", 12, Slic3r::Vec3d(70, 70, 0));
        Slic3r::PlateData plate;
        plate.plate_index = 0;
        plate.objects_and_instances = {{0, 0}};
        auto config = profile.config;
        config.set_key_value("enable_prime_tower", new Slic3r::ConfigOptionBool(true));
        config.set_key_value("enable_wrapping_detection", new Slic3r::ConfigOptionBool(false));
        config.set_key_value("timelapse_type", new Slic3r::ConfigOptionEnum<Slic3r::TimelapseType>(Slic3r::tlTraditional));
        const auto fixture = [&](const std::string& name, bool change) {
            if (change) {
                auto& commands = model.plates_custom_gcodes[0];
                commands.mode = Slic3r::CustomGCode::MultiAsSingle;
                commands.gcodes.push_back({4., Slic3r::CustomGCode::ToolChange, 2, "#FFFFFF", ""});
            }
            const auto path = output / (name + ".3mf");
            write_plate_project(path, config, model, {&plate});
            auto engine = session(name + "-work");
            const auto opened = run(*engine, {{"command", "open"}, {"path", path.string()}, {"mesh", false}}).at("document");
            const auto result = run(*engine, {{"command", "arrange"}, {"scope", "all"}, {"mesh", false}});
            return std::make_pair(opened.at("prepare_prime_towers").at(0), result.at("arrange").at("prime_towers"));
        };
        const auto [single_preview, single_reservations] = fixture("arrange-single-material", false);
        require(single_preview.at("state") == "single_filament" && single_reservations.empty(),
                "A single-material plate reserved a tower without a layer change");
        const auto [change_preview, change_reservations] = fixture("arrange-layer-tool-change", true);
        require(change_preview.at("filaments") == json::array({1, 2}) && change_reservations.size() == 1 &&
                change_reservations.at(0).at("plate") == 0,
                "Arrange did not reserve the prime tower needed by a layer tool change");
        passed("Arrange reserves a prime tower for explicit layer-level filament changes");
    }
    if(slice) {
        auto engine=session("colour-package-work");
        run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}});
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        const auto encoded=[](std::initializer_list<std::string> values){return Slic3r::ConfigOptionStrings(values).serialize();};
        run(*engine,{{"command","settings"},{"values",{{"filament_colour",encoded({"#FF6A13","#000000"})},
            {"filament_multi_colour",encoded({"#FF6A13","#000000 #888888"})},
            {"filament_colour_type",encoded({"0","0"})}}},{"mesh",false}});
        const auto before=run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document");
        auto requested=selection;requested["overrides"]["filament_colour"]=encoded({"#123456","#000000"});
        const auto changed=run(*engine,{{"command","profiles"},{"selection",requested},{"preserve_routing_scope",true},
            {"apply_filament_colors",true},{"edit_single_filament_color",1},{"expected_revision",before.at("revision")},{"mesh",false}}).at("document");
        const auto strict=run(*engine,{{"command","slice_package"},{"expected_revision",changed.at("revision")},
            {"output_directory",(output/"colour-singleton-package").string()},{"workers",2},{"mesh",false}});
        require(strict.value("success",false),"Changed single-colour metadata prevented strict packaging: "+strict.dump());
        require(strict.contains("package_path") && document_fs::file_size(strict.at("package_path").get<std::string>())>0,
            "Strict single-colour package was not published");
        auto spool=selection; spool["overrides"]["filament_colour"]=encoded({"#224466","#000000"});
        const auto spool_changed=run(*engine,{{"command","profiles"},{"selection",spool},{"preserve_routing_scope",true},
            {"apply_filament_colors",true},{"sync_filament_color_indices",{1}},{"expected_revision",changed.at("revision")},{"mesh",false}}).at("document");
        const auto spool_package=run(*engine,{{"command","slice_package"},{"expected_revision",spool_changed.at("revision")},
            {"output_directory",(output/"ams-singleton-package").string()},{"workers",2},{"mesh",false}});
        require(spool_package.value("success",false) && spool_package.contains("package_path"),
                "Changed AMS singleton prevented strict packaging: "+spool_package.dump());
        const auto assigned=run(*engine,{{"command","object_filament"},{"object_id",changed.at("objects")[0].at("id")},
            {"filament",2},{"mesh",false}}).at("document");
        const auto refused=run(*engine,{{"command","slice_package"},{"expected_revision",assigned.at("revision")},
            {"output_directory",(output/"colour-multicolour-refused").string()},{"workers",2},{"mesh",false}});
        require(!refused.value("success",true) && !document_fs::exists(output/"colour-multicolour-refused"),
            "Strict package accepted the untouched genuine multicolour slot");
        const auto config=run(*engine,{{"command","config"}}).at("config");
        Slic3r::ConfigOptionStrings multi;require(multi.deserialize(config.at("filament_multi_colour").get<std::string>()) &&
            multi.values==std::vector<std::string>({"#224466","#000000 #888888"}),"Packaging changed the other slot's multicolour");
        passed("strict package accepts selected singleton after colour edit and refuses preserved genuine multicolour");
    }
    if(slice) {
        // Append an AMS slot whose preset supplies a different singleton. The
        // first slot remains byte-identical and the newly assigned cube is
        // packaged with the new representative colour.
        auto engine=session("ams-appended-colour-work");
        const auto encoded=[](std::initializer_list<std::string> values){return Slic3r::ConfigOptionStrings(values).serialize();};
        auto one=selection; one["filaments"]=json::array({selection.at("filaments")[0]});
        one["overrides"]={{"curr_bed_type","Textured PEI Plate"}};
        require(run(*engine,{{"command","profiles"},{"selection",one},{"mesh",false}}).at("success")==true,"single-filament setup failed");
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        run(*engine,{{"command","settings"},{"values",{{"filament_colour",encoded({"#123456"})},
            {"filament_multi_colour",encoded({"#123456"})},{"filament_colour_type",encoded({"1"})}}},{"mesh",false}});
        const auto before=run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document");
        auto appended=selection;
        // The app carries the existing global nozzle-ID vector when adding a
        // filament. Omitting it lets preset composition invent a two-entry
        // default, which is correctly rejected as a plate nozzle-ID edit.
        const auto initial_config=run(*engine,{{"command","config"}}).at("config");
        Slic3r::ConfigOptionInts inherited_nozzles;
        require(inherited_nozzles.deserialize(initial_config.at("filament_nozzle_map").get<std::string>()),
                "Initial nozzle IDs could not be decoded");
        appended["filament_nozzle_map"]=inherited_nozzles.values;
        appended["overrides"]={{"curr_bed_type","Textured PEI Plate"},
            {"filament_colour",encoded({"#123456","#224466"})},
            {"filament_multi_colour",encoded({"#123456","#ABCDEF"})},
            {"filament_colour_type",encoded({"1","0"})}};
        const auto result=run(*engine,{{"command","profiles"},{"selection",appended},{"preserve_routing_scope",true},
            {"apply_active_routing",true},{"apply_filament_colors",true},{"sync_filament_color_indices",{2}},
            {"expected_revision",before.at("revision")},{"mesh",false}});
        require(result.value("success",false),"AMS appended slot failed: "+result.dump());
        const auto config=run(*engine,{{"command","config"}}).at("config");
        Slic3r::ConfigOptionStrings multi,types;
        require(multi.deserialize(config.at("filament_multi_colour").get<std::string>()) &&
                multi.values==std::vector<std::string>({"#123456","#224466"}),"New AMS singleton is stale or changed another slot");
        require(types.deserialize(config.at("filament_colour_type").get<std::string>()) &&
                types.values==std::vector<std::string>({"1","1"}),"New AMS singleton type differs or changed another slot");
        auto assigned=run(*engine,{{"command","object_filament"},{"object_id",result.at("document").at("objects")[0].at("id")},
            {"filament",2},{"mesh",false}}).at("document");
        const auto package=run(*engine,{{"command","slice_package"},{"expected_revision",assigned.at("revision")},
            {"output_directory",(output/"ams-appended-colour-package").string()},{"workers",2},{"mesh",false}});
        require(package.value("success",false) && package.contains("package_path"),"Appended AMS colour prevented strict package: "+package.dump());
        passed("appended AMS colour matches the new singleton and strict package preserves the original slot");
    }
    if(slice) {
        auto engine=session("preview-only-work");
        require(run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"preview-only profile failed");
        auto doc=run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}}).at("document");
        auto added=run(*engine,{{"command","add_volume"},{"object_id",doc["objects"][0]["id"]},
                                {"type","negative"},{"shape","cube"},{"size_mm",2},{"mesh",false}});
        auto revision=added.at("document").at("revision");
        auto request=[&](const std::string& name){return json{{"command","slice_package"},{"expected_revision",revision},
            {"output_directory",(output/name).string()},{"workers",2},{"mesh",false},{"binary_overview",true}};};
        const auto supported=run(*engine,request("negative-volume-package"));
        require(supported["success"]==true && supported.contains("package_path") &&
                document_fs::file_size(supported.at("package_path").get<std::string>())>0,
                "strict package could not publish a supported negative-volume thumbnail: "+supported.dump());

        // The completed toolpaths resolve both the cut and its materials.
        const auto& object=added.at("document").at("objects")[0];
        const auto& instance=object.at("instances")[0];
        const auto& bounds=instance.at("bounds");
        const double cx=(bounds["min"][0].get<double>()+bounds["max"][0].get<double>())/2;
        const double cy=(bounds["min"][1].get<double>()+bounds["max"][1].get<double>())/2;
        const json camera={cx,cy,100.0}, ray={{"origin",camera},{"direction",{0.0,0.0,-1.0}}};
        run(*engine,{{"command","paint_begin"},{"object_id",object.at("id")},{"instance_id",instance.at("id")},{"kind","colour"}});
        run(*engine,{{"command","paint_stroke"},{"rays",json::array({ray})},{"camera",camera},{"tool","circle"},
                      {"radius_mm",3.0},{"state",1},{"stroke_start",true}});
        const auto painted=run(*engine,{{"command","paint_end"},{"commit",true},{"mesh",false}}).at("document");
        require(painted.at("objects")[0].at("volumes")[0].at("material_painted")==true,
                "painted-cut fallback fixture did not apply a material annotation");
        revision=painted.at("revision");
        auto strict=run(*engine,request("preview-only-strict"));
        const auto check_package = [&](const json& result) {
            require(result.value("success",false) && result.contains("package_receipt") &&
                    !result.at("report").value("preview_only",false) &&
                    document_fs::file_size(result.at("package_path").get<std::string>())>0 &&
                    document_fs::file_size(result.at("gcode_path").get<std::string>())>0 &&
                    document_fs::file_size(result.at("preview_path").get<std::string>())>0,
                    "Painted negative volume did not produce a verified print package: "+result.dump());
        };
        check_package(strict);
        auto opt=request("preview-only-allowed");opt["allow_preview_only_on_package_failure"]=true;
        int thumbnail_count=0;engine->prepare_operation();
        auto preview=json::parse(engine->execute(opt.dump(),[&](int, const std::string& message){if(message=="Rendering plate thumbnail…")++thumbnail_count;}));
        check_package(preview);
        require(thumbnail_count==1,"Painted negative volume rendered the thumbnail more than once");
        auto cancel=request("preview-only-canceled");cancel["allow_preview_only_on_package_failure"]=true;
        engine->prepare_operation();auto stopped=json::parse(engine->execute(cancel.dump(),[&](int,const std::string& message){
            if(message=="Rendering plate thumbnail…") engine->cancel();}));
        require(stopped["success"]==false && stopped["canceled"]==true && !document_fs::exists(output/"preview-only-canceled"),
                "canceled preview-only slice was published");
        passed("simple negative volume packages strictly; painted cutters package in both export modes and honor cancellation");
    }
    if(slice) {
        auto engine=session("safety-placement-work");
        require(run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Safety profile failed");
        auto doc=run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}}).at("document");
        const auto oid=doc["objects"][0]["id"],iid=doc["objects"][0]["instances"][0]["id"];
        auto move=[&](double x){return run(*engine,{{"command","transform"},{"object_id",oid},{"instance_id",iid},{"offset_mm",{x,128,5}},
            {"rotation_degrees",{0,0,0}},{"scale",{1,1,1}},{"mesh",false}}).at("document");};
        move(254);
        const auto over=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-over-edge").string()},{"workers",2},{"mesh",false}});
        require(over["success"]==false&&over["error"].get<std::string>().find("laid over the boundary of plate")!=std::string::npos,
                "A part over the plate edge was sliced: "+over.value("error",std::string()));
        require(!document_fs::exists(output/"safety-over-edge/slice.gcode"),"Refused slice left G-code behind");
        doc=move(330);
        run(*engine,{{"command","add_primitive"},{"kind","cylinder"},{"size_mm",12},{"mesh",false}});
        const auto parked=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-parked").string()},{"workers",2},{"mesh",false}});
        require(parked["success"]==true,"Slice with a part parked off the plate failed: "+parked.value("error",std::string()));
        require(parked["report"]["placement"]["fully_outside"].size()==1,"Off-plate part was not reported as left out");
        const auto [low,high]=extrusion_x(parked["preview_path"].get<std::string>());
        require(low>=-1&&high<=257,"Off-plate part was printed");
        passed("plate safety: parts over the plate edge refuse to slice; parts fully off the plate are left out with a warning");
    }
    {
        // A desktop project whose second object is parked off plate 1 (no
        // plate lists it): it is not sliced, even in a single-plate project.
        Slic3r::Model model;
        add_cube_object(model,"On plate",10,Slic3r::Vec3d(100,100,0));
        add_cube_object(model,"Parked",10,Slic3r::Vec3d(400,100,0));
        auto plate=std::make_unique<Slic3r::PlateData>();plate->plate_index=0;plate->plate_name="";plate->objects_and_instances={{0,0}};
        Slic3r::PlateDataPtrs plates{plate.get()};
        write_plate_project(output/"safety-unassigned.3mf",profile.config,model,plates);
        if(slice) {
            auto engine=session("safety-unassigned-work");
            run(*engine,{{"command","open"},{"path",(output/"safety-unassigned.3mf").string()},{"mesh",false}});
            const auto sliced=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-unassigned-slice").string()},{"workers",2},{"mesh",false}});
            require(sliced["success"]==true,"Single-plate project with a parked object failed to slice: "+sliced.value("error",std::string()));
            const auto [low,high]=extrusion_x(sliced["preview_path"].get<std::string>());
            require(high<300,"An object that is on no plate was sliced into plate 1");
            bool warned=false;for(const auto& w:sliced["report"]["warnings"])warned|=w["message"].get<std::string>().find("not on any plate")!=std::string::npos;
            require(warned,"Objects on no plate were not reported");
            passed("plate safety: a single-plate slice uses plate membership; objects on no plate are not printed");
        }
    }
    if(slice) {
        // H2C: a right-nozzle filament in the left-only strip (x 0..25) is
        // inside the bed but outside the right nozzle's reach (bit 0).
        const json h2c={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},{"filaments",{"Generic PLA @BBL H2C 0.4 nozzle"}},
            {"filament_map_mode","Manual"},{"filament_map",{2}},{"filament_volume_map",{0}},
            {"nozzle_configuration",{{{{"volume_type",0},{"count",1}}},{{{"volume_type",0},{"count",6}}}}},
            {"overrides",{{"brim_type","no_brim"},{"enable_prime_tower","0"},{"curr_bed_type","Textured PEI Plate"}}}};
        auto engine=session("safety-h2c-work");
        require(run(*engine,{{"command","profiles"},{"selection",h2c},{"mesh",false}}).at("success")==true,"H2C safety profile failed");
        auto doc=run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}}).at("document");
        run(*engine,{{"command","transform"},{"object_id",doc["objects"][0]["id"]},{"instance_id",doc["objects"][0]["instances"][0]["id"]},
            {"offset_mm",{6,160,5}},{"rotation_degrees",{0,0,0}},{"scale",{1,1,1}},{"mesh",false}});
        const auto refused=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-h2c-strip").string()},{"workers",2},{"mesh",false}});
        require(refused["success"]==false&&refused["error"].get<std::string>().find("placed in the right nozzle, but the generated G-code path exceeds the printable range of the right nozzle")!=std::string::npos,
                "A path outside the nozzle's printable range was accepted: "+refused.value("error",std::string()));
        require((refused["report"]["gcode_check"]["error_code"].get<int>()&1)!=0,"G-code check result was not reported");
        const auto package=run(*engine,{{"command","slice_package"},{"expected_revision",refused["revision"]},{"output_directory",(output/"safety-h2c-package").string()},
            {"workers",2},{"mesh",false}});
        require(package["success"]==false&&!package.contains("package_path")&&!document_fs::exists(output/"safety-h2c-package"),"An out-of-reach plate was packaged");
        passed("plate safety: export_gcode's nozzle-area check refuses slicing and packaging (H2C left-only strip, right nozzle)");
    }
    if(slice) {
        // H2C two-material plate: the prime tower starts at the desktop's
        // default (165, 250) and any saved spot is pulled back inside the
        // strip both nozzles reach (x 25..325), so the nozzle-range check passes.
        const json h2c={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},
            {"filaments",{"Generic PLA @BBL H2C 0.4 nozzle","Generic PLA @BBL H2C 0.4 nozzle"}},
            {"filament_map_mode","Manual"},{"filament_map",{1,2}},{"filament_volume_map",{0,0}},
            {"nozzle_configuration",{{{{"volume_type",0},{"count",1}}},{{{"volume_type",0},{"count",6}}}}},
            {"overrides",{{"curr_bed_type","Textured PEI Plate"}}}};
        auto engine=session("safety-h2c-tower-work");
        require(run(*engine,{{"command","profiles"},{"selection",h2c},{"mesh",false}}).at("success")==true,"H2C tower profile failed");
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        const auto second=run(*engine,{{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}});
        run(*engine,{{"command","object_filament"},{"object_id",second["added"]["object_id"]},{"filament",2},{"mesh",false}});
        const auto prepare_tower=run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document").at("prepare_prime_towers").at(0);
        const auto fresh=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-h2c-tower").string()},{"workers",2},{"mesh",false}});
        require(fresh["success"]==true,"Two-material H2C plate failed to slice: "+fresh.value("error",std::string()));
        const auto& tower=fresh["report"]["prime_tower"];
        require(prepare_tower["visible"]==true&&prepare_tower["position_mm"][0]==tower["x"]&&prepare_tower["position_mm"][1]==tower["y"]&&
                prepare_tower["size_mm"][0]==tower["estimated_size"][0]&&prepare_tower["size_mm"][1]==tower["estimated_size"][1],
                "Prepare tower estimate differs from the native H2C slice placement");
        require(tower["default_placement"]==true&&std::abs(tower["x"].get<double>()-165)<1e-6&&std::abs(tower["y"].get<double>()-250)<1e-6,
                "The prime tower did not start at the desktop default: "+tower.dump());
        require(fresh["report"]["gcode_check"]["error_code"]==0,"The default tower failed the nozzle-range check");
        // A saved spot in the left-only strip is pulled back to x = 25 + 15.
        auto kept=h2c;kept["overrides"]["wipe_tower_x"]="5";kept["overrides"]["wipe_tower_y"]="120";
        require(run(*engine,{{"command","profiles"},{"selection",kept},{"mesh",false}}).at("success")==true,"H2C kept-tower profile failed");
        const auto pulled=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-h2c-tower-kept").string()},{"workers",2},{"mesh",false}});
        require(pulled["success"]==true,"A saved tower spot out of the right nozzle's reach was not pulled back: "+pulled.value("error",std::string()));
        const auto& moved=pulled["report"]["prime_tower"];
        require(moved["default_placement"]==false&&std::abs(moved["x"].get<double>()-40)<1e-6&&std::abs(moved["y"].get<double>()-120)<1e-6,
                "The saved tower spot was not pulled back like the desktop: "+moved.dump());
        passed("plate safety: H2C prime tower starts at the desktop default and stays where both nozzles reach");
    }
    if(slice) {
        auto engine=session("safety-conflict-work");
        require(run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Conflict profile failed");
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        auto doc=run(*engine,{{"command","append"},{"path",cube.string()},{"mesh",false}}).at("document");
        run(*engine,{{"command","transform"},{"object_id",doc["objects"][1]["id"]},{"instance_id",doc["objects"][1]["instances"][0]["id"]},
            {"offset_mm",{133,131,5}},{"rotation_degrees",{0,0,0}},{"scale",{1,1,1}},{"mesh",false}});
        const auto plain=run(*engine,{{"command","slice"},{"output_directory",(output/"safety-conflict-slice").string()},{"workers",2},{"mesh",false}});
        require(plain["success"]==true&&plain["report"].contains("conflict"),"Overlapping objects did not report a path conflict");
        const auto revision=plain["revision"];
        const auto held=run(*engine,{{"command","slice_package"},{"expected_revision",revision},{"output_directory",(output/"safety-conflict-held").string()},
            {"workers",2},{"mesh",false}});
        require(held["success"]==false&&held["conflict_confirmation_required"]==true&&!held.contains("package_path")&&
                !document_fs::exists(output/"safety-conflict-held"),"A conflicting package was published without confirmation");
        const auto confirmed=run(*engine,{{"command","slice_package"},{"expected_revision",revision},{"accept_conflicts",true},
            {"output_directory",(output/"safety-conflict-confirmed").string()},{"workers",2},{"mesh",false}});
        require(confirmed["success"]==true&&confirmed.contains("package_path"),"A confirmed conflicting package failed: "+confirmed.value("error",std::string()));
        passed("plate safety: G-code path conflicts are reported and a package needs explicit confirmation");
    }
    {
        // Three plates with their own prime-tower slots and layer G-code.
        Slic3r::Model model;
        for(int plate=0;plate<3;++plate)add_cube_object(model,"Plate "+std::to_string(plate+1)+" part",10,Slic3r::Vec3d(100+plate*307.2,100,0));
        Slic3r::CustomGCode::Info first,third;
        first.mode=third.mode=Slic3r::CustomGCode::SingleExtruder;
        first.gcodes.push_back({2.0,Slic3r::CustomGCode::PausePrint,1,"","Plate one pause"});
        third.gcodes.push_back({5.0,Slic3r::CustomGCode::PausePrint,1,"","Plate three pause"});
        model.plates_custom_gcodes[0]=first;model.plates_custom_gcodes[2]=third;
        auto config=profile.config;
        config.set_key_value("wipe_tower_x",new Slic3r::ConfigOptionFloats({10,20,30}));
        config.set_key_value("wipe_tower_y",new Slic3r::ConfigOptionFloats({200,210,220}));
        std::vector<std::unique_ptr<Slic3r::PlateData>> owned;Slic3r::PlateDataPtrs plates;
        for(int plate=0;plate<3;++plate){owned.push_back(std::make_unique<Slic3r::PlateData>());owned.back()->plate_index=plate;
            owned.back()->objects_and_instances={{plate,0}};plates.push_back(owned.back().get());}
        write_plate_project(output/"safety-slots.3mf",config,model,plates);
        auto engine=session("safety-slots-work");
        run(*engine,{{"command","open"},{"path",(output/"safety-slots.3mf").string()},{"mesh",false}});
        const auto before=run(*engine,{{"command","config"}}).at("config");
        require(before["wipe_tower_x"]=="10,20,30","Prime-tower slot fixture did not load");
        run(*engine,{{"command","plate_delete"},{"plate",0},{"mesh",false}});
        const auto after=run(*engine,{{"command","config"}}).at("config");
        require(after["wipe_tower_x"]=="20,30"&&after["wipe_tower_y"]=="210,220","Deleting plate 1 did not remove its prime-tower slot");
        const auto saved=output/"safety-slots-after-delete.3mf";
        require(run(*engine,{{"command","save"},{"path",saved.string()},{"mesh",false}})["save"]["semantic_roundtrip_verified"]==true,"Slot project failed verified save");
        {
            ArchiveModel reopened(saved);
            require(reopened.model.plates_custom_gcodes.size()==1&&reopened.model.plates_custom_gcodes.count(1)==1&&
                    reopened.model.plates_custom_gcodes.at(1).gcodes.front().extra=="Plate three pause",
                    "Plate three's layer G-code did not follow it to plate two");
        }
        run(*engine,{{"command","undo"},{"mesh",false}});
        require(run(*engine,{{"command","config"}}).at("config")["wipe_tower_x"]=="10,20,30","Undo did not restore the prime-tower slots");
        passed("plate safety: deleting a plate removes its prime-tower slot and layer G-code; later plates keep theirs; undo restores");
    }
    {
        // Arrange keeps parts off the prime tower (ArrangeJob::prepare_wipe_tower).
        auto engine=session("safety-tower-work");
        require(run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Tower profile failed");
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        for(int i=0;i<28;++i){
            const auto added=run(*engine,{{"command","add_primitive"},{"kind","cube"},{"size_mm",30},{"mesh",false}});
            if(i%2)run(*engine,{{"command","object_filament"},{"object_id",added["added"]["object_id"]},{"filament",2},{"mesh",false}});
        }
        const auto arranged=run(*engine,{{"command","arrange"},{"scope","all"},{"mesh",false}});
        // The tower arrange kept clear: the desktop's default spot (165, 250)
        // pulled back inside the plate, not libslic3r's fallback (15, 220).
        const auto& towers=arranged["arrange"]["prime_towers"];
        require(towers.is_array()&&!towers.empty()&&towers[0]["plate"]==0,"Arrange did not report plate 1's prime tower");
        const auto& footprint=towers[0]["footprint"];
        const double x=footprint[0].get<double>(),y=footprint[1].get<double>(),x2=footprint[2].get<double>(),y2=footprint[3].get<double>();
        require(towers[0]["x"].get<double>()>100&&towers[0]["y"].get<double>()>150,"Arrange used libslic3r's fallback tower position instead of the desktop default");
        require(x2<=256&&y2<=256,"The arranged prime tower leaves the plate");
        std::size_t on_first=0;
        for(const auto& member:arranged["document"]["plate_view"]["plates"][0]["instances"])
            for(const auto& object:arranged["document"]["objects"])if(object["id"]==member["object_id"])for(const auto& instance:object["instances"])if(instance["id"]==member["instance_id"]){
                ++on_first;
                const auto& b=instance["bounds"];
                const bool overlaps=b["min"][0].get<double>()<x2&&b["max"][0].get<double>()>x&&b["min"][1].get<double>()<y2&&b["max"][1].get<double>()>y;
                require(!overlaps,"Arrange placed a part on the prime tower at ("+std::to_string(x)+", "+std::to_string(y)+")");
            }
        require(on_first>10,"Tower arrange fixture did not fill plate 1");
        passed("plate safety: arrange keeps parts off each plate's prime tower");
    }
    {
        auto engine = session("safety-arrange-plate-contexts");
        run(*engine, {{"command","profiles"},{"selection",selection},{"mesh",false}});
        run(*engine, {{"command","settings"},{"values",{{"enable_prime_tower","1"},{"layer_height","0.2"}}},{"mesh",false}});
        run(*engine, {{"command","add_primitive"},{"kind","cube"},{"size_mm",12},{"mesh",false}});
        run(*engine, {{"command","plate_add"},{"mesh",false}});
        run(*engine, {{"command","plate_select"},{"plate",1},{"mesh",false}});
        const auto second = run(*engine, {{"command","add_primitive"},{"kind","cube"},{"size_mm",12},{"mesh",false}});
        const auto object = second["added"]["object_id"];
        run(*engine, {{"command","object_filament"},{"object_id",object},{"filament",2},{"mesh",false}});
        run(*engine, {{"command","object_settings"},{"object_id",object},{"set",{{"layer_height","0.24"}}},{"mesh",false}});
        auto arranged = run(*engine, {{"command","arrange"},{"scope","all"},{"mesh",false}});
        require(arranged["arrange"]["arranged"]==2 && arranged["arrange"]["plates"]==2,
                "Arrange All combined source plates whose objects require different prime-tower layer grids");
        const auto distinct_layers = arranged["document"]["plate_view"]["plates"];
        require(distinct_layers[0]["instances"].size()==1 && distinct_layers[1]["instances"].size()==1,
                "Each source plate must retain its compatible object group");
        run(*engine, {{"command","undo"},{"mesh",false}});
        run(*engine, {{"command","object_settings"},{"object_id",object},{"remove",{"layer_height"}},{"mesh",false}});
        run(*engine, {{"command","plate_settings"},{"plate",1},{"settings",{{"curr_bed_type","High Temp Plate"}}},{"mesh",false}});
        arranged = run(*engine, {{"command","arrange"},{"scope","all"},{"mesh",false}});
        const auto scoped = arranged["document"]["plate_view"]["plates"];
        require(arranged["arrange"]["arranged"]==2 && scoped.size()==2 &&
                scoped[1]["settings"]["curr_bed_type"]=="High Temp Plate" && scoped[1]["instances"][0]["object_id"]==object,
                "Arrange All moved an object to a plate with a different authored setting");
        passed("arrange all preserves independent plate settings and prime-tower layer grids");
    }
    // Both beds are 256 mm square. Only the X1 has an 18 x 28 mm
    // excluded corner. Two rectangles nearly filling the bed must respect it,
    // even when the user asks to try smaller gaps.
    for (bool excluded_corner : {true, false}) {
        auto fixture_selection = selection;
        if (!excluded_corner) {
            fixture_selection["printer"] = "Bambu Lab A1 0.4 nozzle";
            fixture_selection["process"] = "0.20mm Standard @BBL A1";
            fixture_selection["filaments"] = {"Generic PLA @BBL A1", "Generic PETG HF @BBL A1"};
        }
        auto engine=session(excluded_corner ? "safety-adaptive-x1" : "safety-adaptive-a1");
        run(*engine,{{"command","profiles"},{"selection",fixture_selection},{"mesh",false}});
        for(int i=0;i<2;++i){
            const auto added=run(*engine,{{"command","add_primitive"},{"kind","cube"},{"size_mm",100},{"mesh",false}}).at("added");
            run(*engine,{{"command","transform"},{"object_id",added.at("object_id")},{"instance_id",added.at("instance_id")},
                {"offset_mm",{63.+130.*i,128.,0.}},{"rotation_degrees",{0,0,0}},{"scale",{1.254,2.45,.08}},
                {"settle_on_bed",true},{"mesh",false}});
        }
        const auto snapshot=[&]{return run(*engine,{{"command","snapshot"},{"mesh",false}}).at("document");};
        run(*engine,{{"command","add_primitive"},{"kind","cube"},{"size_mm",10},{"mesh",false}});
        run(*engine,{{"command","undo"},{"mesh",false}});
        const auto before=snapshot();
        require(before.at("can_redo")==true, "Arrange history fixture has no redo step");
        auto request=json{{"command","arrange"},{"scope","plate"},{"plate",0},{"spacing_mm",6},{"mesh",false}};
        reject([&]{run(*engine,request);},"explicit 6 mm arrangement on a tightly packed plate");
        require(snapshot()==before,
                "An explicit-gap refusal changed the arrangement");
        request["adaptive_plate_packing"]=true;
        if (excluded_corner) {
            reject([&]{run(*engine,request);}, "adaptive packing across the X1 excluded corner");
            require(snapshot()==before,
                    "Trying an excluded corner modified the project");
            passed("plate safety: adaptive packing cannot place either rectangle across the X1 exclusion");
            continue;
        }
        const auto placed=run(*engine,request);
        require(placed.at("arrange").at("adaptive_packing").at("spacing_mm")==2 &&
                placed.at("arrange").at("arranged")==2 && placed.at("arrange").at("plates")==1,
                "Automatic packing did not find the tighter gap on the current plate");
        const auto& after=placed.at("document");
        for(const auto& object:after.at("objects")){
            const auto& bounds=object.at("instances")[0].at("bounds");
            for(int axis=0;axis<2;++axis)
                require(bounds.at("min")[axis].get<double>()>=-1.e-6 &&
                        bounds.at("max")[axis].get<double>()<=256.+1.e-6,"Automatic packing moved a part outside the bed");
        }
        run(*engine,{{"command","undo"},{"mesh",false}});
        require(snapshot().at("objects")==before.at("objects"),"Automatic packing could not be undone in one step");
        passed("plate safety: automatic placement retries within one plate while respecting an explicit gap and Undo");
    }
    {
        // Adding a filament resizes every plate's own grouping, so other plates
        // still slice and the project still saves (PartPlate::set_filament_count).
        Slic3r::Model model;
        add_cube_object(model,"First",10,Slic3r::Vec3d(100,100,0));
        add_cube_object(model,"Second",10,Slic3r::Vec3d(100+307.2,100,0));
        std::vector<std::unique_ptr<Slic3r::PlateData>> owned;Slic3r::PlateDataPtrs plates;
        for(int plate=0;plate<2;++plate){owned.push_back(std::make_unique<Slic3r::PlateData>());owned.back()->plate_index=plate;
            owned.back()->objects_and_instances={{plate,0}};plates.push_back(owned.back().get());}
        owned[1]->config.set_key_value("filament_map_mode",new Slic3r::ConfigOptionEnum<Slic3r::FilamentMapMode>(Slic3r::fmmManual));
        owned[1]->config.set_key_value("filament_map",new Slic3r::ConfigOptionInts({1,1}));
        owned[1]->config.set_key_value("filament_volume_map",new Slic3r::ConfigOptionInts({0,0}));
        owned[1]->config.set_key_value("first_layer_print_sequence",new Slic3r::ConfigOptionInts({2,1}));
        write_plate_project(output/"safety-materials.3mf",profile.config,model,plates);
        Studio::DocumentSession document;document.configure_paths(resources.string(),(output/"safety-materials-work").string());
        document.import_file((output/"safety-materials.3mf").string());
        auto three=selection;three["filaments"]={"Generic PLA","Generic PETG","Generic PLA"};
        three["overrides"]={{"curr_bed_type","Textured PEI Plate"}};
        const auto composed=catalog.compose(three);
        document.apply_profile_edit(composed.config,composed.metadata.dump());
        const auto view=json::parse(document.snapshot_json());
        require(view["plates"][1]["config"]["filament_map"]=="1,1,1"&&view["plates"][1]["config"]["filament_volume_map"]=="0,0,0"&&
                view["plates"][1]["config"]["first_layer_print_sequence"]=="2,1,3","Plate 2's own grouping/order did not follow the new filament");
        require(json::parse(document.save_project((output/"safety-materials-saved.3mf").string()))["semantic_roundtrip_verified"]==true,
                "Project with plate grouping failed to save after adding a filament");
        passed("plate safety: adding a filament resizes every plate's grouping and filament order; the project still saves");
    }
    {
        // A printable-area edit moves later plates and their objects together.
        auto engine=session("safety-area-work");
        require(run(*engine,{{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Area profile failed");
        run(*engine,{{"command","open"},{"path",cube.string()},{"mesh",false}});
        run(*engine,{{"command","plate_add"},{"mesh",false}});
        const auto before=run(*engine,{{"command","append"},{"path",cube.string()},{"mesh",false}}).at("document");
        const double local=before["objects"][1]["instances"][0]["offset_mm"][0].get<double>()-before["plate_view"]["plates"][1]["origin_mm"][0].get<double>();
        const auto after=run(*engine,{{"command","settings"},{"values",{{"printable_area","0x0,300x0,300x300,0x300"}}},{"mesh",false}}).at("document");
        const double origin=after["plate_view"]["plates"][1]["origin_mm"][0].get<double>();
        require(std::abs(origin-360)<1e-6,"Plate 2 did not move with the larger bed");
        require(std::abs(after["objects"][1]["instances"][0]["offset_mm"][0].get<double>()-origin-local)<1e-6,"Plate 2's object did not move with its plate");
        const auto undone=run(*engine,{{"command","undo"},{"mesh",false}}).at("document");
        require(undone["objects"]==before["objects"] && undone["plates"]==before["plates"],
                "Bed relayout undo did not restore geometry and plates");
        const auto redone=run(*engine,{{"command","redo"},{"mesh",false}}).at("document");
        require(redone["objects"]==after["objects"] && redone["plates"]==after["plates"],
                "Bed relayout redo did not restore geometry and plates");
        passed("plate safety: editing the printable area moves objects with their plates");
    }
}

// Every retained row points into the independently processed source history.
// Streaming export lacks the standalone viewer's leading dummy; offset=1
// accounts for that single known difference without trusting preview metadata.
json verify_preview_timeline(const Slic3r::GCodeProcessorResult& processed,const json& preview,std::size_t offset){
    using namespace Slic3r;
    require(preview.at("segment_schema").size()==20&&preview.at("segment_schema").back()=="source_move","Missing segment timeline schema");
    require(preview.at("marker_schema")==json::array({"x","y","z","layer","type","source_move","gcode_line"}),"Missing marker timeline schema");
    const auto& moves=processed.moves;
    std::pair<std::size_t,std::size_t> prior{0,0};bool first=true;
    std::size_t segments=0,markers=0,seams=0;
    for(const auto& row:preview.at("segments")){
        require(row.size()==20&&row[19].is_number_unsigned(),"Invalid segment source index");
        const auto source=row[19].get<std::size_t>();require(source<moves.size()&&offset<moves.size()-source,"Segment source index outside history");
        const auto& move=moves[source+offset];const auto key=std::make_pair(row[6].get<std::size_t>(),source);
        require(first||prior<=key,"Preview moved backwards within a layer");prior=key;first=false;
        require(row[7].get<int>()==int(move.extruder_id)&&row[8].get<int>()==int(move.extrusion_role)&&row[9].get<int>()==int(move.type)&&
                row[18].get<unsigned>()==move.gcode_id,"Segment timeline points to the wrong move identity");
        const Vec3f end(row[3].get<float>(),row[4].get<float>(),row[5].get<float>());
        bool found=(end-move.position).norm()<0.001f;
        if(move.is_arc_move_with_interpolation_points())for(const auto& point:move.interpolation_points)found|=(end-point).norm()<0.001f;
        require(found,"Segment endpoint does not belong to its source move");++segments;
    }
    std::vector<std::size_t> marker_sources;
    for(std::size_t i=1+offset;i<moves.size();++i)if(moves[i].type>=EMoveType::Retract&&moves[i].type<=EMoveType::Custom_GCode)marker_sources.push_back(i-offset);
    const auto upstream_markers=marker_sources.size();
    const std::size_t stride=upstream_markers>100000?(upstream_markers+99999)/100000:1;
    require(preview.at("markers").size()==(upstream_markers+stride-1)/stride,"Marker count differs from processed history");
    for(const auto& row:preview.at("markers")){
        require(row.size()==7&&row[5].is_number_unsigned(),"Invalid marker source index");
        const auto source=row[5].get<std::size_t>();require(source<moves.size()&&offset<moves.size()-source,"Marker source index outside history");
        require(source==marker_sources.at(markers*stride),"Marker order/association differs from processed history");
        const auto& move=moves[source+offset];
        require(move.type>=EMoveType::Retract&&move.type<=EMoveType::Custom_GCode&&row[4].get<int>()==int(move.type)&&row[6].get<unsigned>()==move.gcode_id,
                "Marker timeline points to the wrong source event");
        const Vec3f at(row[0].get<float>(),row[1].get<float>(),row[2].get<float>());
        require((at-move.position).norm()<0.001f,"Marker position differs from processed event");
        if(move.type==EMoveType::Seam)++seams;++markers;
    }
    return {{"segments",segments},{"markers",markers},{"seams",seams}};
}

// Decode the bounded binary members independently, and compare EVERY piece
// to the upstream parser, including arc subdivisions and terminal markers.
json verify_lossless_layer_details(const std::string& gcode,const document_fs::path& archive) {
    using namespace Slic3r;
    GCodeProcessor parser;parser.init_filament_maps_when_import_only_gcode();parser.process_file(gcode);
    const auto& processed=parser.get_result();const auto& moves=processed.moves;
    InspectPackage zip(archive);const auto manifest=json::parse(zip.read("manifest.json"));
    std::map<std::size_t,std::size_t> seen;std::set<std::size_t> marker_ids;std::set<int> tools;
    std::size_t total=0,seams=0,arcs=0;
    for(std::size_t layer=0;layer<manifest.at("layers").size();++layer) {
        std::size_t prior=0;
        for(std::size_t part=0;part<manifest["layers"][layer].size();++part) {
            const auto bytes=zip.read("layers/"+std::to_string(layer)+"/"+std::to_string(part)+".bin");
            require(bytes.size()>=32&&bytes.substr(0,8)=="STLPVW01","Missing layer binary header");
            auto integer=[&](std::size_t offset,unsigned count){std::uint64_t value=0;for(unsigned i=0;i<count;++i)value|=std::uint64_t(static_cast<unsigned char>(bytes.at(offset+i)))<<(i*8);return value;};
            auto number=[&](std::size_t offset){const auto bits=integer(offset,8);double value;std::memcpy(&value,&bits,8);return value;};
            const auto count=integer(20,4),markers=integer(24,4);
            require(integer(8,8)==manifest.at("revision").get<std::uint64_t>()&&integer(16,4)==layer&&integer(28,4)==manifest.at("layer_z").size(),"Wrong layer identity");
            require(count<=100000&&markers<=50000&&bytes.size()==32+count*160+markers*56,"Unbounded layer section");
            for(std::size_t i=0;i<count;++i){
                std::array<double,20> row{};for(std::size_t n=0;n<20;++n)row[n]=number(32+i*160+n*8);
                const auto mid=std::size_t(row[19]);require(mid>0&&mid<moves.size()&&mid>=prior,"Layer move order changed");prior=mid;
                const auto& m=moves[mid];require(row[6]==layer&&row[7]==m.extruder_id&&row[8]==int(m.extrusion_role)&&row[9]==int(m.type)&&row[18]==m.gcode_id,"Layer semantic fields changed");
                const auto piece=seen[mid]++;const auto points=m.is_arc_move_with_interpolation_points()?m.interpolation_points.size():0;
                require(piece<=points,"Duplicate full detail piece");
                const auto& from=piece==0?moves[mid-1].position:m.interpolation_points[piece-1];
                const auto& to=piece==points?m.position:m.interpolation_points[piece];
                for(int n=0;n<3;++n)require(row[n]==double(from[n])&&row[n+3]==double(to[n]),"Full detail lost/changed an arc or straight endpoint");
                require(row[10]==double(m.width)&&row[11]==double(m.height)&&row[12]==double(m.feedrate)&&row[14]==double(m.temperature),"Full detail values changed");
                if(points)++arcs;if(m.type==EMoveType::Extrude)tools.insert(m.extruder_id);++total;
            }
            for(std::size_t i=0;i<markers;++i){
                const auto offset=32+count*160+i*56;const auto mid=std::size_t(number(offset+5*8));
                require(mid<moves.size()&&marker_ids.insert(mid).second,"Duplicate/missing marker identity");const auto& m=moves[mid];
                require(number(offset+3*8)==layer&&number(offset+4*8)==int(m.type)&&number(offset+6*8)==m.gcode_id,"Wrong marker event");
                for(int n=0;n<3;++n)require(number(offset+n*8)==double(m.position[n]),"Marker moved");
                if(m.type==EMoveType::Seam)++seams;
            }
        }
    }
    std::size_t expected=0,expected_markers=0;
    for(std::size_t i=1;i<moves.size();++i){const auto& m=moves[i];
        if(m.type==EMoveType::Extrude||m.type==EMoveType::Travel||m.type==EMoveType::Wipe){const auto count=1+(m.is_arc_move_with_interpolation_points()?m.interpolation_points.size():0);expected+=count;require(seen[i]==count,"Missing original move pieces");}
        if(m.type>=EMoveType::Retract&&m.type<=EMoveType::Custom_GCode){++expected_markers;require(marker_ids.count(i)==1,"Missing original marker");}
    }
    require(total==expected&&marker_ids.size()==expected_markers&&seams>0&&arcs>0&&tools.size()==2,"Fixture did not exercise full-detail semantics");
    return {{"segments",total},{"markers",expected_markers},{"seams",seams},{"arc_pieces",arcs},{"tools",tools}};
}

// Reparse the saved G-code through the upstream standalone viewer path, then
// reproduce the consumer contract in LegacyRenderer.cpp:1037-1040. This is
// independent of DocumentSession's Print/export-time result and preview code.
// In particular the fixture must expose stale arc points on actual G1 moves.
json verify_preview_against_upstream_viewer(const std::string& gcode,const json& preview,std::size_t export_moves){
    using namespace Slic3r;
    GCodeProcessor viewer;viewer.process_file(gcode);
    const auto& moves=viewer.get_result().moves;
    // process_file inserts a dummy origin (GCodeProcessor.cpp:2660), whereas
    // GCode::_do_export's init_gcode_processor resets the streaming processor
    // after initialize and clears that dummy (GCode.cpp:2023,2314).
    require(moves.size()==export_moves+1&&moves.front().type==EMoveType::Noop,
            "Standalone and streaming move histories differ beyond the initial dummy");
    // The preview joins straight runs, retaining real points and printed
    // path length per filament/role. Its separate timeline check also covers
    // travel interleaving and the marker association used by partial playback.
    std::set<std::array<long long,3>> vertices;
    auto key=[](const auto& p,int dx,int dy,int dz){return std::array<long long,3>{std::llround(double(p[0])*1000)+dx,std::llround(double(p[1])*1000)+dy,std::llround(double(p[2])*1000)+dz};};
    auto known=[&](double x,double y,double z){const std::array<double,3> p{x,y,z};
        for(int dx=-1;dx<=1;++dx)for(int dy=-1;dy<=1;++dy)for(int dz=-1;dz<=1;++dz)if(vertices.count(key(p,dx,dy,dz)))return true;return false;};
    std::map<std::pair<int,int>,double> upstream_length,preview_length;
    std::size_t source=0,straight=0,stale_straight=0,arc=0,arc_points=0;
    for(std::size_t mid=2;mid<moves.size();++mid){
        const auto& current=moves[mid];const auto& previous=moves[mid-1];
        // The preview draws wipes too (desktop's Wipe option), like travel.
        if(current.type!=EMoveType::Extrude&&current.type!=EMoveType::Travel&&current.type!=EMoveType::Wipe)continue;
        const std::size_t interpolated=current.is_arc_move_with_interpolation_points()?current.interpolation_points.size():0;
        if(interpolated){++arc;arc_points+=interpolated;}
        else{++straight;if(!current.interpolation_points.empty())++stale_straight;}
        for(std::size_t point=0;point<=interpolated;++point){
            const auto& from=point==0?previous.position:current.interpolation_points[point-1];
            const auto& to=point==interpolated?current.position:current.interpolation_points[point];
            ++source;vertices.insert(key(from,0,0,0));vertices.insert(key(to,0,0,0));
            if(current.type==EMoveType::Extrude)upstream_length[{int(current.extruder_id),int(current.extrusion_role)}]+=(to-from).norm();
        }
    }
    require(straight>0,"Regression fixture did not exercise real straight moves after interpolation");
#ifdef STUDIO_UPSTREAM_COMPACT_ARC_VECTORS
    require(stale_straight==0,"Patched preview must not retain arc vectors on straight moves");
#else
    require(stale_straight>0,"Pristine upstream fixture did not expose retained arc vectors on non-arc moves");
#endif
    require(arc>0&&arc_points>0,"Regression fixture did not exercise real arc interpolation");
    require(source==preview.at("source_segment_count").get<std::size_t>(),"Preview source count does not match upstream viewer geometry");
    std::size_t displayed=0;
    for(const auto& row:preview.at("segments")){
        ++displayed;
        require(known(row[0].get<double>(),row[1].get<double>(),row[2].get<double>())&&known(row[3].get<double>(),row[4].get<double>(),row[5].get<double>()),
                "Preview point is not an upstream viewer point: "+row.dump());
        if(row[9].get<int>()==int(EMoveType::Extrude)){
            const double dx=row[3].get<double>()-row[0].get<double>(),dy=row[4].get<double>()-row[1].get<double>(),dz=row[5].get<double>()-row[2].get<double>();
            preview_length[{row[7].get<int>(),row[8].get<int>()}]+=std::sqrt(dx*dx+dy*dy+dz*dz);
        }
    }
    if(!preview.at("display_only_sampling").get<bool>()){
        for(const auto& [bucket,length]:upstream_length){
            const double shown=preview_length.count(bucket)?preview_length.at(bucket):0;
            require(std::abs(shown-length)<=std::max(0.5,length*0.005),"Preview path length differs for tool "+std::to_string(bucket.first)+
                    " role "+std::to_string(bucket.second)+": "+std::to_string(shown)+" vs "+std::to_string(length));
        }
        require(preview_length.size()==upstream_length.size(),"Preview has a tool/role the upstream viewer does not");
    }
    const auto timeline=verify_preview_timeline(viewer.get_result(),preview,1);
    require(timeline.at("seams").get<std::size_t>()>0,"Regression fixture did not exercise seam markers");
    return {{"timeline",timeline},{"standalone_viewer_moves",moves.size()},{"straight_moves",straight},{"straight_moves_with_stale_arc_vectors",stale_straight},
            {"arc_moves",arc},{"arc_interpolation_points",arc_points},{"source_segments",source},{"display_segments",displayed},
            {"extrusion_buckets",upstream_length.size()}};
}
}

// Fresh output directory required. Uses actual pinned core import/export/slice.
// Redesign batch F: values that differ from the presets (preset_diff /
// preset_modified) and per-object settings (model_settings / object_settings).
void verify_preset_diff_and_object_settings(const document_fs::path& resources,const document_fs::path& output,
                                            const std::function<void(const std::string&)>& passed,bool slice) {
    Studio::Engine engine(resources.string(),(output/"preset-diff-work").string());
    auto execute=[&](json request){engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    auto document=[&](){return execute({{"command","snapshot"},{"mesh",false}}).at("document");};
    auto rejects=[&](json request,const std::string& needle,const std::string& name){
        request["mesh"]=false;
        const auto prior=document();
        std::string message;
        try{const auto result=execute(request);if(result.value("success",true)==false)message=result.value("error",std::string("refused"));}
        catch(const std::exception& error){message=error.what();}
        require(!message.empty(),"Expected rejection: "+name);
        require(message.find(needle)!=std::string::npos,"Rejection says \""+message+"\", expected \""+needle+"\": "+name);
        require(document()==prior,"Rejected command changed the document: "+name);
    };
    const json selection={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},
        {"filaments",{"Generic PLA","Generic PETG"}},{"overrides",{{"curr_bed_type","Textured PEI Plate"}}}};
    auto diff=[&](const json& chosen=json()){
        return execute({{"command","preset_diff"},{"selection",chosen.is_null()?selection:chosen}}).at("preset_diff");};
    auto count=[](const json& d){
        std::size_t n=d["process"]["keys"].size()+d["printer"]["keys"].size();
        for(const auto& f:d["filaments"])n+=f["keys"].size();
        return n;
    };
    auto find=[](const json& rows,const std::string& key)->const json*{
        for(const auto& row:rows)if(row["key"]==key)return &row;
        return nullptr;
    };
    require(execute({{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"Preset diff profile failed");
    {
        const auto scopes=execute({{"command","settings_schema"}}).at("model_scopes").at("object");
        const std::set<std::string> keys(scopes.begin(),scopes.end());
        require(keys.count("wall_loops")&&keys.count("sparse_infill_density")&&keys.count("layer_height")&&keys.count("enable_support")&&
                !keys.count("extruder")&&!keys.count("nozzle_temperature")&&!keys.count("printable_area"),"Object setting keys are wrong");
        passed("settings_schema lists the keys an object can override");
    }
    {
        // The desktop's dependent-setting rules (toggle_print_fff_options),
        // evaluated on this project's settings: read-only, and they follow a
        // changed setting exactly as the desktop's rows would.
        auto rules=[&]{return execute({{"command","setting_rules"},{"relations",true}}).at("setting_rules");};
        auto has=[](const json& list,const std::string& key){return std::find(list.begin(),list.end(),key)!=list.end();};
        const auto before_config=execute({{"command","config"}}).at("config");
        require(execute({{"command","settings"},{"values",{{"enable_support","0"},{"ironing_type","no ironing"}}},{"mesh",false}}).at("success")==true,"Rule fixture settings were refused");
        const auto off=rules();
        require(off.at("available")==true&&!off.contains("missing_inputs"),"Setting rules were not evaluated: "+off.dump().substr(0,300));
        require(has(off["disabled"],"support_type")&&has(off["disabled"],"support_threshold_angle")&&!has(off["disabled"],"enable_support"),
                "Support options are editable while supports are off");
        require(has(off["hidden"],"ironing_pattern")&&has(off["hidden"],"ironing_speed")&&!has(off["hidden"],"ironing_type"),
                "Ironing options are shown without an ironing type");
        require(has(off["controls"].at("enable_support"),"support_type")&&has(off["controls"].at("ironing_type"),"ironing_pattern"),
                "The settings that control others were not found: "+off["controls"].dump().substr(0,300));
        for(const auto& key:off["hidden"])require(!has(off["disabled"],key.get<std::string>()),"A hidden setting is also listed as disabled");
        require(execute({{"command","settings"},{"values",{{"enable_support","1"},{"ironing_type","top"}}},{"mesh",false}}).at("success")==true,"Rule fixture settings were refused");
        const auto on=rules();
        require(!has(on["disabled"],"support_type")&&!has(on["hidden"],"ironing_pattern")&&!has(on["hidden"],"ironing_speed"),
                "Support and ironing options did not follow their controlling settings");
        require(execute({{"command","setting_rules"}}).at("setting_rules").at("controls").empty(),"Relations were computed without being asked for");
        execute({{"command","undo"},{"mesh",false}});execute({{"command","undo"},{"mesh",false}});
        require(execute({{"command","config"}}).at("config")==before_config,"Reading setting rules changed the project's settings");
        passed("setting_rules follows the desktop: supports off greys its options, no ironing hides its options, and each controller lists what it controls");
    }
    {
        // The part tab adds these four controls only for actual modifiers.
        // They must pass the preliminary gate yet still reject every other
        // target, including a mixed multi-target transaction, atomically.
        Studio::Engine scoped(resources.string(),(output/"modifier-scope-work").string());
        auto call=[&](json request){scoped.prepare_operation();return json::parse(scoped.execute(request.dump()));};
        call({{"command","profiles"},{"selection",selection},{"mesh",false}});
        const auto added=call({{"command","add_primitive"},{"kind","cube"},{"size_mm",20},{"mesh",false}}).at("document");
        const auto oid=added["objects"][0]["id"];
        const auto modifier=call({{"command","add_volume"},{"object_id",oid},{"type","modifier"},{"shape","cube"},{"mesh",false}});
        const auto mid=modifier.at("added").at("volume_id");
        const auto solid=modifier.at("document")["objects"][0]["volumes"][0]["id"];
        const json changes={{"periodic_modifier","1"},{"periodic_modifier_skip_layers","2"},
                            {"periodic_modifier_apply_layers","3"},{"modifier_ignore_infill","1"}};
        const auto updated=call({{"command","model_settings"},{"targets",json::array({{{"object_id",oid},{"volume_id",mid}}})},
                                 {"set",changes},{"mesh",false}});
        require(updated.value("changed",false),"modifier-only settings were not applied");
        const auto snap=call({{"command","snapshot"},{"mesh",false}}).at("document");
        auto reject_target=[&](const json& targets,const json& values){
            bool refused=false;try {call({{"command","model_settings"},{"targets",targets},{"set",values},{"mesh",false}});}
            catch(const std::exception&) {refused=true;}
            require(refused && call({{"command","snapshot"},{"mesh",false}}).at("document")==snap,
                    "out-of-scope or invalid modifier edit changed a target");
        };
        reject_target(json::array({{{"object_id",oid}}}),changes);
        reject_target(json::array({{{"object_id",oid},{"volume_id",solid}}}),changes);
        reject_target(json::array({{{"object_id",oid},{"volume_id",mid}},{{"object_id",oid}}}),{{"periodic_modifier_skip_layers","4"}});
        reject_target(json::array({{{"object_id",oid},{"volume_id",mid}}}),{{"periodic_modifier_apply_layers","0"}});
        call({{"command","undo"},{"mesh",false}});
        const auto undone=call({{"command","snapshot"},{"mesh",false}}).at("document");
        require(undone!=snap,"modifier edit did not undo");
        passed("modifier-only options apply exclusively to modifiers with atomic refusal and Undo");
    }
    {
        const auto fresh=diff();
        require(count(fresh)==0,"A fresh project reports preset differences: "+fresh.dump());
        require(fresh["process"]["preset"]=="0.20mm Standard @BBL X1C"&&fresh["printer"]["preset"]=="Bambu Lab X1 Carbon 0.4 nozzle"&&
                fresh["filaments"].size()==2&&fresh["filaments"][1]["index"]==1&&fresh["filaments"][1]["preset"]=="Generic PETG"&&
                fresh["reset_values"].empty(),"Fresh preset diff has the wrong shape: "+fresh.dump());
        const auto alias=execute({{"command","preset_modified"},{"selection",selection}});
        require(alias.contains("preset_modified")&&count(alias["preset_modified"])==0&&!alias.contains("document"),"preset_modified alias differs");
        passed("preset_diff reports nothing on a fresh project (and preset_modified is the same command)");
    }
    {
        // The app's default H2C setup (two nozzles, nozzle variants) is clean too.
        Studio::Engine h2c_engine(resources.string(),(output/"preset-diff-h2c-work").string());
        const json h2c={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},{"filaments",{"Generic PLA @BBL H2C 0.4 nozzle"}},
            {"filament_map",{1}},{"filament_volume_map",{0}},{"filament_map_mode","Auto For Flush"},{"filament_nozzle_map",{1}},
            {"nozzle_volume_types",{0,0}},{"nozzle_configuration",{{{{"volume_type",0},{"count",1}}},{{{"volume_type",0},{"count",6}}}}},
            {"overrides",{{"curr_bed_type","Textured PEI Plate"}}}};
        auto run=[&](json request){h2c_engine.prepare_operation();return json::parse(h2c_engine.execute(request.dump()));};
        require(run({{"command","profiles"},{"selection",h2c},{"mesh",false}}).at("success")==true,"H2C preset diff profile failed");
        const auto fresh=run({{"command","preset_diff"},{"selection",h2c}}).at("preset_diff");
        require(count(fresh)==0,"A fresh H2C project reports preset differences: "+fresh.dump());
        // Reapplying the same presets (the sidebar's routing-preserving path)
        // keeps an edit, and it is still reported.
        require(run({{"command","settings"},{"values",{{"wall_loops","4"}}},{"mesh",false}}).at("success")==true,"H2C edit failed");
        require(run({{"command","profiles"},{"selection",h2c},{"preserve_routing_scope",true},{"mesh",false}}).at("success")==true,"H2C reapply failed");
        const auto kept=run({{"command","preset_diff"},{"selection",h2c}}).at("preset_diff");
        require(count(kept)==1&&kept["process"]["keys"][0]["key"]=="wall_loops"&&kept["process"]["keys"][0]["value"]=="4","H2C edit not reported: "+kept.dump());
        passed("preset_diff: the default two-nozzle H2C setup is clean and a kept edit is reported");
    }
    const auto base=json::parse(execute({{"command","config"}}).at("config").dump());
    const auto loops=base.at("wall_loops").get<std::string>();
    const auto temperatures=base.at("nozzle_temperature").get<std::string>();
    const auto second_temperature=temperatures.substr(temperatures.find(',')+1);
    require(loops!="3","Fixture already uses 3 walls");
    execute({{"command","settings"},{"values",{{"wall_loops","3"},{"nozzle_temperature","221,"+second_temperature}}},{"mesh",false}});
    {
        const auto before=document()["revision"];
        const auto edited=diff();
        require(document()["revision"]==before&&edited["revision"]==before,"preset_diff changed the revision");
        const auto* walls=find(edited["process"]["keys"],"wall_loops");
        require(walls&&(*walls)["value"]=="3"&&(*walls)["preset_value"]==loops&&edited["process"]["keys"].size()==1,
                "wall_loops not reported with its preset value: "+edited.dump());
        const auto* first=find(edited["filaments"][0]["keys"],"nozzle_temperature");
        require(first&&(*first)["value"]=="221"&&(*first)["preset_value"]==temperatures.substr(0,temperatures.find(','))&&
                (*first)["reset_value"]==temperatures,"Per-filament key not reported with its index: "+edited.dump());
        require(!find(edited["filaments"][1]["keys"],"nozzle_temperature")&&count(edited)==2,"Unedited filament reported: "+edited.dump());
        require(edited["reset_values"]["wall_loops"]==loops&&edited["reset_values"]["nozzle_temperature"]==temperatures,"Reset values wrong: "+edited.dump());
        passed("preset_diff reports process keys with the preset value and per-filament keys with their index, read-only");
        // Reset to preset: one settings command with the reset values, one undo step.
        const auto reset=execute({{"command","settings"},{"values",edited["reset_values"]},{"mesh",false}});
        require(reset.at("success")==true&&count(diff())==0,"Reset to the preset values left differences: "+diff().dump());
        require(execute({{"command","undo"},{"mesh",false}}).at("changed")==true&&count(diff())==2,"Undo did not restore both edits in one step");
        execute({{"command","redo"},{"mesh",false}});
        require(count(diff())==0,"Redo did not reset again");
        passed("reset to preset is one settings command and one undo step");
    }
    // Per-object settings on an imported cube.
    const auto opened=execute({{"command","open"},{"path",(output/"cube.obj").string()},{"mesh",false}}).at("document");
    const auto oid=opened["objects"][0]["id"].get<std::string>();
    {
        const auto before=document();
        const auto set=execute({{"command","object_settings"},{"object_id",oid},{"set",{{"wall_loops","4"},{"sparse_infill_density","35%"}}},{"mesh",false}});
        require(set.at("success")==true&&set["changed"]==true&&set["model_settings"]["targets"]==1,"object_settings set failed: "+set.dump());
        const auto& config=set["document"]["objects"][0]["config"];
        require(config["wall_loops"]=="4"&&config["sparse_infill_density"]=="35%","Object config not changed: "+config.dump());
        require(set["document"]["revision"]!=before["revision"]&&set["document"]["can_undo"]==true,"object_settings is not an undoable edit");
        require(count(diff())==0,"Object settings changed the global preset difference");
        const auto removed=execute({{"command","object_settings"},{"object_id",oid},{"remove",{"wall_loops"}},{"mesh",false}});
        const auto& after=removed["document"]["objects"][0]["config"];
        require(removed["changed"]==true&&!after.contains("wall_loops")&&after["sparse_infill_density"]=="35%","object_settings remove failed: "+after.dump());
        const auto revision=removed["document"]["revision"];
        const auto again=execute({{"command","object_settings"},{"object_id",oid},{"remove",{"wall_loops"}},{"mesh",false}});
        require(again["changed"]==false&&again["document"]["revision"]==revision,"Removing a missing key made an edit");
        require(execute({{"command","undo"},{"mesh",false}}).at("document")["objects"][0]["config"]["wall_loops"]=="4","Undo did not restore the removed key");
        const auto undone=execute({{"command","undo"},{"mesh",false}}).at("document")["objects"][0]["config"];
        require(!undone.contains("wall_loops")&&!undone.contains("sparse_infill_density"),"Undo did not restore the object's config in one step");
        require(execute({{"command","redo"},{"mesh",false}}).at("document")["objects"][0]["config"]["wall_loops"]=="4","Redo lost the object settings");
        // The general form: one target, nil-only vectors erase, reset keeps the filament.
        const auto general=execute({{"command","model_settings"},{"targets",{{{"object_id",oid}}}},{"set",{{"enable_support","1"}}},{"erase",{"sparse_infill_density"}},{"mesh",false}});
        const auto& g=general["document"]["objects"][0]["config"];
        require(general["changed"]==true&&g["enable_support"]=="1"&&!g.contains("sparse_infill_density")&&g["wall_loops"]=="4","model_settings failed: "+g.dump());
        const auto cleared=execute({{"command","model_settings"},{"targets",{{{"object_id",oid}}}},{"reset",true},{"mesh",false}});
        const auto& c=cleared["document"]["objects"][0]["config"];
        require(cleared["changed"]==true&&!c.contains("wall_loops")&&!c.contains("enable_support")&&c.contains("extruder"),"reset did not keep only the filament: "+c.dump());
        passed("object_settings set and remove change the object's config, one undo step each, and undo restores");
    }
    rejects({{"command","object_settings"},{"object_id",oid},{"set",{{"extruder","2"}}}},"filament menu","object extruder");
    rejects({{"command","object_settings"},{"object_id",oid},{"remove",{"extruder"}}},"filament menu","object extruder removal");
    rejects({{"command","object_settings"},{"object_id",oid},{"set",{{"nozzle_temperature","220,220"}}}},"can't be changed per object","filament key");
    rejects({{"command","object_settings"},{"object_id",oid},{"set",{{"wall_loops","-3"}}}},"wall_loops","negative walls");
    rejects({{"command","object_settings"},{"object_id",oid},{"set",{{"wall_loops",3}}}},"serialized string","unserialized value");
    rejects({{"command","object_settings"},{"object_id",oid},{"set",{{"layer_height","0.9"}}}},"Layer height must be between","layer height above the nozzle");
    rejects({{"command","object_settings"},{"object_id","999999"},{"set",{{"wall_loops","3"}}}},"","unknown object");
    rejects({{"command","object_settings"},{"object_id",oid}},"Choose a setting","empty change");
    rejects({{"command","model_settings"},{"targets",{{{"object_id",oid},{"volume_id","999999"}}}},{"set",{{"wall_loops","3"}}}},"Part ID is no longer present","unknown part target");
    rejects({{"command","model_settings"},{"targets",{{{"object_id",oid},{"range",{0,2}}}}},{"set",{{"wall_loops","3"}}}},"is gone","a height range the object doesn't have");
    passed("object_settings refuses the filament, non-object keys, bad values, unknown parts and height ranges without changing the project");
    {
        const auto tall=execute({{"command","object_settings"},{"object_id",oid},{"set",{{"layer_height","0.12"},{"wall_loops","5"}}},{"mesh",false}});
        require(tall["changed"]==true&&tall["document"]["objects"][0]["config"]["layer_height"]=="0.12","Object layer height not set");
        if(slice){
            const auto sliced=execute({{"command","slice"},{"output_directory",(output/"object-settings-slice").string()},{"workers",2},{"mesh",false}});
            require(sliced["success"]==true,"A project with object settings failed to slice: "+sliced.value("error",std::string()));
            require(sliced["report"]["model_layer_count"].get<int>()>=80,"Object layer height was not used: "+sliced["report"]["model_layer_count"].dump());
            passed("a slice uses the object's own layer height");
        }
    }
}

// H2C nozzle grouping editor (Milestone 1b): manual grouping and the Vortek
// hotend type are written to the active plate, undo, survive save/reopen as
// desktop plate metadata, and slicing honours them; estimates are private;
// TPU on the left is refused like desktop; Convenience uses printer context.
void verify_nozzle_grouping(const document_fs::path& resources,const document_fs::path& output,
                            const std::function<void(const std::string&)>& passed,bool slice) {
    const auto cube=output/"cube.obj";
    auto session=[&](const std::string& name){return std::make_unique<Studio::Engine>(resources.string(),(output/name).string());};
    auto run=[](Studio::Engine& engine,json request){request["mesh"]=false;engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    auto routes=[&](Studio::Engine& engine){return run(engine,{{"command","config"}}).at("routing");};
    auto revision=[&](Studio::Engine& engine){return run(engine,{{"command","snapshot"}}).at("document").at("revision").get<std::uint64_t>();};
    json h2c={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},
        {"filaments",{"Generic PLA @BBL H2C 0.4 nozzle","Generic PETG @BBL H2C 0.4 nozzle","Generic TPU @BBL H2C 0.4 nozzle"}},
        {"filament_map_mode","Manual"},{"filament_map",{1,2,2}},{"filament_volume_map",{0,0,0}},
        {"nozzle_configuration",{{{{"volume_type",0},{"count",1}}},{{{"volume_type",0},{"count",2}},{{"volume_type",1},{"count",4}}}}},
        {"overrides",{{"curr_bed_type","Textured PEI Plate"}}}};
    auto with=[&](std::vector<int> map,std::vector<int> flows,const std::string& mode="Manual"){
        auto value=h2c;value["filament_map"]=map;value["filament_volume_map"]=flows;value["filament_map_mode"]=mode;return value;};
    auto engine=session("grouping-work");
    const auto composed=run(*engine,{{"command","profiles"},{"selection",h2c}});
    require(composed.at("success")==true,"H2C grouping profile failed: "+composed.value("error",std::string()));
    h2c=composed.at("profile").at("selection");
    run(*engine,{{"command","open"},{"path",cube.string()}});
    const auto second=run(*engine,{{"command","add_primitive"},{"kind","cube"},{"size_mm",20}});
    run(*engine,{{"command","object_filament"},{"object_id",second.at("added").at("object_id")},{"filament",2}});

    // Moving PETG to the left nozzle writes the plate's routing; undo and redo restore it.
    require(run(*engine,{{"command","routing"},{"selection",with({1,1,2},{0,0,0})}}).at("success")==true,"Manual grouping edit failed");
    auto current=routes(*engine);
    require(current.at("effective_config").at("filament_map")=="1,1,2"&&current.at("effective_config").at("filament_map_mode")=="Manual",
            "Manual grouping did not apply: "+current.at("effective_config").value("filament_map",std::string()));
    require(current.at("plate_overrides").at("filament_map")=="1,1,2","Grouping was not stored on the active plate");
    require(current.at("machine_context")==false,"A fresh session reported printer context");
    run(*engine,{{"command","undo"}});
    require(routes(*engine).at("effective_config").at("filament_map")=="1,2,2","Undo did not restore the grouping");
    run(*engine,{{"command","redo"}});
    require(routes(*engine).at("effective_config").at("filament_map")=="1,1,2","Redo did not reapply the grouping");
    passed("nozzle grouping: a manual move writes the plate's filament_map and undoes");

    // The Vortek hotend type (filament_volume_map) is chosen per filament on the right.
    require(run(*engine,{{"command","routing"},{"selection",with({1,2,2},{0,1,0})}}).at("success")==true,"Hotend type edit failed");
    current=routes(*engine);
    require(current.at("effective_config").at("filament_volume_map")=="0,1,0","Hotend type did not apply");
    const auto saved=output/"grouping.3mf";
    run(*engine,{{"command","save"},{"path",saved.string()}});
    auto reopened=session("grouping-reopen-work");
    run(*reopened,{{"command","open"},{"path",saved.string()}});
    const auto restored=routes(*reopened);
    require(restored.at("effective_config").at("filament_map")=="1,2,2"&&restored.at("effective_config").at("filament_volume_map")=="0,1,0"&&
            restored.at("effective_config").at("filament_map_mode")=="Manual","Grouping did not survive save and reopen: "+restored.at("effective_config").dump().substr(0,200));
    passed("nozzle grouping: mode, sides and hotend types survive 3MF save and reopen");

    // Explicit logical-group authoring uses the desktop global field, while
    // routing remains plate scoped. It must never write a private plate key.
    auto manual=session("grouping-manual-ids-work");
    require(run(*manual,{{"command","profiles"},{"selection",h2c}}).at("success")==true,"Manual group setup failed");
    run(*manual,{{"command","open"},{"path",cube.string()}});
    const auto other=run(*manual,{{"command","add_primitive"},{"kind","cube"},{"size_mm",20}});
    run(*manual,{{"command","object_filament"},{"object_id",other.at("added").at("object_id")},{"filament",2}});
    auto nozzles=with({2,2,2},{0,0,0},"Nozzle Manual");nozzles["filament_nozzle_map"]={37,99,99};
    auto refused=[&](Studio::Engine& target,json request){
        bool rejected=false;try{rejected=run(target,request).value("success",true)==false;}catch(const std::exception&){rejected=true;}
        require(rejected,"Unsafe manual-group edit was accepted");
    };
    const auto before_groups=routes(*manual);const auto before_revision=revision(*manual);
    refused(*manual,{{"command","routing"},{"selection",nozzles}});
    require(revision(*manual)==before_revision&&routes(*manual)==before_groups,"Implicit project-group edit changed state");
    refused(*manual,{{"command","routing"},{"selection",nozzles},{"edit_global_nozzle_groups",true},{"expected_revision",before_revision+1}});
    require(revision(*manual)==before_revision&&routes(*manual)==before_groups,"Stale project-group edit changed state");
    require(run(*manual,{{"command","routing"},{"selection",nozzles},{"edit_global_nozzle_groups",true},{"expected_revision",before_revision}}).at("success")==true,
            "Explicit manual-group authoring failed");
    const auto authored=routes(*manual);
    require(authored.at("global").at("filament_nozzle_map")=="37,99,99"&&
            !authored.at("plate_overrides").contains("filament_nozzle_map")&&
            authored.at("effective_config").at("filament_map_mode")=="Nozzle Manual","Manual IDs have the wrong serialization scope");
    run(*manual,{{"command","undo"}});require(routes(*manual)==before_groups,"Group undo did not restore exact routing");
    run(*manual,{{"command","redo"}});require(routes(*manual)==authored,"Group redo did not restore exact routing");
    const auto authored_revision=revision(*manual);
    require(run(*manual,{{"command","routing"},{"selection",nozzles},{"edit_global_nozzle_groups",true}}).at("success")==true&&
            revision(*manual)==authored_revision,"Unchanged group authoring added an undo step");
    auto too_many=nozzles;too_many["filament_nozzle_map"]={37,99,101};
    refused(*manual,{{"command","routing"},{"selection",too_many},{"edit_global_nozzle_groups",true}});
    auto mixed=nozzles;mixed["filament_map"]={1,2,2};mixed["filament_nozzle_map"]={99,99,37};
    refused(*manual,{{"command","routing"},{"selection",mixed},{"edit_global_nozzle_groups",true}});
    require(revision(*manual)==authored_revision&&routes(*manual)==authored,"Invalid group capacity/identity changed the document");
    const auto manual_file=output/"manual-nozzle-groups.3mf";
    require(run(*manual,{{"command","save"},{"path",manual_file.string()}}).at("success")==true,"Manual group save failed");
    auto manual_reopen=session("grouping-manual-ids-reopen");
    require(run(*manual_reopen,{{"command","open"},{"path",manual_file.string()}}).at("success")==true,"Manual group reopen failed");
    const auto reopened_groups=routes(*manual_reopen);
    require(reopened_groups.at("global").at("filament_nozzle_map")=="37,99,99"&&
            reopened_groups.at("effective_config").at("filament_map_mode")=="Nozzle Manual"&&
            reopened_groups.at("effective_config").at("filament_map")=="2,2,2"&&
            !reopened_groups.at("plate_overrides").contains("filament_nozzle_map"),"Manual groups did not survive desktop-compatible 3MF");
    // Adding a plate does not grant permission to rewrite another plate's manual groups.
    run(*manual,{{"command","plate_add"}});run(*manual,{{"command","plate_select"},{"plate",1}});
    const auto two_plate_before=run(*manual,{{"command","snapshot"}}).at("document");
    auto regrouped=nozzles;regrouped["filament_nozzle_map"]={99,37,37};
    refused(*manual,{{"command","routing"},{"selection",regrouped},{"edit_global_nozzle_groups",true}});
    require(run(*manual,{{"command","snapshot"}}).at("document")==two_plate_before,"Another plate's manual groups were changed");
    passed("nozzle grouping: logical IDs author atomically, undo/reopen exactly, and reject capacity, stale revision and cross-plate changes");
    if(!slice)return;

    const auto manual_slice=run(*manual_reopen,{{"command","slice"},{"output_directory",(output/"manual-groups-slice").string()},{"workers",2}});
    require(manual_slice.at("success")==true,"Manual-group slice failed: "+manual_slice.value("error",std::string()));
    const auto& completed=manual_slice.at("report").at("routing");
    require(completed.at("manual_assignments_verified")==true,"Manual-group identities were not verified");
    std::map<int,std::set<int>> actual_groups;
    for(const auto& material:completed.at("completed"))for(const auto& nozzle:material.at("nozzles"))
        actual_groups[material.at("material").get<int>()].insert(nozzle.at("nozzle_group").get<int>());
    require(!actual_groups[1].empty()&&!actual_groups[2].empty(),"Manual-group slice omitted a used material");
    for(const auto id:actual_groups[1])require(actual_groups[2].count(id)==0,"Distinct same-flow groups collapsed in completed G-code");
    // A private estimate can compare another valid grouping without persisting IDs.
    const auto estimate_before=routes(*manual_reopen);const auto estimate_revision=revision(*manual_reopen);
    auto joined=nozzles;joined["filament_nozzle_map"]={37,37,37};
    const auto estimated=run(*manual_reopen,{{"command","routing_estimate"},{"selection",joined}}).at("estimate");
    require(estimated.at("available")==true,"Private manual-group estimate failed: "+estimated.dump());
    require(routes(*manual_reopen)==estimate_before&&revision(*manual_reopen)==estimate_revision,"Estimate persisted its private group IDs");
    passed("nozzle grouping: distinct same-flow identities survive slicing and proposed group estimates stay private");

    // Slicing honours the grouping and its hotend types.
    const auto sliced=run(*reopened,{{"command","slice"},{"output_directory",(output/"grouping-slice").string()},{"workers",2}});
    require(sliced.at("success")==true,"Grouped H2C plate failed to slice: "+sliced.value("error",std::string()));
    const auto& routing=sliced.at("report").at("routing");
    require(routing.at("manual_assignments_verified")==true,"Manual grouping was not verified");
    for(const auto& row:routing.at("completed")){
        const auto material=row.at("material").get<int>();const auto& nozzle=row.at("nozzles")[0];
        if(material==1)require(nozzle.at("logical_extruder")==1,"Filament 1 left the left nozzle");
        if(material==2)require(nozzle.at("logical_extruder")==2&&nozzle.at("volume_type")==1,"Filament 2 did not use the right High Flow hotend");
    }
    require(sliced.at("report").at("grouping_stats").at("current").contains("flush_g"),"Slice report has no grouping statistics");
    passed("nozzle grouping: slicing honours the sides and hotend types");

    // Estimates slice privately: no revision, no settings change; a repeat is cached.
    const auto before=revision(*engine);const auto settings=run(*engine,{{"command","config"}}).at("config");
    const auto right=run(*engine,{{"command","routing_estimate"},{"selection",with({1,2,2},{0,0,0})}}).at("estimate");
    const auto left=run(*engine,{{"command","routing_estimate"},{"selection",with({1,1,2},{0,0,0})}}).at("estimate");
    require(right.at("available")==true&&left.at("available")==true,"Grouping estimates failed: "+right.dump()+left.dump());
    require(right.at("seconds").get<double>()>0&&left.at("seconds").get<double>()>0,"Estimates have no time");
    require(right.at("sides")[1]==2&&left.at("sides")[1]==1,"Estimates did not slice the proposed sides");
    require(right.at("flush_g").get<double>()>=0&&right.contains("best")&&right.at("cached")==false,"Estimate shape is incomplete");
    const auto again=run(*engine,{{"command","routing_estimate"},{"selection",with({1,2,2},{0,0,0})}}).at("estimate");
    require(again.at("cached")==true&&again.at("seconds")==right.at("seconds"),"A repeated estimate was not cached");
    require(revision(*engine)==before&&run(*engine,{{"command","config"}}).at("config")==settings,"An estimate changed the project");
    passed("nozzle grouping: estimates are private, report time and flush, and are cached");

    // TPU may only print on the right nozzle (filament_printable), as desktop refuses.
    auto tpu=session("grouping-tpu-work");
    require(run(*tpu,{{"command","profiles"},{"selection",h2c}}).at("success")==true,"TPU profile failed");
    const auto tpu_doc=run(*tpu,{{"command","open"},{"path",cube.string()}}).at("document");
    run(*tpu,{{"command","object_filament"},{"object_id",tpu_doc.at("objects")[0].at("id")},{"filament",3}});
    std::string refusal;
    try{const auto moved=run(*tpu,{{"command","routing"},{"selection",with({1,2,1},{0,0,0})}});if(moved.value("success",true)==false)refusal=moved.value("error",std::string());}
    catch(const std::exception& error){refusal=error.what();}
    if(refusal.empty()){
        const auto refused=run(*tpu,{{"command","slice"},{"output_directory",(output/"grouping-tpu-left").string()},{"workers",2}});
        require(refused.at("success")==false,"TPU on the left nozzle was sliced");
        refusal=refused.value("error",std::string());
        require(refusal.find("can't print filament 3")!=std::string::npos,"TPU refusal is unclear: "+refusal);
    }
    passed("nozzle grouping: TPU on the left nozzle is refused ("+refusal.substr(0,80)+")");

    // Convenience needs the printer's loaded filaments; with them it slices.
    require(run(*engine,{{"command","routing"},{"selection",with({1,2,2},{0,0,0},"Auto For Match")}}).at("success")==true,"Convenience edit failed");
    const auto blocked=run(*engine,{{"command","slice"},{"output_directory",(output/"grouping-match-blocked").string()},{"workers",2}});
    require(blocked.at("success")==false&&blocked.value("error",std::string()).find("filaments loaded in the printer")!=std::string::npos,
            "Convenience sliced without printer context: "+blocked.value("error",std::string()));
    const json spools=json::array({json::array({{{"type","PLA"},{"color","#FFFFFF"},{"tray","A1"}}}),
                                   json::array({{{"type","PETG"},{"color","#202020"},{"tray","B1"}},{{"type","TPU"},{"color","#FF0000"},{"tray","Ext"}}})});
    const auto prior=revision(*engine);
    require(run(*engine,{{"command","machine_filaments"},{"extruders",spools}}).at("changed")==true,"Printer context was not taken");
    require(revision(*engine)!=prior&&routes(*engine).at("machine_context")==true,"Printer context did not invalidate slices");
    require(run(*engine,{{"command","machine_filaments"},{"extruders",spools}}).at("changed")==false,"Unchanged printer context bumped the revision");
    const auto matched=run(*engine,{{"command","slice"},{"output_directory",(output/"grouping-match").string()},{"workers",2}});
    require(matched.at("success")==true,"Convenience failed with printer context: "+matched.value("error",std::string()));
    require(matched.at("report").at("routing").at("mode")=="Auto For Match","Convenience slice used another mode");
    bool rejected=false;
    try{const auto bad=run(*engine,{{"command","machine_filaments"},{"extruders",json::array({json::array({{{"type","PLA"},{"color","red"},{"tray","A1"}}})})}});rejected=bad.value("success",true)==false;}
    catch(const std::exception&){rejected=true;}
    require(rejected,"A malformed printer colour was accepted");
    const auto completed_revision=revision(*engine);
    require(run(*engine,{{"command","machine_filaments"},{"extruders",json::array()}}).at("changed")==true&&routes(*engine).at("machine_context")==false,"Printer context did not clear");
    require(revision(*engine)==completed_revision,"Temporary report loss invalidated the completed preview");
    const auto disconnected=run(*engine,{{"command","slice"},{"output_directory",(output/"grouping-match-disconnected").string()},{"workers",2}});
    require(disconnected.at("success")==false&&disconnected.value("error",std::string()).find("filaments loaded in the printer")!=std::string::npos,
            "A new Convenience slice used unavailable printer context");
    require(run(*engine,{{"command","machine_filaments"},{"extruders",spools}}).at("changed")==true&&revision(*engine)==completed_revision,
            "Restoring the same inventory invalidated the completed preview");
    auto changed_spools=spools; changed_spools[0][0]["color"]="#808080";
    require(run(*engine,{{"command","machine_filaments"},{"extruders",changed_spools}}).at("changed")==true&&revision(*engine)!=completed_revision,
            "A genuine filament change did not invalidate the completed slice");
    passed("nozzle grouping: Convenience slices only with the printer's loaded filaments");
}


void verify_transform_bed_settlement(const document_fs::path& resources,const document_fs::path& output,
                                     const Slic3r::DynamicPrintConfig& config,const json& provenance,
                                     const std::function<void(const std::string&)>& passed,bool slice) {
    const auto base_path=output/"transform-bed-base.3mf", input=output/"transform-bed-two-instances.3mf";
    {
        Studio::DocumentSession seed;seed.configure_paths(resources.string(),(output/"transform-bed-seed").string());
        seed.apply_config(config,provenance.dump());seed.import_file((output/"cube.obj").string());seed.save_project(base_path.string());
        ArchiveModel fixture(base_path);auto* object=fixture.model.objects.at(0);
        auto* second=object->add_instance(*object->instances.at(0));second->set_offset(second->get_offset()+Slic3r::Vec3d(30,0,0));
        require(fixture.plates.size()==1,"Bed transform fixture has one plate");
        // The imported base may have no explicit plate membership. Assign
        // both instances, including the below-bed negative-control instance.
        fixture.plates[0]->objects_and_instances = {{0,0},{0,1}};fixture.save(input);
    }
    Studio::Engine engine(resources.string(),(output/"transform-bed-engine").string());
    auto run=[&](json request){engine.prepare_operation();auto result=json::parse(engine.execute(request.dump()));
        require(result.value("success",false),result.value("error",std::string("Transform command failed")));return result;};
    const auto original=run({{"command","open"},{"path",input.string()},{"mesh",false}}).at("document");
    require(original["objects"].size()==1&&original["objects"][0]["instances"].size()==2,"Bed fixture lost its two instances");
    auto snapshot=[&]{return run({{"command","snapshot"},{"mesh",false}}).at("document");};
    auto pose=[&](const json& document,std::size_t index=0){return document["objects"][0]["instances"][index];};
    const auto oid=original["objects"][0]["id"].get<std::string>();
    const auto first=pose(original), other=pose(original,1);
    const auto members=original.at("plate_view").at("plates").at(0).at("instances");
    require(members.is_array() && members.size()==2 &&
            std::set<std::string>{members[0].at("instance_id").get<std::string>(),members[1].at("instance_id").get<std::string>()} ==
                std::set<std::string>{first.at("id").get<std::string>(),other.at("id").get<std::string>()},
            "Both fixture instances must belong to the plate being packaged");
    auto request=[&](const json& instance){return json{{"command","transform"},{"object_id",oid},{"instance_id",instance["id"]},
        {"offset_mm",instance["offset_mm"]},{"rotation_degrees",instance["rotation_degrees"]},{"scale",instance["scale"]},{"mesh",false}};};
    auto min_z=[&](const json& document,std::size_t index=0){return pose(document,index)["bounds"]["min"][2].get<double>();};
    auto scale=request(first);scale["scale"]=json::array({1.01,1.01,1.01});
    require(std::abs(min_z(original))<1e-7,"Cube fixture must start on the bed");
    const auto unflagged=run(scale).at("document");
    require(pose(unflagged)["offset_mm"]==first["offset_mm"]&&min_z(unflagged)<-0.01,
            "Default transform must preserve absolute offset and reproduce the unchanged-offset scale regression");
    if(slice) {
        engine.prepare_operation();const auto rejected=json::parse(engine.execute(json{{"command","slice_package"},{"plate",0},
            {"output_directory",(output/"transform-bed-rejected").string()},{"workers",2},{"expected_revision",unflagged["revision"]},{"mesh",false}}.dump()));
        // 13 Nov 2026: a part left under the bed packages as on desktop, whose thumbnail shader
        // simply draws nothing below the bed (thumbnail.fs). It used to stop the print file.
        require(rejected.value("success",false)&&rejected.contains("package_path"),
                rejected.value("error",std::string("A part left under the bed must still package, its picture cut at the bed")));
    }
    require(run({{"command","undo"},{"mesh",false}})["document"]["objects"]==original["objects"],"Unflagged scale Undo failed");
    scale["settle_on_bed"]=true;
    const auto scaled=run(scale).at("document");
    require(std::abs(min_z(scaled))<1e-7&&pose(scaled)["offset_mm"][2].get<double>()>first["offset_mm"][2].get<double>()+0.01,
            "Opt-in 1.01 scale did not settle its authoritative Z offset");
    require(pose(scaled,1)==other&&pose(scaled)["mirror"]==first["mirror"],"Scale settlement changed the other instance or mirror");
    require(run({{"command","undo"},{"mesh",false}})["document"]["objects"]==original["objects"],"Scale and settlement must be one Undo");
    require(run({{"command","redo"},{"mesh",false}})["document"]["objects"]==scaled["objects"],"Redo did not retain settled offset");
    run({{"command","undo"},{"mesh",false}});
    auto rotation=request(first);rotation["rotation_degrees"]=json::array({37,0,0});rotation["settle_on_bed"]=true;
    const auto rotated=run(rotation).at("document");
    require(std::abs(min_z(rotated))<1e-7&&pose(rotated,1)==other,"X rotation must settle only the chosen instance");
    require(run({{"command","undo"},{"mesh",false}})["document"]["objects"]==original["objects"],"Rotate and settlement must be one Undo");
    passed("transform: opt-in scale/rotate settle only the target instance, preserve mirror and form one Undo/Redo step");
    auto fly=request(first);auto raised=first["offset_mm"].get<std::array<double,3>>();raised[2]+=2;fly["offset_mm"]=raised;fly["settle_on_bed"]=false;
    const auto flying=run(fly).at("document");
    require(std::abs(min_z(flying)-2)<1e-7&&pose(flying)["offset_mm"]==fly["offset_mm"],"Explicit positive Move Z was incorrectly settled");
    auto fly_scale=request(pose(flying));fly_scale["scale"]=json::array({1.01,1.01,1.01});fly_scale["settle_on_bed"]=true;
    require(std::abs(min_z(run(fly_scale).at("document")))<1e-7,"Desktop scaling must return a flying instance to the bed");
    run(request(first));
    auto move=request(first);auto offset=first["offset_mm"].get<std::array<double,3>>();offset[2]-=1;move["offset_mm"]=offset;move["settle_on_bed"]=false;
    const auto sunk=run(move).at("document");require(std::abs(min_z(sunk)+1)<1e-7,"Explicit Move Z was incorrectly settled");
    auto sunk_scale=request(pose(sunk));sunk_scale["scale"]=json::array({1.01,1.01,1.01});sunk_scale["settle_on_bed"]=true;
    const auto still_sunk=run(sunk_scale).at("document");
    require(min_z(still_sunk)<-1&&pose(still_sunk)["offset_mm"]==pose(sunk)["offset_mm"],"An intentionally sunk instance must remain sunk");
    auto rise=request(pose(still_sunk));rise["scale"]=json::array({0.5,0.5,0.5});rise["settle_on_bed"]=true;
    require(std::abs(min_z(run(rise).at("document")))<1e-7,"A formerly sunk instance lifted above the threshold must settle");
    for(const double previous_min:{double(Slic3r::SINKING_Z_THRESHOLD)+0.0001,double(Slic3r::SINKING_Z_THRESHOLD)-0.0001}) {
        auto place=request(first);auto at=first["offset_mm"].get<std::array<double,3>>();at[2]+=previous_min;place["offset_mm"]=at;
        const auto placed=run(place).at("document");auto changed=request(pose(placed));changed["scale"]=json::array({1.01,1.01,1.01});changed["settle_on_bed"]=true;
        const auto after=run(changed).at("document");
        if(previous_min>=Slic3r::SINKING_Z_THRESHOLD)require(std::abs(min_z(after))<1e-7,"Near-bed threshold must settle");
        else require(pose(after)["offset_mm"]==pose(placed)["offset_mm"]&&min_z(after)<previous_min,"Below threshold must preserve deliberate sinking");
    }
    run(request(first));
    const auto mirrored=run({{"command","mirror"},{"object_id",oid},{"instance_id",first["id"]},{"axis",0},{"mesh",false}}).at("document");
    auto mirrored_scale=request(pose(mirrored));mirrored_scale["scale"]=json::array({1.01,1.01,1.01});mirrored_scale["settle_on_bed"]=true;
    const auto mirrored_after=run(mirrored_scale).at("document");
    require(pose(mirrored_after)["mirror"]==pose(mirrored)["mirror"]&&std::abs(min_z(mirrored_after))<1e-7,"Settlement dropped an existing mirror");
    passed("transform: explicit Z, deliberate sinking, exact desktop threshold and existing mirrors remain intact");
    const auto valid=snapshot();
    for(const auto& invalid:std::vector<json>{nullptr,0,1,"true",json::array(),json::object()}) {
        auto bad=request(pose(valid));bad["settle_on_bed"]=invalid;
        reject([&]{run(bad);},"nonboolean settle_on_bed");
        const auto unchanged=snapshot();require(unchanged["objects"]==valid["objects"]&&unchanged["revision"]==valid["revision"],"Malformed flag changed native state");
    }
    Studio::Engine grouped(resources.string(),(output/"transform-bed-batch").string());
    auto batch_run=[&](json value){grouped.prepare_operation();auto result=json::parse(grouped.execute(value.dump()));
        require(result.value("success",false),result.value("error",std::string("Batch failed")));return result;};
    const auto batch_before=batch_run({{"command","open"},{"path",input.string()},{"mesh",false}}).at("document");
    auto a=request(pose(batch_before)),b=request(pose(batch_before,1));
    a["object_id"]=batch_before["objects"][0]["id"];b["object_id"]=batch_before["objects"][0]["id"];
    a["scale"]=json::array({1.01,1.01,1.01});b["scale"]=json::array({1.02,1.02,1.02});
    a["settle_on_bed"]=true;b["settle_on_bed"]="true";
    reject([&]{batch_run({{"command","batch"},{"ops",json::array({a,b})},{"label","Invalid settling group"},{"mesh",false}});},"invalid batch settle flag");
    const auto rolled=batch_run({{"command","snapshot"},{"mesh",false}}).at("document");
    require(rolled["objects"]==batch_before["objects"]&&rolled["can_undo"]==batch_before["can_undo"],"Rejected batch retained a settlement or Undo step");
    b["settle_on_bed"]=true;
    const auto batch_after=batch_run({{"command","batch"},{"ops",json::array({a,b})},{"label","Scale on bed"},{"mesh",false}}).at("document");
    require(std::abs(min_z(batch_after))<1e-7&&std::abs(min_z(batch_after,1))<1e-7,"Both batch transform flags must reach native settlement");
    require(batch_run({{"command","undo"},{"mesh",false}})["document"]["objects"]==batch_before["objects"],"Grouped settlement is not one Undo");
    require(batch_run({{"command","redo"},{"mesh",false}})["document"]["objects"]==batch_after["objects"],"Grouped redo changed settled poses");
    passed("transform: direct/batch flag schema is strict, rejected batches roll back, grouped settlement is one Undo");
    if(slice) {
        const auto current=batch_run({{"command","snapshot"},{"mesh",false}}).at("document");
        const auto completed=batch_run({{"command","slice_package"},{"plate",0},{"output_directory",(output/"transform-bed-package").string()},
            {"workers",2},{"expected_revision",current["revision"]},{"mesh",false}});
        require(completed.contains("package_path")&&completed["package_receipt"]["structurally_verified"]==true,
                "Settled scales must produce the strict verified package, not preview-only fallback");
        passed("transform: settled 1.01 scales pass unchanged strict below-bed thumbnail and package verification");
    }
}

// Speed paths (UX backlog "Speed and responsiveness"): meshes travel only when
// the display geometry changes, simplified display meshes are cached, the
// automatic recovery copy skips the reopen check, G-code progress moves.
void verify_speed_paths(const document_fs::path& resources,const document_fs::path& output,const json& selection,
                        const std::function<void(const std::string&)>& passed,bool slice) {
    using clock=std::chrono::steady_clock;
    const auto since=[](clock::time_point start){return std::chrono::duration<double,std::milli>(clock::now()-start).count();};
    Studio::Engine engine(resources.string(),(output/"speed-work").string());
    auto run=[&](json request,Studio::Engine::Progress progress={}){engine.prepare_operation();return json::parse(engine.execute(request.dump(),progress));};
    json evidence={{"timings_ms",json::object()}};auto& timings=evidence["timings_ms"];
    require(run({{"command","profiles"},{"selection",selection},{"mesh",false}}).at("success")==true,"speed profile failed");
    const auto opened=run({{"command","open"},{"path",(resources/"model/3DBenchy.stl").string()},{"mesh",false}});
    require(opened.at("success")==true&&opened.at("document").at("mesh_included")==false,"mesh:false open sent meshes");
    auto start=clock::now();
    const auto cold=run({{"command","snapshot"}}).at("document");timings["snapshot_cold_simplify"]=since(start);
    start=clock::now();
    const auto warm=run({{"command","snapshot"}}).at("document");timings["snapshot_cached_simplify"]=since(start);
    require(cold.at("mesh_included")==true&&cold.at("display_mesh_sampled")==true&&cold.at("meshes").size()==1,"Benchy display was not simplified");
    require(cold.at("display_triangle_count").get<std::size_t>()<=120000,"cached display exceeds its budget");
    require(cold.at("meshes")==warm.at("meshes")&&cold.at("geometry_token")==warm.at("geometry_token"),"cached simplification differs from a fresh one");
    const auto token=cold.at("geometry_token").get<std::string>();
    const auto key=cold.at("meshes")[0].at("display_key");
    const auto known=run({{"command","snapshot"},{"known_geometry",token}}).at("document");
    require(known.at("mesh_included")==false&&known.at("meshes").empty()&&known.at("geometry_token")==token,"known geometry was sent again");
    evidence["response_bytes"]={{"snapshot_with_meshes",warm.dump().size()},{"snapshot_known_geometry",known.dump().size()}};
    start=clock::now();
    const auto setting=run({{"command","settings"},{"values",{{"layer_height","0.16"}}},{"known_geometry",token}});timings["settings_known_geometry"]=since(start);
    require(setting.at("success")==true&&setting.at("document").at("mesh_included")==false&&setting.at("document").at("geometry_token")==token,
            "a settings change re-sent unchanged meshes");
    const auto& before_bounds=cold.at("objects")[0];
    const auto& settings_bounds=setting.at("document").at("objects")[0];
    require(settings_bounds.at("volumes")[0].at("local_bounds")==before_bounds.at("volumes")[0].at("local_bounds") &&
            settings_bounds.at("instances")[0].at("bounds")==before_bounds.at("instances")[0].at("bounds"),
            "Settings changed exact local or instance bounds");
    const auto undone=run({{"command","undo"},{"known_geometry",token}}).at("document");
    require(undone.at("mesh_included")==false&&undone.at("geometry_token")==token,"undoing a setting re-sent unchanged meshes");
    require(undone.at("objects")[0].at("volumes")[0].at("local_bounds")==before_bounds.at("volumes")[0].at("local_bounds") &&
            undone.at("objects")[0].at("instances")[0].at("bounds")==before_bounds.at("instances")[0].at("bounds"),
            "Settings undo changed exact local or instance bounds");
    reject([&]{run({{"command","snapshot"},{"known_geometry",7}});},"non-string known_geometry");
    const auto& object=cold.at("objects")[0];const auto& instance=object.at("instances")[0];
    json moved={{"command","transform"},{"object_id",object.at("id")},{"instance_id",instance.at("id")},{"offset_mm",instance.at("offset_mm")},
                {"rotation_degrees",instance.at("rotation_degrees")},{"scale",instance.at("scale")},{"known_geometry",token}};
    moved["offset_mm"][0]=moved["offset_mm"][0].get<double>()+5;
    start=clock::now();
    const auto transformed=run(moved).at("document");timings["transform_cached_simplify"]=since(start);
    require(transformed.at("mesh_included")==true&&transformed.at("geometry_token")!=token&&transformed.at("meshes")[0].at("display_key")!=key,
            "a move kept the old geometry identity");
    require(transformed.at("meshes")[0].at("display_triangle_count")==cold.at("meshes")[0].at("display_triangle_count"),"a move changed the cached simplification");
    passed("speed: meshes are sent only when display geometry changes; cached simplified display equals a fresh one");

    start=clock::now();
    const auto quick=run({{"command","save"},{"path",(output/"speed-recovery.3mf").string()},{"recovery",true},{"mesh",false}});timings["save_recovery"]=since(start);
    start=clock::now();
    const auto full=run({{"command","save"},{"path",(output/"speed-verified.3mf").string()},{"mesh",false}});timings["save_verified"]=since(start);
    require(quick.at("success")==true&&quick.at("save").at("semantic_roundtrip_verified")==false,"recovery save did not use the fast mode");
    require(full.at("success")==true&&full.at("save").at("semantic_roundtrip_verified")==true,"a normal save skipped verification");
    reject([&]{run({{"command","save"},{"path",(output/"speed-recovery.3mf").string()},{"recovery",true},{"mesh",false}});},"fast save over an existing file");
    reject([&]{run({{"command","save"},{"path",(output/"speed-bad.3mf").string()},{"recovery","yes"},{"mesh",false}});},"non-boolean recovery");
    std::function<void(json&)> strip=[&](json& value){if(value.is_object()){value.erase("id");value.erase("part_guid");for(auto& item:value.items())strip(item.value());}else if(value.is_array())for(auto& item:value)strip(item);};
    auto reopen=[&](const std::string& name){
        Studio::DocumentSession session;session.configure_paths(resources.string(),(output/(name+"-work")).string());
        auto value=json::parse(session.import_file((output/(name+".3mf")).string()));
        auto objects=value.at("objects");strip(objects);
        return json{{"objects",objects},{"plates",value.at("plates")},{"triangles",value.at("source_triangle_count")}};
    };
    // Each save writes a fresh part uuid when the part has none; nothing else may differ.
    require(reopen("speed-recovery")==reopen("speed-verified"),"the fast recovery copy reopens differently from a verified save");
    passed("speed: recovery copy skips only the reopen check and reopens identically to a verified save");

    for(const int workers:{0,3,5,7,10}) {
        const auto single_path=output/("speed-invalid-single-"+std::to_string(workers));
        const auto invalid=run({{"command","slice"},{"output_directory",single_path.string()},{"workers",workers},{"mesh",false}});
        require(invalid.at("success")==false && invalid.value("error",std::string()).find("Worker count")!=std::string::npos &&
                !document_fs::exists(single_path),"Invalid worker count reached single-plate slicing");
        const auto all_path=output/("speed-invalid-all-"+std::to_string(workers));
        const auto revision=run({{"command","snapshot"},{"mesh",false}}).at("document").at("revision");
        const auto invalid_all=run({{"command","slice_all_package"},{"expected_revision",revision},
                                    {"output_directory",all_path.string()},{"workers",workers},{"mesh",false}});
        require(invalid_all.at("success")==false && invalid_all.value("error",std::string()).find("workers")!=std::string::npos &&
                !document_fs::exists(all_path),"Invalid worker count reached all-plate slicing");
    }
    passed("speed: unsupported worker counts refuse single and all-plate work before publishing");
    if(slice){
        json reference_layers, reference_tools;
        for(const int workers:{2,4,6,8}){
            std::vector<std::pair<int,std::string>> events;
            start=clock::now();
            const auto result=run({{"command","slice"},{"output_directory",(output/("speed-slice-"+std::to_string(workers))).string()},{"workers",workers},{"binary_overview",workers==2},{"mesh",false}},
                [&](int percent,const std::string& message){events.emplace_back(percent,message);});
            const auto elapsed=since(start);timings["slice_workers_"+std::to_string(workers)]=elapsed;
            require(result.at("success")==true,"speed slice failed: "+result.value("error",std::string()));
            require(result.at("report").at("max_workers")==workers,"Reported worker cap differs from request");
            require(document_fs::is_regular_file(result.at("gcode_path").get<std::string>()) &&
                    document_fs::file_size(result.at("gcode_path").get<std::string>())>0,"Worker slice has no G-code");
            std::ifstream preview_file(result.at("preview_path").get<std::string>());const auto preview=json::parse(preview_file);
            require(preview.at("layer_z").is_array() && !preview.at("layer_z").empty(),"Worker slice has no layers");
            const auto tools=result.at("report").at("extrusion_tools");
            if(reference_layers.is_null()){reference_layers=preview.at("layer_z");reference_tools=tools;}
            else require(preview.at("layer_z")==reference_layers && tools==reference_tools,
                         "Worker count changed slice layers or extrusion tools");
            verify_slice_phase_times(result.at("report"));
            if(workers==2) {
                std::ifstream overview(result.at("preview_path").get<std::string>());const auto metadata=json::parse(overview);
                const auto binary=output/"speed-slice-2"/"preview-overview.bin";
                require(metadata["binary_overview"]["complete"]==true && metadata["segments"].empty() && document_fs::is_regular_file(binary) &&
                        metadata["binary_overview"]["sha256"]==Studio::PrintPackage::detail::hash_file(binary),"Real slice did not produce its binary overview");
            }
            std::set<int> gcode;std::size_t layer_events=0;bool building=false,saving=false;int previous=0;bool ordered=true;
            for(const auto& event:events){
                if(event.second.rfind("Generating G-code: layer ",0)==0){gcode.insert(event.first);++layer_events;}
                building|=event.second=="Building preview…";saving|=event.second=="Saving preview…";
                if(event.first<previous)ordered=false;previous=std::max(previous,event.first);
            }
            evidence["slices"].push_back({{"workers",workers},{"events",events.size()},{"layer_events",layer_events},{"gcode_percents",gcode},
                {"layers",result.at("report").at("model_layer_count")},{"ordered",ordered},{"sequence",events},{"gcode_bytes",result.at("report").at("gcode_bytes")}});
            require(gcode.size()>=3&&*gcode.begin()>=80&&*gcode.rbegin()<=89,"G-code export progress did not move past 80%");
            require(building&&saving,"preview building and saving were not reported");
            require(layer_events<=20+std::size_t(elapsed/100),"G-code layer progress was not throttled");
        }
        auto read=[&](const std::string& name){std::ifstream in(output/name/"slice.gcode",std::ios::binary);std::stringstream text;text<<in.rdbuf();return text.str();};
        evidence["gcode_identical_2_vs_4_workers"]=read("speed-slice-2")==read("speed-slice-4");
        passed("speed: 2, 4, 6 and 8 workers preserve slice layers and tools and report G-code/preview progress");
    }
    write(output/"speed-evidence.json",evidence.dump(2));
}

void verify_binary_overview(const document_fs::path& resources,const document_fs::path& output,
                            const std::function<void(const std::string&)>& passed) {
    {
        using Slic3r::EMoveType;
        Studio::slice_statistics_detail::PreviewExtrusionTimes times;
        auto add = [&](EMoveType type, unsigned char slot, float normal, float silent) {
            Slic3r::GCodeProcessorResult::MoveVertex move;
            move.type = type; move.extruder_id = slot; move.time = {normal, silent};
            times.include(move);
        };
        add(EMoveType::Travel, 2, 10, 18);
        add(EMoveType::Extrude, 2, 14, 25);
        add(EMoveType::Seam, 2, 0, 0);
        add(EMoveType::Tool_change, 0, 22, 38);
        add(EMoveType::Extrude, 0, 31, 54);
        add(EMoveType::Wipe, 0, 41, 63);
        add(EMoveType::Extrude, 2, 44, 68);
        Slic3r::PrintEstimatedStatistics estimates{};
        estimates.modes[0].time = 44; estimates.modes[1].time = 68;
        json a = json::object(), b = json::object(), absent = json::object();
        times.append(a, 0, estimates); times.append(b, 2, estimates); times.append(absent, 1, estimates);
        require(a.at("extrusion_s") == 9 && a.at("silent_extrusion_s") == 16 &&
                b.at("extrusion_s") == 7 && b.at("silent_extrusion_s") == 12 && absent.empty(),
                "Extrusion time must follow the real slot, skip overhead and preserve unknown amounts");
        add(EMoveType::Extrude, 2, 38, 68);
        json invalid = json::object(); times.append(invalid, 2, estimates);
        require(!invalid.contains("extrusion_s") && invalid.at("silent_extrusion_s") == 12, "Reversed timeline contaminated a valid mode");
    }
    const auto gcode=output/"binary-overview-fixture.gcode";
    write(gcode,"G90\nM83\nG1 Z0.2 F1200\nG1 X10 Y10 F3000\n; FEATURE: Outer wall\n"
                "G1 X20 Y10 E0.4 F1200\nG2 X20 Y20 I0 J5 E0.4 F1200\n"
                "G1 X10 Y20 E0.4 F1200\nG1 X10 Y10 E0.4 F1200\n"
                "G1 Z0.4 F1200\nT1\nG1 X12 Y12 F3000\n; FEATURE: Sparse infill\n"
                "G1 X18 Y12 E0.3 F1200\nG1 X18 Y18 E0.3 F1200\n");
    Studio::DocumentSession session;session.configure_paths(resources.string(),(output/"overview-test-work").string());
    session.prepare_operation();
    const auto result=json::parse(session.gcode_preview(gcode.string(),(output/"overview-binary").string(),0,true));
    std::ifstream metadata_file(result.at("preview_path").get<std::string>());const auto metadata=json::parse(metadata_file);
    const auto& desc=metadata.at("binary_overview");
    require(desc.at("complete")==true && metadata.at("segments").empty() && metadata.at("markers").empty(),"Binary overview metadata or JSON rows wrong");
    const auto binary=output/"overview-binary"/"preview-overview.bin";
    std::ifstream in(binary,std::ios::binary);std::string bytes((std::istreambuf_iterator<char>(in)),{});
    auto integer=[&](std::size_t offset,unsigned count){std::uint64_t n=0;for(unsigned i=0;i<count;++i)n|=std::uint64_t(static_cast<unsigned char>(bytes.at(offset+i)))<<(8*i);return n;};
    require(bytes.size()>=32 && bytes.substr(0,8)=="STOVW001" && integer(8,8)==metadata.at("revision").get<std::uint64_t>() &&
            integer(16,4)==metadata.at("layer_z").size() && integer(28,4)==20,"Binary overview header mismatch");
    const auto segments=integer(20,4),markers=integer(24,4);
    require(segments>0 && bytes.size()==32+segments*160+markers*56 && desc.at("segments")==segments &&
            desc.at("markers")==markers && desc.at("bytes")==bytes.size() && desc.at("sha256")==Studio::PrintPackage::detail::hash_file(binary),
            "Binary overview counts, bounds or SHA-256 differ");
    std::set<int> tools,roles;std::map<std::uint64_t,std::size_t> move_pieces;
    for(std::size_t i=0;i<segments;++i){
        auto read_double=[&](std::size_t column){const auto bits=integer(32+i*160+column*8,8);double d;std::memcpy(&d,&bits,8);return d;};
        tools.insert(int(read_double(7)));if(int(read_double(9))==int(Slic3r::EMoveType::Extrude)) roles.insert(int(read_double(8)));
        ++move_pieces[std::uint64_t(read_double(19))];
    }
    require(tools.size()>=2 && roles.size()>=2 && std::any_of(move_pieces.begin(),move_pieces.end(),[](const auto& pair){return pair.second>1;}),
            "Overview fixture must exercise multiple tools, roles and arc subdivisions");
    InspectPackage zip(output/"overview-binary"/"preview-layers.zip"); const auto manifest=json::parse(zip.read("manifest.json"));
    const auto& info = metadata.at("move_info");
    require(info.at("schema_version") == 1 && info == manifest.at("move_info") && info.at("filaments").size() == 2 &&
            std::none_of(info.at("filaments").begin(), info.at("filaments").end(), [](const json& row) {
                return row.contains("extruder") || row.contains("group");
            }), "Standalone preview lost move metadata or displayed a synthetic nozzle");
    std::string segment_rows,marker_rows;
    for(std::size_t layer=0;layer<manifest.at("layers").size();++layer) for(std::size_t part=0;part<manifest["layers"][layer].size();++part) {
        const auto piece=zip.read("layers/"+std::to_string(layer)+"/"+std::to_string(part)+".bin");
        auto read=[&](std::size_t offset){std::uint64_t n=0;for(unsigned i=0;i<4;++i)n|=std::uint64_t(static_cast<unsigned char>(piece.at(offset+i)))<<(8*i);return n;};
        const auto count=read(20),mark=read(24);segment_rows+=piece.substr(32,count*160);marker_rows+=piece.substr(32+count*160,mark*56);
    }
    require(bytes.substr(32,segments*160)==segment_rows && bytes.substr(32+segments*160)==marker_rows,
            "Binary overview differs from lossless source rows, order or markers");
    session.prepare_operation();
    const auto fallback=json::parse(session.gcode_preview(gcode.string(),(output/"overview-fallback").string(),0,true,0,3));
    std::ifstream fallback_file(fallback.at("preview_path").get<std::string>());const auto small=json::parse(fallback_file);
    require(small["binary_overview"]["complete"]==false && small["binary_overview"]["reason"]=="segment_limit" &&
            small["display_only_sampling"]==true && small["segments"].size()<=3 &&
            !document_fs::exists(output/"overview-fallback"/"preview-overview.bin"),"Overflow fallback not explicit or bounded");
    // Each kept run must contain every original segment of that run: no
    // independent point/segment sampling may introduce holes.
    auto number=[&](std::size_t offset){const auto bits=integer(offset,8);double d;std::memcpy(&d,&bits,8);return d;};
    std::vector<std::array<double,20>> all;std::vector<bool> retained(segments,false);
    for(std::size_t i=0;i<segments;++i){std::array<double,20> row{};for(std::size_t c=0;c<20;++c)row[c]=number(32+i*160+c*8);all.push_back(row);}
    for(const auto& row:small["segments"]) for(std::size_t i=0;i<all.size();++i){
        bool same=true;for(std::size_t c=0;c<20;++c)if(std::abs(row[c].get<double>()-all[i][c])>1e-6){same=false;break;}
        if(same){retained[i]=true;break;}
    }
    for(std::size_t begin=0;begin<all.size();) {
        std::size_t end=begin+1;
        while(end<all.size()) {const auto& a=all[end-1];const auto& b=all[end];
            if(a[6]!=b[6]||a[9]!=b[9]||a[7]!=b[7]||a[8]!=b[8]||b[19]>a[19]+1 ||
               std::abs(a[3]-b[0])>1e-5||std::abs(a[4]-b[1])>1e-5||std::abs(a[5]-b[2])>1e-5)break; ++end;}
        std::size_t kept=0;for(std::size_t i=begin;i<end;++i)kept+=retained[i];
        if(kept>0 && kept<end-begin) {
            require(small["overview_partial_run_count"].get<std::size_t>()>0,"A partial run must be reported");
            for(std::size_t i=0;i<end-begin;++i) require(retained[begin+i]==(i<kept),"Fallback partial run is not a prefix");
        }
        begin=end;
    }
    struct DetailRows { std::vector<std::array<double,20>> segments;std::size_t markers=0; };
    auto detail_rows=[&](const document_fs::path& directory) {
        DetailRows rows;InspectPackage archive(directory/"preview-layers.zip");const auto index=json::parse(archive.read("manifest.json"));
        for(std::size_t layer=0;layer<index.at("layers").size();++layer) for(std::size_t part=0;part<index["layers"][layer].size();++part) {
            const auto piece=archive.read("layers/"+std::to_string(layer)+"/"+std::to_string(part)+".bin");
            auto read=[&](std::size_t offset,unsigned count){std::uint64_t value=0;for(unsigned i=0;i<count;++i)value|=std::uint64_t(static_cast<unsigned char>(piece.at(offset+i)))<<(8*i);return value;};
            require(piece.size()>=32 && piece.substr(0,8)=="STLPVW01" && read(8,8)==index.at("revision").get<std::uint64_t>() &&
                    read(16,4)==layer && read(28,4)==index.at("layers").size(),"Fallback detail header mismatch");
            const auto count=read(20,4),marks=read(24,4);
            require(count==index["layers"][layer][part].at("segments") && marks==index["layers"][layer][part].at("markers") &&
                    piece.size()==32+count*160+marks*56,"Fallback detail counts or bounds differ");
            for(std::size_t i=0;i<count;++i) {std::array<double,20> row{};
                for(std::size_t column=0;column<20;++column) {const auto bits=read(32+i*160+column*8,8);std::memcpy(&row[column],&bits,8);}rows.segments.push_back(row);}
            rows.markers+=marks;
        }
        return rows;
    };
    auto same_run=[](const auto& a,const auto& b) {
        return a[6]==b[6] && a[9]==b[9] && a[7]==b[7] && b[19]<=a[19]+1 &&
               std::abs(a[3]-b[0])<=1e-5 && std::abs(a[4]-b[1])<=1e-5 && std::abs(a[5]-b[2])<=1e-5;
    };
    auto verify_prefix=[&](const json& preview,const DetailRows& detail) {
        require(preview["display_only_sampling"]==true && preview["sampling_stride"]==1 && preview["overview_contiguous_prefix"]==true &&
                preview["overview_prefix_segments"]==2 && preview["segments"].size()==2 &&
                detail.segments.size()==preview.at("source_segment_count").get<std::size_t>() && detail.segments.size()>2,
                "Overlong fallback must retain an explicit bounded nonempty prefix and all detailed segments");
        for(std::size_t begin=0;begin<detail.segments.size();) {
            std::size_t end=begin+1;while(end<detail.segments.size() && same_run(detail.segments[end-1],detail.segments[end]))++end;
            require(end-begin>2,"Overlong fixture must make every complete run exceed the two-row budget");begin=end;
        }
        const auto first=std::find_if(detail.segments.begin(),detail.segments.end(),[](const auto& row){return int(row[9])==int(Slic3r::EMoveType::Extrude);});
        require(first!=detail.segments.end() && detail.segments.end()-first>=2 && same_run(*first,*(first+1)),"Overlong fixture has no contiguous extrusion prefix");
        for(std::size_t row=0;row<2;++row) for(std::size_t column=0;column<20;++column)
            require(std::abs(preview["segments"][row][column].get<double>()-(*(first+row))[column])<=1e-6,"Fallback prefix changed source geometry or attributes");
    };
    const std::string overlong_gcode="G90\nM83\nG1 Z0.2 F1200\nG1 X5 Y5 F3000\nG1 X10 Y10 F3000\n; FEATURE: Sparse infill\n"
                                      "G1 X20 Y10 E0.4 F1200\nG1 X20 Y20 E0.4 F1200\nG1 X10 Y20 E0.4 F1200\n";
    const auto overlong_file=output/"overview-overlong-run.gcode";write(overlong_file,overlong_gcode);session.prepare_operation();
    const auto overlong_result=json::parse(session.gcode_preview(overlong_file.string(),(output/"overview-overlong-run").string(),0,true,0,2));
    std::ifstream overlong_metadata(overlong_result.at("preview_path").get<std::string>());const auto prefix=json::parse(overlong_metadata);
    require(prefix["binary_overview"]["complete"]==false && prefix["binary_overview"]["reason"]=="segment_limit" &&
            !document_fs::exists(output/"overview-overlong-run"/"preview-overview.bin"),"Overlong fallback must advertise its segment limit");
    verify_prefix(prefix,detail_rows(output/"overview-overlong-run"));
    // Exceed the production marker cap without a large geometry fixture.
    // Firmware retract/unretract commands each preserve an observed marker.
    std::string marker_gcode=overlong_gcode;marker_gcode.reserve(marker_gcode.size()+125001*8);
    for(std::size_t i=0;i<125001;++i)marker_gcode+="G10\nG11\n";
    const auto marker_file=output/"overview-marker-cap.gcode";write(marker_file,marker_gcode);session.prepare_operation();
    const auto marker_result=json::parse(session.gcode_preview(marker_file.string(),(output/"overview-marker-cap").string(),0,true,1500000,2));
    std::ifstream marker_metadata(marker_result.at("preview_path").get<std::string>());const auto marker_fallback=json::parse(marker_metadata);
    const auto marker_detail=detail_rows(output/"overview-marker-cap");
    require(marker_fallback["binary_overview"]["complete"]==false && marker_fallback["binary_overview"]["reason"]=="marker_limit" &&
            marker_fallback["markers"].size()<=100000 && marker_detail.markers>=250002 &&
            !document_fs::exists(output/"overview-marker-cap"/"preview-overview.bin"),"Marker fallback must cap overview markers and preserve the complete detailed archive");
    verify_prefix(marker_fallback,marker_detail);
    // Overflow fallback must represent bottom, middle and top with actual
    // source extrusion and never float an unrelated marker over absent paths.
    const std::string layered="G90\nM83\nG1 Z0.2 F1200\nG1 X0 Y0 F3000\n; FEATURE: Outer wall\n"
        "G1 X10 Y0 E0.2 F1200\nG1 X10 Y10 E0.2\nG10\nG11\n"
        "G1 Z0.4 F1200\nG1 X0 Y0 F3000\n; FEATURE: Outer wall\nG1 X10 Y0 E0.2 F1200\nG1 X10 Y10 E0.2\nG10\nG11\n"
        "G1 Z0.6 F1200\nG1 X0 Y0 F3000\n; FEATURE: Outer wall\nG1 X10 Y0 E0.2 F1200\nG1 X10 Y10 E0.2\nG10\nG11\n";
    const auto layered_file=output/"overview-three-layers.gcode";write(layered_file,layered);session.prepare_operation();
    const auto layered_result=json::parse(session.gcode_preview(layered_file.string(),(output/"overview-three-layers").string(),0,true,0,9));
    std::ifstream layered_metadata(layered_result.at("preview_path").get<std::string>());const auto layered_preview=json::parse(layered_metadata);
    const auto layered_detail=detail_rows(output/"overview-three-layers");
    require(layered_preview["binary_overview"]["complete"]==false && layered_preview["segments"].size()<=9 && layered_preview["layer_z"].size()==3,
            "Three-layer fallback fixture did not overflow as intended");
    std::set<int> visible_layers;
    for(const auto& row:layered_preview["segments"]) {
        require(int(row[9])==int(Slic3r::EMoveType::Extrude),"Fallback used non-extrusion path");
        visible_layers.insert(row[6].get<int>());
        bool exact=false;
        for(const auto& original:layered_detail.segments) {bool same=true;for(std::size_t c=0;c<20;++c)if(std::abs(row[c].get<double>()-original[c])>1e-6){same=false;break;}if(same){exact=true;break;}}
        require(exact,"Fallback introduced invented geometry");
    }
    require(visible_layers==std::set<int>({0,1,2}),"Fallback lost bottom, middle or top layer");
    for(const auto& marker:layered_preview["markers"]) {
        bool attached=false;
        for(const auto& row:layered_preview["segments"]) {
            const auto source=row[19].get<long long>(), marker_source=marker[5].get<long long>();
            if(row[6]!=marker[3]||std::abs(source-marker_source)>1)continue;
            double a=0,b=0;for(int axis=0;axis<3;++axis){a+=std::pow(row[axis].get<double>()-marker[axis].get<double>(),2);b+=std::pow(row[axis+3].get<double>()-marker[axis].get<double>(),2);}
            if(a<1e-8||b<1e-8){attached=true;break;}
        }
        require(attached,"Fallback exposed an orphan marker");
    }
    session.prepare_operation();session.cancel();
    reject([&]{session.gcode_preview(gcode.string(),(output/"overview-canceled").string(),0,true);},"canceled binary preview");
    require(!document_fs::exists(output/"overview-canceled"/"preview-overview.bin") &&
            !document_fs::exists(output/"overview-canceled"/"preview-overview.bin.partial"),"Canceled overview was published or left partial");
    passed("binary overview: complete rows match lossless layers; segment/marker overflow retains contiguous geometry and full detail; cancellation is explicit");
}

static void verify_atomic_empty_restore(const document_fs::path& resources, const document_fs::path& output,
                                        const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(), (output/"empty-restore-work").string());
    auto run = [&](json request) { engine.prepare_operation(); return json::parse(engine.execute(request.dump())); };
    const json selection={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},
                          {"filaments",{"Generic PLA","Generic PETG"}}};
    require(run({{"command","profiles"},{"selection",selection}})["success"]==true,"Empty restore profiles");
    require(run({{"command","add_primitive"},{"kind","cube"},{"size_mm",10}})["success"]==true,"Empty restore fixture");
    const auto path=(output/"empty-base.3mf").string();
    require(run({{"command","save"},{"path",path},{"recovery",true},{"mesh",false}})["success"]==true,"Empty restore base save");
    require(run({{"command","new_project"}})["success"]==true,"Empty fixture clear");
    require(run({{"command","settings"},{"values",{{"wall_loops","4"}}}})["success"]==true,"Empty settings edit");
    const auto config=run({{"command","config"}}).at("config");
    json setup={{"schema_version",1},{"config",config},{"selection",selection}};
    require(run({{"command","add_primitive"},{"kind","cube"},{"size_mm",5}})["success"]==true,"Live fixture for atomicity");
    const auto before=run({{"command","snapshot"},{"mesh",false}}).at("document");
    auto check_failure=[&](json candidate) {
        reject([&]{ run({{"command","restore_empty_project"},{"path",path},{"setup",candidate},{"mesh",true}}); }, "invalid empty setup");
        const auto after=run({{"command","snapshot"},{"mesh",false}}).at("document");
        require(after==before,"Failed empty restore changed document, revision or undo");
    };
    auto invalid=setup; invalid["schema_version"]=2; check_failure(invalid);
    invalid=setup; invalid["config"]["wall_loops"]="not-a-number"; check_failure(invalid);
    invalid=setup; invalid["config"].erase("wall_loops"); check_failure(invalid);
    invalid=setup; invalid["selection"]=json::object(); check_failure(invalid);
    invalid=setup; invalid["config"]["printer_model"]="invalid"; invalid["selection"]=json::object(); check_failure(invalid);
    const auto restored=run({{"command","restore_empty_project"},{"path",path},{"setup",setup},{"mesh",true}});
    require(restored["success"]==true,"Empty restore failed: "+restored.dump());
    require(restored["document"]["objects"].empty() && restored["document"]["meshes"].empty(),"Restore must clear objects and display meshes");
    require(restored["document"]["can_undo"]==false && restored["document"]["can_redo"]==false,"Restore must clear history");
    require(run({{"command","config"}}).at("config")==config,"Empty project configuration did not round trip exactly");
    const auto legacy=run({{"command","restore_empty_project"},{"path",path},{"mesh",true}});
    require(legacy["success"]==true && legacy["document"]["objects"].empty(),"Legacy empty restore failed");
    passed("empty project restore stages complete config and preserves live state on failure");
}

static void verify_h2c_empty_host_restore(const document_fs::path& resources, const document_fs::path& output,
                                        const std::function<void(const std::string&)>& passed) {
    document_fs::create_directories(output);
    Studio::Engine engine(resources.string(), (output/"empty-restore-work").string());
    auto run = [&](json request) { engine.prepare_operation(); return json::parse(engine.execute(request.dump())); };
    const json selection={{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},
                          {"filaments",{"Generic PLA @BBL H2C 0.4 nozzle"}}};
    const json baseSelection={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},
                          {"filaments",{"Generic PLA","Generic PETG"}}};
    require(run({{"command","profiles"},{"selection",baseSelection}})["success"]==true,"Empty restore profiles");
    require(run({{"command","add_primitive"},{"kind","cube"},{"size_mm",10}})["success"]==true,"Empty restore fixture");
    const auto path=(output/"empty-base.3mf").string();
    require(run({{"command","save"},{"path",path},{"recovery",true},{"mesh",false}})["success"]==true,"Empty restore base save");
    require(run({{"command","new_project"}})["success"]==true,"Empty fixture clear");
    require(run({{"command","profiles"},{"selection",selection}})["success"]==true,"H2C recovery selection");
    require(run({{"command","settings"},{"values",{{"wall_loops","4"}}}})["success"]==true,"Empty settings edit");
    const auto config=run({{"command","config"}}).at("config");
    json setup={{"schema_version",1},{"config",config},{"selection",selection}};
    setup["config"]["print_host"]="";
    const auto preflight=run({{"command","restore_empty_project"},{"path",path},{"setup",setup},{"mesh",true}});
    require(preflight["success"]==true,"Empty host default restoration failed");
    // An empty host field and no host field are the same thing, and the app is
    // shown neither; a restore must accept the saved empty default and return
    // every other saved setting unchanged.
    const auto shown_setup=[&]{ auto saved=setup.at("config"); saved.erase("print_host"); return saved; };
    require(run({{"command","config"}}).at("config")==shown_setup(),"Empty project restore changed a saved setting");
    require(run({{"command","add_primitive"},{"kind","cube"},{"size_mm",5}})["success"]==true,"Live fixture for atomicity");
    const auto before=run({{"command","snapshot"},{"mesh",false}}).at("document");
    auto check_failure=[&](json candidate) {
        reject([&]{ run({{"command","restore_empty_project"},{"path",path},{"setup",candidate},{"mesh",true}}); }, "invalid empty setup");
        const auto after=run({{"command","snapshot"},{"mesh",false}}).at("document");
        require(after==before,"Failed empty restore changed document, revision or undo");
    };
    auto invalid=setup; invalid["schema_version"]=2; check_failure(invalid);
    invalid=setup; invalid["config"]["wall_loops"]="not-a-number"; check_failure(invalid);
    invalid=setup; invalid["config"].erase("wall_loops"); check_failure(invalid);
    invalid=setup; invalid["selection"]=json::object(); check_failure(invalid);
    invalid=setup; invalid["config"]["printer_model"]="invalid"; invalid["selection"]=json::object(); check_failure(invalid);
    invalid=setup; invalid["config"]["unknown_host_option"]=""; check_failure(invalid);
    // Some imported bases omit this known empty upstream default. It must be
    // restored exactly, rather than treated as an unknown override or dropped.
    const auto restored=run({{"command","restore_empty_project"},{"path",path},{"setup",setup},{"mesh",true}});
    require(restored["success"]==true,"Empty restore failed: "+restored.dump());
    require(restored["document"]["objects"].empty() && restored["document"]["meshes"].empty(),"Restore must clear objects and display meshes");
    require(restored["document"]["can_undo"]==false && restored["document"]["can_redo"]==false,"Restore must clear history");
    require(run({{"command","config"}}).at("config")==shown_setup(),"Empty project configuration did not round trip exactly");
    const auto legacy=run({{"command","restore_empty_project"},{"path",path},{"mesh",true}});
    require(legacy["success"]==true && legacy["document"]["objects"].empty(),"Legacy empty restore failed");
    passed("H2C empty host default restores complete config and preserves atomicity");
}

static void verify_translation_recovery(const document_fs::path& resources, const document_fs::path& output,
                                        const document_fs::path& original, const std::function<void(const std::string&)>& passed) {
    const auto mirrored=output/"translation-mirrored-input.3mf";
    {
        ArchiveModel fixture(original);
        auto* instance=fixture.model.objects.at(0)->instances.at(0);
        instance->set_rotation(Slic3r::Vec3d(0.13,-0.21,0.37));
        instance->set_scaling_factor(Slic3r::Vec3d(1.2,0.8,1.1));
        instance->set_mirror(Slic3r::Vec3d(-1,1,1));
        require(fixture.plates.size()==1,"Translation fixture needs one plate");
        fixture.plates[0]->objects_and_instances={{0,0}};
        fixture.save(mirrored);
    }
    Studio::Engine live(resources.string(), (output/"translation-live-work").string());
    auto run = [&](json request) { live.prepare_operation(); return json::parse(live.execute(request.dump())); };
    require(run({{"command","open"},{"path",mirrored.string()},{"mesh",false}})["success"]==true,"Translation fixture open");
    require(run({{"command","add_primitive"},{"kind","cube"},{"size_mm",7},{"mesh",false}})["success"]==true,"Translation second object");
    const auto before=run({{"command","snapshot"},{"mesh",false}}).at("document");
    require(before["objects"].size()==2 && before["objects"][0]["volumes"].size()>1,"Translation needs painted multipart and second object");
    const auto base=output/"translation-base.3mf";
    require(run({{"command","save"},{"path",base.string()},{"recovery",true},{"mesh",false}})["success"]==true,"Translation base save");
    json objects=json::array();
    for (std::size_t i=0;i<before["objects"].size();++i) {
        const auto& o=before["objects"][i]; const auto& instance=o["instances"][0];
        const std::array<double,3> delta = i==0 ? std::array<double,3>{4.25,-3.5,0.5} : std::array<double,3>{-2.0,1.25,0.0};
        auto offset=instance["offset_mm"].get<std::array<double,3>>();
        for(int a=0;a<3;++a)offset[a]+=delta[a];
        const auto moved=run({{"command","transform"},{"object_id",o["id"]},{"instance_id",instance["id"]},{"offset_mm",offset},
                     {"rotation_degrees",instance["rotation_degrees"]},{"scale",instance["scale"]},{"mesh",false}});
        require(moved["success"]==true,"Translation live move");
        const auto& after=moved["document"]["objects"][i]["instances"][0];
        require(after["linear"]==instance["linear"] && after["rotation_degrees"]==instance["rotation_degrees"] &&
                after["scale"]==instance["scale"] && after["mirror"]==instance["mirror"],
                "A pure translation must preserve the exact rotated/scaled/mirrored linear basis");
        objects.push_back({{"name",o["name"]},{"volume_count",o["volumes"].size()},
                           {"instances",json::array({{{"delta_mm",delta}}})}});
    }
    const auto expectedPath=output/"translation-expected.3mf";
    require(run({{"command","save"},{"path",expectedPath.string()},{"mesh",false}})["success"]==true,"Save expected translation");
    json journal={{"schema_version",1},{"base_sha256",Studio::PrintPackage::detail::hash_file(base)},{"objects",objects}};
    std::reverse(journal["objects"].begin(),journal["objects"].end()); // match by name, not journal order
    Studio::Engine target(resources.string(), (output/"translation-restore-work").string());
    auto restore=[&](json request) { target.prepare_operation(); return json::parse(target.execute(request.dump())); };
    require(restore({{"command","add_primitive"},{"kind","cube"},{"size_mm",5},{"mesh",false}})["success"]==true,"Atomicity fixture");
    const auto prior=restore({{"command","snapshot"},{"mesh",false}}).at("document");
    auto reject_journal=[&](const json& j,const document_fs::path& path) {
        reject([&]{restore({{"command","restore_translated_project"},{"path",path.string()},{"journal",j},{"mesh",true}});},"invalid translation recovery");
        require(restore({{"command","snapshot"},{"mesh",false}}).at("document")==prior,"Failed translation restore changed live document or history");
    };
    auto bad=journal;bad["base_sha256"]=std::string(64,'0');reject_journal(bad,base);
    reject_journal(journal,output/"missing-checkpoint.3mf");
    const auto linked=output/"translation-base-link.3mf";
    document_fs::create_symlink(base,linked); reject_journal(journal,linked);
    bad=journal;bad["schema_version"]=2;reject_journal(bad,base);
    bad=journal;bad["objects"][0]["name"]=bad["objects"][1]["name"];reject_journal(bad,base);
    bad=journal;bad["objects"][0]["volume_count"]=99;reject_journal(bad,base);
    bad=journal;bad["objects"][0]["instances"][0]["delta_mm"][0]=1000001;reject_journal(bad,base);
    bad=journal;bad["objects"][0]["instances"].push_back(bad["objects"][0]["instances"][0]);reject_journal(bad,base);
    for (int kind=0;kind<3;++kind) {
        ArchiveModel modified(base);
        require(modified.plates.size()==1 && modified.model.objects.size()==2,"Translation rejection fixture structure");
        modified.plates[0]->objects_and_instances={{0,0},{1,0}};
        if(kind==0) { auto* o=modified.model.objects[0];o->add_instance(*o->instances[0]); modified.plates[0]->objects_and_instances.emplace_back(0,1); }
        else if(kind==1) { auto plate=std::make_unique<Slic3r::PlateData>();plate->plate_index=1;plate->plate_name="Second";modified.plates.push_back(plate.release()); }
        else modified.model.objects[1]->name=modified.model.objects[0]->name;
        const auto unsupported=output/(kind==0?"translation-multi-instance.3mf":kind==1?"translation-multi-plate.3mf":"translation-duplicate-names.3mf");modified.save(unsupported);
        auto j=journal;j["base_sha256"]=Studio::PrintPackage::detail::hash_file(unsupported);reject_journal(j,unsupported);
    }
    target.prepare_operation(); target.cancel();
    reject([&]{ target.execute(json{{"command","restore_translated_project"},{"path",base.string()},{"journal",journal}}.dump()); },"canceled translation recovery");
    require(restore({{"command","snapshot"},{"mesh",false}}).at("document")==prior,"Canceled restore changed live document or history");
    Studio::Engine checkpoint(resources.string(), (output/"translation-base-work").string());
    const auto loaded=json::parse(checkpoint.execute(json{{"command","open"},{"path",base.string()},{"mesh",false}}.dump())).at("document");
    const auto restored=restore({{"command","restore_translated_project"},{"path",base.string()},{"journal",journal},{"mesh",true}});
    require(restored["success"]==true && restored["document"]["objects"].size()==2 && restored["pose_base_offsets_mm"].size()==2,
            "Translation recovery returned incomplete state");
    for(std::size_t i=0;i<loaded["objects"].size();++i)
        require(restored["document"]["objects"][i]["name"]==loaded["objects"][i]["name"] &&
                restored["pose_base_offsets_mm"][i][0]==loaded["objects"][i]["instances"][0]["offset_mm"],
                "Translation baseline offsets must follow restored object order");
    require(restored["document"]["can_undo"]==false && restored["document"]["can_redo"]==false,"Translation recovery must clear old history");
    const auto recoveredPath=output/"translation-recovered.3mf";
    require(restore({{"command","save"},{"path",recoveredPath.string()},{"mesh",false}})["success"]==true,"Save recovered translation");
    ArchiveModel expected(expectedPath), recovered(recoveredPath);
    require(Studio::ProfileCatalog::serialized_options(expected.config)==Studio::ProfileCatalog::serialized_options(recovered.config),"Translation recovery changed configuration");
    require(expected.model.objects.size()==recovered.model.objects.size() && expected.plates.size()==recovered.plates.size(),"Translation recovery changed object/plate counts");
    for(std::size_t i=0;i<expected.model.objects.size();++i) {
        const auto& a=*expected.model.objects[i];const auto& b=*recovered.model.objects[i];
        require(a.name==b.name && a.instances.size()==1 && b.instances.size()==1,"Translation recovery changed object identity");
        require(a.instances[0]->get_matrix().matrix().isApprox(b.instances[0]->get_matrix().matrix(),1e-7),"Translation recovery changed world transform, including rotation, scale and mirror");
        require_same_parts(a,b,false); // geometry, part settings, and every painted face
    }
    require(expected.plates[0]->objects_and_instances==recovered.plates[0]->objects_and_instances,"Translation recovery changed plate membership");
    // V2 uses the same painted, multipart and mirrored object, with two plates.
    Studio::Engine author(resources.string(), (output/"affine-author-work").string());
    auto author_run=[&](json request) { author.prepare_operation(); return json::parse(author.execute(request.dump())); };
    require(author_run({{"command","open"},{"path",base.string()},{"mesh",false}})["success"]==true,"Affine base open");
    require(author_run({{"command","plate_add"},{"mesh",false}})["success"]==true,"Affine second plate");
    auto initial=author_run({{"command","snapshot"},{"mesh",false}}).at("document");
    const auto second=initial["objects"][1];
    require(author_run({{"command","move_to_plate"},{"object_id",second["id"]},{"instance_id",second["instances"][0]["id"]},
                        {"plate",1},{"mesh",false}})["success"]==true,"Affine second object on plate 2");
    const auto affineBase=output/"affine-base.3mf";
    require(author_run({{"command","save"},{"path",affineBase.string()},{"recovery",true},{"mesh",false}})["success"]==true,"Affine base save");
    // Use the re-imported base, just as recovery does, including exporter normalization.
    require(author_run({{"command","open"},{"path",affineBase.string()},{"mesh",false}})["success"]==true,"Affine re-import base");
    const auto imported=author_run({{"command","snapshot"},{"mesh",false}}).at("document");
    const auto baseLayerHeight=author_run({{"command","config"}}).at("config").at("layer_height");
    auto affine=[](const json& instance) {
        Slic3r::Transform3d m=Slic3r::Transform3d::Identity();
        for(int r=0;r<3;++r) { for(int c=0;c<3;++c)m.matrix()(r,c)=instance["linear"][r*3+c].get<double>();
            m.matrix()(r,3)=instance["offset_mm"][r].get<double>(); }
        return m;
    };
    json affineObjects=json::array();
    for(std::size_t i=0;i<imported["objects"].size();++i) {
        const auto object=imported["objects"][i], instance=object["instances"][0];
        auto position=instance["offset_mm"].get<std::array<double,3>>(); position[0]+=i==0?3.0:-4.0;position[1]+=2.0;
        auto rotation=instance["rotation_degrees"].get<std::array<double,3>>(); rotation[2]+=23.0;
        auto scale=instance["scale"].get<std::array<double,3>>(); for(auto& n:scale)n*=1.2;
        const auto changed=author_run({{"command","transform"},{"object_id",object["id"]},{"instance_id",instance["id"]},
            {"offset_mm",position},{"rotation_degrees",rotation},{"scale",scale},{"mesh",false}});
        require(changed["success"]==true,"Affine live transform");
        const Slic3r::Transform3d delta=affine(changed["document"]["objects"][i]["instances"][0])*affine(instance).inverse();
        json values=json::array();for(int r=0;r<3;++r)for(int c=0;c<4;++c)values.push_back(delta.matrix()(r,c));
        affineObjects.push_back({{"name",object["name"]},{"volume_count",object["volumes"].size()},
            {"instances",json::array({{{"delta_affine",values},{"plate_index",static_cast<int>(i)}}})}});
    }
    const auto movedObject=imported["objects"][1];
    const auto transferred=author_run({{"command","move_to_plate"},{"object_id",movedObject["id"]},
        {"instance_id",movedObject["instances"][0]["id"]},{"plate",0},{"mesh",false}});
    require(transferred["success"]==true,"Affine plate transfer");
    const Slic3r::Transform3d transferredDelta=affine(transferred["document"]["objects"][1]["instances"][0])*
        affine(movedObject["instances"][0]).inverse();
    json transferredValues=json::array();for(int r=0;r<3;++r)for(int c=0;c<4;++c)transferredValues.push_back(transferredDelta.matrix()(r,c));
    affineObjects[1]["instances"][0]["delta_affine"]=transferredValues;
    affineObjects[1]["instances"][0]["plate_index"]=0;
    require(author_run({{"command","settings"},{"values",{{"layer_height","0.16"}}},{"mesh",false}})["success"]==true,
            "Affine expected layer height edit");
    const auto affineExpected=output/"affine-expected.3mf";
    require(author_run({{"command","save"},{"path",affineExpected.string()},{"mesh",false}})["success"]==true,"Affine expected save");
    json affineJournal={{"schema_version",2},{"base_sha256",Studio::PrintPackage::detail::hash_file(affineBase)},
                        {"plate_count",2},{"objects",affineObjects},{"settings",{{"layer_height","0.16"}}}};
    Studio::Engine affineTarget(resources.string(),(output/"affine-restore-work").string());
    auto affine_run=[&](json request) { affineTarget.prepare_operation(); return json::parse(affineTarget.execute(request.dump())); };
    require(affine_run({{"command","add_primitive"},{"kind","cube"},{"size_mm",5},{"mesh",false}})["success"]==true,"Affine prior fixture");
    const auto affinePrior=affine_run({{"command","snapshot"},{"mesh",false}}).at("document");
    auto invalid=[&](const json& j) {
        reject([&]{affine_run({{"command","restore_translated_project"},{"path",affineBase.string()},{"journal",j}});},"invalid affine recovery");
        require(affine_run({{"command","snapshot"},{"mesh",false}}).at("document")==affinePrior,"Failed affine recovery changed live document");
    };
    auto badAffine=affineJournal;badAffine["base_sha256"]=std::string(64,'0');invalid(badAffine);
    badAffine=affineJournal;badAffine["objects"][0]["instances"][0]["plate_index"]=2;invalid(badAffine);
    badAffine=affineJournal;badAffine["plate_count"]=1;invalid(badAffine);
    badAffine=affineJournal;badAffine["objects"][0]["instances"][0]["delta_affine"]=json::array({0,0,0,0,0,0,0,0,0,0,0,0});invalid(badAffine);
    badAffine=affineJournal;badAffine["objects"][0]["instances"][0]["delta_affine"][3]=1000001;invalid(badAffine);
    badAffine=affineJournal;badAffine["settings"]["printable_area"]="0x0,100x100";invalid(badAffine);
    badAffine=affineJournal;badAffine["settings"]={{"printer_settings_id","other printer"}};invalid(badAffine);
    badAffine=affineJournal;badAffine["settings"]["layer_height"]="invalid";invalid(badAffine);
    badAffine=affineJournal;badAffine["settings"]["layer_height"]="-1";invalid(badAffine);
    badAffine=affineJournal;badAffine["settings"]["layer_height"]=std::string(129,'1');invalid(badAffine);
    auto withoutSettings=affineJournal;withoutSettings.erase("settings");
    require(affine_run({{"command","restore_translated_project"},{"path",affineBase.string()},{"journal",withoutSettings},{"mesh",false}})["success"]==true,
        "Existing v2 journal without settings must restore");
    require(affine_run({{"command","config"}}).at("config").at("layer_height")==baseLayerHeight,
        "Absent v2 settings must retain checkpoint layer height");
    const auto affineResult=affine_run({{"command","restore_translated_project"},{"path",affineBase.string()},{"journal",affineJournal},{"mesh",false}});
    require(affineResult["success"]==true && affineResult["pose_base_matrices"].size()==2,"Affine restore and base matrices");
    require(affine_run({{"command","config"}}).at("config").at("layer_height")=="0.16","Affine layer height was not restored");
    const auto affineRecovered=output/"affine-recovered.3mf";
    require(affine_run({{"command","save"},{"path",affineRecovered.string()},{"mesh",false}})["success"]==true,"Affine recovered save");
    ArchiveModel affineA(affineExpected),affineB(affineRecovered);
    require(Studio::ProfileCatalog::serialized_options(affineA.config)==Studio::ProfileCatalog::serialized_options(affineB.config),"Affine config changed");
    require(affineA.plates.size()==2 && affineB.plates.size()==2,"Affine plate count changed");
    for(std::size_t i=0;i<affineA.model.objects.size();++i) {
        const auto& a=*affineA.model.objects[i];const auto& b=*affineB.model.objects[i];
        require(a.instances[0]->get_matrix().matrix().isApprox(b.instances[0]->get_matrix().matrix(),1e-7),"Affine world pose changed");
        require_same_parts(a,b,false);
    }
    for(std::size_t i=0;i<2;++i)require(affineA.plates[i]->objects_and_instances==affineB.plates[i]->objects_and_instances,"Affine plate membership changed");
    auto repeated=affineJournal;
    auto& dx=repeated["objects"][0]["instances"][0]["delta_affine"][3];dx=dx.get<double>()+2.0;
    const auto again=affine_run({{"command","restore_translated_project"},{"path",affineBase.string()},{"journal",repeated},{"mesh",false}});
    require(again["success"]==true && std::abs(again["document"]["objects"][0]["instances"][0]["offset_mm"][0].get<double>() -
        affineResult["document"]["objects"][0]["instances"][0]["offset_mm"][0].get<double>()-2.0)<1e-6,
        "Repeated affine recovery must compose from the immutable base");
    passed("translation and affine recovery preserve immutable checkpoint semantics transactionally");
}

static void verify_snapshot_json_response(const document_fs::path& resources, const document_fs::path& output,
                                          const Slic3r::DynamicPrintConfig& config, const json& provenance,
                                          const std::function<void(const std::string&)>& passed) {
    Studio::DocumentSession document;
    document.configure_paths(resources.string(),(output/"snapshot-response-work").string());
    document.apply_config(config,provenance.dump());document.create_parity_fixture();
    const json envelope={{"success",true},{"command","snapshot"},{"source_commit","snapshot-test"}};
    const std::string unknown_paint;
    auto verify=[&](bool mesh, bool binary, const std::string& geometry, const std::string* paint) {
        const auto legacy=document.snapshot_json(mesh,120000,geometry,paint,binary);
        const auto value=document.snapshot_value(mesh,120000,geometry,paint,binary);
        require(value.dump()==legacy,"Snapshot string API changed its exact encoding");
        auto expected=envelope;expected["document"]=json::parse(legacy);
        unsigned calls=0;
        const auto encoded=Studio::detail::snapshot_response_json(envelope,document.revision(),[&] {
            ++calls;return document.snapshot_value(mesh,120000,geometry,paint,binary);
        });
        require(calls==1 && encoded==expected.dump(),"Native snapshot response differs from legacy wire JSON");
        const auto actual=json::parse(encoded).at("document");
        require(actual.at("schema_version")==1 && actual.at("objects").size()==1 &&
                actual.at("objects")[0].at("volumes").size()==5 && actual.at("source_triangle_count")==60,
                "Snapshot fixture schema or full source geometry changed");
        return actual;
    };
    for(bool binary:{false,true}) {
        const auto metadata=verify(false,binary,{},nullptr);
        require(metadata.at("mesh_included")==false && metadata.at("meshes").empty() && !metadata.contains("colour_paint"),
                "Metadata snapshot unexpectedly includes geometry or paint");
        const auto full=verify(true,binary,{},&unknown_paint);
        require(full.at("mesh_included")==true && full.at("meshes").size()==5 &&
                full.contains("colour_paint") && !full.at("colour_paint").empty(),"Snapshot geometry or painted triangles omitted");
        for(const auto& mesh:full.at("meshes"))
            require(mesh.contains("vertices_f32le_base64")==binary && mesh.contains("vertices")==!binary,
                    "Snapshot changed numeric/binary mesh fields");
        const auto geometry=full.at("geometry_token").get<std::string>();
        const auto paint=full.at("colour_paint_token").get<std::string>();
        const auto cached=verify(true,binary,geometry,&paint);
        require(cached.at("mesh_included")==false && cached.at("meshes").empty() && !cached.contains("colour_paint"),
                "Known geometry or paint no longer suppresses its payload");
    }
    passed("snapshot value path and legacy string API retain exact numeric, binary, metadata and token-omission wire JSON");

    const auto before=document.snapshot_value(false);
    const auto oid=before.at("objects")[0].at("id").get<std::string>();
    const auto iid=before.at("objects")[0].at("instances")[0].at("id").get<std::string>();
    document.transform(oid,iid,{110,115,0},{0,0,25},{1.2,1.1,1});
    const auto committed=document.snapshot_value(false);
    const auto revision=document.revision();
    require(revision>before.at("revision").get<std::uint64_t>() && committed.at("can_undo")==true,
            "Refresh failure fixture must contain an acknowledged native edit");
    const json edit={{"success",true},{"command","transform"},{"source_commit","snapshot-test"}};
    auto verify_failure=[&](auto snapshot,const std::string& error) {
        unsigned calls=0;
        const auto failed=json::parse(Studio::detail::snapshot_response_json(edit,revision,[&] {
            ++calls;return snapshot();
        }));
        require(calls==1 && failed.at("success")==true && failed.at("command")=="transform" &&
                failed.at("source_commit")=="snapshot-test" && failed.at("document_refresh_required")==true &&
                failed.at("snapshot_error")==error && failed.at("revision")==revision &&
                !failed.contains("document") && !failed.contains("error"),
                "Presentation failure was reported as failed mutation or exposed an unusable document");
        require(document.snapshot_value(false)==committed,"Presentation failure changed the committed document");
    };
    verify_failure([]() -> json { throw std::runtime_error("fixture snapshot build failed"); },"fixture snapshot build failed");
    auto malformed=committed;malformed["source"]=std::string(1,static_cast<char>(0xff));
    std::string encoding_error;
    try { (void)malformed.dump(); } catch(const std::exception& error) { encoding_error=error.what(); }
    require(!encoding_error.empty(),"Serialization failure fixture must contain invalid UTF-8");
    verify_failure([&] { return malformed; },encoding_error);
    auto bad_envelope=edit;bad_envelope["source_commit"]=std::string(1,static_cast<char>(0xff));
    reject([&] { Studio::detail::snapshot_response_json(bad_envelope,revision,[&] { return committed; }); },
            "non-document response encoding failure");
    document.undo();
    require(document.snapshot_value(false).at("objects")==before.at("objects"),"Snapshot failure lost the edit's Undo");
    document.redo();
    require(document.snapshot_value(false).at("objects")==committed.at("objects"),"Snapshot failure lost the edit's Redo");
    passed("snapshot construction and strict encoding failures preserve committed success, revision, document and Undo/Redo");
}

static void verify_presented_open_transaction(const document_fs::path& resources, const document_fs::path& output,
                                              const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(), (output / "open-presentation-work").string());
    const auto run = [&](const json& request) {
        engine.prepare_operation();
        return json::parse(engine.execute(request.dump()));
    };
    const auto original = (output / "painted-two-material-bridge.3mf").string();
    const auto replacement = (output / "affine-expected.3mf").string();
    const auto first = run({{"command", "open"}, {"path", original}, {"mesh", false}}).at("document");
    run({{"command", "add_primitive"}, {"kind", "cube"}, {"size_mm", 15}, {"mesh", false}});
    const auto before = run({{"command", "snapshot"}, {"mesh", false}}).at("document");
    require(before.at("can_undo") == true, "Prepared open fixture needs live Undo");
    const auto prepare = [&] {
        return run({{"command", "open"}, {"path", replacement}, {"binary_mesh", true}, {"defer_commit", true}});
    };
    const auto staged = prepare();
    require(staged.at("document").at("mesh_included") == true && !staged.at("document").at("meshes").empty(),
            "Prepared open returned no replacement geometry");
    require(run({{"command", "snapshot"}, {"mesh", false}}).at("document") == before,
            "Preparing a replacement changed the live document before acknowledgement");
    run({{"command", "open_discard"}});
    reject([&] { run({{"command", "open_commit"}, {"open_token", staged.at("open_token")}}); }, "discarded replacement token");
    const auto undone = run({{"command", "undo"}, {"mesh", false}}).at("document");
    require(undone.at("objects") == first.at("objects") && undone.at("can_redo") == true,
            "Discarding the replacement lost the existing Undo");
    const auto redone = run({{"command", "redo"}, {"mesh", false}}).at("document");
    require(redone.at("objects") == before.at("objects"), "Discarding the replacement lost the existing Redo");

    const auto next = prepare();
    require(next.at("open_token") != staged.at("open_token"), "Open tokens were reused across attempts");
    reject([&] { run({{"command", "open_commit"}, {"open_token", staged.at("open_token")}}); }, "old replacement token");
    run({{"command", "open_commit"}, {"open_token", next.at("open_token")}});
    const auto committed = run({{"command", "snapshot"}, {"binary_mesh", true}}).at("document");
    require(committed == next.at("document") && committed.at("can_undo") == false,
            "Acknowledging the replacement diverged from its prepared scene or inherited history");
    passed("prepared project opens leave the live scene and Undo intact until acknowledged");
}

static void verify_presented_open_display_limit(const document_fs::path& resources, const document_fs::path& output,
                                                const std::function<void(const std::string&)>& passed) {
    constexpr std::size_t cube_triangles = 12;
    constexpr auto max_cubes = Studio::document_display_triangle_budget / cube_triangles;
    const auto write_cubes = [&](const document_fs::path& path, std::size_t count, bool missing_tail = false) {
        auto xml = generic_cube_xml();
        const std::string unit = "centimeter";
        xml.replace(xml.find(unit), unit.size(), "millimeter");
        const std::string build = "<build>";
        xml.resize(xml.find(build) + build.size());
        std::ostringstream items;
        // Share the cube mesh while exercising the display cost of every instance.
        for (std::size_t i = 0; i < count; ++i)
            items << "<item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 "
                  << 10 + 2 * (i % 100) << ' ' << 10 + 2 * (i / 100) << " 0\"/>";
        if (missing_tail) items << "<item objectid=\"99\"/>";
        write_model_package(path, xml + items.str() + "</build></model>");
    };
    const auto at_limit = output / "display-at-limit.3mf";
    const auto over_limit = output / "display-over-limit.3mf";
    const auto over_limit_with_tail = output / "display-over-limit-missing-tail.3mf";
    write_cubes(at_limit, max_cubes);
    write_cubes(over_limit, max_cubes + 1);
    write_cubes(over_limit_with_tail, max_cubes + 1, true);

    Studio::Engine engine(resources.string(), (output / "open-display-limit-work").string());
    const auto run = [&](const json& request) {
        engine.prepare_operation();
        return json::parse(engine.execute(request.dump()));
    };
    const auto prepare = [&](const document_fs::path& path) {
        return run({{"command", "open"}, {"path", path.string()}, {"mesh", true}, {"binary_mesh", true}, {"defer_commit", true}});
    };
    const auto live_scene = [&] {
        return run({{"command", "snapshot"}, {"mesh", true}, {"binary_mesh", true}}).at("document");
    };
    run({{"command", "add_primitive"}, {"kind", "cube"}, {"size_mm", 15}, {"mesh", false}});
    const auto before = live_scene();
    require(before.at("can_undo") == true && !before.at("meshes").empty(), "Display-limit fixture needs a live edit");
    {
        const auto prepared = prepare(at_limit);
        const auto& scene = prepared.at("document");
        require(scene.at("mesh_included") == true && scene.at("objects").size() == 1 &&
                scene.at("objects")[0].at("instances").size() == max_cubes &&
                scene.at("display_triangle_count") == max_cubes * cube_triangles,
                "Opening a project at the display limit lost editable instances or display geometry");
    }
    run({{"command", "open_discard"}});

    // The missing object comes after the over-budget instance. Reaching it
    // before reporting the display limit would allow a late snapshot-only guard.
    for (const auto& path : {over_limit, over_limit_with_tail}) {
        std::string error;
        try { (void)prepare(path); }
        catch (const std::runtime_error& refused) { error = refused.what(); }
        require(error.find("too many parts for the current 3D display budget") != std::string::npos,
                "Expected display-limit refusal while opening " + path.filename().string() + ", got: " + error);
        require(live_scene() == before, "Display-limit refusal changed the current scene or revision");
    }
    const auto undone = run({{"command", "undo"}, {"mesh", false}}).at("document");
    require(undone.at("objects").empty() && undone.at("can_redo") == true,
            "Display-limit refusal lost Undo for the existing scene");
    passed("3MF open admits the display limit and refuses excess before building geometry");
}

static void verify_binary_display_mesh(const document_fs::path& resources, const document_fs::path& output,
                                       const std::function<void(const std::string&)>& passed) {
    Studio::Engine engine(resources.string(),(output/"binary-display-work").string());
    auto run=[&](json request) { engine.prepare_operation();return json::parse(engine.execute(request.dump())); };
    const auto opened=run({{"command","open"},{"path",(output/"affine-expected.3mf").string()},{"mesh",false}}).at("document");
    require(opened["objects"].size()==2 && opened["objects"][0]["volumes"].size()>1,"Binary fixture must be multipart");
    bool mirrored=false,rotated=false,scaled=false;
    for(const auto& object:opened["objects"])for(const auto& instance:object["instances"])for(int axis=0;axis<3;++axis) {
        mirrored |= instance["mirror"][axis].get<double>() < 0;
        rotated |= std::abs(instance["rotation_degrees"][axis].get<double>()) > 1e-5;
        scaled |= std::abs(instance["scale"][axis].get<double>()-1.0) > 1e-5;
    }
    require(mirrored && rotated && scaled,"Binary fixture must exercise mirrored, rotated and scaled instances");
    const auto numeric=run({{"command","snapshot"},{"mesh",true}}).at("document");
    const auto compact=run({{"command","snapshot"},{"mesh",true},{"binary_mesh",true}}).at("document");
    require(numeric["mesh_included"]==true && compact["mesh_included"]==true &&
            numeric["geometry_token"]==compact["geometry_token"] && numeric["meshes"].size()==compact["meshes"].size() &&
            numeric["display_triangle_count"]==compact["display_triangle_count"],"Compact snapshot changed mesh identity or counts");
    for(std::size_t i=0;i<numeric["meshes"].size();++i) {
        auto original=numeric["meshes"][i], packed=compact["meshes"][i];
        require(original.contains("vertices") && !original.contains("vertices_f32le_base64") &&
                packed.contains("vertices_f32le_base64") && !packed.contains("vertices"),"Compact and default mesh fields are wrong");
        const auto values=original.at("vertices");
        const auto text=packed.at("vertices_f32le_base64").get<std::string>();
        require(packed.at("vertex_float_count").get<std::size_t>()==values.size() && values.size()%18==0 && text.size()%4==0,
                "Compact vertex count is invalid");
        std::vector<unsigned char> bytes(text.size()/4*3+1);
        const int decoded=EVP_DecodeBlock(bytes.data(),reinterpret_cast<const unsigned char*>(text.data()),static_cast<int>(text.size()));
        require(decoded>=0,"Compact mesh is not base64");
        std::size_t padding=0;if(!text.empty() && text.back()=='=')++padding;
        if(text.size()>1 && text[text.size()-2]=='=')++padding;
        require(static_cast<std::size_t>(decoded)-padding==values.size()*4,"Compact byte count is invalid");
        for(std::size_t j=0;j<values.size();++j) {
            const float expected=static_cast<float>(values[j].get<double>());std::uint32_t bits;
            std::memcpy(&bits,&expected,sizeof(bits));
            const std::uint32_t actual=std::uint32_t(bytes[4*j]) | (std::uint32_t(bytes[4*j+1])<<8) |
                (std::uint32_t(bytes[4*j+2])<<16) | (std::uint32_t(bytes[4*j+3])<<24);
            require(actual==bits,"Compact float differs from converted numeric mesh");
        }
        original.erase("vertices");packed.erase("vertices_f32le_base64");packed.erase("vertex_float_count");
        require(original==packed,"Compact mesh changed metadata");
    }
    const auto cached=run({{"command","snapshot"},{"mesh",true},{"binary_mesh",true},{"known_geometry",numeric["geometry_token"]}}).at("document");
    require(cached["mesh_included"]==false && cached["meshes"].empty(),"Compact mesh ignored known geometry");
    const auto absent=run({{"command","snapshot"},{"mesh",false},{"binary_mesh",true}}).at("document");
    require(absent["mesh_included"]==false && absent["meshes"].empty(),"Compact mesh ignored mesh=false");
    reject([&]{run({{"command","snapshot"},{"binary_mesh","true"}});},"non-boolean binary_mesh");
    passed("compact float32 display matches numeric meshes and retains cache behavior");
}

static void verify_recovery_uses_live_user_presets(const document_fs::path& resources, const document_fs::path& output,
                                                   const std::function<void(const std::string&)>& passed) {
    // The affine fixture was authored and saved by verify_translation_recovery.
    // Turn it into a foreign project whose valid-length, out-of-range routing
    // requires catalog conformance, selecting an installed custom process.
    const auto original=output/"affine-base.3mf", foreign=output/"foreign-user-preset.3mf";
    InspectPackage source(original); mz_zip_archive writer{};
    require(mz_zip_writer_init_file_v2(&writer,foreign.string().c_str(),0,MZ_ZIP_FLAG_WRITE_ZIP64),"Create foreign fixture");
    bool open=true, replaced=false;
    try {
        for(mz_uint i=0;i<mz_zip_reader_get_num_files(&source.zip);++i) {
            mz_zip_archive_file_stat stat{};require(mz_zip_reader_file_stat(&source.zip,i,&stat),"Read foreign fixture entry");
            if(std::string(stat.m_filename)=="Metadata/project_settings.config") {
                auto config=json::parse(source.read(stat.m_filename));
                config["print_settings_id"]="My Standard @BBL X1C";
                config["outer_wall_speed"]=json::array({"1","2","3"});
                const auto materialCount=config.at("filament_settings_id").size();
                require(materialCount>0,"Foreign fixture needs filaments");
                config["filament_map"]=json::array();
                for(std::size_t n=0;n<materialCount;++n)config["filament_map"].push_back("99");
                config["future_unknown_option"]="1";
                const auto bytes=config.dump();
                require(mz_zip_writer_add_mem(&writer,stat.m_filename,bytes.data(),bytes.size(),MZ_DEFAULT_COMPRESSION),"Write foreign settings");
                replaced=true;
            } else require(mz_zip_writer_add_from_zip_reader(&writer,&source.zip,i),"Copy foreign fixture entry");
        }
        require(replaced && mz_zip_writer_finalize_archive(&writer),"Finalize foreign fixture");
        require(mz_zip_writer_end(&writer),"Close foreign fixture");open=false;
    } catch(...) { if(open)mz_zip_writer_end(&writer); throw; }

    const auto presetRoot=output/"recovery-user-presets";
    document_fs::create_directories(presetRoot/"process");
    std::ofstream(presetRoot/"process"/"My Standard @BBL X1C.json") <<
        R"({"version":"2.5.0.5","name":"My Standard @BBL X1C","from":"User","inherits":"0.20mm Standard @BBL X1C","print_settings_id":"My Standard @BBL X1C","outer_wall_speed":["123"]})";
    std::ofstream(presetRoot/"process"/"My Standard @BBL X1C.info") << "sync_info = \nuser_id = \nsetting_id = \nbase_id = GP252\nupdated_time = 1\n";
    Studio::Engine live(resources.string(),(output/"foreign-user-live").string());
    auto run=[&](json request) { live.prepare_operation();return json::parse(live.execute(request.dump())); };
    const auto loaded=run({{"command","presets_load"},{"directory",presetRoot.string()}});
    require(loaded.at("presets_load").at("loaded").get<int>()==1,"Custom process preset must load");
    const auto opened=run({{"command","open"},{"path",foreign.string()},{"mesh",false}}).at("document");
    const auto expectedConfig=run({{"command","config"}}).at("config");
    require(opened.value("project_loaded",false),"Foreign fixture must be a project");
    require(opened.at("warnings").dump().find("didn't fit this version")!=std::string::npos,
            "Fixture must actually trigger config conformance");
    Studio::Engine systemOnly(resources.string(),(output/"foreign-system-only").string());
    const auto systemOpen=json::parse(systemOnly.execute(json{{"command","open"},{"path",foreign.string()},{"mesh",false}}.dump())).at("document");
    const auto systemConfig=json::parse(systemOnly.execute(json{{"command","config"}}.dump())).at("config");
    // Extent repair can preserve the serialized values even with a missing
    // preset. The distinguishing regression is then the false generic-layout
    // warning: a loaded user preset must remain available to staged import.
    require(opened.at("warnings").dump().find("presets that aren't on this iPad")==std::string::npos &&
            systemOpen.at("warnings").dump().find("presets that aren't on this iPad")!=std::string::npos,
            "Fixture must prove the live custom preset avoids system-only fallback");
    json v2Objects=json::array();
    for(std::size_t i=0;i<opened.at("objects").size();++i) {
        const auto& object=opened.at("objects")[i];
        require(object.at("instances").size()==1,"Fixture needs one instance");
        int plate=-1;
        for(std::size_t p=0;p<opened.at("plates").size();++p)
            for(const auto& member:opened.at("plates")[p].at("objects_and_instances"))
                if(member[0]==i && member[1]==0)plate=static_cast<int>(p);
        v2Objects.push_back({{"name",object.at("name")},{"volume_count",object.at("volumes").size()},
            {"instances",json::array({{{"delta_affine",{1,0,0,0,0,1,0,0,0,0,1,0}},{"plate_index",plate}}})}});
    }
    const auto hash=Studio::PrintPackage::detail::hash_file(foreign);
    const json v2={{"schema_version",2},{"base_sha256",hash},{"plate_count",opened.at("plates").size()},{"objects",v2Objects}};
    const auto restored=run({{"command","restore_translated_project"},{"path",foreign.string()},{"journal",v2},{"mesh",false}}).at("document");
    require(run({{"command","config"}}).at("config")==expectedConfig,"V2 recovery changed conformed global config");
    require(restored.at("plates")==opened.at("plates"),"V2 recovery changed conformed plate configuration");
    require(restored.at("warnings")==opened.at("warnings"),"V2 recovery lost user-preset availability during staged import");
    passed("v2 recovery imports foreign settings with the live user-preset catalog");
}

int main(int argc,char** argv){
    if(argc<3||argc>4){std::cerr<<"usage: StudioDocumentTests <resources> <new-output-directory> [--skip-slice]\n";return 2;}
    const document_fs::path resources=document_fs::canonical(argv[1]),output=document_fs::absolute(argv[2]);
    if(document_fs::exists(output)){std::cerr<<"test output already exists\n";return 2;}
    document_fs::create_directories(output);
    json report={{"schema_version",1},{"success",false},{"tests",json::array()},{"source_revision","56a57d00a591360cf41bf21383915ee5bf357be5"}};
    auto passed=[&](const std::string& name){report["tests"].push_back({{"name",name},{"passed",true}});};
    try{
        verify_atomic_empty_restore(resources,output,passed);
        verify_h2c_empty_host_restore(resources,output / "h2c-empty-host",passed);
        verify_binary_overview(resources,output,passed);
        Studio::DocumentSession document;document.configure_paths(resources.string(),(output/"work").string());
        Studio::ProfileCatalog catalog((resources/"profiles").string());
        {
            Slic3r::DynamicPrintConfig material;
            material.set_key_value("filament_settings_id", new Slic3r::ConfigOptionStrings({
                "Generic PLA @BBL A1M", "Missing fixture preset", "Generic PETG @BBL A1M", "Generic PLA @BBL A1M"}));
            material.set_key_value("filament_type", new Slic3r::ConfigOptionStrings({"PLA", "PLA", "PLA", "PLA"}));
            material.set_key_value("filament_ids", new Slic3r::ConfigOptionStrings({"", "", "", "GFA00"}));
            catalog.resolve_missing_filament_ids(material);
            const auto* ids = material.option<Slic3r::ConfigOptionStrings>("filament_ids");
            require(ids->values == std::vector<std::string>({"GFL99", "", "", "GFA00"}),
                    "Material ID recovery must require an exact preset and type and preserve nonempty IDs");
            passed("Blank material ID recovery uses exact bundled preset and type without replacing authored IDs");
        }
        const json selection={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},
            {"filaments",{"Generic PLA","Generic PETG"}},
            {"overrides",{{"filament_enable_overhang_speed","1,1"},{"filament_bridge_speed","17,23"},{"curr_bed_type","Textured PEI Plate"}}}};
        auto profile=catalog.compose(selection);document.apply_config(profile.config,profile.metadata.dump());
        {
            // A preset switch finds the applied edits it would replace and can keep them.
            Studio::DocumentSession edited;edited.configure_paths(resources.string(),(output/"preset-edits-work").string());
            const json plain={{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Generic PLA","Generic PETG"}}};
            const auto base=catalog.compose(plain);edited.apply_config(base.config,base.metadata.dump());
            require(json::parse(edited.preset_edits(base.config,base.config))["edits"].empty(),"unedited presets reported edits");
            edited.set_config_json(json{{"wall_loops","5"},{"nozzle_temperature","221,250"}}.dump());
            json process=plain;process["process"]="0.16mm Optimal @BBL X1C";
            const auto by_process=json::parse(edited.preset_edits(base.config,catalog.compose(process).config));
            require(by_process["edits"].size()==1&&by_process["edits"][0]["key"]=="wall_loops"&&by_process["edits"][0]["scope"]=="process","process edit not found");
            require(by_process["keep"]["wall_loops"]=="5"&&!by_process["keep"].contains("nozzle_temperature"),"process edit not kept alone");
            require(by_process["edits"][0]["yours"]=="5"&&!by_process["edits"][0]["preset"].get<std::string>().empty()&&
                    by_process["edits"][0]["preset"]!="5","The switch shows both values: "+by_process["edits"][0].dump());
            json material=plain;material["filaments"]={"Generic ABS","Generic PETG"};
            const auto by_material=json::parse(edited.preset_edits(base.config,catalog.compose(material).config));
            require(by_material["edits"].size()==1&&by_material["edits"][0]["key"]=="nozzle_temperature"&&by_material["edits"][0]["filament"]==0,"filament edit not found");
            require(by_material["keep"]["nozzle_temperature"].get<std::string>().rfind("221,",0)==0,"filament edit not carried to the new preset");
            require(by_material["edits"][0]["yours"]=="221"&&!by_material["edits"][0]["preset"].get<std::string>().empty()&&
                    by_material["edits"][0]["preset"]!="221","The switch shows the filament's two values: "+by_material["edits"][0].dump());
            passed("preset switch reports and keeps applied process and filament edits");
        }
        verify_snapshot_json_response(resources,output,profile.config,profile.metadata,passed);
        verify_solid_display_mesh(resources,output,profile.config,profile.metadata,passed);
        write(output/"composed-profile.json",profile.metadata.dump(2));
        verify_generic_3mf(resources,output,profile.config,profile.metadata,passed,argc==3);
        write(output/"cube.obj","v 0 0 0\nv 10 0 0\nv 10 10 0\nv 0 10 0\nv 0 0 10\nv 10 0 10\nv 10 10 10\nv 0 10 10\nf 1 3 2\nf 1 4 3\nf 5 6 7\nf 5 7 8\nf 1 2 6\nf 1 6 5\nf 2 3 7\nf 2 7 6\nf 3 4 8\nf 3 8 7\nf 4 1 5\nf 4 5 8\n");
        verify_transform_bed_settlement(resources,output,profile.config,profile.metadata,passed,argc==3);
        verify_single_volume_mesh_imports(resources,output,profile.config,profile.metadata,passed);
        verify_model_file_imports(resources,output,passed);
        verify_filament_slot_retention(resources,output,passed);
        verify_empty_plate_history(resources,output,selection,catalog,passed);
        verify_project_staging_cleanup(resources,output,profile.config,profile.metadata,passed);
        verify_plates(resources,output,selection,passed,argc==3);
        verify_plate_safety(resources,output,selection,catalog,passed,argc==3);
        verify_preset_diff_and_object_settings(resources,output,passed,argc==3);
        verify_nozzle_grouping(resources,output,passed,argc==3);
        verify_speed_paths(resources,output,selection,passed,argc==3);
        auto imported=json::parse(document.import_file((output/"cube.obj").string()));
        require(imported.at("source_triangle_count")==12,"OBJ triangle count wrong");passed("actual OBJ import");
        const auto oid=imported["objects"][0]["id"].get<std::string>();
        const auto iid=imported["objects"][0]["instances"][0]["id"].get<std::string>();
        document.transform(oid,iid,{110,115,0},{0,0,25},{1.2,1.1,1});
        const auto transformed=json::parse(document.snapshot_json(true));
        require(transformed["meshes"][0]["vertices"].size()==216,"Metal triangle layout wrong");
        require(document.undo(),"Undo unavailable");require(document.redo(),"Redo unavailable");
        require(json::parse(document.snapshot_json())["objects"]==transformed["objects"],"Redo changed geometry");passed("absolute transform, undo, redo, world-space mesh snapshot");
        document.mirror(oid,iid,0);
        require(json::parse(document.snapshot_json())["objects"][0]["instances"][0]["mirror"][0].get<double>()<0,"Mirror not applied");
        document.transform(oid,iid,{120,115,0},{0,0,40},{1.2,1.1,1});
        require(json::parse(document.snapshot_json())["objects"][0]["instances"][0]["mirror"][0].get<double>()<0,"A later transform dropped the mirror");
        require(document.undo()&&document.undo(),"Undo of mirror/transform unavailable");passed("transform keeps an instance's mirror");
        const auto revision=document.revision();write(output/"broken.3mf","not a zip");
        reject([&]{document.import_file((output/"broken.3mf").string());},"malformed project");
        require(document.revision()==revision,"Failed import changed revision");
        require(json::parse(document.snapshot_json())["objects"]==transformed["objects"],"Failed import replaced model");passed("malformed project preserves previous document");
        document.create_parity_fixture();
        const auto fixture=json::parse(document.snapshot_json(true));write(output/"fixture-before.json",fixture.dump(2));
        require(fixture["objects"][0]["volumes"].size()==5,"fixture missing volume/modifier");
        report["save"]=json::parse(document.save_project((output/"painted-two-material-bridge.3mf").string()));
        passed("actual Bambu 3MF export and semantic reopen verification");
        reject([&]{document.save_project((output/"painted-two-material-bridge.3mf").string());},"overwrite existing project");passed("existing output preservation");
        verify_inactive_fast_purge_default(resources,output,output/"painted-two-material-bridge.3mf",catalog,passed);
        verify_variable_device_rows(resources,output,output/"painted-two-material-bridge.3mf",catalog,passed);
        verify_duplicate(resources,output,output/"painted-two-material-bridge.3mf",passed);
        verify_saved_ams_slots(resources,output,output/"painted-two-material-bridge.3mf",passed);
        verify_translation_recovery(resources,output,output/"painted-two-material-bridge.3mf",passed);
        verify_presented_open_transaction(resources,output,passed);
        verify_presented_open_display_limit(resources,output,passed);
        verify_binary_display_mesh(resources,output,passed);
        verify_recovery_uses_live_user_presets(resources,output,passed);
        verify_append_triangle_budget(passed);
        verify_append(resources,output,output/"painted-two-material-bridge.3mf",profile.config,profile.metadata,passed,argc==3);
        verify_filament_removal_and_3mf_append(resources,output,output/"painted-two-material-bridge.3mf",passed);
        verify_batch_edits(resources,output,output/"painted-two-material-bridge.3mf",passed);
        verify_measure(resources,output,passed);
        verify_layer_height(resources,output,passed);
        verify_cut(resources,output,passed);
        verify_parts(resources,output,passed,argc==3);
        verify_object_booleans(resources,output,passed);
        verify_painting(resources,output,passed);
        Studio::DocumentSession reopened;reopened.configure_paths(resources.string(),(output/"reopen-work").string());
        const auto after=json::parse(reopened.import_file((output/"painted-two-material-bridge.3mf").string()));write(output/"fixture-after.json",after.dump(2));
        require(after["objects"][0]["volumes"][2]["support_painted"]==true,"support paint lost");
        require(after["objects"][0]["volumes"][2]["seam_painted"]==true,"seam paint lost");
        require(after["objects"][0]["volumes"][3]["material_painted"]==true,"material paint lost");
        require(after["objects"][0]["adaptive_layers"]==fixture["objects"][0]["adaptive_layers"],"adaptive profile lost");
        require(after["plates"][0]["name"]=="Painted bridge parity","plate name lost");passed("project paint, material assignment, modifier, adaptive layers and plate survive open");
        reopened.prepare_operation();reopened.cancel();
        const auto queued_cancel=reopened.slice((output/"queued-cancel").string(),2);
        require(queued_cancel.canceled&&!queued_cancel.success,"queued cancel was lost");passed("cancellation between admission and worker start");
        if(argc==3){
            reopened.prepare_operation();std::atomic<bool> requested{false};
            auto canceled=reopened.slice((output/"cancel-in-process").string(),2,[&](const Studio::DocumentProgress& p){if(p.percent>=5&&!requested.exchange(true))reopened.cancel();});
            write(output/"cancel-report.json",canceled.report_json);
            require(requested.load()&&canceled.canceled&&!canceled.success,"direct Print cancellation did not terminate job: "+canceled.error);passed("in-process direct Print cancellation");
            reopened.prepare_operation();const auto sliced=reopened.slice((output/"sliced").string(),2);
            write(output/"slice-result.json",sliced.report_json);require(sliced.success,"slice failed: "+sliced.error);
            const auto slicing=json::parse(sliced.report_json);require(slicing["support_layer_count"].get<std::size_t>()>0,"support fixture produced no support");
            require(slicing["extrusion_tools"]==json::array({0,1}),"fixture did not use both materials");
            require(slicing.at("extrusion_tool_role_move_counts").at("1").at(std::to_string(int(Slic3r::erBridgeInfill))).get<int>()>0,"material 2 did not exercise actual bridge extrusion");
            std::ifstream preview_file(sliced.preview_path);const auto preview=json::parse(preview_file);
            require(!preview["segments"].empty()&&!preview["layer_z"].empty(),"No actual processed preview toolpaths");
            const auto& preview_filaments = preview.at("move_info").at("filaments");
            require(preview_filaments.size() == 2, "Missing preview filament rows");
            double extrusion_seconds = 0;
            for (const auto& row : preview_filaments) {
                const auto& route = slicing.at("routing").at("completed").at(row.at("slot").get<std::size_t>());
                require(route.at("nozzles").size() == 1 && row.at("extruder") == route.at("nozzles").front().at("logical_extruder") &&
                        row.at("group") == route.at("nozzles").front().at("nozzle_group"), "Preview must use the completed nozzle route");
                extrusion_seconds += row.value("extrusion_s", 0.0);
            }
            require(extrusion_seconds > 0 && extrusion_seconds <= slicing.at("estimated_seconds").get<double>(), "Invalid preview extrusion intervals");
            report["slice"]=slicing;passed("real two-material bridge/support slice, export and processed layer preview");
            {
                // Desktop's G-code window: each row names the G-code line of the move it ends on.
                std::ifstream gcode_file(sliced.gcode_path);std::vector<std::string> gcode_lines;std::string text_line;
                while(std::getline(gcode_file,text_line))gcode_lines.push_back(text_line);
                std::size_t checked=0;
                for(const auto& row:preview["segments"]){
                    if(row.size()<19||row[9]!=10)continue;
                    const auto line=row[18].get<std::size_t>();
                    require(line>=1&&line<=gcode_lines.size(),"A G-code line outside the file: "+std::to_string(line));
                    const auto& raw=gcode_lines[line-1];
                    const auto code=raw.substr(std::min(raw.size(),raw.find_first_not_of(" \t")));
                    require(code.rfind("G0",0)==0||code.rfind("G1",0)==0||code.rfind("G2",0)==0||code.rfind("G3",0)==0,"Row's G-code line is not a move: "+code);
                    if(++checked==200)break;
                }
                require(checked>0,"No extrusion rows to check against the G-code");
            }
            report["independent_preview_validation"]=verify_preview_against_upstream_viewer(sliced.gcode_path,preview,slicing.at("move_count").get<std::size_t>());
            passed("preview matches standalone upstream viewer: real points only, path length kept per tool and role");
            // Desktop's preview-only G-code: the sliced file's moves come back as a preview.
            Studio::Engine viewer(resources.string(),(output/"gcode-view-engine-work").string());
            auto view=[&](json request){viewer.prepare_operation();return json::parse(viewer.execute(request.dump()));};
            const auto viewed=view({{"command","gcode_preview"},{"path",sliced.gcode_path},{"output_directory",(output/"gcode-view").string()}}).at("gcode_preview");
            require(viewed.at("layers").get<std::size_t>()==preview["layer_z"].size()&&viewed.at("estimated_seconds").get<double>()>0,
                    "The G-code's layers and time are read: "+viewed.dump().substr(0,300));
            report["lossless_layer_detail_validation"]=verify_lossless_layer_details(sliced.gcode_path,output/"gcode-view"/"preview-layers.zip");
            passed("lossless layer sections match every upstream arc endpoint, seam, material and move");
            std::ifstream viewed_file(viewed.at("preview_path").get<std::string>());const auto viewed_preview=json::parse(viewed_file);
            require(!viewed_preview.at("segments").empty()&&viewed_preview.at("segment_schema").size()==20,"The G-code preview has the same rows as a slice");
            bool refused=false;try{view({{"command","gcode_preview"},{"path",(output/"document-tests.json").string()},{"output_directory",(output/"gcode-view-2").string()}});}catch(...){refused=true;}
            require(refused,"A file that isn't G-code is refused");
            passed("gcode_preview: a G-code file becomes a preview without touching the project");
            {
                // Distinct external colors/names must come from this file, not
                // the viewer engine's current project. No additional slicing.
                const auto before=view({{"command","snapshot"},{"mesh",false}}).at("document");
                std::ifstream source(sliced.gcode_path);std::ostringstream colored,unnamed,missing;std::string line;
                bool found_colors=false,found_names=false;
                while(std::getline(source,line)){
                    if(line.rfind("; filament_colour =",0)!=0&&line.rfind("; filament_settings_id =",0)!=0&&line.rfind("; printer_settings_id =",0)!=0)
                        missing<<line<<'\n';
                    if(line.rfind("; filament_colour =",0)==0){line="; filament_colour = #F01020;#20E040";found_colors=true;}
                    if(line.rfind("; filament_settings_id =",0)==0){
                        colored<<"; filament_settings_id = \"External red\";\"External green\"\n";
                        unnamed<<"; filament_settings_id = \"\";\"\"\n";found_names=true;
                    }else{colored<<line<<'\n';unnamed<<line<<'\n';}
                }
                require(found_colors&&found_names,"Fixture G-code lacks its color/name configuration fields");
                write(output/"external-colors.gcode",colored.str());write(output/"external-colors-unnamed.gcode",unnamed.str());
                write(output/"external-missing-metadata.gcode",missing.str());
                for(const int variant:{0,1,2}){
                    const bool names=variant==0,absent=variant==2;
                    const auto file=output/(absent?"external-missing-metadata.gcode":names?"external-colors.gcode":"external-colors-unnamed.gcode");
                    const auto response=view({{"command","gcode_preview"},{"path",file.string()},
                                              {"output_directory",(output/(absent?"external-missing-view":names?"external-colors-view":"external-unnamed-view")).string()}}).at("gcode_preview");
                    require(response.at("filament_colors")== (absent?json::array():json::array({"#F01020","#20E040"})),"Imported preview lost source-file colors or supplied defaults for absent colors");
                    require(response.at("filament_names")== (absent?json::array():names?json::array({"External red","External green"}):json::array({"",""})),
                            "Imported preview substituted unknown material names");
                    Slic3r::GCodeProcessor source_viewer;source_viewer.init_filament_maps_when_import_only_gcode();source_viewer.process_file(file.string());
                    require(response.at("filament_count")==source_viewer.get_result().filaments_count&&
                            response.at("printer_profile_name")==source_viewer.get_result().settings_ids.printer,"Imported metadata does not match its processor");
                    std::ifstream imported(response.at("preview_path").get<std::string>());const auto imported_preview=json::parse(imported);
                    verify_preview_timeline(source_viewer.get_result(),imported_preview,0);
                    require(view({{"command","snapshot"},{"mesh",false}}).at("document")==before,"External preview changed the open project");
                }
                passed("gcode_preview: source colors and known/unknown names remain independent of the open project; timeline matches source moves");
            }
            {
                // Desktop's Export toolpaths as OBJ: the extrusions as solid beads with a material per colour.
                const auto folder=output/"toolpaths";std::filesystem::create_directories(folder);
                auto export_obj=[&](const std::string& name,json options){
                    return view({{"command","export_toolpaths"},{"gcode_path",sliced.gcode_path},{"path",(folder/(name+".obj")).string()},{"options",options}}).at("toolpaths");};
                struct ObjStats{std::size_t v=0,vn=0,f=0,materials=0,max_index=0;float min_z=1e9f,max_z=-1e9f;bool mtllib=false;};
                auto read_obj=[&](const std::filesystem::path& path){ObjStats stats;std::ifstream in(path);std::string line;
                    while(std::getline(in,line)){
                        if(line.rfind("v ",0)==0){++stats.v;float x,y,z;std::sscanf(line.c_str()+2,"%f %f %f",&x,&y,&z);stats.min_z=std::min(stats.min_z,z);stats.max_z=std::max(stats.max_z,z);}
                        else if(line.rfind("vn ",0)==0)++stats.vn;
                        else if(line.rfind("usemtl ",0)==0)++stats.materials;
                        else if(line.rfind("mtllib ./",0)==0)stats.mtllib=true;
                        else if(line.rfind("f ",0)==0){++stats.f;std::size_t a,an,b,bn,c,cn;
                            require(std::sscanf(line.c_str()+2,"%zu//%zu %zu//%zu %zu//%zu",&a,&an,&b,&bn,&c,&cn)==6,"A face is v//vn: "+line);
                            stats.max_index=std::max({stats.max_index,a,b,c});require(an>=1&&bn>=1&&cn>=1,"Face normals are 1-based");}}
                    return stats;};
                const json two_colours={{"mode","material"},{"palette",json::array({json::array({1.0,0.0,0.0}),json::array({0.0,0.0,1.0}),json::array({0.6,0.6,0.6})})}};
                const auto all=export_obj("all",{{"color",two_colours}});
                const auto stats=read_obj(folder/"all.obj");
                require(std::filesystem::exists(folder/"all.mtl")&&stats.mtllib,"The OBJ names its material file beside it");
                require(stats.v==all.at("vertices").get<std::size_t>()&&stats.v==8*all.at("beads").get<std::size_t>()&&stats.vn==4*all.at("beads").get<std::size_t>(),
                        "Eight corners and four normals per bead: "+all.dump());
                require(stats.f==all.at("triangles").get<std::size_t>()&&stats.max_index<=stats.v&&stats.f>=8*all.at("beads").get<std::size_t>(),"Faces stay inside the vertices");
                require(stats.materials==all.at("materials").get<std::size_t>()&&stats.materials==slicing["extrusion_tools"].size(),
                        "One material per filament colour: "+std::to_string(stats.materials)+" for "+slicing["extrusion_tools"].dump());
                const float top=preview["layer_z"].back().get<float>();
                require(stats.min_z>-0.001f&&stats.max_z<=top+0.001f,"Beads sit from the bed to the top layer: "+std::to_string(stats.min_z)+".."+std::to_string(stats.max_z));
                // Preview's layer range and hidden line types limit what is exported.
                const auto first=export_obj("first",{{"color",two_colours},{"first_layer",0},{"last_layer",0}});
                const auto first_stats=read_obj(folder/"first.obj");
                require(first.at("beads").get<std::size_t>()<all.at("beads").get<std::size_t>()&&first_stats.max_z<=preview["layer_z"][0].get<float>()+0.001f,
                        "Only the first layer: "+first.dump());
                json roles=json::array();for(const auto& row:preview["segments"])if(row[9]==10)roles.push_back(row[8]);
                bool nothing=false;try{export_obj("none",{{"color",two_colours},{"hidden_roles",roles}});}catch(const std::exception& e){nothing=std::string(e.what()).find("No toolpaths")!=std::string::npos;}
                require(nothing,"Hiding every line type leaves nothing to export");
                const auto speed=export_obj("speed",{{"color",{{"mode","range"},{"value","speed"},{"range",json::array({10.0,500.0})},
                    {"palette",json::array({json::array({1.0,0.0,1.0}),json::array({1.0,1.0,0.0}),json::array({0.0,1.0,0.0})})}}}});
                require(speed.at("materials").get<std::size_t>()>2,"Speed colours make several materials: "+speed.dump());
                bool refused_path=false;try{view({{"command","export_toolpaths"},{"gcode_path",sliced.gcode_path},{"path",(folder/"x.stl").string()}});}catch(...){refused_path=true;}
                require(refused_path,"Only an .obj path is accepted");
                passed("export_toolpaths: Preview's toolpaths as an OBJ with materials, limited to the shown layers and line types");
            }
            // The max volumetric speed wall prints faster as it climbs (GCode.cpp's Calib_Vol_speed_Tower).
            json::parse(reopened.calibrate("vol_speed",5,20,0.5,0));
            reopened.prepare_operation();const auto speed_slice=reopened.slice((output/"speed-test").string(),2);
            require(speed_slice.success,"The speed test slices: "+speed_slice.error);
            std::ifstream speed_gcode(speed_slice.gcode_path);std::string gcode_line;double at_z=0,feed=0,low_feed=0,high_feed=0;
            while(std::getline(speed_gcode,gcode_line)){
                if(gcode_line.rfind("G1 ",0)!=0&&gcode_line.rfind("G2 ",0)!=0&&gcode_line.rfind("G3 ",0)!=0)continue;
                auto word=[&](char axis,double& out){const auto at=gcode_line.find(std::string(" ")+axis);if(at==std::string::npos)return false;out=std::atof(gcode_line.c_str()+at+2);return true;};
                double value=0;if(word('Z',value))at_z=value;if(word('F',value))feed=value;
                if(gcode_line.find(" E")==std::string::npos||(gcode_line.find(" X")==std::string::npos&&gcode_line.find(" Y")==std::string::npos))continue;
                if(at_z>2&&at_z<5)low_feed=std::max(low_feed,feed);
                if(at_z>28&&at_z<31)high_feed=std::max(high_feed,feed);
            }
            require(low_feed>0&&high_feed>low_feed*2,"The wall speeds up with height: "+std::to_string(low_feed)+" to "+std::to_string(high_feed)+" mm/min");
            passed("max volumetric speed: the vase wall slices and its outer wall speeds up with height");
        }else{require(std::string(argv[3])=="--skip-slice","Unknown test argument");report["slice_not_run"]=true;}
        report["success"]=true;
    }catch(const std::exception& e){report["error"]=e.what();}
    write(output/"document-tests.json",report.dump(2));std::cout<<json{{"success",report["success"]},{"report",(output/"document-tests.json").string()},{"error",report.value("error","")}}.dump()<<"\n";
    return report["success"]==true?0:1;
}
