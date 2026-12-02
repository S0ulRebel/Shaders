shader_type spatial;

render_mode unshaded;

uniform sampler2D height_tex: filter_linear, repeat_disable;
uniform float world_size = 4096.0;

varying vec2 world_xz;

void vertex() {
	world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

void fragment() {
	vec2 uv = world_xz / world_size + 0.5;
	// sample height_tex with uv
	float height = texture(height_tex, uv).r;
	ALBEDO = height > 0.0 ? vec3(0.2, 0.6, 0.2) : vec3(0.1, 0.2, 0.6);
}
