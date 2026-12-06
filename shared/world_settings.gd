@tool
class_name WorldSettings
extends Resource
## Shared world dimensions, octree depth, leaf resolution, and render-chunk layout.

signal extents_changed
signal mesh_layout_changed

## Total world dimensions in metres. The world is centred on the origin.
@export var world_size := Vector3(4096.0, 4096.0, 4096.0):
	set(value):
		world_size = value
		emit_changed()
		extents_changed.emit()

## Edge length of each cubic octree root tile in metres.
@export var root_tile_size := 4096.0:
	set(value):
		root_tile_size = value
		emit_changed()
		extents_changed.emit()

## Deepest level within each root tile.
@export var max_depth := 8:
	set(value):
		max_depth = value
		emit_changed()

## Cells along each edge of a leaf. Must be even for Transvoxel.
@export_range(2, 64, 1) var cells_per_edge := 16:
	set(value):
		cells_per_edge = value
		emit_changed()
		mesh_layout_changed.emit()

## Number of smallest leaves along one render-chunk edge.
## Must be a power of two so chunks align with the octree.
@export var leaves_per_chunk_edge := 8:
	set(value):
		leaves_per_chunk_edge = value
		emit_changed()
		mesh_layout_changed.emit()

var tile_counts: Vector3i:
	get:
		return Vector3i(
			roundi(world_size.x / root_tile_size),
			roundi(world_size.y / root_tile_size),
			roundi(world_size.z / root_tile_size)
		)

var world_origin: Vector3:
	get:
		return -world_size * 0.5

var leaf_size: float:
	get:
		return root_tile_size / float(1 << max_depth)

var sample_spacing: float:
	get:
		return leaf_size / float(cells_per_edge)

var chunk_size: float:
	get:
		return leaf_size * leaves_per_chunk_edge


func validate() -> void:
	assert(root_tile_size > 0.0, "root_tile_size must be positive.")
	assert(max_depth >= 0, "max_depth cannot be negative.")
	assert(
		cells_per_edge >= 2 and cells_per_edge % 2 == 0,
		"cells_per_edge must be an even integer of at least 2."
	)
	assert(
		leaves_per_chunk_edge > 0
		and (leaves_per_chunk_edge & (leaves_per_chunk_edge - 1)) == 0,
		"leaves_per_chunk_edge must be a positive power of two."
	)
	assert(
		leaves_per_chunk_edge <= (1 << max_depth),
		"A render chunk cannot contain more leaves than exist at max_depth."
	)

	for axis in 3:
		var tiles := world_size[axis] / root_tile_size
		assert(
			tiles >= 1.0 and is_equal_approx(tiles, roundf(tiles)),
			"Each world dimension must be a positive whole multiple "
			+ "of root_tile_size; partial tiles are not supported."
		)
