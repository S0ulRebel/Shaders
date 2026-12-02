@tool
class_name TerrainMeshBuilder
extends Node
## Builds changed octree leaves in batches and combines their geometry into spatial meshes.

## A combined mesh for one rendering chunk is ready or has changed.
signal mesh_chunk_updated(chunk_key: Vector3i, mesh: ArrayMesh)

## A rendering chunk no longer contains any terrain triangles.
signal mesh_chunk_removed(chunk_key: Vector3i)

const LEAVES_PER_JOB := 32
const MAX_ACTIVE_JOBS := 4
const RENDER_CHUNK_DEPTH := 3

## The octree whose leaves get meshes.
@export var octree: LodOctree:
	set(value):
		octree = value
		update_configuration_warnings()

## Cells along each edge of every leaf. More cells = finer triangles, slower to build.
@export_range(2, 64) var cells_per_edge := 16:
	set(value):
		cells_per_edge = value
		_rebuild_all()

## Leaves from the latest octree update.
var _leaves: Array[LodNode] = []
var _current_leaves: Dictionary[LodNode, bool] = {}

## A true value means the leaf was built, including leaves with no surface.
var _built_by_leaf: Dictionary[LodNode, bool] = {}

## Active batches and the generation currently building each leaf.
var _jobs: Array[LeafMeshJob] = []
var _inflight_generation: Dictionary[LodNode, int] = {}
var _generation := 0

## Cached leaf vertices grouped by a fixed depth-3 world grid.
var _vertices_by_chunk: Dictionary[Vector3i, Dictionary] = {}
var _chunk_by_leaf: Dictionary[LodNode, Vector3i] = {}
var _dirty_chunks: Dictionary[Vector3i, bool] = {}


func _ready() -> void:
	if octree == null:
		return  # The scene tree shows a warning icon on this node; see below.
	octree.leaves_changed.connect(_on_octree_leaves_changed)


## Completes bounded batches and uploads changed chunk meshes on the main thread.
func _process(_delta: float) -> void:
	for job in _jobs.duplicate():
		if not job.is_done():
			continue
		job.finish()
		_jobs.erase(job)

		for index in job.leaves.size():
			var leaf: LodNode = job.leaves[index]
			if _inflight_generation.get(leaf, -1) == job.generation:
				_inflight_generation.erase(leaf)
			if job.generation != _generation or not _current_leaves.has(leaf):
				continue

			_built_by_leaf[leaf] = true
			var vertices: PackedVector3Array = job.vertices_by_leaf[index]
			if not vertices.is_empty():
				_store_leaf_vertices(leaf, vertices)

	_flush_dirty_chunks()
	_pump_jobs()


## Waits for every batch that is still running, so none outlives this node.
func _exit_tree() -> void:
	for job in _jobs:
		job.finish()
	_jobs.clear()


func _get_configuration_warnings() -> PackedStringArray:
	if octree == null:
		return PackedStringArray(["Assign a LodOctree node to Octree."])
	return PackedStringArray()


## Keeps cached leaves, removes stale meshes, and schedules only leaves with no result.
func _on_octree_leaves_changed(leaves: Array[LodNode]) -> void:
	_leaves = leaves.duplicate()
	_current_leaves.clear()
	for leaf in _leaves:
		_current_leaves[leaf] = true

	for leaf in _built_by_leaf.keys():
		if not _current_leaves.has(leaf):
			_remove_leaf_vertices(leaf)
			_built_by_leaf.erase(leaf)

	_flush_dirty_chunks()
	_pump_jobs()


## Starts at most [constant MAX_ACTIVE_JOBS] batches. Further work is selected from the
## latest leaf list only after a batch finishes, so obsolete camera updates do not queue up.
func _pump_jobs() -> void:
	while _jobs.size() < MAX_ACTIVE_JOBS:
		var batch: Array[LodNode] = []
		for leaf in _leaves:
			if _built_by_leaf.has(leaf) or _inflight_generation.has(leaf):
				continue
			batch.append(leaf)
			if batch.size() == LEAVES_PER_JOB:
				break

		if batch.is_empty():
			return

		var job := LeafMeshJob.new(batch, cells_per_edge, _generation)
		for leaf in batch:
			_inflight_generation[leaf] = _generation
		job.start()
		_jobs.append(job)


## Stores a finished leaf result and marks its spatial render chunk for repacking.
func _store_leaf_vertices(leaf: LodNode, vertices: PackedVector3Array) -> void:
	var chunk_key := _chunk_key_for(leaf.bounds)
	var chunk_vertices: Dictionary = _vertices_by_chunk.get(chunk_key, {})
	chunk_vertices[leaf] = vertices
	_vertices_by_chunk[chunk_key] = chunk_vertices
	_chunk_by_leaf[leaf] = chunk_key
	_dirty_chunks[chunk_key] = true


## Removes a leaf's cached result and marks its old render chunk for repacking.
func _remove_leaf_vertices(leaf: LodNode) -> void:
	if not _chunk_by_leaf.has(leaf):
		return

	var chunk_key: Vector3i = _chunk_by_leaf[leaf]
	var chunk_vertices: Dictionary = _vertices_by_chunk[chunk_key]
	chunk_vertices.erase(leaf)
	if chunk_vertices.is_empty():
		_vertices_by_chunk.erase(chunk_key)
	else:
		_vertices_by_chunk[chunk_key] = chunk_vertices
	_chunk_by_leaf.erase(leaf)
	_dirty_chunks[chunk_key] = true


## Uses the centre of each leaf to assign it to one stable world-space render chunk.
func _chunk_key_for(bounds: AABB) -> Vector3i:
	var chunk_count := 1 << RENDER_CHUNK_DEPTH
	var chunk_size := octree.world.size / float(chunk_count)
	var half_world := octree.world.size * 0.5
	var center := bounds.get_center()
	return Vector3i(
		clampi(floori((center.x + half_world) / chunk_size), 0, chunk_count - 1),
		clampi(floori((center.y + half_world) / chunk_size), 0, chunk_count - 1),
		clampi(floori((center.z + half_world) / chunk_size), 0, chunk_count - 1),
	)


## Combines cached leaf vertices for each changed chunk into one ArrayMesh surface.
func _flush_dirty_chunks() -> void:
	for chunk_key in _dirty_chunks.keys():
		var vertices := PackedVector3Array()
		var chunk_vertices: Dictionary = _vertices_by_chunk.get(chunk_key, {})
		for leaf_vertices in chunk_vertices.values():
			vertices.append_array(leaf_vertices)

		if vertices.is_empty():
			mesh_chunk_removed.emit(chunk_key)
			continue

		var arrays: Array = []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = vertices
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		mesh_chunk_updated.emit(chunk_key, mesh)

	_dirty_chunks.clear()


## Invalidates cached geometry and asks the latest leaf set to rebuild at the new resolution.
func _rebuild_all() -> void:
	_generation += 1
	for chunk_key in _vertices_by_chunk.keys():
		mesh_chunk_removed.emit(chunk_key)
	_vertices_by_chunk.clear()
	_chunk_by_leaf.clear()
	_built_by_leaf.clear()
	_dirty_chunks.clear()
	_inflight_generation.clear()
	if is_node_ready():
		_pump_jobs()
