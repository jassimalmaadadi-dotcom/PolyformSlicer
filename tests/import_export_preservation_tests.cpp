#include "DocumentSession.hpp"
#include "Engine.hpp"
#include "ProfileCatalog.hpp"
#include <libslic3r/Format/bbs_3mf.hpp>
#include <libslic3r/PresetBundle.hpp>
#include <libslic3r/MultiNozzleUtils.hpp>
#include <libslic3r/Model.hpp>
#include <libslic3r/miniz_extension.hpp>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <set>
using namespace Slic3r;
using json=nlohmann::json;
namespace viewFS=std::filesystem;
void need(bool ok,const char* message){if(!ok)throw std::runtime_error(message);}
std::string bytes(const viewFS::path& p){std::ifstream f(p,std::ios::binary);need(bool(f),"Cannot read original fixture");return {std::istreambuf_iterator<char>(f),std::istreambuf_iterator<char>()};}
json command(Studio::Engine& e,json q){q["mesh"]=false;e.prepare_operation();return json::parse(e.execute(q.dump()));}
json good(Studio::Engine& e,json q){auto j=command(e,std::move(q));need(j.value("success",false),"Unexpected command rejection");return j;}
struct Bare{DynamicPrintConfig config;Model model;PlateDataPtrs plates;std::vector<Preset*> presets;~Bare(){release_PlateData_list(plates);for(auto* p:presets)delete p;}};
void load(const viewFS::path& path,Bare& b){bool bambu=false;Semver v;ConfigSubstitutionContext s(ForwardCompatibilitySubstitutionRule::Enable);need(load_bbs_3mf(path.c_str(),&b.config,&s,&b.model,&b.plates,&b.presets,&bambu,&v,nullptr,LoadStrategy::LoadModel|LoadStrategy::LoadConfig|LoadStrategy::LoadAuxiliary|LoadStrategy::AddDefaultInstances|LoadStrategy::Silence)&&bambu,"Cannot load actual project for comparison");}
std::string settings_text(const viewFS::path& source){mz_zip_archive r{};need(open_zip_reader(&r,source.string()),"Cannot read source ZIP");struct Close{mz_zip_archive* p;~Close(){close_zip_reader(p);}}close{&r};const int i=mz_zip_reader_locate_file(&r,"Metadata/project_settings.config",nullptr,0);need(i>=0,"No producer settings");mz_zip_archive_file_stat st{};need(mz_zip_reader_file_stat(&r,i,&st),"Cannot inspect producer settings");std::string text(std::size_t(st.m_uncomp_size),'\0');need(mz_zip_reader_extract_to_mem(&r,i,text.data(),text.size(),0),"Cannot read producer settings");return text;}
json settings(const viewFS::path& p){return json::parse(settings_text(p));}
void fixture(const viewFS::path& source,const viewFS::path& dest,const std::function<std::string(std::string)>& transform){mz_zip_archive r{},w{};need(open_zip_reader(&r,source.string()),"Cannot open fixture source");bool reading=true,writing=false;try{need(mz_zip_writer_init_file_v2(&w,dest.c_str(),0,MZ_ZIP_FLAG_WRITE_ZIP64),"Cannot create fixture");writing=true;int count=0;for(mz_uint i=0;i<mz_zip_reader_get_num_files(&r);++i){mz_zip_archive_file_stat st{};need(mz_zip_reader_file_stat(&r,i,&st),"Cannot inspect fixture member");bool ok;if(std::string(st.m_filename)=="Metadata/project_settings.config"){auto text=transform(settings_text(source));ok=mz_zip_writer_add_mem(&w,st.m_filename,text.data(),text.size(),MZ_DEFAULT_COMPRESSION);++count;}else ok=mz_zip_writer_add_from_zip_reader(&w,&r,i);need(ok,"Cannot copy fixture member");}need(count==1&&mz_zip_writer_finalize_archive(&w),"Cannot finalize fixture");need(mz_zip_writer_end(&w),"Cannot close fixture");writing=false;need(close_zip_reader(&r),"Cannot close fixture source");reading=false;}catch(...){if(writing)mz_zip_writer_end(&w);if(reading)close_zip_reader(&r);throw;}}
std::string append_row(std::string text,const std::string& row){const auto end=text.find_last_not_of(" \r\n\t");need(end!=std::string::npos&&text[end]=='}',"Expected settings object");text.insert(end,","+row);return text;}
std::string cell(const ConfigOption* value,std::size_t row){need(value&&value->is_vector(),"Expected vector option");std::unique_ptr<ConfigOption> c(value->clone());auto* v=static_cast<ConfigOptionVectorBase*>(c.get());v->set_at(value,0,row);v->resize(1);return c->serialize();}
void unchanged_except(const DynamicPrintConfig& a,const DynamicPrintConfig& b,const std::set<std::string>& keys){need(a.keys()==b.keys(),"Material edit changed option inventory");for(const auto& k:a.keys())if(!keys.count(k)){const auto* x=a.option(k);const auto* y=b.option(k);need(x&&y&&x->type()==y->type()&&*x==*y,"Material edit changed an unrelated option");}}
void duplicate_identity_fixture(const viewFS::path& source,const viewFS::path& dest,bool missing_process=false){mz_zip_archive r{},w{};need(open_zip_reader(&r,source.string()),"Cannot open source fixture");bool reading=true,writing=false;try{need(mz_zip_writer_init_file_v2(&w,dest.c_str(),0,MZ_ZIP_FLAG_WRITE_ZIP64),"Cannot create private ambiguity fixture");writing=true;std::size_t changed=0;for(mz_uint i=0;i<mz_zip_reader_get_num_files(&r);++i){mz_zip_archive_file_stat st{};need(mz_zip_reader_file_stat(&r,i,&st),"Cannot inspect archive entry");if(std::string(st.m_filename)=="Metadata/project_settings.config"){std::string text(std::size_t(st.m_uncomp_size),'\0');need(mz_zip_reader_extract_to_mem(&r,i,text.data(),text.size(),0),"Cannot read fixture settings");auto j=json::parse(text);if(missing_process)j["print_extruder_variant"][1]="Direct Drive Future Flow";else j["filament_extruder_variant"][1]=j["filament_extruder_variant"][0];text=j.dump();need(mz_zip_writer_add_mem(&w,st.m_filename,text.data(),text.size(),MZ_DEFAULT_COMPRESSION),"Cannot write private fixture settings");++changed;}else need(mz_zip_writer_add_from_zip_reader(&w,&r,i),"Cannot copy archive member");}need(changed==1&&mz_zip_writer_finalize_archive(&w),"Cannot finalize ambiguity fixture");need(mz_zip_writer_end(&w),"Cannot close ambiguity fixture");writing=false;need(close_zip_reader(&r),"Cannot close source fixture");reading=false;}catch(...){if(writing)mz_zip_writer_end(&w);if(reading)close_zip_reader(&r);throw;}}
// Include after Engine.hpp/json/filesystem/functional. Real native commands,
// no engine double. Caller provides retained isolated output and report sink.
// Include after Engine.hpp/json/filesystem/functional. Real native commands,
// no engine double. Caller provides retained isolated output and report sink.
static void paint_replay_regressions(const std::filesystem::path& resources,
                                    const std::filesystem::path& output,
                                    const std::function<void(const char*)>& pass) {
    using J = nlohmann::json;
    Studio::Engine engine(resources.string(), (output / "paint-replay-work").string());
    auto require = [](bool value, const char* message) { if (!value) throw std::runtime_error(message); };
    auto execute = [&](J request) {
        request["mesh"] = false;
        engine.prepare_operation();
        auto value = J::parse(engine.execute(request.dump()));
        require(value.value("success", false), "Paint engine response failed");
        return value;
    };
    auto reject = [&](J request, const char* message) {
        bool rejected = false;
        try { (void)execute(std::move(request)); } catch (const std::exception&) { rejected = true; }
        require(rejected, message);
    };
    auto same_paint = [&](const J& first, const J& second) {
        for (const auto* key : {"overlay", "areas", "can_undo", "can_redo", "changed"})
            require(first.at(key) == second.at(key), "Paint replay changed visible state/history");
    };
    auto document = execute({{"command","add_primitive"},{"kind","cube"},{"size_mm",20}}).at("document");
    const auto object = document["objects"][0]["id"].get<std::string>();
    const auto instance = document["objects"][0]["instances"][0]["id"].get<std::string>();
    const auto bounds = document["objects"][0]["instances"][0]["bounds"];
    const double x = (bounds["min"][0].get<double>() + bounds["max"][0].get<double>()) / 2;
    const double y = (bounds["min"][1].get<double>() + bounds["max"][1].get<double>()) / 2;
    const J begin = {{"command","paint_begin"},{"object_id",object},{"instance_id",instance},{"kind","supports"}};
    J stroke = {{"command","paint_stroke"},{"operation_id","stroke-1"},
        {"rays",J::array({J{{"origin",{x,y,100.0}},{"direction",{0.0,0.0,-1.0}}}})},
        {"camera",{x,y,100.0}},{"tool","circle"},{"radius_mm",3.0},{"state",1},{"stroke_start",true}};
    execute(begin);
    const auto first = execute(stroke).at("paint");
    require(!first.at("overlay").empty(), "Replay fixture ray missed real cube");
    auto replay = stroke; replay["known_colour_paint"] = "presentation-refreshed";
    same_paint(first, execute(replay).at("paint"));
    pass("paint_reply_loss_replays_without_applying_stroke_twice");
    reject({{"command","open"},{"path",(output / "missing-paint-replay-input.3mf").string()}},
           "Missing import fixture unexpectedly opened");
    same_paint(first, execute(stroke).at("paint"));
    pass("paint_failed_atomic_open_preserves_completed_receipt");
    auto conflicting = stroke; conflicting["state"] = 2;
    reject(conflicting, "Reusing a paint identity for changed authoring was accepted");
    same_paint(first, execute(stroke).at("paint"));
    pass("paint_identity_payload_conflict_preserves_successful_receipt");
    J undo = {{"command","paint_undo"},{"operation_id","undo-1"}};
    const auto undone = execute(undo).at("paint");
    require(undone.at("overlay").empty() && undone.at("can_undo") == false && undone.at("can_redo") == true,
            "Duplicate stroke created a second native Undo boundary");
    same_paint(undone, execute(undo).at("paint"));
    pass("paint_undo_replay_does_not_pop_twice_and_stroke_has_one_boundary");
    const J redo = {{"command","paint_redo"},{"operation_id","redo-1"}};
    const auto redone = execute(redo).at("paint");
    require(!redone.at("overlay").empty() && redone.at("can_redo") == false, "Native paint Redo did not restore stroke");
    same_paint(redone, execute(redo).at("paint"));
    pass("paint_redo_replay_restores_exactly_once");
    const J erase = {{"command","paint_erase_all"},{"operation_id","erase-1"}};
    const auto erased = execute(erase).at("paint");
    require(erased.at("overlay").empty(), "Native paint erase failed");
    same_paint(erased, execute(erase).at("paint"));
    undo["operation_id"] = "undo-erase";
    require(!execute(undo).at("paint").at("overlay").empty(), "Replayed erase inserted extra Undo step");
    pass("paint_erase_replay_keeps_one_undo_step");
    const auto before_done = execute({{"command","snapshot"}}).at("document").at("revision").get<std::uint64_t>();
    const J done = {{"command","paint_end"},{"operation_id","done-1"},{"commit",true}};
    const auto kept = execute(done);
    require(kept.at("changed") == true && kept.at("document").at("revision").get<std::uint64_t>() == before_done + 1,
            "Native paint Done did not commit exactly one revision");
    const auto kept_again = execute(done);
    require(kept_again.at("document").at("revision") == kept.at("document").at("revision") &&
            kept_again.at("document")["objects"][0]["volumes"][0]["support_painted"] == true,
            "Replayed Done changed revision or lost committed paint");
    pass("paint_done_reply_loss_preserves_one_project_commit");
    const auto project_undo = execute({{"command","undo"}}).at("document");
    require(project_undo["objects"][0]["volumes"][0]["support_painted"] == false,
            "One project Undo did not remove completed paint session");
    reject(done, "A stale completed paint receipt ignored document revision change");
    pass("paint_completed_receipt_refuses_changed_document");
    execute(begin);
    require(!execute(stroke).at("paint").at("overlay").empty(), "New paint session retained obsolete operation receipt");
    const J cancel = {{"command","paint_end"},{"operation_id","cancel-1"},{"commit",false}};
    const auto cancelled = execute(cancel), cancelled_again = execute(cancel);
    require(cancelled.at("changed") == false && cancelled_again.at("changed") == false,
            "Replayed Cancel authored project paint");
    pass("paint_new_session_retires_receipt_and_cancel_replays_safely");
    execute(begin);
    auto legacy = stroke; legacy.erase("operation_id");
    require(!execute(legacy).at("paint").at("overlay").empty(), "Legacy paint stroke no longer works");
    require(execute({{"command","paint_undo"}}).at("paint").at("overlay").empty(), "Legacy paint Undo no longer works");
    execute({{"command","paint_end"},{"commit",false}});
    pass("paint_legacy_request_contract_remains_compatible");
    execute(begin);
    auto invalid = stroke; invalid["operation_id"] = "indeterminate-1"; invalid["state"] = 999;
    reject(invalid, "Invalid paint state was accepted");
    reject(invalid, "Indeterminate native failure was replayed blindly");
    auto discard = cancel; discard["operation_id"] = "cancel-after-failure";
    require(execute(discard).at("changed") == false, "Indeterminate failure prevented explicit discard");
    pass("paint_native_failure_fails_closed_but_explicit_discard_remains_available");
}

