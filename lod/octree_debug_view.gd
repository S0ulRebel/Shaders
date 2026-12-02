@tool
class_name OctreeDebugView
extends Node3D
## Draws every leaf of [member octree] as a see-through box, coloured by depth.
## The boxes live in a child node created in code. That child has no owner,
## so Godot never saves the boxes into the scene file.

## Shrinks each box a little so touching faces do not flicker against each other.
const SHRINK := 0.98

## Hue of the deepest boxes. The root is hue 0 (red); deeper boxes move towards blue.
const MAX_HUE := 0.7

## The octree whose leaves are drawn.
@export var octree: LodOctree:
	set(value):
		octree = value
		update_configuration_warnings()

## Opacity of each box, from 0 (invisible) to 1 (solid).
@export var box_alpha := 0.08

var _boxes: MultiMeshInstance3D


func _ready() -> void:
	_boxes = MultiMeshInstance3D.new()
	_boxes.top_level = true  # Boxes use world positions, wherever this node is placed.
	_boxes.multimesh = _make_multimesh()
	add_child(_boxes)  # No owner, so it is not saved into the scene.

	if octree == null:
		return  # The scene tree shows a warning icon on this node; see below.
	octree.leaves_changed.connect(_on_octree_leaves_changed)


func _get_configuration_warnings() -> PackedStringArray:
	if octree == null:
		return PackedStringArray(["Assign a LodOctree node to Octree."])
	return PackedStringArray()


func _on_octree_leaves_changed(leaves: Array[LodNode]) -> void:
	var multimesh := _boxes.multimesh
	multimesh.instance_count = leaves.size()
	for index in leaves.size():
		var leaf := leaves[index]
		var box_basis := Basis.from_scale(leaf.bounds.size * SHRINK)
		multimesh.set_instance_transform(index, Transform3D(box_basis, leaf.bounds.get_center()))
		var hue := float(leaf.depth) / octree.max_depth * MAX_HUE
		multimesh.set_instance_color(index, Color.from_hsv(hue, 0.8, 1.0, box_alpha))


func _make_multimesh() -> MultiMesh:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.vertex_color_use_as_albedo = true  # Needed for set_instance_color().

	var box := BoxMesh.new()
	box.size = Vector3.ONE
	box.material = material

	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.use_colors = true  # Must be set while instance_count is still 0.
	multimesh.mesh = box
	return multimesh
