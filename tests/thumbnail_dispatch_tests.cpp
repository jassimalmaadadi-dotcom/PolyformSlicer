#include "ThumbnailRenderer.hpp"
#include <libslic3r/Model.hpp>
#include <libslic3r/Print.hpp>
#include <iostream>
#include <stdexcept>
#include <string_view>
using namespace Slic3r;
namespace P=Studio::PrintPackage;
namespace Studio::PrintPackage {
RevisionThumbnail render_revision_thumbnail_full(const Slic3r::Model&, const Slic3r::DynamicPrintConfig&,
    std::uint64_t, const std::vector<std::size_t>&, const std::function<void()>&, ThumbnailLimits);
}
void need(bool ok,const char*what){if(!ok)throw std::runtime_error(what);}
Model fixture(bool dense,bool malformed=false){Model m;auto*o=m.add_object();o->config.set_key_value("extruder",new ConfigOptionInt(1));auto*v=o->add_volume(make_cube(10,16,7));for(int i=0;i<(dense?12:1);++i)v->mmu_segmentation_facets.set_triangle_from_string(i,malformed?"F":"4");auto*x=o->add_instance();x->loaded_id=2;x->use_loaded_id_for_label=true;return m;}
int classify(const Model&m,const DynamicPrintConfig&c,P::ThumbnailLimits limits){try{P::render_revision_thumbnail(m,c,41,{2},{},limits);return 0;}catch(const P::UnsupportedThumbnail&){return 1;}catch(const std::exception&){return 2;}}

void check_object_snapshot(const DynamicPrintConfig& config) {
    auto model = fixture(false);
    auto* volume = model.objects[0]->volumes[0];
    volume->mmu_segmentation_facets.reset();
    volume->mmu_segmentation_facets.set_triangle_from_string(0, "48483");
    const auto annotation = volume->mmu_segmentation_facets.get_data();
    auto plain = fixture(false);
    plain.objects[0]->volumes[0]->mmu_segmentation_facets.reset();
    const auto reference = P::render_revision_thumbnail(plain, config, 41, {2});

    // The original faces fit under this deliberately small working budget,
    // but a paint selector does not. Exercise the real memory-refusal path.
    P::ThumbnailLimits limits;
    limits.max_paint_working_bytes = 70000;
    bool refused = false;
    try { P::render_revision_thumbnail_full(model, config, 41, {2}, {}, limits); }
    catch (const P::PaintedThumbnailMemoryLimit&) { refused = true; }
    need(refused, "fixture did not reach the paint selector memory limit");

    // Exclude a second model instance from the completed plate labels.
    auto* other = model.objects[0]->add_instance();
    other->loaded_id = 9;
    other->use_loaded_id_for_label = true;
    other->set_offset(Vec3d(40, 0, 0));
    for (std::size_t source_cap : {250000, 11}) {
        limits.max_painted_source_triangles = source_cap;
        const auto snapshot = P::render_revision_thumbnail(model, config, 41, {2}, {}, limits);
        need(snapshot.rgba.pixels == reference.rgba.pixels, "snapshot differs from the completed plate's base object view");
        need(snapshot.revision == 41 && snapshot.loaded_labels == reference.loaded_labels,
             "snapshot lost the completed revision or instance labels");
        need(volume->mmu_segmentation_facets.get_data() == annotation, "snapshot changed model painting");
    }
    std::cout << "PASS both memory refusals produce the same plate's object image and retain paint\n";

    limits.max_painted_source_triangles = 250000;
    auto invalid_mesh = volume->mesh();
    invalid_mesh.its.indices.push_back(invalid_mesh.its.indices.front());
    volume->set_mesh(std::move(invalid_mesh));
    volume->mmu_segmentation_facets.reset();
    volume->mmu_segmentation_facets.set_triangle_from_string(0, "48483");
    bool needs_sliced_surface = false;
    try { (void)P::render_revision_thumbnail(model, config, 41, {2}, {}, limits); }
    catch (const P::SlicedImageRequired&) { needs_sliced_surface = true; }
    need(needs_sliced_surface, "memory fallback did not require the completed slice for inconsistent painted topology");
    std::cout << "PASS paint-memory snapshot requires a sliced image for inconsistent topology\n";
}

void check_pixel_budget_dispatch(const DynamicPrintConfig& config) {
    for (std::size_t source_cap : {250000, 11}) {
        P::ThumbnailLimits limits;
        limits.max_painted_source_triangles = source_cap;
        limits.max_pixel_visits = 1;
        bool needs_sliced_surface = false;
        try { (void)P::render_revision_thumbnail(fixture(false), config, 41, {2}, {}, limits); }
        catch (const P::SlicedImageRequired&) { needs_sliced_surface = true; }
        need(needs_sliced_surface, "pixel budget did not request a completed-slice thumbnail");
    }
    std::cout << "PASS full and sparse pixel budgets request the completed-slice image\n";
}