static void reordered_variant_regression(const viewFS::path& resources, const viewFS::path& out,
                                         const viewFS::path& source,
                                         const json& original_working,
                                         const std::function<void(const char*)>& pass) {
    const auto reordered = out / "reordered-preset-rows.3mf";
    fixture(source, reordered, [](const std::string& text) {
        auto data = json::parse(text);
        const auto reverse_rows = [&](const std::set<std::string>& keys, std::size_t rows, std::size_t stride) {
            for (const auto& key : keys) {
                if (!data.contains(key)) continue;
                auto& values = data.at(key);
                need(values.is_array() && values.size() == rows * stride, "Unexpected 3MF fixture row shape");
                for (std::size_t left = 0; left < rows / 2; ++left)
                    for (std::size_t column = 0; column < stride; ++column)
                        std::swap(values[left * stride + column], values[(rows - left - 1) * stride + column]);
            }
        };
        auto materials = filament_options_with_variant;
        materials.insert("filament_self_index");
        reverse_rows(materials, data.at("filament_self_index").size(), 1);
        auto printer = printer_options_with_variant_1;
        printer.insert({"printer_extruder_id", "printer_extruder_variant"});
        reverse_rows(printer, data.at("printer_extruder_id").size(), 1);
        reverse_rows(printer_options_with_variant_2, data.at("printer_extruder_id").size(), 2);
        auto process = print_options_with_variant;
        process.insert({"print_extruder_id", "print_extruder_variant"});
        reverse_rows(process, data.at("print_extruder_id").size(), 1);
        return data.dump();
    });

    Studio::DocumentSession doc;
    doc.configure_paths(resources.string(), (out / "reordered-work").string());
    doc.import_file(reordered.string(), true, {}, {}, false);
    const auto working = json::parse(doc.presentation_config_json());
    need(working.at("configuration_view").at("validated"), "Reordered settings did not produce a validated working view");
    for (const auto* key : {"nozzle_temperature", "filament_flow_ratio", "filament_extruder_variant",
                            "retraction_length", "machine_max_acceleration_x", "initial_layer_speed",
                            "printer_extruder_variant", "print_extruder_variant"})
        need(working.at("config").at(key) == original_working.at(key), "Reordering source rows changed a selected setting");

    const auto saved = out / "reordered-preset-rows-saved.3mf";
    need(json::parse(doc.save_project(saved.string())).at("semantic_roundtrip_verified"), "Saving reordered settings failed verification");
    const auto input_rows = settings(reordered), output_rows = settings(saved);
    for (const auto* key : {"filament_extruder_variant", "filament_self_index", "nozzle_temperature",
                            "printer_extruder_id", "printer_extruder_variant", "machine_max_acceleration_x",
                            "print_extruder_id", "print_extruder_variant", "initial_layer_speed"})
        need(input_rows.at(key) == output_rows.at(key), "Saving changed the authored order or values");
    Studio::DocumentSession reopened;
    reopened.configure_paths(resources.string(), (out / "reordered-reopen-work").string());
    reopened.import_file(saved.string(), true, {}, {}, false);
    auto reopened_settings = json::parse(reopened.presentation_config_json()).at("config");
    auto imported_settings = working.at("config");
    // Export can regenerate desktop inheritance metadata. Compare every setting.
    for (const auto* key : {"different_settings_to_system", "inherits_group"}) {
        reopened_settings.erase(key);
        imported_settings.erase(key);
    }
    need(reopened_settings == imported_settings, "Reopening reordered settings changed the working configuration");
    pass("reordered_variant_rows_keep_exact_selected_values_and_archived_order");
}

