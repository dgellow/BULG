#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
layout(std140) uniform bulg_Params {
  float uLift;
};
out vec2 vUv;
void main() {
  vec2 p = vec2(float(gl_VertexID << 1 & 2), float(gl_VertexID & 2));
  vUv = p;
  gl_Position = vec4(p * 2. - 1. + vec2(0., uLift), 0., 1.);
}
