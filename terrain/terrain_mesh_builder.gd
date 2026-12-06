@tool
class_name TerrainMeshBuilder
extends Node
## Builds changed octree leaves in batches and stores each leaf as its own
## surface in a persistent spatial chunk mesh. Outgoing surfaces stay visible
## until every current leaf covering their bounds has finished meshing.

## A combined mesh for one rendering chunk is ready or has changed.
signal mesh_chunk_updated(chunk_key: Vector3i, mesh: ArrayMesh)

## A rendering chunk no longer contains any terrain triangles.
signal mesh_chunk_removed(chunk_key: Vector3i)

const LEAVES_PER_JOB := 32
const MAX_ACTIVE_JOBS := 4

## The octree whose leaves get meshes.
@export var octree: LodOctree:
	set(value):
		octree = value
		update_configuration_warnings()

## Compatibility accessor. Configure leaf resolution on WorldSettings.
var cells_per_edge: int:
	get:
		if octree != null and octree.world != null:
			return octree.world.cells_per_edge
		return 16

## Normals method for newly generated leaves. Changing this does not rebuild
## already-cached meshes; it takes effect as leaves are (re)meshed.
@export var normal_calculation_method: LeafMesher.NormalCalculationMethod = LeafMesher.NormalCalculationMethod.GRADIENT

## Leaves from the latest octree update.
var _leaves: Array[LodNode] = []
var _current_leaves: Dictionary[LodNode, bool] = {}

## A true value means the leaf was built, including leaves with no surface.
## This includes visible stale leaves and finished results awaiting activation.
var _built_by_leaf: Dictionary[LodNode, bool] = {}

## Finished current-leaf arrays waiting for overlapping stale surfaces to retire.
var _pending_arrays: Dictionary[LodNode, Array] = {}

## Number of unbuilt current leaves touching each render chunk.
var _unbuilt_by_chunk: Dictionary[Vector3i, int] = {}

## Visible stale surfaces indexed by every render chunk their bounds touch.
var _stale_leaves_by_chunk: Dictionary[Vector3i, Dictionary] = {}
var _stale_chunks_by_leaf: Dictionary[LodNode, Array] = {}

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
var _dirty_leaves: Dictionary[LodNode, Array] = {}


func _ready() -> void:
	if octree == null:
		return  # The scene tree shows a warning icon on this node; see below.
	octree.leaves_changed.connect(_on_octree_leaves_changed)
	if octree.world != null:
		octree.world.mesh_layout_changed.connect(_rebuild_all)


## Completes bounded batches, commits ready swaps, and uploads changed surfaces.
func _process(_delta: float) -> void:
	var finished_leaves: Array[LodNode] = []
	var ready_chunks: Dictionary[Vector3i, bool] = {}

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
			_pending_arrays[leaf] = job.arrays_by_leaf[index]
			finished_leaves.append(leaf)
			_mark_leaf_built(leaf, ready_chunks)

	# Only chunks whose unfinished count changed are considered here.
	_retire_ready_stale_leaves(ready_chunks)

	# Results with no overlapping old surface need no deferral.
	for leaf in finished_leaves:
		if _pending_arrays.has(leaf) and not _has_overlapping_stale(leaf):
			_activate_pending_leaf(leaf)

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


## Keeps outgoing surfaces visible and schedules only leaves with no result.
func _on_octree_leaves_changed(leaves: Array[LodNode]) -> void:
	var previous_leaves: Array[LodNode] = _leaves
	_leaves = leaves.duplicate()
	_current_leaves.clear()
	for leaf in _leaves:
		_current_leaves[leaf] = true

	# Only leaves leaving the previous desired set can become newly stale.
	# Older stale entries remain indexed without being scanned here.
	var newly_stale: Array[LodNode] = []
	for leaf in previous_leaves:
		if _current_leaves.has(leaf):
			continue
		if _chunk_by_leaf.has(leaf):
			if _track_stale_leaf(leaf):
				newly_stale.append(leaf)
		else:
			# Empty or still-pending results have no visible surface to preserve.
			_built_by_leaf.erase(leaf)
			_pending_arrays.erase(leaf)

	# A camera reversal can make an old surface current again.
	for leaf in _leaves:
		if _stale_chunks_by_leaf.has(leaf):
			_untrack_stale_leaf(leaf)

	var ready_chunks: Dictionary[Vector3i, bool] = {}
	_rebuild_unbuilt_chunks(ready_chunks)
	_retire_ready_stale_leaves(ready_chunks)

	# This covers transitions whose replacements were already cached.
	for leaf in newly_stale:
		if _stale_chunks_by_leaf.has(leaf) and _stale_leaf_ready(leaf):
			_retire_stale_leaf(leaf)

	_flush_dirty_leaves()
	_pump_jobs()


