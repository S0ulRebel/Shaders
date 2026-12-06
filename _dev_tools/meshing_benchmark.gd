extends SceneTree
## Headless benchmark for the current octree and terrain meshing pipeline.
## Run with: godot --headless --path . --script res://_dev_tools/meshing_benchmark.gd

const WORLD_SCENE := preload("res://level/world.tscn")
const CAMERA_POSITIONS: Array[Vector3] = [
	Vector3(-24.221802, 73.11685, 219.31708),
	Vector3(0.0, 30.0, 0.0),
	Vector3(1000.0, 50.0, 1000.0),
	Vector3(-1500.0, 100.0, -1500.0),
	Vector3(2000.0, 30.0, 0.0),
	Vector3(381.24454, 73.11685, 834.54913),
]

var _builder: TerrainMeshBuilder
var _octree: LodOctree
var _view: TerrainMeshView
var _camera: Camera3D


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	var world := WORLD_SCENE.instantiate() as Node3D
	root.add_child(world)
	_builder = world.get_node("TerrainMeshBuilder") as TerrainMeshBuilder
	_octree = world.get_node("LodOctree") as LodOctree
	_view = world.get_node("TerrainMeshView") as TerrainMeshView
	_camera = world.get_node("Camera3D") as Camera3D

	# Drive updates explicitly so each measurement includes exactly one camera change.
	_builder.set_process(false)
	(world.get_node("CameraTracker") as CameraTracker).set_process(false)

	var settings := _octree.world
	print((
		"BENCHMARK world_size=%s origin=%s root_tile_size=%.3f "
		+ "tile_counts=%s leaf_size=%.3f sample_spacing=%.4f "
		+ "chunk_size=%.3f max_depth=%d k=%.2f cells=%d "
		+ "leaves_per_chunk=%d batch=%d max_jobs=%d"
	) % [
		str(settings.world_size),
		str(settings.world_origin),
		settings.root_tile_size,
		str(settings.tile_counts),
		settings.leaf_size,
		settings.sample_spacing,
		settings.chunk_size,
		_octree.max_depth,
		_octree.k,
		_builder.cells_per_edge,
		settings.leaves_per_chunk_edge,
		TerrainMeshBuilder.LEAVES_PER_JOB,
		TerrainMeshBuilder.MAX_ACTIVE_JOBS,
	])

	_validate_sdf_rejection()

	# Keep the original six positions as the compatibility baseline.
	# The seam assertion requires the eligible fine/coarse pairs present at
	# the final baseline position; arbitrary corner views may not contain all six.
	for camera_position in CAMERA_POSITIONS:
		_camera.global_position = camera_position
		await _measure_camera_position(camera_position)

	_assert_transition_seams_closed()

	# Add four positions derived from the configured world extents.
	var world_bounds := AABB(settings.world_origin, settings.world_size)
	var inset := settings.root_tile_size * 0.25
	for x in [world_bounds.position.x + inset, world_bounds.end.x - inset]:
		for z in [world_bounds.position.z + inset, world_bounds.end.z - inset]:
			var camera_position := Vector3(x, 30.0, z)
			_camera.global_position = camera_position
			await _measure_camera_position(camera_position)

	_benchmark_cell_scaling()
	_benchmark_octree_updates()
	await _benchmark_continuous_movement()
	quit()


