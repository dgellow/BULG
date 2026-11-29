#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
const float AMP = 2.;
out vec2 vUv;
void main() {
  vec2 p = vec2(float(gl_VertexID << 1 & 2), float(gl_VertexID & 2));
  vUv = p + vec2(AMP * .01);
  gl_Position = vec4(p * 2. - 1., 0., 1.);
}
