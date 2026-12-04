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
	if _root == null:
		return
	var splits: Array[LodNode] = []
	var changed := _root.update(camera_position, k, max_depth, _can_merge, splits)
	if not changed:
		return  # No split or merge: the balance invariant still holds; stay quiet.
	_balance_leaves(splits)
	_leaves.clear()
	_root.collect_leaves(_leaves)
	leaves_changed.emit(_leaves)


## Face directions used for 2:1 balance checks.
const FACE_DIRECTIONS: Array[Vector3i] = [
	Vector3i(1, 0, 0), Vector3i(-1, 0, 0),
	Vector3i(0, 1, 0), Vector3i(0, -1, 0),
	Vector3i(0, 0, 1), Vector3i(0, 0, -1),
]


## Merging is allowed only when no face-neighbor leaf would end up
## more than one level finer than the merged node. Without this veto the
## distance merge and the balance split would recreate the same nodes every
## update, destroying the cached leaf meshes each time.
func _can_merge(node: LodNode) -> bool:
	for direction in FACE_DIRECTIONS:
		if _finest_leaf_depth_beyond_face(node.bounds, direction) > node.depth + 1:
			return false
	return true


## Leaves touching the outside of one face, found with a thin probe box
## just beyond it. Empty when the face is on the world boundary.
func _leaves_beyond_face(bounds: AABB, direction: Vector3i) -> Array[LodNode]:
	var epsilon := bounds.size.x * 0.001
	var probe_position := bounds.position
	var probe_size := bounds.size
	for axis in 3:
		var component: int = direction[axis]
		if component > 0:
			probe_position[axis] = bounds.position[axis] + bounds.size[axis]
			probe_size[axis] = epsilon
		elif component < 0:
			probe_position[axis] = bounds.position[axis] - epsilon
			probe_size[axis] = epsilon
	var overlapping: Array[LodNode] = []
	_root.collect_leaves_overlapping(AABB(probe_position, probe_size), overlapping)
	return overlapping


## Depth of the finest leaf touching the outside of one face.
## -1 when the face is on the world boundary.
func _finest_leaf_depth_beyond_face(bounds: AABB, direction: Vector3i) -> int:
	var deepest := -1
	for leaf in _leaves_beyond_face(bounds, direction):
		deepest = maxi(deepest, leaf.depth)
	return deepest


## Coarsest face-neighbor leaf depth per FACE_DIRECTIONS face, snapped to the
## current topology. -1 means the face is on the world boundary.
## Balancing guarantees a coarse neighbor is exactly one level coarser.
func get_face_neighbor_depths(bounds: AABB) -> PackedInt32Array:
	var depths := PackedInt32Array()
	depths.resize(6)
	for i in 6:
		var coarsest := 1 << 30
		for leaf in _leaves_beyond_face(bounds, FACE_DIRECTIONS[i]):
			coarsest = mini(coarsest, leaf.depth)
		depths[i] = -1 if coarsest == 1 << 30 else coarsest
	return depths


## Restores 2:1 face balance incrementally. Only splits during the distance
## update can create violations: a new leaf may be more than one level finer
## than a coarse face neighbor, so that neighbor must split. Merges are already
## constrained by _can_merge, and children of a split can never be too coarse
## for their finer neighbors. Splitting a neighbor queues its children, so
## cascades propagate only through the affected region, never the whole tree.
func _balance_leaves(splits: Array[LodNode]) -> void:
	var queue: Array[LodNode] = []
	for node in splits:
		queue.append_array(node.children)

	while not queue.is_empty():
		var leaf: LodNode = queue.pop_back()
		if not leaf.children.is_empty():
			continue  # Already split as a neighbor; its children are queued.
		for direction in FACE_DIRECTIONS:
			for neighbor in _leaves_beyond_face(leaf.bounds, direction):
				if neighbor.children.is_empty() and neighbor.depth < leaf.depth - 1:
					for index in 8:
						neighbor.children.append(LodNode.new(
							LodNode.child_bounds(neighbor.bounds, index), neighbor.depth + 1))
					queue.append_array(neighbor.children)
