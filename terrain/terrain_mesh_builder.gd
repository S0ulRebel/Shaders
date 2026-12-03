@tool
class_name TerrainMeshBuilder
extends Node
## Builds changed octree leaves in batches and stores each leaf as its own
## surface in a persistent spatial chunk mesh.

## A combined mesh for one rendering chunk is ready or has changed.
signal mesh_chunk_updated(chunk_key: Vector3i, mesh: ArrayMesh)

## A rendering chunk no longer contains any terrain triangles.
signal mesh_chunk_removed(chunk_key: Vector3i)

const LEAVES_PER_JOB := 32
const MAX_ACTIVE_JOBS := 4
const RENDER_CHUNK_DEPTH := 4  # 256 m chunks: keeps leaf surfaces well under Godot's 256-per-mesh limit.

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

## One persistent mesh per render chunk, with one surface per leaf.
var _meshes_by_chunk: Dictionary[Vector3i, ArrayMesh] = {}
## Surface order inside each chunk mesh: surface N belongs to leaves[N].
var _leaves_by_chunk: Dictionary[Vector3i, Array] = {}
var _chunk_by_leaf: Dictionary[LodNode, Vector3i] = {}
## Queued per-leaf updates. An empty array means the leaf's surface is removed.
var _dirty_leaves: Dictionary[LodNode, PackedVector3Array] = {}


func _ready() -> void:
	if octree == null:
		return  # The scene tree shows a warning icon on this node; see below.
	octree.leaves_changed.connect(_on_octree_leaves_changed)


## Completes bounded batches and uploads changed leaf surfaces on the main thread.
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

	_flush_dirty_leaves()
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

	_flush_dirty_leaves()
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


## Queues a finished leaf result for upload as its own surface.
func _store_leaf_vertices(leaf: LodNode, vertices: PackedVector3Array) -> void:
	_chunk_by_leaf[leaf] = _chunk_key_for(leaf.bounds)
	_dirty_leaves[leaf] = vertices


## Queues removal of a stale leaf's surface.
func _remove_leaf_vertices(leaf: LodNode) -> void:
	if not _chunk_by_leaf.has(leaf):
		return
	_dirty_leaves[leaf] = PackedVector3Array()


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


## Applies queued per-leaf surface swaps. Only changed leaves are uploaded;
## every other surface stays on the GPU untouched.
func _flush_dirty_leaves() -> void:
	# Snapshot each leaf's chunk up front: removals erase _chunk_by_leaf entries
	# while later chunks are still being processed.
	var op_chunk: Dictionary[LodNode, Vector3i] = {}
	var dirty_chunks: Dictionary[Vector3i, bool] = {}
	for leaf: LodNode in _dirty_leaves.keys():
		var chunk_key: Vector3i = _chunk_by_leaf[leaf]
		op_chunk[leaf] = chunk_key
		dirty_chunks[chunk_key] = true

	for chunk_key: Vector3i in dirty_chunks.keys():
		var mesh: ArrayMesh = _meshes_by_chunk.get(chunk_key)
		if mesh == null:
			mesh = ArrayMesh.new()
			_meshes_by_chunk[chunk_key] = mesh
		var leaves: Array = _leaves_by_chunk.get(chunk_key, [])
		_leaves_by_chunk[chunk_key] = leaves

		for leaf: LodNode in _dirty_leaves.keys():
			if op_chunk[leaf] != chunk_key:
				continue
			var old_index := leaves.find(leaf)
			if old_index >= 0:
				mesh.surface_remove(old_index)
				leaves.remove_at(old_index)
			var vertices: PackedVector3Array = _dirty_leaves[leaf]
			if vertices.is_empty():
				_chunk_by_leaf.erase(leaf)
				continue
			var arrays: Array = []
			arrays.resize(Mesh.ARRAY_MAX)
			arrays[Mesh.ARRAY_VERTEX] = vertices
			if mesh.get_surface_count() >= 256:  # MAX_MESH_SURFACES is not exposed to GDScript.
				push_error("Chunk %s hit the 256-surface limit; raise RENDER_CHUNK_DEPTH." % chunk_key)
				continue  # Skip the append too, so leaves and surfaces stay in sync.
			mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
			leaves.append(leaf)

		if leaves.is_empty():
			_meshes_by_chunk.erase(chunk_key)
			_leaves_by_chunk.erase(chunk_key)
			mesh_chunk_removed.emit(chunk_key)
		else:
			mesh_chunk_updated.emit(chunk_key, mesh)

	_dirty_leaves.clear()


## Invalidates cached geometry and asks the latest leaf set to rebuild at the new resolution.
func _rebuild_all() -> void:
	_generation += 1
	for chunk_key in _meshes_by_chunk.keys():
		mesh_chunk_removed.emit(chunk_key)
	_meshes_by_chunk.clear()
	_leaves_by_chunk.clear()
	_chunk_by_leaf.clear()
	_built_by_leaf.clear()
	_dirty_leaves.clear()
	_inflight_generation.clear()
	if is_node_ready():
		_pump_jobs()