void check_mixed_filament() {
    DynamicPrintConfig plain;
    plain.set_key_value("filament_colour", new ConfigOptionStrings({"#F00000", "#E6A03D", "#382654", "#FFFFFF", "#856953"}));
    plain.set_key_value("filament_type", new ConfigOptionStrings({"PLA", "PLA", "PLA", "PLA", "PLA"}));
    auto mix = plain;
    mix.set_key_value("filament_is_mixed", new ConfigOptionBools{false, false, false, false, true});
    mix.set_key_value("filament_mixed_components", new ConfigOptionStrings({"", "", "", "", "3,2"}));
    mix.set_key_value("filament_mixed_sublayer_ratios", new ConfigOptionStrings({"", "", "", "", "0.4500,0.5500"}));
    auto model = fixture(false);
    auto* object = model.objects[0];
    auto& paint = object->volumes[0]->mmu_segmentation_facets;
    paint.reset();
    auto render = [&](const DynamicPrintConfig& c, P::ThumbnailLimits limits = {}) {
        return P::render_revision_thumbnail(model, c, 41, {2}, {}, limits).rgba.pixels;
    };
    const auto base = render(plain);
    object->config.set_key_value("extruder", new ConfigOptionInt(5));
    const auto assigned = render(plain);
    need(assigned != base && render(mix) == assigned, "mixed object lost its saved project color");
    object->config.set_key_value("extruder", new ConfigOptionInt(1));
    paint.set_triangle_from_string(2, "2C"); // Top face, extended paint state 3 + 2.
    const auto annotation = paint.get_data();
    const auto painted = render(plain);
    need(painted != base && painted != assigned, "mixed paint fixture has no visible boundary");
    for (std::size_t source_cap : {250000, 11}) {
        P::ThumbnailLimits limits;
        limits.max_painted_source_triangles = source_cap;
        need(render(mix, limits) == painted, "mixed paint differs from its ordinary display color");
        limits.max_paint_working_bytes = 70000;
        need(render(mix, limits) == base, "mixed paint prevented the object snapshot");
    }
    need(paint.get_data() == annotation, "mixed rendering changed the painted slot");
    std::cout << "PASS assigned and painted 45/55 mix uses the saved color in full and sparse renders and permits snapshots\n";

    auto invalid = [&](const DynamicPrintConfig& candidate) {
        need(classify(model, candidate, {}) == 2, "malformed mix was rendered or treated as recoverable");
    };
    for (const auto* key : {"filament_is_mixed", "filament_mixed_components", "filament_mixed_sublayer_ratios"}) {
        auto bad = mix;
        bad.erase(key);
        invalid(bad);
    }
    for (const auto* ids : {"", "3", "3,3", "3,0", "3,5", "3,6", "3,2junk", "3,2,", "3,4294967298"}) {
        auto bad = mix;
        bad.set_key_value("filament_mixed_components", new ConfigOptionStrings({"", "", "", "", ids}));
        invalid(bad);
    }
    for (const auto* shares : {"0.45", "0,1", "-1,2", "0.45,0.55junk", "0.45,0.55,", "nan,1", "1,inf"}) {
        auto bad = mix;
        bad.set_key_value("filament_mixed_sublayer_ratios", new ConfigOptionStrings({"", "", "", "", shares}));
        invalid(bad);
    }
    auto nested = mix;
    nested.set_key_value("filament_is_mixed", new ConfigOptionBools{false, false, true, false, true});
    nested.set_key_value("filament_mixed_components", new ConfigOptionStrings({"", "", "1,2", "", "3,2"}));
    invalid(nested);
    auto swatches = mix;
    swatches.set_key_value("filament_multi_colour", new ConfigOptionStrings({"", "", "", "", "#0000F0 #00FFFF"}));
    need(classify(model, swatches, {}) == 1, "a mixed slot hid a multicolor spool");
    // A translucent base forces the sliced-image path before the paint is read.
    // An empty Print lets us distinguish reaching that path from hiding bad paint.
    Print empty;
    auto sliced_error = [&](DynamicPrintConfig candidate) {
        candidate.set_key_value("filament_colour", new ConfigOptionStrings({"#F0000080", "#E6A03D", "#382654", "#FFFFFF", "#856953"}));
        try { (void)P::render_print_thumbnail(empty, model, candidate, 41, {2}, {}); }
        catch (const P::UnsupportedThumbnail&) { throw; }
        catch (const std::runtime_error& error) { return std::string(error.what()); }
        throw std::runtime_error("empty print yielded a thumbnail");
    };
    need(sliced_error(mix).find("incomplete sliced object image") != std::string::npos, "valid mix blocked sliced-image admission");
    need(sliced_error(nested).find("invalid thumbnail mix") != std::string::npos, "sliced-image fallback hid a nested mix");
    std::cout << "PASS invalid mixes remain fatal and separate alpha and multicolor rules still apply\n";
}