static void saved_printer_compatibility_regression(const viewFS::path& resources, const viewFS::path& out,
                                                    const viewFS::path& source,
                                                    const std::function<void(const char*)>& pass) {
    const std::vector<std::string> saved_printers{"Bambu Lab H2D 0.4 nozzle", "Bambu Lab H2D Pro 0.4 nozzle"};
    const auto input = out / "saved-printer-compatibility.3mf";
    fixture(source, input, [&](const std::string& text) {
        auto data = json::parse(text);
        data["upward_compatible_machine"] = saved_printers;
        data.erase("extruder_nozzle_stats_new");
        return data.dump();
    });

    Studio::DocumentSession doc;
    doc.configure_paths(resources.string(), (out / "saved-printer-compatibility-work").string());
    doc.import_file(input.string(), true, {}, {}, false);
    const auto working = json::parse(doc.presentation_config_json());
    need(working.at("configuration_view").at("validated"), "A saved printer compatibility list prevented preset validation");
    need(working.at("config").at("upward_compatible_machine") == ConfigOptionStrings(saved_printers).serialize(),
         "The working project replaced its saved printer compatibility list");

    const auto saved = out / "saved-printer-compatibility-reexported.3mf";
    need(json::parse(doc.save_project(saved.string())).at("semantic_roundtrip_verified").get<bool>(),
         "Saving the older printer compatibility list failed verification");
    need(settings(saved).at("upward_compatible_machine") == saved_printers,
         "Export replaced the project's saved printer compatibility list");
    pass("saved_printer_compatibility_list_survives_import_and_export");
}