## Starts tracking an outgoing visible surface. Returns true only for a new entry.
func _track_stale_leaf(leaf: LodNode) -> bool:
	if _stale_chunks_by_leaf.has(leaf):
		return false

	var chunk_keys := _chunk_keys_for(leaf.bounds)
	_stale_chunks_by_leaf[leaf] = chunk_keys
	for chunk_key in chunk_keys:
		var bucket: Dictionary = _stale_leaves_by_chunk.get(chunk_key, {})
		bucket[leaf] = true
		_stale_leaves_by_chunk[chunk_key] = bucket
	return true


## Cancels retirement without deleting the leaf's visible surface.
func _untrack_stale_leaf(leaf: LodNode) -> void:
	if not _stale_chunks_by_leaf.has(leaf):
		return

	for chunk_key: Vector3i in _stale_chunks_by_leaf[leaf]:
		var bucket: Dictionary = _stale_leaves_by_chunk.get(chunk_key, {})
		bucket.erase(leaf)
		if bucket.is_empty():
			_stale_leaves_by_chunk.erase(chunk_key)
	_stale_chunks_by_leaf.erase(leaf)


## Rebuilds unfinished-work counts from current leaves only.
## Chunks that just became ready are returned through [param ready_chunks].
func _rebuild_unbuilt_chunks(ready_chunks: Dictionary[Vector3i, bool]) -> void:
	var previously_unbuilt := _unbuilt_by_chunk.duplicate()
	_unbuilt_by_chunk.clear()
	if _stale_chunks_by_leaf.is_empty():
		for chunk_key: Vector3i in previously_unbuilt:
			ready_chunks[chunk_key] = true
		return

	for leaf in _leaves:
		if _built_by_leaf.has(leaf):
			continue
		for chunk_key in _chunk_keys_for(leaf.bounds):
			if not _stale_leaves_by_chunk.has(chunk_key):
				continue  # No stale surface here needs a readiness barrier.
			_unbuilt_by_chunk[chunk_key] = int(_unbuilt_by_chunk.get(chunk_key, 0)) + 1

	for chunk_key: Vector3i in previously_unbuilt:
		if not _unbuilt_by_chunk.has(chunk_key):
			ready_chunks[chunk_key] = true


## Decrements readiness counters for one successfully completed current leaf.
func _mark_leaf_built(leaf: LodNode, ready_chunks: Dictionary[Vector3i, bool]) -> void:
	for chunk_key in _chunk_keys_for(leaf.bounds):
		var remaining := int(_unbuilt_by_chunk.get(chunk_key, 0))
		if remaining == 0:
			continue
		if remaining == 1:
			_unbuilt_by_chunk.erase(chunk_key)
			ready_chunks[chunk_key] = true
		else:
			_unbuilt_by_chunk[chunk_key] = remaining - 1


## A stale surface is ready only when its entire volume has built replacements.
func _stale_leaf_ready(leaf: LodNode) -> bool:
	for chunk_key: Vector3i in _stale_chunks_by_leaf[leaf]:
		if _unbuilt_by_chunk.has(chunk_key):
			return false
	return true