func _validate_sdf_rejection() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 42

	var settings := _octree.world
	var world_bounds := AABB(settings.world_origin, settings.world_size)
	var step := settings.sample_spacing * 0.5

	# A. The scaled field's gradient must never exceed 1, or the distance
	# guarantee (and therefore empty-leaf rejection) is void.
	var max_gradient := 0.0
	for i in 5000:
		var p := Vector3(
			rng.randf_range(world_bounds.position.x, world_bounds.end.x),
			rng.randf_range(-100.0, 200.0),  # Explicit vertical test range.
			rng.randf_range(world_bounds.position.z, world_bounds.end.z)
		)
		var gradient := Vector3(
			TerrainSdf.sample(p + Vector3(step, 0, 0))
				- TerrainSdf.sample(p - Vector3(step, 0, 0)),
			TerrainSdf.sample(p + Vector3(0, step, 0))
				- TerrainSdf.sample(p - Vector3(0, step, 0)),
			TerrainSdf.sample(p + Vector3(0, 0, step))
				- TerrainSdf.sample(p - Vector3(0, 0, step))
		) / (2.0 * step)
		max_gradient = maxf(max_gradient, gradient.length())
	print("SDF_GRADIENT max=%.3f must_be<=1.0" % max_gradient)
	assert(max_gradient <= 1.0, "Raise TerrainSdf.SLOPE_BOUND.")

	# B. Brute-force check: no rejected cube may contain a sign change.
	var rejected := 0
	var missed := 0
	var leaf_size := settings.leaf_size
	var rejection_sample_spacing := leaf_size / 8.0

	for i in 2000:
		var center := Vector3(
			rng.randf_range(world_bounds.position.x, world_bounds.end.x),
			rng.randf_range(-100.0, 200.0),  # Explicit vertical test range.
			rng.randf_range(world_bounds.position.z, world_bounds.end.z)
		)
		var bounds := AABB(
			center - Vector3.ONE * leaf_size * 0.5,
			Vector3.ONE * leaf_size
		)
		if not LeafMesher._is_too_far_from_surface(bounds):
			continue
		rejected += 1
		var lowest := INF
		var highest := -INF
		for x in 9:
			for y in 9:
				for z in 9:
					var v := TerrainSdf.sample(
						bounds.position
						+ Vector3(x, y, z) * rejection_sample_spacing
					)
					lowest = minf(lowest, v)
					highest = maxf(highest, v)
		if lowest < 0.0 and highest > 0.0:
			missed += 1

	print("SDF_REJECTION rejected=%d wrongly_rejected=%d" % [rejected, missed])
	assert(missed == 0, "Rejection skipped cubes containing surface.")