static void profile_authoring_regressions(const viewFS::path& resources,const viewFS::path& out,const viewFS::path& source,
                                         const std::function<void(const char*)>& pass) {
    Studio::DocumentSession doc;doc.configure_paths(resources.string(),(out/"profile-edit-work").string());doc.import_file(source.string(),true,{}, {},false);
    const auto status=json::parse(doc.presentation_config_json()).at("configuration_view");
    doc.edit_expanded_material_settings_json(2,status.at("plate"),status.at("revision"),status.at("view_token"),R"({"filament_flow_ratio":"0.91"})");
    {auto raw=doc.config_copy();const auto* original=raw.option("filament_dev_ams_drying_temperature");need(original&&original->is_vector(),"Missing actual multicolumn device material fixture");std::unique_ptr<ConfigOption> values(original->clone()),single(original->clone());auto* rows=static_cast<ConfigOptionVectorBase*>(values.get());auto* cell_value=static_cast<ConfigOptionVectorBase*>(single.get());cell_value->resize(1);need(single->deserialize("50"),"Could not construct device material edit");need(rows->size()==16,"Unexpected actual device material fixture extent");for(std::size_t row=8;row<12;++row)rows->set_at(single.get(),row,0);doc.set_config_json(json{{"filament_dev_ams_drying_temperature",values->serialize()}}.dump());}
    const auto authored=doc.config_copy();const auto authored_json=doc.config_json();
    json selection={{"printer",authored.option<ConfigOptionString>("printer_settings_id")->value},
                    {"process",authored.option<ConfigOptionString>("print_settings_id")->value},
                    {"filaments",authored.option<ConfigOptionStrings>("filament_settings_id")->values}};
    for(const char* key:{"filament_map","filament_volume_map","filament_nozzle_map"})selection[key]=authored.option<ConfigOptionInts>(key)->values;
    selection["filament_map_mode"]=authored.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode")->serialize();
    selection["nozzle_volume_types"]=authored.option<ConfigOptionEnumsGeneric>("nozzle_volume_type")->values;
    selection["nozzle_configuration"]=json::array();
    for(const auto& group:get_extruder_nozzle_stats(authored.option<ConfigOptionStrings>("extruder_nozzle_stats")->values)){
        json rows=json::array();for(const auto& [flow,count]:group)rows.push_back({{"volume_type",int(flow)},{"count",count}});selection["nozzle_configuration"].push_back(rows);
    }
    Studio::ProfileCatalog catalog((resources/"profiles").string());auto composed=catalog.compose(selection);
    auto colors=authored.option<ConfigOptionStrings>("filament_colour")->values;colors[0]="#123456";
    composed.config.set_key_value("filament_colour",new ConfigOptionStrings(colors));
    doc.apply_profile_edit(composed.config,composed.metadata.dump(),nullptr,false,doc.revision(),true,0,0,1);
    const auto colored=doc.config_copy();
    unchanged_except(authored, colored, {"filament_colour", "filament_multi_colour", "filament_colour_type"});
    need(colored.option<ConfigOptionStrings>("filament_colour")->values==colors,"Color edit failed");
    auto wrong_setup = composed.config;
    wrong_setup.option<ConfigOptionStrings>("filament_settings_id")->values[0] = "Another material";
    const auto color_revision = doc.revision();
    bool rejected = false;
    try {
        doc.apply_profile_edit(wrong_setup, composed.metadata.dump(), nullptr, false, color_revision, true, 0, 0, 1);
    } catch (const std::invalid_argument&) {
        rejected = true;
    }
    need(rejected && doc.revision() == color_revision, "Color edit accepted a different material identity");
    need(doc.undo()&&doc.config_json()==authored_json,"Color Undo lost exact authoring state");pass("profile_color_edit_preserves_all_authored_variant_rows");
    selection["filaments"][0]="Bambu PLA Basic @BBL H2D";composed=catalog.compose(selection);
    doc.apply_profile_edit(composed.config,composed.metadata.dump(),nullptr,false,doc.revision());const auto replaced=doc.config_copy();
    need(replaced.option<ConfigOptionStrings>("filament_settings_id")->values[0]=="Bambu PLA Basic @BBL H2D","Selected material preset did not change");
    for(const char* key:{"nozzle_temperature","filament_flow_ratio","filament_max_volumetric_speed"})for(std::size_t row=3;row<12;++row)
        need(cell(authored.option(key),row)==cell(replaced.option(key),row),"Changing one material preset changed another material's authored variants");
    for(const auto& key:filament_dev_options){const auto* original=dynamic_cast<const ConfigOptionVectorBase*>(authored.option(key));const auto* changed=dynamic_cast<const ConfigOptionVectorBase*>(replaced.option(key));if(!original||!changed)continue;need(original->size()==changed->size()&&original->size()%4==0,"Device-specific material table changed shape");const auto stride=original->size()/4;for(std::size_t row=stride;row<original->size();++row)need(cell(original,row)==cell(changed,row),"Changing one preset changed another material's device-specific settings");}
    need(doc.undo()&&doc.config_json()==authored_json,"Material preset Undo lost exact authoring state");pass("partial_material_preset_edit_preserves_other_materials_all_variants");
}

