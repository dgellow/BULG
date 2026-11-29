#version 330 core
in vec2 vUv;
out vec4 fragColor;
void main() {
  {
    fragColor = vec4(vUv, 0., 1.);
  }
}