void check_sliced_image_admission(const DynamicPrintConfig& config) {
    auto color_config = config;
    color_config.set_key_value("filament_colour", new ConfigOptionStrings({"#G0000080", "#0000F0"}));
    for (std::size_t source_cap : {250000, 11}) {
        P::ThumbnailLimits limits;
        limits.max_painted_source_triangles = source_cap;
        need(classify(fixture(false), color_config, limits) == 2, "invalid translucent RGB reached an image fallback");
    }
    // A depth-33 chain is grammatically valid and one level beyond the
    // renderer's selector budget. It requires no large fixture or allocation.
    auto model = fixture(false);
    auto* object = model.objects.front();
    auto* first = object->volumes.front();
    first->mmu_segmentation_facets.reset();
    std::string deep = "4";
    for (int i = 0; i < 33; ++i) deep = "4" + deep + "1";
    first->mmu_segmentation_facets.set_triangle_from_string(0, deep);
    need(classify(model, config, {}) == 1, "valid deep paint did not reach the selector budget");
    auto* bad = object->add_volume(make_cube(10, 16, 7));
    bad->mmu_segmentation_facets.set_triangle_from_string(0, "F");
    Print completed;
    const auto expect_fatal = [&](const DynamicPrintConfig& candidate, std::string_view message) {
        try { (void)P::render_print_thumbnail(completed, model, candidate, 41, {2}, {}); }
        catch (const P::UnsupportedThumbnail&) {
            throw std::runtime_error("a thumbnail fallback hid malformed input");
        } catch (const std::runtime_error& error) {
            return std::string_view(error.what()).find(message) != std::string_view::npos;
        }
        return false;
    };
    auto translucent = config;
    translucent.set_key_value("filament_colour", new ConfigOptionStrings({"#F0000080", "#0000F0"}));
    auto multicolor = config;
    multicolor.set_key_value("filament_multi_colour", new ConfigOptionStrings({"#F00000 #0000F0", ""}));
    for (const auto* candidate : {&config, static_cast<const DynamicPrintConfig*>(&translucent),
                                 static_cast<const DynamicPrintConfig*>(&multicolor)})
        need(expect_fatal(*candidate, "paint annotation is malformed"), "a first-volume fallback hid malformed paint");
    bad->mmu_segmentation_facets.reset();
    auto mesh = bad->mesh();
    mesh.its.indices.front()[0] = -1;
    bad->set_mesh(std::move(mesh));
    need(expect_fatal(translucent, "invalid triangle index"), "the sliced-image fallback masked an invalid triangle");
    std::cout << "PASS malformed RGBA, paint, and mesh indices remain fatal across both thumbnail fallbacks\n";
}

int main(){try{DynamicPrintConfig c;c.set_key_value("filament_colour",new ConfigOptionStrings({"#F00000","#0000F0"}));c.set_key_value("filament_type",new ConfigOptionStrings({"PLA","PLA"}));P::ThumbnailLimits l;l.max_painted_source_triangles=11;need(classify(fixture(false),c,l)==0,"sparse fit must render under supplied selector cap");std::cout<<"PASS sparse fits supplied selector cap\n";need(classify(fixture(true),c,l)==1,"fully annotated source must not bypass supplied selector cap");std::cout<<"PASS dense source respects supplied selector cap\n";need(classify(fixture(false,true),c,l)==2,"malformed sparse paint must remain fatal");std::cout<<"PASS malformed sparse paint remains fatal\n";P::ThumbnailLimits ordinary;need(classify(fixture(false),c,ordinary)==0,"ordinary full selector must remain renderable");std::cout<<"PASS ordinary full-selector path remains valid\n";
auto invalid=fixture(false);auto *bad=invalid.objects[0]->volumes[0];auto mesh=bad->mesh();mesh.its.indices[0][0]=-1;bad->set_mesh(std::move(mesh));bad->mmu_segmentation_facets.reset();bad->mmu_segmentation_facets.set_triangle_from_string(0,"4");need(classify(invalid,c,l)==2,"invalid sparse geometry must remain fatal");std::cout<<"PASS invalid sparse geometry remains fatal\n";
l.max_duration=std::chrono::milliseconds(0);need(classify(fixture(false),c,l)==2,"dispatch must honor one duration budget");std::cout<<"PASS duration budget cannot restart\n";check_object_snapshot(c);check_pixel_budget_dispatch(c);check_sliced_image_admission(c);check_mixed_filament();return 0;}catch(const std::exception&e){std::cerr<<"FAIL "<<e.what()<<'\n';return 1;}}
