@tool
class_name LodNode
extends RefCounted
## One cube of the level-of-detail octree.
## Splits into 8 children when the camera is close and merges them back when it is far.

## A cube merges only when the camera is this many times further than its split distance.
## The gap stops cubes from splitting and merging over and over at the boundary.
const MERGE_FACTOR := 1.25

var bounds: AABB
var depth: int
var children: Array[LodNode] = []


func _init(node_bounds: AABB, node_depth: int = 0) -> void:
	bounds = node_bounds
	depth = node_depth


## Returns the box of child [param index] (0-7) inside [param parent].
## Bit 0 picks the +X half, bit 1 the +Y half, bit 2 the +Z half.
static func child_bounds(parent: AABB, index: int) -> AABB:
	var half := parent.size * 0.5
	var offset := Vector3(index & 1, (index >> 1) & 1, (index >> 2) & 1) * half
	return AABB(parent.position + offset, half)


## Splits or merges this cube and its children for a camera at [param point].
## A cube splits when the closest point of the cube is nearer to the camera than
## [param k] × its edge length.
## Returns true if this cube or any descendant actually split or merged.
func update(point: Vector3, k: float, max_depth: int) -> bool:
	var edge := bounds.size.x
	var closest := point.clamp(bounds.position, bounds.end)
	var distance := point.distance_to(closest)
	var changed := false

	if children.is_empty() and depth < max_depth and distance < k * edge:
		for index in 8:
			children.append(LodNode.new(child_bounds(bounds, index), depth + 1))
		changed = true
	elif not children.is_empty() and distance > k * edge * MERGE_FACTOR:
		children.clear()
		changed = true

	for child in children:
		if child.update(point, k, max_depth):
			changed = true

	return changed


## Appends every cube without children to [param out].
func collect_leaves(out: Array[LodNode]) -> void:
	if children.is_empty():
		out.append(self)
		return

	for child in children:
		child.collect_leaves(out)
