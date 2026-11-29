#include <metal_stdlib>
using namespace metal;
namespace {
struct bulg_Stage {
  float2 vUv;
  float4 fragColor;
  void main() {
    {
      fragColor = float4(vUv, 0.f, 1.f);
    }
  }
};
}
struct bulg_FragmentIn {
  float2 vUv [[user(vUv)]];
};
struct bulg_FragmentOut {
  float4 fragColor [[color(0)]];
};
[[fragment]] bulg_FragmentOut shade_frag(
    bulg_FragmentIn bulg_in [[stage_in]]) {
  bulg_Stage s;
  s.vUv = bulg_in.vUv;
  s.main();
  bulg_FragmentOut bulg_out;
  bulg_out.fragColor = s.fragColor;
  return bulg_out;
}