static void plate_slice_cache_regressions(const viewFS::path& resources,const viewFS::path& out,
                                         const std::function<void(const char*)>& pass){
    Studio::Engine engine(resources.string(),(out/"plate-cache-work").string());
    const auto run=[&](json request){request["mesh"]=false;engine.prepare_operation();return json::parse(engine.execute(request.dump()));};
    const auto ok=[&](json request){auto response=run(std::move(request));if(!response.value("success",false))throw std::runtime_error("Plate-cache command failed: "+response.value("error",std::string()));return response;};
    ok({{"command","profiles"},{"selection",{{"printer","Bambu Lab X1 Carbon 0.4 nozzle"},{"process","0.20mm Standard @BBL X1C"},{"filaments",{"Bambu PLA Basic @BBL X1C"}}}}});
    ok({{"command","add_primitive"},{"kind","cube"},{"size_mm",3}});ok({{"command","plate_add"}});ok({{"command","add_primitive"},{"kind","cube"},{"size_mm",3}});
    const auto snapshot=[&]{return ok({{"command","snapshot"}}).at("document");};
    const auto ids=[](const json& document){std::vector<std::string> result;for(const auto& plate:document.at("plate_view").at("plates"))result.push_back(plate.at("slice_input_id").get<std::string>());return result;};
    auto document=snapshot();const auto original_ids=ids(document);const auto original_revision=document.at("revision");
    std::vector<json> slices;
    for(int plate=0;plate<2;++plate){const auto output=out/("retained-original-"+std::to_string(plate));auto sliced=ok({{"command","slice_package"},{"plate",plate},{"workers",1},{"expected_revision",original_revision},{"output_directory",output.string()}});need(sliced.at("slice_input_id")==original_ids[plate]&&sliced.at("report").at("slice_input_id")==original_ids[plate]&&sliced.at("artifact_revision")==original_revision,"Native slice did not bind exact dependency and artifact revisions");need(!sliced.at("retained_slice_token").get<std::string>().empty(),"Native slice omitted retained token");slices.push_back(std::move(sliced));}
    pass("each_completed_plate_binds_exact_dependencies_and_immutable_artifact_revision");
    need(snapshot().at("retained_slice_count")==2,"Completed plates were not retained independently");bool refused_open=false;try{run({{"command","open"},{"path",(out/"missing-retained-project.3mf").string()}});}catch(const std::exception&){refused_open=true;}need(refused_open&&snapshot().at("retained_slice_count")==2,"Failed project replacement discarded valid retained slices");
    ok({{"command","plate_rename"},{"plate",0},{"name","Renamed first"}});ok({{"command","plate_lock"},{"plate",0},{"locked",true}});ok({{"command","plate_rename"},{"plate",1},{"name","Renamed second"}});
    need(ids(snapshot())==original_ids,"Plate names or locks changed slice dependencies");pass("plate_metadata_changes_preserve_both_dependency_ids");
    const auto refresh=[&](int plate,const std::string& name){return run({{"command","slice_revalidate"},{"token",slices[plate].at("retained_slice_token")},{"plate",plate},{"expected_revision",snapshot().at("revision")},{"output_directory",(out/name).string()},{"package",true}});};
    for(int plate=0;plate<2;++plate){const auto reused=refresh(plate,"retained-refreshed-"+std::to_string(plate));need(reused.value("success",false)&&reused.value("reused",false),"Unchanged plate did not refresh its retained package");need(reused.at("revision")==snapshot().at("revision")&&reused.at("artifact_revision")==original_revision&&reused.at("package_receipt").at("revision")==reused.at("revision"),"Retained output conflated artifact and current metadata revisions");need(bytes(reused.at("gcode_path").get<std::string>())==bytes(slices[plate].at("gcode_path").get<std::string>())&&bytes(reused.at("preview_path").get<std::string>())==bytes(slices[plate].at("preview_path").get<std::string>()),"Revalidation rewrote completed toolpath/preview bytes");need(reused.at("report").value("reused",false),"Revalidation omitted report reuse proof");}
    pass("unchanged_plates_repackage_current_metadata_without_reslicing_or_rewriting_preview");
    document=snapshot();const auto& object=document.at("objects").at(1);const auto& instance=object.at("instances").at(0);auto offset=instance.at("offset_mm").get<std::array<double,3>>();offset[0]+=1;
    ok({{"command","transform"},{"object_id",object.at("id")},{"instance_id",instance.at("id")},{"offset_mm",offset},{"rotation_degrees",instance.at("rotation_degrees")},{"scale",instance.at("scale")}});
    const auto moved_ids=ids(snapshot());need(moved_ids[0]==original_ids[0]&&moved_ids[1]!=original_ids[1],"Moving an instance invalidated unrelated plate or missed target plate");
    const auto stale=refresh(1,"retained-moved-refusal");need(stale.value("success",false)&&!stale.value("reused",true)&&!viewFS::exists(out/"retained-moved-refusal"),"Changed plate reused old toolpaths or created partial artifacts");
    need(refresh(0,"retained-other-plate-edit").value("reused",false),"Unrelated plate change discarded valid completed slice");pass("geometry_edits_invalidate_only_member_plate_and_refuse_stale_token_without_artifacts");
    const auto prior=ids(snapshot());const auto cfg=ok({{"command","config"}}).at("config");const auto old_temperature=std::stoi(cfg.at("nozzle_temperature").get<std::string>());
    ok({{"command","settings"},{"values",{{"nozzle_temperature",std::to_string(old_temperature+1)}}}});
    const auto global=ids(snapshot());need(global[0]!=prior[0]&&global[1]!=prior[1],"Global material change failed to invalidate every dependent plate");
    const auto changed=refresh(0,"retained-global-refusal");need(changed.value("success",false)&&!changed.value("reused",true)&&!viewFS::exists(out/"retained-global-refusal"),"Global material edit reused stale G-code");ok({{"command","undo"}});need(ids(snapshot())==prior,"Undo did not restore exact slice dependencies");pass("global_material_edits_invalidate_all_dependents_and_undo_restores_identity");
    const auto script_config=ok({{"command","config"}}).at("config");
    ok({{"command","settings"},{"values",{{"machine_end_gcode",script_config.at("machine_end_gcode").get<std::string>()+"\n; dependency-check {plate_name}\n"}}}});
    const auto scripted=ids(snapshot());ok({{"command","plate_rename"},{"plate",1},{"name","Template-dependent name"}});const auto script_rename=ids(snapshot());need(script_rename[0]==scripted[0]&&script_rename[1]!=scripted[1],"Plate-name G-code template did not invalidate the renamed plate");ok({{"command","undo"}});ok({{"command","undo"}});need(ids(snapshot())==prior,"Script dependency test Undo did not restore prior inputs");pass("plate_name_script_reference_invalidates_only_renamed_plate");
    ok({{"command","custom_gcode_set"},{"plate",1},{"z",0.2},{"type","custom"},{"gcode","; custom-context {plate_name}"}});const auto custom=ids(snapshot());ok({{"command","plate_rename"},{"plate",1},{"name","Custom-context name"}});const auto custom_rename=ids(snapshot());need(custom_rename[0]==custom[0]&&custom_rename[1]!=custom[1],"Per-plate custom script context ignored the plate name");ok({{"command","undo"}});ok({{"command","undo"}});need(ids(snapshot())==prior,"Custom context Undo did not restore exact inputs");pass("custom_plate_gcode_context_preserves_name_dependency");
    const auto original_preview=slices[0].at("preview_path").get<std::string>();{std::ofstream corrupt(original_preview,std::ios::app);corrupt<<' ';}
    const auto corrupt=refresh(0,"retained-corruption-refusal");need(!corrupt.value("success",true)&&!viewFS::exists(out/"retained-corruption-refusal"),"Corrupted retained artifact was admitted or left partial output");pass("retained_artifact_integrity_failure_refuses_before_publication");
    const auto missing=run({{"command","slice_revalidate"},{"token","expired-token"},{"plate",0},{"expected_revision",snapshot().at("revision")},{"output_directory",(out/"retained-expired-refusal").string()},{"package",false}});
    need(missing.value("success",false)&&!missing.value("reused",true)&&!viewFS::exists(out/"retained-expired-refusal"),"Expired token did not return safe slice fallback");pass("expired_token_returns_explicit_fallback_without_artifacts");
    ok({{"command","new_project"}});need(snapshot().at("retained_slice_count")==0,"Successful new project retained prior thumbnail/capture memory");const auto retired=run({{"command","slice_revalidate"},{"token",slices[1].at("retained_slice_token")},{"plate",0},{"expected_revision",snapshot().at("revision")},{"output_directory",(out/"retired-project-refusal").string()},{"package",false}});need(retired.value("success",false)&&!retired.value("reused",true)&&!viewFS::exists(out/"retired-project-refusal"),"Retired project token published artifacts");pass("successful_project_replacement_releases_all_retained_captures");
}

