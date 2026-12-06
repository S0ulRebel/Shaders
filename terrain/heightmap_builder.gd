@tool
class_name HeightmapBuilder
extends Node
## Bakes the terrain heights into a texture file and gives it to [member plane].
## Runs only in the editor: it rebuilds when [member plane] or [member world] is
## assigned, or when the world extents change. The game just loads the saved texture.

## Pixels on each side of the heightmap texture.
const RESOLUTION := 256

## Height in metres wherever there is no land.
const SEABED_LEVEL := -100.0

## Names of the parameters in heightmap.gdshader.
const HEIGHT_TEXTURE_PARAM := &"height_tex"
const WORLD_SIZE_PARAM := &"world_size"

## The terrain plane. Needs a PlaneMesh and a ShaderMaterial in Material Override.
@export var plane: MeshInstance3D:
	set(value):
		plane = value
		update_configuration_warnings()
		_rebuild_if_editing()

## World settings. The plane and heightmap cover the world's XZ extents.
@export var world: WorldSettings:
	set(value):
		if world != null and world.extents_changed.is_connected(_rebuild_if_editing):
			world.extents_changed.disconnect(_rebuild_if_editing)
		world = value
		if world != null and not world.extents_changed.is_connected(_rebuild_if_editing):
			world.extents_changed.connect(_rebuild_if_editing)
		update_configuration_warnings()
		_rebuild_if_editing()

## Where the baked heightmap texture is saved.
@export_file("*.res") var texture_path := "res://terrain/heightmap.res"


func _ready() -> void:
	# First build only: later builds are triggered by changes, not by opening the scene.
	if Engine.is_editor_hint() and not ResourceLoader.exists(texture_path):
		rebuild()


func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	if world == null:
		warnings.append("Assign a WorldSettings resource to World.")
	if plane == null:
		warnings.append("Assign the terrain MeshInstance3D to Plane.")
	elif not (plane.mesh is PlaneMesh):
		warnings.append("Plane needs a PlaneMesh as its mesh.")
	elif not (plane.material_override is ShaderMaterial):
		warnings.append("Plane needs a ShaderMaterial in Material Override.")
	return warnings


## Bakes the heightmap, saves it to [member texture_path] and updates the plane.
func rebuild() -> void:
	if not _get_configuration_warnings().is_empty():
		return  # The scene tree shows a warning icon on this node.

	var start_ms := Time.get_ticks_msec()

	var mesh := plane.mesh as PlaneMesh
	mesh.size = Vector2(world.world_size.x, world.world_size.z)

	var material := plane.material_override as ShaderMaterial
	var texture := _save_texture(_bake_heights(), material)
	material.set_shader_parameter(HEIGHT_TEXTURE_PARAM, texture)
	# The heightmap shader remains scalar during this cubic single-root stage.
	material.set_shader_parameter(WORLD_SIZE_PARAM, world.world_size.x)

	print("Heightmap built in %d ms" % (Time.get_ticks_msec() - start_ms))


func _rebuild_if_editing() -> void:
	# Setters also run while the scene loads; only rebuild for changes made after that.
	if Engine.is_editor_hint() and is_node_ready():
		rebuild()


func _bake_heights() -> PackedFloat32Array:
	var heights := PackedFloat32Array()
	heights.resize(RESOLUTION * RESOLUTION)
	for pixel_y in RESOLUTION:
		for pixel_x in RESOLUTION:
			heights[pixel_y * RESOLUTION + pixel_x] = _height_at(_pixel_to_world(pixel_x, pixel_y))
	return heights


## Centre of a pixel in world metres. The returned y is world Z.
func _pixel_to_world(pixel_x: int, pixel_y: int) -> Vector2:
	var x := (
		world.world_origin.x
		+ (pixel_x + 0.5) / float(RESOLUTION) * world.world_size.x
	)
	var z := (
		world.world_origin.z
		+ (pixel_y + 0.5) / float(RESOLUTION) * world.world_size.z
	)
	return Vector2(x, z)


## Height in metres at a world position. All terrain features go here.
func _height_at(world_position: Vector2) -> float:
	var test_island_center := Vector2(1000.0, -1500.0)
	if world_position.distance_to(test_island_center) < 500.0:
		return 50.0
	return SEABED_LEVEL


## Writes the heights into the plane's existing texture (or a new one) and saves it.
func _save_texture(heights: PackedFloat32Array, material: ShaderMaterial) -> ImageTexture:
	var image := Image.create_from_data(
		RESOLUTION, RESOLUTION, false, Image.FORMAT_RF, heights.to_byte_array()
	)

	var texture := material.get_shader_parameter(HEIGHT_TEXTURE_PARAM) as ImageTexture
	if texture == null:
		texture = ImageTexture.create_from_image(image)
	else:
		texture.set_image(image)

	var error := ResourceSaver.save(texture, texture_path)
	if error != OK:
		push_error("Could not save %s (error %d)" % [texture_path, error])
	texture.take_over_path(texture_path)
	return texture
