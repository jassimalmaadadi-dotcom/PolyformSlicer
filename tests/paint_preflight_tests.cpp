#include "PaintStreamPreflight.hpp"
#include <libslic3r/Model.hpp>
#include <nlohmann/json.hpp>
#include <fstream>
#include <iostream>
using namespace Slic3r;
namespace E {
using PaintData = Studio::PrintPackage::detail::PaintData;
struct PaintBudget : Studio::PrintPackage::detail::PaintBudget {
    PaintBudget() : Studio::PrintPackage::detail::PaintBudget{1000000, 1000000, 32, 32} {}
};
auto preflight(const PaintData& data, std::size_t faces, PaintBudget budget = {},
               const std::function<void()>& check = {}) {
    return Studio::PrintPackage::detail::preflight_paint(data, faces, budget, check);
}
}
using json=nlohmann::json;
int main(int argc,char**argv){
 if(argc!=2)return 2;json report={{"success",false},{"passed",json::array()},{"physical_operations",false}};
 auto data=[](std::string text){Model m;auto* v=m.add_object()->add_volume(make_cube(10,16,7));auto& a=v->mmu_segmentation_facets;a.set_triangle_from_string(0,text);return a.get_data();};
 auto pass=[&](const char*n){report["passed"].push_back(n);};
 auto reject=[&](const char*n,auto action){bool failed=false;try{action();}catch(const std::exception&){failed=true;}if(!failed)throw std::runtime_error(n);pass(n);};
 try{
  const auto empty=E::preflight({},12);if(empty.states[0]!=12||empty.nodes!=12||empty.leaves!=12)throw std::runtime_error("default leaves");pass("empty annotation retains all default leaves");
  auto multiple=data("8");multiple.first.push_back({11,4});auto another=data("4");multiple.second.insert(multiple.second.end(),another.second.begin(),another.second.end());const auto multi=E::preflight(multiple,12);if(multi.states[0]!=10||multi.states[1]!=1||multi.states[2]!=1)throw std::runtime_error("multiple roots");pass("multiple exact root boundaries and remaining defaults");
  E::PaintBudget depth_budget;depth_budget.depth=1;reject("nested depth before allocation",[&]{E::preflight(data("4844813"),12,depth_budget);});depth_budget.depth=2;const auto nested=E::preflight(data("4844813"),12,depth_budget);if(nested.nodes!=18||nested.leaves!=16)throw std::runtime_error("nested nodes");pass("complete nested tree at the allowed depth");
  const auto flat=E::preflight(data("8"),12);if(flat.leaves!=12||flat.states[2]!=1||flat.states[0]!=11)throw std::runtime_error("flat states");pass("whole-facet material and remaining default leaves");
  const auto split=E::preflight(data("48483"),12);if(split.nodes!=16||split.leaves!=15||split.splits!=1||split.states[1]!=2||split.states[2]!=2||split.states[0]!=11)throw std::runtime_error("split states");pass("source-qualified four-child states and allocation counts");
  const auto maximum=E::preflight(data("EFC"),12);if(maximum.states[32]!=1)throw std::runtime_error("extended material 32");pass("extended material 32 has no signed-state wrap");
  for(const auto&s:{"3","43","F","FC","04","D","F3"})reject(("malformed "+std::string(s)).c_str(),[&]{E::preflight(data(s),12);});
  E::PaintBudget b;b.material_count=1;reject("missing painted material",[&]{E::preflight(data("8"),12,b);});
  b={};b.nodes=15;
  try {
   E::preflight(data("48483"),12,b);
   throw std::runtime_error("expected a sliced image for valid over-budget paint");
  } catch (const Studio::PrintPackage::SlicedImageRequired&) { pass("valid over-budget paint uses the sliced image"); }
  auto oversized_with_tail=data("48483");
  oversized_with_tail.second.insert(oversized_with_tail.second.end(),another.second.begin(),another.second.end());
  bool malformed_tail=false;
  try { E::preflight(oversized_with_tail,12,b); }
  catch (const Studio::PrintPackage::SlicedImageRequired&) {
   throw std::runtime_error("the selector budget masked malformed trailing bits");
  } catch (const std::runtime_error&) { malformed_tail=true; }
  if (!malformed_tail) throw std::runtime_error("malformed oversized paint was accepted");
  pass("malformed trailing bits remain fatal after exceeding the selector budget");
  b={};b.leaves=14;reject("expanded leaf budget",[&]{E::preflight(data("48483"),12,b);});
  b={};b.depth=0;reject("depth before split allocation",[&]{E::preflight(data("48483"),12,b);});
  auto d=data("8");d.first.push_back(d.first.front());reject("duplicate source facet/offset",[&]{E::preflight(d,12);});
  d=data("8");d.first[0].first=-1;reject("negative original facet",[&]{E::preflight(d,12);});
  d=data("8");d.first[0].second=1;reject("unaligned start bit",[&]{E::preflight(d,12);});
  d=data("8");d.second.push_back(false);reject("partial terminal nibble",[&]{E::preflight(d,12);});
  reject("cancellation callback",[&]{E::preflight(data("48483"),12,{},[]{throw std::runtime_error("cancel");});});
  report["success"]=true;
 }catch(const std::exception&e){report["error"]=e.what();}
 std::ofstream(argv[1])<<report.dump(2)<<'\n';std::cout<<report.dump()<<'\n';return report["success"]==true?0:1;
}
