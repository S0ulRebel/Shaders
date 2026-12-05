@tool
class_name LeafMeshJob
extends RefCounted
## Builds a batch of octree leaves on one worker thread.
## Each job owns a fixed bounds snapshot and writes only to its own result arrays.

## Leaves this batch was created for. Read by the main thread after [method finish].
var leaves: Array[LodNode] = []

## ArrayMesh-compatible arrays for each leaf, in the same order as [member leaves].
## Each result contains vertices, normals, UVs, and indices.
var arrays_by_leaf: Array[Array] = []

## Generation helps the builder discard results from an outdated settings rebuild.
var generation: int

var _bounds_by_leaf: Array[AABB] = []
var _cells: int
var _normal_method: int  # Immutable snapshot taken when the job is created.
var _world_size: float   # Immutable snapshot taken when the job is created.
var _task_id := -1

## Coarsest face-neighbor depth per leaf and face, in the same order as
## [member leaves]. Immutable main-thread snapshot; workers never touch the octree.
var _neighbor_depths_by_leaf: Array[PackedInt32Array] = []

## 6-bit mask per leaf: bit i set means FACE_DIRECTIONS[i] borders a coarser
## leaf, so this (finer) leaf owns the transition cells for that face.
var _coarse_faces_by_leaf := PackedInt32Array()


func _init(batch_leaves: Array[LodNode], cells: int, job_generation: int, normal_method: int, world_size: float, neighbor_depths: Array[PackedInt32Array]) -> void:
	leaves = batch_leaves.duplicate()
	_cells = cells
	_normal_method = normal_method
	_world_size = world_size
	_neighbor_depths_by_leaf = neighbor_depths
	generation = job_generation
	for i in leaves.size():
		var leaf := leaves[i]
		_bounds_by_leaf.append(leaf.bounds)
		arrays_by_leaf.append([])
		var mask := 0
		var depths := _neighbor_depths_by_leaf[i]
		for face in 6:
			if depths[face] != -1 and depths[face] < leaf.depth:
				mask |= 1 << face
		_coarse_faces_by_leaf.append(mask)


## Starts the batch on a worker thread.
func start() -> void:
	_task_id = WorkerThreadPool.add_task(_run)


## True when the worker thread has finished the batch.
func is_done() -> bool:
	return WorkerThreadPool.is_task_completed(_task_id)


## Waits until the worker thread is done and lets Godot free the task.
func finish() -> void:
	WorkerThreadPool.wait_for_task_completion(_task_id)


## Runs on a worker thread: touches no nodes and creates no GPU resources.
func _run() -> void:
	for index in _bounds_by_leaf.size():
		arrays_by_leaf[index] = LeafMesher.build(_bounds_by_leaf[index], _cells, _normal_method, _world_size, _coarse_faces_by_leaf[index])