## Checks only stale surfaces indexed by chunks that just became ready.
func _retire_ready_stale_leaves(ready_chunks: Dictionary[Vector3i, bool]) -> void:
	for chunk_key: Vector3i in ready_chunks:
		if _unbuilt_by_chunk.has(chunk_key):
			continue
		var bucket: Dictionary = _stale_leaves_by_chunk.get(chunk_key, {})
		var candidates: Array = bucket.keys()
		for leaf: LodNode in candidates:
			if not _stale_chunks_by_leaf.has(leaf):
				continue
			if _stale_leaf_ready(leaf):
				_retire_stale_leaf(leaf)


## Atomically queues all replacements and the outgoing surface removal.
func _retire_stale_leaf(leaf: LodNode) -> void:
	var replacements := octree.get_leaves_overlapping(leaf.bounds)

	# This exact check is the final no-hole guarantee. It runs only at commit,
	# not on every camera update or every job completion.
	for replacement in replacements:
		if not _built_by_leaf.has(replacement):
			push_error("Deferred swap blocked: replacement coverage is incomplete.")
			return

	for replacement in replacements:
		if _pending_arrays.has(replacement):
			_activate_pending_leaf(replacement)

	_remove_leaf_arrays(leaf)
	_built_by_leaf.erase(leaf)
	_untrack_stale_leaf(leaf)


## True when a finished result must wait for an overlapping visible old surface.
func _has_overlapping_stale(leaf: LodNode) -> bool:
	for chunk_key in _chunk_keys_for(leaf.bounds):
		var bucket: Dictionary = _stale_leaves_by_chunk.get(chunk_key, {})
		for stale: LodNode in bucket.keys():
			if LodNode.overlaps_volume(leaf.bounds, stale.bounds):
				return true
	return false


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

		var neighbor_depths: Array[PackedInt32Array] = []
		for leaf in batch:
			neighbor_depths.append(octree.get_face_neighbor_depths(leaf))
		var job := LeafMeshJob.new(
			batch,
			cells_per_edge,
			_generation,
			normal_calculation_method,
			octree.world.world_size.x,
			neighbor_depths
		)
		for leaf in batch:
			_inflight_generation[leaf] = _generation
		job.start()
		_jobs.append(job)


## Moves a finished result out of the deferred CPU cache and queues its upload.
func _activate_pending_leaf(leaf: LodNode) -> void:
	var arrays: Array = _pending_arrays[leaf]
	_pending_arrays.erase(leaf)
	if _has_geometry(arrays):
		_store_leaf_arrays(leaf, arrays)


## Queues a finished non-empty leaf result for upload as its own surface.
func _store_leaf_arrays(leaf: LodNode, arrays: Array) -> void:
	_chunk_by_leaf[leaf] = _chunk_key_for(leaf.bounds)
	_dirty_leaves[leaf] = arrays


## Empty arrays represent no geometry; non-empty results always contain vertices.
func _has_geometry(arrays: Array) -> bool:
	if arrays.is_empty():
		return false
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	return not vertices.is_empty()


## Queues removal of a stale leaf's surface.
func _remove_leaf_arrays(leaf: LodNode) -> void:
	if not _chunk_by_leaf.has(leaf):
		return
	_dirty_leaves[leaf] = []


## Number of render chunks along each world axis.
func _chunk_counts() -> Vector3i:
	var settings := octree.world
	return Vector3i(
		roundi(settings.world_size.x / settings.chunk_size),
		roundi(settings.world_size.y / settings.chunk_size),
		roundi(settings.world_size.z / settings.chunk_size)
	)


## Uses the centre of each leaf to assign it to one stable world-space render chunk.
func _chunk_key_for(bounds: AABB) -> Vector3i:
	var settings := octree.world
	var chunk_count := _chunk_counts()
	var center := bounds.get_center()
	var origin := settings.world_origin
	var chunk_size := settings.chunk_size
	return Vector3i(
		clampi(
			floori((center.x - origin.x) / chunk_size),
			0, chunk_count.x - 1
		),
		clampi(
			floori((center.y - origin.y) / chunk_size),
			0, chunk_count.y - 1
		),
		clampi(
			floori((center.z - origin.z) / chunk_size),
			0, chunk_count.z - 1
		)
	)


