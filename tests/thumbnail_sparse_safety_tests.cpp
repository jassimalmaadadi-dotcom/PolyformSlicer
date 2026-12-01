#include "ThumbnailRenderer.hpp"
#include <libslic3r/Model.hpp>
#include <iostream>
#include <limits>
#include <stdexcept>
namespace Studio::PrintPackage { RevisionThumbnail render_revision_thumbnail_sparse(const Slic3r::Model&,const Slic3r::DynamicPrintConfig&,std::uint64_t,const std::vector<std::size_t>&,const std::function<void()>&,ThumbnailLimits); }
using namespace Slic3r;
namespace P = Studio::PrintPackage;
void require(bool condition, const char* message) { if (!condition) throw std::runtime_error(message); }
Model model() {
    Model value;
    auto* object = value.add_object();
    auto* volume = object->add_volume(make_cube(10, 16, 7));
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    volume->mmu_segmentation_facets.set_triangle_from_string(0, "4");
    auto* instance = object->add_instance();
    instance->loaded_id = 2; instance->use_loaded_id_for_label = true;
    return value;
}
DynamicPrintConfig config() {
    DynamicPrintConfig value;
    value.set_key_value("filament_colour", new ConfigOptionStrings({"#F00000", "#0000F0"}));
    value.set_key_value("filament_type", new ConfigOptionStrings({"PLA", "PLA"}));
    return value;
}
int classification(const Model& model, const DynamicPrintConfig& config, P::ThumbnailLimits limits) {
    try { P::render_revision_thumbnail_sparse(model, config, 41, {2}, {}, limits); return 0; }
    catch (const P::UnsupportedThumbnail&) { return 1; }
    catch (const std::exception&) { return 2; }
}
int main() {
    try {
        auto m = model(); auto c = config();
        P::ThumbnailLimits cap;
        cap.max_painted_source_triangles = 0;
        require(m.objects[0]->volumes[0]->mesh().its.indices.size() == 12, "fixture changed");
        require(classification(m,c,cap) == 1, "source-cap refusal is not recoverable by explicit preview-only opt-in");
        std::cout << "PASS source-cap refusal is typed unsupported; no thumbnail produced\n";
        { auto dense=model();auto* vol=dense.objects[0]->volumes[0];vol->mmu_segmentation_facets.reset();
          for(int i=0;i<12;++i)vol->mmu_segmentation_facets.set_triangle_from_string(i,"4");
          auto dense_cap=cap;dense_cap.max_painted_source_triangles=11;
          require(classification(dense,c,dense_cap)==1,"fully annotated input cannot bypass selector cap");
          std::cout << "PASS fully annotated source cannot bypass selector cap\n"; }
        cap.max_painted_source_triangles = 1;
        require(classification(m,c,cap) == 0, "exact source cap must still render");
        std::cout << "PASS exact unchanged cap still renders\n";
        cap.max_painted_nodes = std::size_t(std::numeric_limits<int>::max());
        require(classification(m,c,cap) == 2, "invalid index limit must remain fatal");
        std::cout << "PASS index range remains fatal\n";
        cap = {};
        m.objects[0]->volumes[0]->mmu_segmentation_facets.reset();
        m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(0, "F");
        require(classification(m,c,cap) == 2, "malformed paint must remain fatal");
        std::cout << "PASS malformed paint remains fatal\n";
        cap.max_painted_source_triangles=0;
        require(classification(m,c,cap) == 2, "malformed paint above source cap must remain fatal");
        std::cout << "PASS malformed paint above cap remains fatal\n";
        for (int kind : {0, 1, 2}) {
            m=model(); auto *v=m.objects[0]->volumes[0]; auto mesh=v->mesh();
            if (kind==0) mesh.its.indices[0][0]=-1;
            if (kind==1) mesh.its.vertices[0].z()=std::numeric_limits<float>::quiet_NaN();
            if (kind==2) mesh.its.indices[0][1]=mesh.its.indices[0][0];
            v->set_mesh(std::move(mesh)); v->mmu_segmentation_facets.reset();v->mmu_segmentation_facets.set_triangle_from_string(0,"4");
            require(classification(m,c,cap)==2,"invalid geometry above source cap must remain fatal");
        }
        std::cout << "PASS over-cap invalid indices, nonfinite vertices and degeneracy remain fatal\n";
        m=model(); cap.max_painted_nodes=11;
        bool needs_sliced_surface=false;
        try { (void)P::render_revision_thumbnail_sparse(m,c,41,{2},{},cap); }
        catch (const P::SlicedImageRequired&) { needs_sliced_surface=true; }
        require(needs_sliced_surface,"valid paint above the node limit must require the sliced image");
        cap={};cap.max_painted_source_triangles=0;cap.max_paint_working_bytes=1;
        require(classification(m,c,cap)==2,"over-cap validation working-memory limit remains fatal");
        std::cout << "PASS valid paint above the node limit uses the sliced image and the validation memory limit remains fatal\n";
        cap={};cap.max_paint_working_bytes=1;m=model();
        require(classification(m,c,cap)==2,"selector working-memory limit must remain fatal");
        m.objects[0]->volumes[0]->mmu_segmentation_facets.reset();m.objects[0]->volumes[0]->mmu_segmentation_facets.set_triangle_from_string(0,"F");
        require(classification(m,c,cap)==2,"malformed paint with working-memory refusal must remain fatal");
        std::cout << "PASS working-memory fallback validates paint first\n";

        cap={};
        cap={};cap.max_paint_working_bytes=70000;m=model();
        require(classification(m,c,cap)==1,"validated input exceeding selector working budget must be unsupported");
        std::cout << "PASS validated selector-memory refusal is unsupported\n";
        m=model(); c.set_key_value("filament_colour",new ConfigOptionStrings({"invalid", "#0000F0"}));
        cap.max_painted_source_triangles=0;
        require(classification(m,c,cap) == 2, "invalid material must remain fatal before cap");
        std::cout << "PASS invalid material remains fatal\n";
        return 0;
    } catch(const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
}
