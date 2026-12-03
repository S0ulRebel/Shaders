@tool
class_name LodOctree
extends Node
## Level-of-detail octree over the whole world.
## Rebuilds its leaves each time [member camera_tracker] reports that the camera moved
## and the tree topology actually changed, then emits [signal leaves_changed].

signal leaves_changed(leaves: Array[LodNode])

## World settings. The root cube is [member WorldSettings.size] metres on each edge.
@export var world: WorldSettings:
	set(value):
		world = value
		update_configuration_warnings()

## Tells the octree where the camera is.
@export var camera_tracker: CameraTracker:
	set(value):
		camera_tracker = value
		update_configuration_warnings()

## Deepest level a cube can split to. 4096 / 2^8 = 16 m smallest cube.
@export var max_depth := 8

## A cube splits when the camera is closer than k × its edge length.
@export var k := 1.5

var _root: LodNode
var _leaves: Array[LodNode] = []


func _ready() -> void:
	if world == null or camera_tracker == null:
		return  # The scene tree shows a warning icon on this node; see below.

	var half := world.size * 0.5
	_root = LodNode.new(AABB(-Vector3.ONE * half, Vector3.ONE * world.size))
	camera_tracker.moved.connect(_on_camera_tracker_moved)


func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	if world == null:
		warnings.append("Assign a WorldSettings resource to World.")
	if camera_tracker == null:
		warnings.append("Assign a CameraTracker node to Camera Tracker.")
	return warnings


## Returns current leaves overlapping [param area] without scanning unrelated regions.
func get_leaves_overlapping(area: AABB) -> Array[LodNode]:
	var overlapping: Array[LodNode] = []
	if _root != null:
		_root.collect_leaves_overlapping(area, overlapping)
	return overlapping


func _on_camera_tracker_moved(camera_position: Vector3) -> void:
	if not _root.update(camera_position, k, max_depth):
		return  # No split or merge: keep the cached leaves and stay quiet.
	_leaves.clear()
	_root.collect_leaves(_leaves)
	leaves_changed.emit(_leaves)