int main(int argc,char** argv){
 if(argc!=5)return 2;const viewFS::path resources=argv[1],out=argv[2],source=argv[3],truncated=argv[4];if(viewFS::exists(out))return 2;viewFS::create_directories(out);json report={{"success",false},{"checks",json::array()},{"scope","Imported authoring preservation, editing/history, official upstream desktop inheritance, reduced real slice"}};const auto source_bytes=bytes(source),truncated_bytes=bytes(truncated);auto pass=[&](const char* n){report["checks"].push_back(n);};
 try{
  fixture(source,out/"duplicate-known.3mf",[](std::string t){return append_row(t,"\"nozzle_temperature\":[\"999\"]");});
  fixture(source,out/"duplicate-escaped.3mf",[](std::string t){return append_row(t,R"("future_object":{"key":1,"\u006bey":2})");});
  fixture(source,out/"duplicate-wrapper.3mf",[](std::string t){return append_row(t,R"("future_object":{"nested":{"x":1,"x":2}})");});
  duplicate_identity_fixture(source,out/"ambiguous.3mf");duplicate_identity_fixture(source,out/"missing-process.3mf",true);Studio::Engine e(resources.string(),(out/"engine-work").string());good(e,{{"command","profiles"},{"selection",{{"printer","Bambu Lab H2C 0.4 nozzle"},{"process","0.20mm Standard @BBL H2C"},{"filaments",{"Bambu PLA Basic @BBL H2C"}}}}});good(e,{{"command","add_primitive"},{"kind","cube"},{"size_mm",20}});good(e,{{"command","add_primitive"},{"kind","cube"},{"size_mm",20}});good(e,{{"command","undo"}});const auto before=good(e,{{"command","snapshot"}}).at("document"),config=good(e,{{"command","config"}}).at("config");need(before.at("can_undo")&&before.at("can_redo"),"Atomicity seed lacks both histories");
  for(const auto& bad:{truncated,out/"ambiguous.3mf",out/"missing-process.3mf",out/"duplicate-known.3mf",out/"duplicate-escaped.3mf",out/"duplicate-wrapper.3mf"}){bool rejected=false;try{command(e,{{"command","open"},{"path",bad.string()}});}catch(const std::exception&){rejected=true;}need(rejected,"Invalid source was admitted");need(good(e,{{"command","snapshot"}}).at("document")==before&&good(e,{{"command","config"}}).at("config")==config,"Rejected import changed exact prior model/config/history");}need(good(e,{{"command","redo"}}).at("document").at("objects").size()==2,"Failed import lost redo contents");need(good(e,{{"command","undo"}}).at("document").at("objects")==before.at("objects"),"Failed import lost undo contents");pass("truncated_and_ambiguous_import_preserve_actual_history");
  const auto opened=good(e,{{"command","open"},{"path",source.string()}});need(opened.at("document").at("configuration_view").at("validated").get<bool>(),"Open lacks explicit validated no-edit status");report["source_import_warnings"]=opened.at("document").at("warnings");const auto view=good(e,{{"command","config"}});need(view.at("configuration_view").at("state")=="validated_expanded_authoring"&&view.at("configuration_view").at("editable").get<bool>()&&view.at("configuration_view").at("slice_allowed").get<bool>(),"Presentation failed closed status contract");const auto v=view.at("config");need(v.at("filament_self_index")=="1,2,3,4"&&v.at("nozzle_temperature")=="220,220,220,220"&&v.at("filament_flow_ratio")=="0.98,0.98,0.98,0.98"&&v.at("filament_max_volumetric_speed")=="25,25,40,40"&&v.at("filament_cost")=="19.99,19.99,19.99,19.99"&&v.at("inner_wall_speed")=="600,300"&&v.at("outer_wall_speed")=="500,200"&&v.at("sparse_infill_speed")=="600,350","Presentation changed authored material/process values or actual saved-route projection");need(view.at("routing").at("editable").get<bool>()&&!view.at("routing").at("global_requires_repair").get<bool>()&&view.at("routing").at("effective_config")==v,"Routing did not expose the exact validated editable working view");pass("config_and_routing_share_exact_validated_editable_values");
  const auto stable=good(e,{{"command","snapshot"}}).at("document");good(e,{{"command","settings"},{"values",{{"nozzle_temperature","230,230,230,230"}}}});need(good(e,{{"command","config"}}).at("config").at("nozzle_temperature")=="230,230,230,230","Generic settings did not resolve edited rows");good(e,{{"command","undo"}});need(good(e,{{"command","config"}}).at("config")==v,"Generic settings Undo did not restore working values");good(e,{{"command","add_primitive"},{"kind","cube"},{"size_mm",3}});good(e,{{"command","undo"}});need(good(e,{{"command","snapshot"}}).at("document").at("objects")==stable.at("objects"),"Geometry Undo changed imported model");pass("ordinary_settings_and_geometry_edits_use_authoring_history");
  Studio::DocumentSession d;d.configure_paths(resources.string(),(out/"document-work").string());d.import_file(source.string(),true,{}, {},false);Bare raw;load(source,raw);auto authored=d.config_copy();for(const auto& key:raw.config.keys()){const auto* a=raw.config.option(key);const auto* b=authored.option(key);if(!a||!b||a->type()!=b->type()||*a!=*b)throw std::runtime_error("Known producer option changed at import: "+key);}need(authored.option<ConfigOptionStrings>("filament_extruder_variant")->size()==12&&authored.option<ConfigOptionInts>("filament_self_index")->size()==12,"Stored authoring table was flattened");pass("all_known_typed_producer_options_remain_authoritative");const auto raw_before=d.config_json();const auto selected=json::parse(d.presentation_config_json()).at("configuration_view").at("selected_raw_rows").get<std::vector<std::size_t>>();d.set_config_json("{\"nozzle_temperature\":\"230,230,230,230\"}");const auto generic=d.config_copy();for(std::size_t row=0;row<12;++row)need(cell(generic.option("nozzle_temperature"),row)==(std::find(selected.begin(),selected.end(),row)!=selected.end()?"230":cell(authored.option("nozzle_temperature"),row)),"Generic settings changed an unselected source row");need(d.undo()&&d.config_json()==raw_before,"Generic settings Undo lost authored source");pass("generic_material_settings_preserve_every_unselected_variant");
  const auto saved=out/"known-typed-verified.3mf";need(json::parse(d.save_project(saved.string())).at("semantic_roundtrip_verified").get<bool>(),"Known typed save did not pass unchanged semantic verification");Studio::DocumentSession reopened;reopened.configure_paths(resources.string(),(out/"reopen-work").string());reopened.import_file(saved.string(),true,{}, {},false);const auto again=reopened.config_copy();for(const auto& key:raw.config.keys()){if(key=="different_settings_to_system")continue;const auto* a=raw.config.option(key);const auto* b=again.option(key);if(!a||!b||a->type()!=b->type()||*a!=*b)throw std::runtime_error("Known producer option changed on save/reopen: "+key);}need(again.option<ConfigOptionInts>("filament_self_index")->size()==12&&again.option<ConfigOptionInts>("filament_map_2"),"Save/reopen lost authored/derived-option presence");pass("known_typed_raw_save_and_reopen_pass_unweakened_semantics");
  const auto original_json=settings(source),saved_json=settings(saved);report["raw_source_unrecognized_rows"]=json::object();report["raw_source_known_row_count"]=raw.config.keys().size();for(const auto& item:original_json.items())if(item.key()!="name"&&item.key()!="from"&&item.key()!="version"&&!raw.config.option(item.key()))report["raw_source_unrecognized_rows"][item.key()]=item.value();report["unrecognized_rows_retained_in_saved_JSON"]=json::object();for(const auto& item:report["raw_source_unrecognized_rows"].items())report["unrecognized_rows_retained_in_saved_JSON"][item.key()]=saved_json.contains(item.key())&&saved_json.at(item.key())==item.value();report["complete_source_fidelity_qualified"]=false;need(original_json.contains("nozzle_type")&&report["raw_source_unrecognized_rows"].contains("nozzle_type"),"Expected unknown physical-type source row not reported");need(saved_json.at("nozzle_type")==original_json.at("nozzle_type"),"Actual opaque nozzle_type producer row was lost");pass("actual_unknown_nozzle_type_retained_in_saved_JSON");
  const std::string future=R"({"large":9007199254740993,"decimal":1.0000000000000000000000000001,"nested":{"array":[-0,1e-20]}})";
  fixture(source,out/"future.3mf",[&](std::string text){return append_row(text,"\"future_exact\":"+future);});
  Studio::DocumentSession future_doc;future_doc.configure_paths(resources.string(),(out/"future-work").string());future_doc.import_file((out/"future.3mf").string(),true,{}, {},false);
  const auto future_saved=out/"future-verified.3mf";need(json::parse(future_doc.save_project(future_saved.string())).at("semantic_roundtrip_verified"),"Opaque exact-value save failed semantic verification");
  need(settings_text(future_saved).find("\"future_exact\":"+future)!=std::string::npos,"Unknown numeric value lexemes changed");pass("opaque_nested_numeric_lexemes_survive_verified_archive_save");
  const auto before_edits=d.config_copy();const auto before_text=d.config_json();const auto original_status=json::parse(d.presentation_config_json()).at("configuration_view");
  const auto edit=[&](std::size_t m,const json& values){const auto status=json::parse(d.presentation_config_json()).at("configuration_view");d.edit_expanded_material_settings_json(m,status.at("plate"),status.at("revision"),status.at("view_token"),values.dump());};
  edit(0,{{"filament_flow_ratio","0.91"}});const auto after_one=d.config_copy();const auto after_one_text=d.config_json();
  unchanged_except(before_edits,after_one,{"filament_flow_ratio","different_settings_to_system"});
  for(std::size_t r=0;r<12;++r)need(cell(after_one.option("filament_flow_ratio"),r)==(r==0?"0.91":cell(before_edits.option("filament_flow_ratio"),r)),"First material edit changed an unselected raw variant");
  edit(2,{{"nozzle_temperature","225"}});const auto after_two=d.config_copy();const auto after_two_text=d.config_json();unchanged_except(after_one,after_two,{"nozzle_temperature","different_settings_to_system"});
  for(std::size_t r=0;r<12;++r)need(cell(after_two.option("nozzle_temperature"),r)==(r==7?"225":cell(after_one.option("nozzle_temperature"),r)),"Second material edit changed an unselected raw variant");
  const auto dirty_before=before_edits.option<ConfigOptionStrings>("different_settings_to_system");const auto dirty_after=after_two.option<ConfigOptionStrings>("different_settings_to_system");for(std::size_t i=0;i<dirty_before->size();++i)if(i!=1&&i!=3)need(dirty_before->values[i]==dirty_after->values[i],"Edit changed another material's modified-key metadata");pass("two_material_edits_change_only_unique_exact_source_rows");
  const auto stable_edit=d.snapshot_json(false);auto expect_edit_refusal=[&](std::size_t m,int plate,std::uint64_t rev,std::string token,json values){bool failed=false;try{d.edit_expanded_material_settings_json(m,plate,rev,token,values.dump());}catch(const std::exception&){failed=true;}need(failed&&d.config_json()==after_two_text&&d.snapshot_json(false)==stable_edit,"Invalid material edit was not an atomic refusal");};
  const auto now=json::parse(d.presentation_config_json()).at("configuration_view");const auto rev=now.at("revision").get<std::uint64_t>();const auto token=now.at("view_token").get<std::string>();
  expect_edit_refusal(0,0,original_status.at("revision"),original_status.at("view_token"),{{"filament_flow_ratio","0.9"}});
  expect_edit_refusal(0,1,rev,token,{{"filament_flow_ratio","0.9"}});expect_edit_refusal(0,0,rev,"foreign-token",{{"filament_flow_ratio","0.9"}});expect_edit_refusal(4,0,rev,token,{{"filament_flow_ratio","0.9"}});
  expect_edit_refusal(0,0,rev,token,{{"nozzle_temperature","225,226"}});expect_edit_refusal(0,0,rev,token,{{"nozzle_temperature","99999"}});expect_edit_refusal(0,0,rev,token,{{"filament_extruder_variant","Direct Drive Standard"}});expect_edit_refusal(0,0,rev,token,{{"nozzle_type","invented"}});pass("stale_foreign_plate_extent_range_and_identity_edits_refuse_atomically");
  need(d.undo()&&d.config_json()==after_one_text,"Undo did not restore exact first authored state");need(d.undo()&&d.config_json()==before_text,"Undo did not restore exact original authored table");need(d.redo()&&d.config_json()==after_one_text,"Redo lost first exact edit");need(d.redo()&&d.config_json()==after_two_text,"Redo lost second exact edit");pass("undo_redo_restore_exact_raw_tables_and_metadata");
  const auto edited_saved=out/"edited-verified.3mf";need(json::parse(d.save_project(edited_saved.string())).at("semantic_roundtrip_verified"),"Edited authoring save failed semantic verification");Studio::DocumentSession edited_reopened;edited_reopened.configure_paths(resources.string(),(out/"edited-reopen-work").string());edited_reopened.import_file(edited_saved.string(),true,{}, {},false);unchanged_except(d.config_copy(),edited_reopened.config_copy(),{"different_settings_to_system"});need(settings(edited_saved).at("nozzle_type")==original_json.at("nozzle_type"),"Known-setting edits overwrote opaque nozzle_type");pass("edited_authoring_and_opaque_rows_save_reopen_exactly");
  const auto engine_status=good(e,{{"command","config"}}).at("configuration_view");good(e,{{"command","material_settings"},{"material",0},{"plate",engine_status.at("plate")},{"expected_revision",engine_status.at("revision")},{"view_token",engine_status.at("view_token")},{"values",{{"filament_flow_ratio","0.91"}}}});need(good(e,{{"command","config"}}).at("config").at("filament_flow_ratio")=="0.91,0.98,0.98,0.98","Engine fenced material command failed");need(good(e,{{"command","undo"}}).at("changed")&&good(e,{{"command","redo"}}).at("changed"),"Engine history rejected qualified material edits");pass("engine_fenced_command_and_history_work_without_general_edit_bypass");
  // A small real Print.apply/process/export uses the imported author's exact
  // table through the same production path. The large painted source is never sliced here.
  Studio::DocumentSession tiny;tiny.configure_paths(resources.string(),(out/"tiny-work").string());auto tiny_config=d.config_copy();tiny.apply_config(tiny_config,json{{"kind","test"},{"producer_version",SEMVER.to_string()}}.dump());tiny.add_primitive("cube",3);const auto tiny_before=tiny.config_json();tiny.prepare_operation();const auto sliced=tiny.slice((out/"tiny-slice").string(),1,{},10000);need(sliced.success,"Reduced imported-variant slice failed");need(tiny.config_json()==tiny_before,"Actual slice changed authored rows");const auto effective=json::parse(bytes(out/"tiny-slice/effective-config.json"));need(effective.at("nozzle_temperature")==json::parse(tiny.presentation_config_json()).at("config").at("nozzle_temperature"),"Actual slice did not use exact selected source values");pass("reduced_real_slice_preserves_raw_authoring_and_selected_values");
  reordered_variant_regression(resources,out,source,view.at("config"),pass);
  saved_printer_compatibility_regression(resources,out,source,pass);
  // Exercise the official desktop preset-inheritance implementation separately
  // from Studio's read_project path. The four values reproduce the causal defect.
  Studio::DocumentSession desktop;desktop.configure_paths(resources.string(),(out/"desktop-work").string());desktop.import_file(source.string(),true,{}, {},false);
  desktop.set_config_json(R"({"enable_support":"1","sparse_infill_density":"10%","sparse_infill_pattern":"gyroid","enable_arc_fitting":"0"})");const auto handoff=out/"desktop-handoff.3mf";desktop.save_project(handoff.string());Bare archive;load(handoff,archive);
  PresetBundle desktop_bundle;desktop_bundle.setup_directories();const auto loaded=desktop_bundle.load_vendor_configs_from_json((resources/"profiles").string(),"BBL",PresetBundle::LoadConfigBundleAttribute::LoadSystem,ForwardCompatibilitySubstitutionRule::Disable);need(loaded.first.empty()&&loaded.second>0,"Desktop loader has no exact parents");desktop_bundle.load_config_model(handoff.string(),archive.config,SEMVER);
  const auto& process=desktop_bundle.prints.get_edited_preset().config;const auto wanted=desktop.config_copy();for(const char* key:{"enable_support","sparse_infill_density","sparse_infill_pattern","enable_arc_fitting"}){const auto* a=wanted.option(key);const auto* b=process.option(key);need(a&&b&&a->type()==b->type()&&*a==*b,"Official desktop preset inheritance changed an authored override");}
  need(settings(handoff).at("print_compatible_printers")==settings(source).at("print_compatible_printers"),"Export changed real process compatibility restrictions");pass("official_desktop_preset_inheritance_preserves_four_authored_overrides");
  profile_authoring_regressions(resources,out,source,pass);
  paint_replay_regressions(resources,out,pass);
  plate_slice_cache_regressions(resources,out,pass);
  need(bytes(source)==source_bytes&&bytes(truncated)==truncated_bytes,"Original input bytes changed");pass("original_input_files_unchanged");report["success"]=true;
 }catch(const std::exception& e){report["error"]=e.what();}
 std::ofstream f(out/"result.json");f<<report.dump(2)<<'\n';std::cout<<json{{"success",report["success"]},{"checks",report["checks"].size()}}.dump()<<'\n';return report["success"].get<bool>()?0:1;
}