func _measure_camera_position(camera_position: Vector3) -> void:
	var update_start := Time.get_ticks_usec()
	_octree._on_camera_tracker_moved(camera_position)
	var octree_ms := float(Time.get_ticks_usec() - update_start) / 1000.0

	var pending := 0
	var surface_leaves := 0
	var depth_counts: Dictionary[int, int] = {}
	for leaf: LodNode in _octree._leaves:
		if not _builder._built_by_leaf.has(leaf):
			pending += 1
		if not LeafMesher._is_too_far_from_surface(leaf.bounds):
			surface_leaves += 1
		depth_counts[leaf.depth] = depth_counts.get(leaf.depth, 0) + 1

	var settle_start := Time.get_ticks_usec()
	var builder_total_ms := 0.0
	var builder_max_ms := 0.0
	var process_calls := 0
	while not _builder._jobs.is_empty():
		var process_start := Time.get_ticks_usec()
		_builder._process(0.0)
		var process_ms := float(Time.get_ticks_usec() - process_start) / 1000.0
		builder_total_ms += process_ms
		builder_max_ms = maxf(builder_max_ms, process_ms)
		process_calls += 1
		await create_timer(0.001).timeout

	_assert_no_deferred_work_left()
	var settle_ms := float(Time.get_ticks_usec() - settle_start) / 1000.0
	var vertices := 0
	var index_count := 0
	for chunk_key: Vector3i in _view._instances:
		var instance: MeshInstance3D = _view._instances[chunk_key]
		if instance.mesh == null:
			continue
		# Surface N belongs to leaves[N]; the leaf's cell size determines the
		# epsilon its GRADIENT normals were generated with.
		var leaves: Array = _builder._leaves_by_chunk.get(chunk_key, [])
		for surface in instance.mesh.get_surface_count():
			var arrays := instance.mesh.surface_get_arrays(surface)
			var normal_epsilon := 0.5
			if surface < leaves.size():
				var leaf := leaves[surface] as LodNode
				normal_epsilon = leaf.bounds.size.x / _builder.cells_per_edge * 0.5
			_validate_indexed_arrays(arrays, true, normal_epsilon)
			vertices += (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
			index_count += (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size()

	print(
		"POSITION %s leaves=%d depths=%s surface=%d pending=%d octree_ms=%.3f settle_ms=%.3f builder_total_ms=%.3f builder_max_ms=%.3f process_calls=%d chunks=%d unique_vertices=%d triangles=%d position_MiB=%.3f normal_MiB=%.3f uv_MiB=%.3f index_MiB=%.3f indexed_payload_MiB=%.3f total_payload_MiB=%.3f" % [
			str(camera_position), _octree._leaves.size(), str(depth_counts), surface_leaves,
			pending, octree_ms, settle_ms, builder_total_ms, builder_max_ms, process_calls,
			_view._instances.size(), vertices, index_count / 3,
			vertices * 12.0 / 1048576.0,
			vertices * 12.0 / 1048576.0,
			vertices * 8.0 / 1048576.0,
			index_count * 4.0 / 1048576.0,
			(vertices * 12.0 + index_count * 4.0) / 1048576.0,
			(vertices * 32.0 + index_count * 4.0) / 1048576.0,
		]
	)
	_assert_balanced()


## Mesh real fine/coarse neighbor pairs on all six faces. Every triangle edge
## on their shared plane must be used twice with opposite winding. Same-depth
## in-plane border neighbors and diagonal edge neighbors own outer-perimeter
## matches, so include each once with the full masks used by real mesh jobs.
## Direct perimeters involving a third depth are checked separately during the
## visual edge/corner assessment, not silently accepted by this assertion.
func _assert_transition_seams_closed() -> void:
	for face in 6:
		var tested_pairs := 0
		var total_edges := 0
		var bad_edges := 0
		var bad_examples: Array[String] = []
		var direction: Vector3i = LodOctree.FACE_DIRECTIONS[face]

		for fine: LodNode in _octree._leaves:
			if tested_pairs == 8:
				break
			var depths := _octree.get_face_neighbor_depths(fine)
			if depths[face] != fine.depth - 1:
				continue

			var coarse: LodNode = null
			for neighbor: LodNode in _octree._leaves_beyond_face(fine.bounds, direction):
				if neighbor.depth == fine.depth - 1:
					coarse = neighbor
					break
			assert(coarse != null,
				"Neighbor snapshot did not resolve to coarse face %d." % face)

			var border_neighbors: Array[LodNode] = []
			for border_face in 6:
				if (border_face >> 1) == (face >> 1):
					continue  # Opposite faces are not in-plane border neighbors.
				var neighbors := _octree._leaves_beyond_face(
					fine.bounds, LodOctree.FACE_DIRECTIONS[border_face])
				if neighbors.size() != 1 or neighbors[0].depth != fine.depth:
					break
				border_neighbors.append(neighbors[0])
			if border_neighbors.size() != 4:
				continue

			var sources: Array[LodNode] = [fine, coarse]
			sources.append_array(border_neighbors)
			for border_face in 6:
				if (border_face >> 1) == (face >> 1):
					continue
				var diagonals := _leaves_beyond_edge(fine.bounds, direction,
					LodOctree.FACE_DIRECTIONS[border_face])
				for diagonal: LodNode in diagonals:
					if not sources.has(diagonal):
						sources.append(diagonal)

			var cells := _builder.cells_per_edge
			var edge_uses: Dictionary[Vector4i, Vector2i] = {}
			for source: LodNode in sources:
				var source_depths := _octree.get_face_neighbor_depths(source)
				var source_mask := 0
				for source_face in 6:
					if source_depths[source_face] == source.depth - 1:
						source_mask |= 1 << source_face
				var arrays := LeafMesher.build(
					source.bounds,
					cells,
					LeafMesher.NormalCalculationMethod.GRADIENT,
					_octree.world.world_size.x,
					source_mask
				)
				_validate_indexed_arrays(
					arrays, false, source.bounds.size.x / cells * 0.5)
				_append_transition_plane_edges(
					arrays, fine.bounds, face, edge_uses)

			if edge_uses.is_empty():
				continue  # The isosurface does not cross this shared face.

			tested_pairs += 1
			total_edges += edge_uses.size()
			for key: Vector4i in edge_uses:
				var usage := edge_uses[key]  # x = count, y = directed winding sum.
				if usage.x != 2 or usage.y != 0:
					bad_edges += 1
					if bad_examples.size() < 6:
						bad_examples.append(
							"%s count=%d winding=%d" % [str(key), usage.x, usage.y])

		print(
			"TRANSITION_SEAMS direction=%s pairs=%d edges=%d bad_edges=%d examples=%s" % [
				str(direction), tested_pairs, total_edges, bad_edges, str(bad_examples),
			]
		)
		assert(tested_pairs > 0,
			"No non-empty transition seams were tested for face %d." % face)
		assert(bad_edges == 0,
			"Face %d has open, duplicated, or inconsistently wound edges." % face)


## Leaves touching the outside of an edge shared by two perpendicular faces.
func _leaves_beyond_edge(
	bounds: AABB, face_direction: Vector3i, border_direction: Vector3i
) -> Array[LodNode]:
	var epsilon := bounds.size.x * 0.001
	var probe_position := bounds.position
	var probe_size := bounds.size
	var edge_direction := face_direction + border_direction
	for axis in 3:
		var component: int = edge_direction[axis]
		if component > 0:
			probe_position[axis] = bounds.position[axis] + bounds.size[axis]
			probe_size[axis] = epsilon
		elif component < 0:
			probe_position[axis] = bounds.position[axis] - epsilon
			probe_size[axis] = epsilon
	return _octree.get_leaves_overlapping(AABB(probe_position, probe_size))


func _append_transition_plane_edges(
	arrays: Array, face_bounds: AABB, face: int,
	edge_uses: Dictionary[Vector4i, Vector2i]
) -> void:
	if arrays.is_empty():
		return

	var vertices := arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array
	var indices := arrays[Mesh.ARRAY_INDEX] as PackedInt32Array
	var axis := face >> 1
	var u := (axis + 1) % 3
	var v := (axis + 2) % 3
	var direction: Vector3i = LodOctree.FACE_DIRECTIONS[face]
	var plane: float = (
		face_bounds.end[axis] if direction[axis] > 0
		else face_bounds.position[axis]
	)
	var min_u: float = face_bounds.position[u]
	var min_v: float = face_bounds.position[v]
	var max_u: float = face_bounds.end[u]
	var max_v: float = face_bounds.end[v]

	for i in range(0, indices.size(), 3):
		for edge in 3:
			var a := vertices[indices[i + edge]]
			var b := vertices[indices[i + (edge + 1) % 3]]
			if absf(a[axis] - plane) > 0.001 or absf(b[axis] - plane) > 0.001:
				continue

			# A coarse face can cover four fine leaves. Only count the rectangle
			# shared with this fine leaf, not edges belonging to fine neighbors.
			if (
				a[u] < min_u - 0.001 or b[u] < min_u - 0.001
				or a[u] > max_u + 0.001 or b[u] > max_u + 0.001
				or a[v] < min_v - 0.001 or b[v] < min_v - 0.001
				or a[v] > max_v + 0.001 or b[v] > max_v + 0.001
			):
				continue

			# Quantize across leaves to tolerate floating-point differences:
			# one unit is 0.1 mm. Cyclic face axes preserve directed winding.
			var qa := Vector2i(
				roundi(a[u] * 10000.0), roundi(a[v] * 10000.0))
			var qb := Vector2i(
				roundi(b[u] * 10000.0), roundi(b[v] * 10000.0))
			var winding := 1
			if qb.x < qa.x or (qb.x == qa.x and qb.y < qa.y):
				var swap := qa
				qa = qb
				qb = swap
				winding = -1

			var key := Vector4i(qa.x, qa.y, qb.x, qb.y)
			var usage: Vector2i = edge_uses.get(key, Vector2i.ZERO)
			edge_uses[key] = usage + Vector2i(1, winding)


func _benchmark_cell_scaling() -> void:
	# Use a currently rendered maximum-depth leaf for real geometry.
	var sample_leaf: LodNode = null
	for leaf: LodNode in _builder._chunk_by_leaf:
		if leaf.depth == _octree.max_depth:
			sample_leaf = leaf
			break
	assert(
		sample_leaf != null,
		"No rendered maximum-depth leaf is available for cell scaling."
	)

	for cells in [8, 16, 24, 32]:
		var durations: Array[float] = []
		var vertices := 0
		var index_count := 0
		for repetition in 3:
			var start := Time.get_ticks_usec()
			var arrays := LeafMesher.build(
				sample_leaf.bounds,
				cells,
				LeafMesher.NormalCalculationMethod.GRADIENT,
				_octree.world.world_size.x
			)
			durations.append(float(Time.get_ticks_usec() - start) / 1000.0)
			_validate_indexed_arrays(
				arrays, false, sample_leaf.bounds.size.x / cells * 0.5
			)
			vertices = 0 if arrays.is_empty() else (
				arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array
			).size()
			index_count = 0 if arrays.is_empty() else (
				arrays[Mesh.ARRAY_INDEX] as PackedInt32Array
			).size()
		print("CELLS %d repetitions_ms=%s unique_vertices=%d triangles=%d position_KiB=%.3f normal_KiB=%.3f uv_KiB=%.3f index_KiB=%.3f" % [
			cells,
			str(durations),
			vertices,
			index_count / 3,
			vertices * 12.0 / 1024.0,
			vertices * 12.0 / 1024.0,
			vertices * 8.0 / 1024.0,
			index_count * 4.0 / 1024.0,
		])


func _benchmark_continuous_movement() -> void:
	var start_position := Vector3(-300.0, 30.0, 0.0)
	await _measure_camera_position(start_position)

	var durations: Array[float] = []
	var max_jobs := 0
	var max_pending := 0
	var max_stale := 0
	var max_deferred := 0
	var movement_start := Time.get_ticks_usec()
	for step in 600:
		_camera.global_position = start_position + Vector3(step, 0.0, 0.0)
		var frame_start := Time.get_ticks_usec()
		_octree._on_camera_tracker_moved(_camera.global_position)
		_builder._process(0.0)
		durations.append(float(Time.get_ticks_usec() - frame_start) / 1000.0)
		max_jobs = maxi(max_jobs, _builder._jobs.size())
		max_pending = maxi(max_pending, _count_pending_current_leaves())
		max_stale = maxi(max_stale, _builder._stale_chunks_by_leaf.size())
		max_deferred = maxi(max_deferred, _builder._pending_arrays.size())
		await create_timer(1.0 / 60.0).timeout
	var movement_ms := float(Time.get_ticks_usec() - movement_start) / 1000.0

	var drain_start := Time.get_ticks_usec()
	while not _builder._jobs.is_empty():
		_builder._process(0.0)
		await create_timer(0.001).timeout
	var drain_ms := float(Time.get_ticks_usec() - drain_start) / 1000.0
	_assert_no_deferred_work_left()

	durations.sort()
	var total := 0.0
	for duration in durations:
		total += duration
	print("CONTINUOUS_60M_S frames=%d wall_ms=%.3f main_mean_ms=%.3f main_p95_ms=%.3f main_max_ms=%.3f max_jobs=%d max_pending=%d max_stale=%d max_deferred=%d drain_ms=%.3f final_leaves=%d" % [
		durations.size(), movement_ms, total / durations.size(),
		durations[int(durations.size() * 0.95)], durations[-1], max_jobs, max_pending,
		max_stale, max_deferred, drain_ms, _octree._leaves.size(),
	])
	_assert_balanced()


func _count_pending_current_leaves() -> int:
	var pending := 0
	for leaf: LodNode in _octree._leaves:
		if not _builder._built_by_leaf.has(leaf):
			pending += 1
	return pending


func _assert_no_deferred_work_left() -> void:
	assert(_builder._jobs.is_empty(), "Mesh jobs remained after settling.")
	assert(_builder._unbuilt_by_chunk.is_empty(), "Chunk readiness counters did not drain.")
	assert(_builder._pending_arrays.is_empty(), "Finished replacement surfaces were never activated.")
	assert(_builder._stale_chunks_by_leaf.is_empty(), "Stale surfaces remained after settling.")


## Every leaf's face neighbors may be at most one depth level finer.
## Checking every leaf covers both directions: a much coarser neighbor would
## fail its own check against this leaf. Also validates the per-leaf neighbor
## snapshots: -1 only at the world boundary, coarsest never below leaf.depth-1
## (the balance guarantee the mesher relies on), and consistent with probes.
func _assert_balanced() -> void:
	assert(
		_octree._leaf_by_grid_key.size() == _octree._leaves.size(),
		"Grid lookup size does not match the current leaf count."
	)

	for leaf: LodNode in _octree._leaves:
		assert(
			_octree._leaf_by_grid_key.get(_octree._leaf_grid_key(leaf)) == leaf,
			"Grid lookup points to the wrong leaf."
		)

		var snapshot := _octree.get_face_neighbor_depths(leaf)
		var probed := _octree._probe_face_neighbor_depths(leaf.bounds)
		assert(snapshot.size() == 6, "Neighbor snapshot must have one entry per face.")

		for i in 6:
			var direction: Vector3i = LodOctree.FACE_DIRECTIONS[i]
			var deepest := -1
			for neighbor: LodNode in _octree._leaves_beyond_face(leaf.bounds, direction):
				if neighbor == leaf:
					continue  # Exclude floating-point self-hits on negative faces.
				deepest = maxi(deepest, neighbor.depth)

			assert(
				snapshot[i] == probed[i],
				"Cached depth mismatch on face %d: cached=%d probed=%d bounds=%s" % [
					i, snapshot[i], probed[i], str(leaf.bounds),
				]
			)
			assert(
				deepest <= leaf.depth + 1,
				"Leaf at depth %d borders a face neighbor at depth %d." % [
					leaf.depth, deepest,
				]
			)
			assert(
				(deepest == -1) == (snapshot[i] == -1),
				"Snapshot disagrees with probes about the world boundary."
			)
			assert(
				snapshot[i] == -1 or snapshot[i] >= leaf.depth - 1,
				"Snapshot found a neighbor more than one level coarser."
			)
			assert(
				snapshot[i] <= deepest,
				"Coarsest snapshot depth exceeds the finest probed depth."
			)

	print(
		("BALANCE leaves=%d face_neighbors_within_one_level=ok "
		+ "neighbor_snapshots=ok grid_lookup=exact") % _octree._leaves.size()
	)


func _validate_indexed_arrays(arrays: Array, require_vertices: bool = true, normal_epsilon: float = 0.5) -> void:
	if arrays.is_empty():
		assert(not require_vertices, "Empty surfaces should not be uploaded.")
		return

	assert(arrays.size() == Mesh.ARRAY_MAX, "Mesh arrays have the wrong size.")
	var vertices := arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array
	var indices := arrays[Mesh.ARRAY_INDEX] as PackedInt32Array

	assert(not require_vertices or not vertices.is_empty(),
		"Empty surfaces should not be uploaded.")
	assert(vertices.is_empty() == indices.is_empty(),
		"Vertices and indices must be empty together.")
	assert(indices.size() % 3 == 0, "Indices do not form complete triangles.")
	assert(arrays[Mesh.ARRAY_NORMAL] != null,
		"Normals are missing from the worker result.")
	assert(arrays[Mesh.ARRAY_TEX_UV] != null,
		"UVs are missing from the worker result.")

	var normals := arrays[Mesh.ARRAY_NORMAL] as PackedVector3Array
	assert(normals.size() == vertices.size(), "Normals and vertices differ in length.")
	for i in normals.size():
		assert(absf(normals[i].length() - 1.0) < 1e-3, "Normal is not unit length.")

	# UVs must equal normalized world-space XZ recomputed independently
	# from the configured world origin and X/Z extents.
	var uvs := arrays[Mesh.ARRAY_TEX_UV] as PackedVector2Array
	assert(uvs.size() == vertices.size(), "UVs and vertices differ in length.")
	var settings := _octree.world
	for i in uvs.size():
		var expected := Vector2(
			(vertices[i].x - settings.world_origin.x) / settings.world_size.x,
			(vertices[i].z - settings.world_origin.z) / settings.world_size.z
		)
		assert(uvs[i].distance_to(expected) < 1e-4,
			"UV does not match normalized world-space XZ.")
		assert(uvs[i].x >= 0.0 and uvs[i].x <= 1.0 and uvs[i].y >= 0.0 and uvs[i].y <= 1.0,
			"UV lies outside [0, 1].")

	# Orientation: normals must agree with the outward SDF gradient at the
	# same smoothing scale they were generated with. Coarse leaves intentionally
	# smooth over cave noise that a fine epsilon would resolve differently.
	# Sampling every Nth vertex keeps this check cheap on large surfaces.
	var stride := maxi(1, vertices.size() / 64)
	for i in range(0, vertices.size(), stride):
		var gradient := LeafMesher._gradient_normal(vertices[i], normal_epsilon)
		assert(normals[i].dot(gradient) > 0.0, "Normal points against the SDF gradient.")

	var used_vertices := PackedByteArray()
	used_vertices.resize(vertices.size())
	for index in indices:
		assert(index >= 0 and index < vertices.size(), "Mesh index is out of range.")
		used_vertices[index] = 1

	for used in used_vertices:
		assert(used == 1, "Generated vertex is not referenced by any triangle.")


func _benchmark_octree_updates() -> void:
	var durations: Array[float] = []
	var position := Vector3(0.0, 30.0, 0.0)
	for step in 200:
		position.x += 1.0
		var start := Time.get_ticks_usec()
		_octree._on_camera_tracker_moved(position)
		durations.append(float(Time.get_ticks_usec() - start) / 1000.0)
	durations.sort()
	var total := 0.0
	for duration in durations:
		total += duration
	print("OCTREE_200_STEPS mean_ms=%.3f p95_ms=%.3f max_ms=%.3f final_leaves=%d" % [
		total / durations.size(), durations[int(durations.size() * 0.95)], durations[-1],
		_octree._leaves.size(),
	])
