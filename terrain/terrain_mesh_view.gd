@tool
class_name TerrainMeshView
extends Node3D
## Shows combined spatial terrain meshes from [member builder] as wireframe.

## Where the meshes come from.
@export var builder: TerrainMeshBuilder:
	set(value):
		builder = value
		update_configuration_warnings()

## One mesh instance per populated spatial render chunk.
var _instances: Dictionary[Vector3i, MeshInstance3D] = {}

var _material := ShaderMaterial.new()


func _ready() -> void:
	_material.shader = preload("res://terrain/terrain_wireframe.gdshader")
	if builder == null:
		return  # The scene tree shows a warning icon on this node; see below.
	builder.mesh_chunk_updated.connect(_on_mesh_chunk_updated)
	builder.mesh_chunk_removed.connect(_on_mesh_chunk_removed)


func _get_configuration_warnings() -> PackedStringArray:
	if builder == null:
		return PackedStringArray(["Assign a TerrainMeshBuilder node to Builder."])
	return PackedStringArray()


func _on_mesh_chunk_updated(chunk_key: Vector3i, mesh: ArrayMesh) -> void:
	var instance: MeshInstance3D = _instances.get(chunk_key)
	if instance == null:
		instance = MeshInstance3D.new()
		instance.material_override = _material
		add_child(instance)  # No owner, so it is not saved into the scene.
		_instances[chunk_key] = instance
	instance.mesh = mesh


func _on_mesh_chunk_removed(chunk_key: Vector3i) -> void:
	if not _instances.has(chunk_key):
		return
	_instances[chunk_key].queue_free()
	_instances.erase(chunk_key)
