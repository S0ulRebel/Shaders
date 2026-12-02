shader_type spatial;

uniform vec4 water_color: source_color;

uniform sampler2D noise1: repeat_enable, filter_linear;
uniform vec2 direction1 = vec2(0.75, 0.25);
uniform float speed1 = 0.0125;

uniform sampler2D noise2: repeat_enable, filter_linear;
uniform vec2 direction2 = vec2(0.4, 0.6);
uniform float speed2 = 0.0125;

void fragment() {	
	vec2 offset1 = TIME * direction1 * speed1;
	vec3 normal1 = texture(noise1, UV + offset1).rgb;
	
	vec2 offset2 = TIME * direction2 * speed2;
	vec3 normal2 = texture(noise2, UV + offset2).rgb;
	
	vec3 normal = mix(normal1, normal2, 0.5);
	
	ALBEDO = water_color.rgb;
	METALLIC = 0.0;
	ROUGHNESS = 0.1;
	NORMAL_MAP = normal;
}
