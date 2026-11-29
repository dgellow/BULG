#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
layout(std140) uniform Frame {
  vec4 uRes4;
  float uTime;
};
in vec2 vUv;
out vec4 fragColor;
vec3 scene(vec2 p) {
  return vec3(p, fract(uTime));
}
void main() {
  vec3 c = scene(vUv * uRes4.xy / uRes4.xy.y);
  {
    c *= .5;
  }
  fragColor = vec4(c, 1.);
}