## Returns every render chunk touched by [param bounds].
## Bounds are half-open: ceili() - 1 prevents a face on a chunk boundary
## from adding the adjacent chunk.
func _chunk_keys_for(bounds: AABB) -> Array[Vector3i]:
	var keys: Array[Vector3i] = []
	var settings := octree.world
	var chunk_count := _chunk_counts()
	var chunk_size := settings.chunk_size

	if bounds.size.x <= chunk_size:
		# Cubic octree leaves at or below chunk size never cross a boundary.
		keys.append(_chunk_key_for(bounds))
		return keys

	var origin := settings.world_origin
	var minimum := (bounds.position - origin) / chunk_size
	var maximum := (bounds.end - origin) / chunk_size

	var min_x := clampi(floori(minimum.x), 0, chunk_count.x - 1)
	var min_y := clampi(floori(minimum.y), 0, chunk_count.y - 1)
	var min_z := clampi(floori(minimum.z), 0, chunk_count.z - 1)
	var max_x := clampi(ceili(maximum.x) - 1, 0, chunk_count.x - 1)
	var max_y := clampi(ceili(maximum.y) - 1, 0, chunk_count.y - 1)
	var max_z := clampi(ceili(maximum.z) - 1, 0, chunk_count.z - 1)

	for x in range(min_x, max_x + 1):
		for y in range(min_y, max_y + 1):
			for z in range(min_z, max_z + 1):
				keys.append(Vector3i(x, y, z))
	return keys


## Applies queued per-leaf surface swaps. Removals happen before additions so
## temporary old/new overlap cannot exceed Godot's surface limit.
func _flush_dirty_leaves() -> void:
	# Group operations once up front. Besides avoiding a dirty-leaves × dirty-chunks
	# scan, this snapshots chunk ownership before removals erase _chunk_by_leaf.
	var ops_by_chunk: Dictionary[Vector3i, Array] = {}
	for leaf: LodNode in _dirty_leaves.keys():
		var chunk_key: Vector3i = _chunk_by_leaf[leaf]
		var chunk_ops: Array = ops_by_chunk.get(chunk_key, [])
		if chunk_ops.is_empty():
			ops_by_chunk[chunk_key] = chunk_ops
		chunk_ops.append(leaf)

	for chunk_key: Vector3i in ops_by_chunk:
		var chunk_ops: Array = ops_by_chunk[chunk_key]
		var mesh: ArrayMesh = _meshes_by_chunk.get(chunk_key)
		if mesh == null:
			mesh = ArrayMesh.new()
			_meshes_by_chunk[chunk_key] = mesh
		var leaves: Array = _leaves_by_chunk.get(chunk_key, [])
		_leaves_by_chunk[chunk_key] = leaves

		# First remove every outgoing surface in this chunk.
		for leaf: LodNode in chunk_ops:
			var arrays: Array = _dirty_leaves[leaf]
			if _has_geometry(arrays):
				continue
			var old_index := leaves.find(leaf)
			if old_index >= 0:
				mesh.surface_remove(old_index)
				leaves.remove_at(old_index)
			_chunk_by_leaf.erase(leaf)

		# Then add or replace incoming surfaces.
		for leaf: LodNode in chunk_ops:
			var arrays: Array = _dirty_leaves[leaf]
			if not _has_geometry(arrays):
				continue

			var old_index := leaves.find(leaf)
			if old_index >= 0:
				mesh.surface_remove(old_index)
				leaves.remove_at(old_index)

			if mesh.get_surface_count() >= 256:  # MAX_MESH_SURFACES is not exposed to GDScript.
				push_error((
					"Chunk %s hit the 256-surface limit; "
					+ "reduce WorldSettings.leaves_per_chunk_edge."
				) % chunk_key)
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
	_pending_arrays.clear()
	_unbuilt_by_chunk.clear()
	_stale_leaves_by_chunk.clear()
	_stale_chunks_by_leaf.clear()
	_dirty_leaves.clear()
	_inflight_generation.clear()
	if is_node_ready():
		var ready_chunks: Dictionary[Vector3i, bool] = {}
		_rebuild_unbuilt_chunks(ready_chunks)
		_pump_jobs()
