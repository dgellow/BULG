#include <metal_stdlib>
using namespace metal;
namespace {
struct bulg_Stage {
  float4 fragColor;
  void main() {
    {
      fragColor = float4(1.f);
    }
  }
};
}
struct bulg_FragmentOut {
  float4 fragColor [[color(0)]];
};
[[fragment]] bulg_FragmentOut shade_frag_bc47d84a0aeb() {
  bulg_Stage s;
  s.main();
  bulg_FragmentOut bulg_out;
  bulg_out.fragColor = s.fragColor;
  return bulg_out;
}
