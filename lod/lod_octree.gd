@tool
class_name LodOctree
extends Node
## Level-of-detail octree over the whole world.
## Rebuilds its leaves each time [member camera_tracker] reports that the camera moved
## and the tree topology actually changed, then emits [signal leaves_changed].

signal leaves_changed(leaves: Array[LodNode])

## World settings. Each root cube uses WorldSettings.root_tile_size.
@export var world: WorldSettings:
	set(value):
		world = value
		update_configuration_warnings()

## Tells the octree where the camera is.
@export var camera_tracker: CameraTracker:
	set(value):
		camera_tracker = value
		update_configuration_warnings()

## Compatibility accessor. Configure the depth on WorldSettings.
var max_depth: int:
	get:
		return world.max_depth if world != null else 8

## A cube splits when the camera is closer than k × its edge length.
@export var k := 1.5

var _root: LodNode
var _leaves: Array[LodNode] = []

## Current leaves indexed by integer grid XYZ and depth in Vector4i.w.
## Rebuilt only after actual topology changes, before leaves_changed is emitted.
var _leaf_by_grid_key: Dictionary[Vector4i, LodNode] = {}


func _ready() -> void:
	if world == null or camera_tracker == null:
		return  # The scene tree shows a warning icon on this node; see below.

	world.validate()
	assert(
		world.tile_counts == Vector3i.ONE,
		"Single-root compatibility stage: exactly one root tile is required. "
		+ "Multi-root forests are a separate implementation stage."
	)
	_root = LodNode.new(AABB(
		world.world_origin,
		Vector3.ONE * world.root_tile_size
	))
	_leaves.append(_root)
	_rebuild_leaf_lookup()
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
	_rebuild_leaf_lookup()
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


## Coarsest face-neighbor depth per FACE_DIRECTIONS face for a current leaf.
## Uses the topology grid index instead of six spatial tree traversals.
func get_face_neighbor_depths(leaf: LodNode) -> PackedInt32Array:
	var key := _leaf_grid_key(leaf)
	assert(
		_leaf_by_grid_key.get(key) == leaf,
		"Neighbor lookup requested for a leaf outside the current topology."
	)

	var grid := Vector3i(key.x, key.y, key.z)
	var depths := PackedInt32Array()
	depths.resize(6)
	for face in 6:
		depths[face] = _coarsest_face_neighbor_depth(grid, leaf.depth, face)
	return depths


## Rebuilds the lookup after balancing is complete. No stale entries or removed
## leaf references survive a topology change.
func _rebuild_leaf_lookup() -> void:
	_leaf_by_grid_key.clear()
	for leaf: LodNode in _leaves:
		_leaf_by_grid_key[_leaf_grid_key(leaf)] = leaf


## Integer coordinate at the leaf's own depth. Octree bounds are aligned, but
## rounding makes the float-to-grid conversion explicit.
func _leaf_grid_key(leaf: LodNode) -> Vector4i:
	var grid_position := (
		(leaf.bounds.position - _root.bounds.position) / leaf.bounds.size.x
	)
	return Vector4i(
		roundi(grid_position.x),
		roundi(grid_position.y),
		roundi(grid_position.z),
		leaf.depth
	)


func _has_grid_leaf(grid: Vector3i, depth: int) -> bool:
	return _leaf_by_grid_key.has(Vector4i(grid.x, grid.y, grid.z, depth))


## A balanced face can border a leaf one level coarser, at the same depth,
## or one level finer. Check those three possibilities in coarsest-first order.
func _coarsest_face_neighbor_depth(grid: Vector3i, depth: int, face: int) -> int:
	var direction := FACE_DIRECTIONS[face]
	var adjacent := grid + direction

	if depth > 0:
		var coarse := Vector3i(
			floori(adjacent.x / 2.0),
			floori(adjacent.y / 2.0),
			floori(adjacent.z / 2.0)
		)
		if _has_grid_leaf(coarse, depth - 1):
			return depth - 1

	if _has_grid_leaf(adjacent, depth):
		return depth

	if depth < max_depth:
		var axis := face >> 1
		var u := (axis + 1) % 3
		var v := (axis + 2) % 3
		for u_offset in 2:
			for v_offset in 2:
				var finer := adjacent * 2
				# Of the neighbor's eight children, four touch this face.
				finer[axis] += 1 if direction[axis] < 0 else 0
				finer[u] += u_offset
				finer[v] += v_offset
				if _has_grid_leaf(finer, depth + 1):
					return depth + 1

	return -1  # World boundary.


## Independent reference implementation retained for benchmark verification.
## Production job creation uses get_face_neighbor_depths above.
func _probe_face_neighbor_depths(bounds: AABB) -> PackedInt32Array:
	var depths := PackedInt32Array()
	depths.resize(6)
	for i in 6:
		var coarsest := 1 << 30
		for leaf in _leaves_beyond_face(bounds, FACE_DIRECTIONS[i]):
			# Negative probes can include the source leaf itself because adding
			# epsilon back to a large coordinate rounds slightly past its face.
			if leaf.bounds == bounds:
				continue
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
