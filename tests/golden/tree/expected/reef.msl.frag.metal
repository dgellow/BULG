#include <metal_stdlib>
using namespace metal;
struct Frame {
  float4 uRes4;
  float uTime;
  char bulg_pad0[12];
};
namespace {
struct bulg_Stage {
  constant Frame* bulg_Frame;
  float2 vUv;
  float4 fragColor;
  float3 scene(float2 p) {
    return float3(p, fract(bulg_Frame->uTime));
  }
  void main() {
    float3 c = scene(vUv * bulg_Frame->uRes4.xy / bulg_Frame->uRes4.xy.y);
    {
      c *= .5f;
    }
    fragColor = float4(c, 1.f);
  }
};
}
struct bulg_FragmentIn {
  float2 vUv [[user(vUv)]];
};
struct bulg_FragmentOut {
  float4 fragColor [[color(0)]];
};
[[fragment]] bulg_FragmentOut world_main_frag_1b4677c6a3f8(
    bulg_FragmentIn bulg_in [[stage_in]],
    constant Frame& bulg_Frame_buffer [[buffer(0)]]) {
  bulg_Stage s;
  s.bulg_Frame = &bulg_Frame_buffer;
  s.vUv = bulg_in.vUv;
  s.main();
  bulg_FragmentOut bulg_out;
  bulg_out.fragColor = s.fragColor;
  return bulg_out;
}
