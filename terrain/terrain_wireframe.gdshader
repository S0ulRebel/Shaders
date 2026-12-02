shader_type spatial;
// Draws the terrain mesh as lines only, so every triangle is visible.
render_mode unshaded, wireframe, cull_disabled;

// Colour of the lines.
uniform vec4 line_color : source_color = vec4(0.1, 0.9, 0.6, 1.0);

void fragment() {
	ALBEDO = line_color.rgb;
}
