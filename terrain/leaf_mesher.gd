@tool
class_name LeafMesher
extends RefCounted
## Runs marching cubes for one octree leaf and returns ArrayMesh-compatible arrays.
## Safe to run on a worker thread: it touches no nodes and creates no GPU resources.

const TransvoxelTables = preload("res://terrain/transvoxel_tables.gd")

## How vertex normals are produced for newly meshed leaves.
enum NormalCalculationMethod {
	GRADIENT,      ## Central-difference SDF gradient per vertex (smooth, default).
	AREA_WEIGHTED, ## Area-weighted average of adjacent face normals.
}

## Returns indexed triangle positions of the surface inside [param bounds].
## Vertices on the same grid edge are deduplicated within this leaf.
## An empty Array means no surface. Three consecutive indices form one triangle.
## [param cells] is the number of cells along each edge of the leaf. Every leaf gets
## the same count, so big leaves get big triangles and small leaves get small ones.
## [param coarse_faces] is a 6-bit mask: bit i is set when the face in
## LodOctree.FACE_DIRECTIONS[i] borders a coarser leaf. This leaf owns the
## Transvoxel transition cells for that face.
static func build(bounds: AABB, cells: int, normal_method: int = NormalCalculationMethod.GRADIENT, world_size: float = 4096.0, coarse_faces: int = 0) -> Array:
	if _is_too_far_from_surface(bounds):
		return []

	var values := _sample_grid(bounds, cells)
	var sample_count := values.size()
	var cell_size := bounds.size.x / cells
	var points := cells + 1
	var layer_stride := points * points
	var corner_sample_offsets := PackedInt32Array([
		0,
		1,
		1 + layer_stride,
		layer_stride,
		points,
		points + 1,
		points + 1 + layer_stride,
		points + layer_stride,
	])

	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()

	# UVs are normalized world-space XZ: the whole world spans [0, 1]^2.
	# World-derived UVs are continuous across leaves and LOD levels, and stay
	# fixed when a leaf remeshes at another depth. Materials tile via uv1_scale.
	var half_world := world_size * 0.5

	# A grid edge is identified by its two flattened sample endpoints.
	# Sorting the endpoints gives every cell sharing that edge the same key.
	var edge_vertices: Dictionary[int, int] = {}

	# Avoid repeated dictionary lookups when a cell reuses an edge in its triangles.
	var cell_edge_vertices := PackedInt32Array()
	cell_edge_vertices.resize(12)

	var corner_points: Array[Vector3] = []
	corner_points.resize(8)
	var corner_grid_points: Array[Vector3i] = []
	corner_grid_points.resize(8)
	var corner_values := PackedFloat32Array()
	corner_values.resize(8)

	for z in cells:
		for y in cells:
			for x in cells:
				# Classify corners using flat-array offsets first. Empty/full cells need no
				# Vector3 construction or edge lookup.
				var case_index := 0
				var sample_index := x + y * points + z * layer_stride
				for corner in 8:
					if values[sample_index + corner_sample_offsets[corner]] < 0.0:
						case_index |= 1 << corner
				if case_index == 0 or case_index == 255:
					continue

				# Only crossing cells need corner positions and interpolation values.
				var cell_origin := Vector3i(x, y, z)
				for corner in 8:
					var grid_point: Vector3i = (
						cell_origin + MarchingCubesTables.CORNERS[corner]
					)
					corner_grid_points[corner] = grid_point
					corner_points[corner] = bounds.position + Vector3(grid_point) * cell_size
					corner_values[corner] = values[
						sample_index + corner_sample_offsets[corner]
					]

				cell_edge_vertices.fill(-1)

				# The table row says which edges get a triangle corner. -1 ends the row.
				var edges: Array = MarchingCubesTables.TRI_TABLE[case_index]
				var i := 0
				while edges[i] != -1:
					var edge_number: int = edges[i]
					var vertex_index := cell_edge_vertices[edge_number]

					if vertex_index == -1:
						var edge: Array = MarchingCubesTables.EDGES[edge_number]
						var corner_a: int = edge[0]
						var corner_b: int = edge[1]

						var endpoint_a := _index(corner_grid_points[corner_a], cells)
						var endpoint_b := _index(corner_grid_points[corner_b], cells)
						var edge_key := (
							mini(endpoint_a, endpoint_b) * sample_count
							+ maxi(endpoint_a, endpoint_b)
						)

						vertex_index = edge_vertices.get(edge_key, -1)
						if vertex_index == -1:
							vertex_index = vertices.size()
							edge_vertices[edge_key] = vertex_index
							var point := _point_on_edge(
								corner_points[corner_a], corner_points[corner_b],
								corner_values[corner_a], corner_values[corner_b]
							)
							vertices.append(point)
							uvs.append(Vector2(point.x + half_world, point.z + half_world) / world_size)
							if normal_method == NormalCalculationMethod.GRADIENT:
								normals.append(_gradient_normal(point, cell_size * 0.5))
							else:
								normals.append(Vector3.ZERO)  # Accumulated after all triangles.

						cell_edge_vertices[edge_number] = vertex_index

					indices.append(vertex_index)
					i += 1

	for face in 6:
		if coarse_faces & (1 << face):
			_mesh_transition_face(face, bounds, cells, values, cell_size, sample_count,
				vertices, normals, uvs, indices, edge_vertices,
				normal_method, half_world, world_size)

	if normal_method == NormalCalculationMethod.AREA_WEIGHTED:
		_accumulate_area_weighted_normals(vertices, indices, normals)

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	return arrays


## Adds zero-width Transvoxel transition cells on one face. All samples are
## existing leaf grid points; sharing edge keys welds them to the regular mesh
## and to transition cells on adjacent faces.
static func _mesh_transition_face(
	face: int, bounds: AABB, cells: int, values: PackedFloat32Array,
	cell_size: float, sample_count: int,
	vertices: PackedVector3Array, normals: PackedVector3Array,
	uvs: PackedVector2Array, indices: PackedInt32Array,
	edge_vertices: Dictionary[int, int],
	normal_method: int, half_world: float, world_size: float
) -> void:
	const CORNER_ALIASES := [0, 2, 6, 8]  # Samples 9/10/11/12 alias 0/2/6/8.
	var sample_grid: Array[Vector3i] = []
	sample_grid.resize(13)
	var samples := PackedFloat32Array()
	samples.resize(13)
	for fy in range(0, cells, 2):
		for fx in range(0, cells, 2):
			for i in 9:
				sample_grid[i] = _transition_grid_point(
					face, fx + i % 3, fy + i / 3, cells)
				samples[i] = values[_index(sample_grid[i], cells)]
			for alias in 4:
				sample_grid[9 + alias] = sample_grid[CORNER_ALIASES[alias]]
				samples[9 + alias] = samples[CORNER_ALIASES[alias]]
			var case_code := 0
			for bit in 9:
				if samples[TransvoxelTables.CASE_BIT_SAMPLES[bit]] < 0.0:
					case_code |= 1 << bit
			if case_code == 0 or case_code == 511:
				continue
			var class_value := TransvoxelTables.CELL_CLASS[case_code]
			var flip := (class_value & 0x80) != 0
			var class_index := class_value & 0x7F
			var counts := TransvoxelTables.CELL_COUNTS[class_index]
			var vertex_count := counts >> 4
			var triangle_count := counts & 0xF
			var cell_vertices := PackedInt32Array()
			cell_vertices.resize(12)
			cell_vertices.fill(-1)
			for v in vertex_count:
				var edge_code := TransvoxelTables.VERTEX_DATA[case_code * 12 + v]
				var a := (edge_code >> 4) & 0xF
				var b := edge_code & 0xF
				var value_a := samples[a]
				var value_b := samples[b]
				if (value_a < 0.0) == (value_b < 0.0):
					continue  # No crossing (also guards zero division).
				var endpoint_a := _index(sample_grid[a], cells)
				var endpoint_b := _index(sample_grid[b], cells)
				var edge_key := mini(endpoint_a, endpoint_b) * sample_count + maxi(endpoint_a, endpoint_b)
				var vertex_index: int = edge_vertices.get(edge_key, -1)
				if vertex_index == -1:
					vertex_index = vertices.size()
					edge_vertices[edge_key] = vertex_index
					var point := _point_on_edge(
						bounds.position + Vector3(sample_grid[a]) * cell_size,
						bounds.position + Vector3(sample_grid[b]) * cell_size,
						value_a, value_b)
					vertices.append(point)
					uvs.append(Vector2(point.x + half_world, point.z + half_world) / world_size)
					if normal_method == NormalCalculationMethod.GRADIENT:
						normals.append(_gradient_normal(point, cell_size * 0.5))
					else:
						normals.append(Vector3.ZERO)
				cell_vertices[v] = vertex_index
			for t in triangle_count:
				var base := class_index * 36 + t * 3
				var ia := TransvoxelTables.CELL_INDICES[base]
				var ib := TransvoxelTables.CELL_INDICES[base + 1]
				var ic := TransvoxelTables.CELL_INDICES[base + 2]
				# Godot's front-face convention is opposite the table's base order.
				if not flip:
					var swap := ib
					ib = ic
					ic = swap
				indices.append(cell_vertices[ia])
				indices.append(cell_vertices[ib])
				indices.append(cell_vertices[ic])


## Converts face-space XY to the leaf's sample grid. Face indices follow
## LodOctree.FACE_DIRECTIONS: +X, -X, +Y, -Y, +Z, -Z.
## The mappings preserve the reference implementation's winding convention.
static func _transition_grid_point(face: int, x: int, y: int, cells: int) -> Vector3i:
	match face:
		0:  # +X
			return Vector3i(cells, y, x)
		1:  # -X
			return Vector3i(0, x, y)
		2:  # +Y
			return Vector3i(x, cells, y)
		3:  # -Y
			return Vector3i(y, 0, x)
		4:  # +Z
			return Vector3i(y, x, cells)
		5:  # -Z
			return Vector3i(x, y, 0)
	return Vector3i.ZERO  # Unreachable: face is always in 0...5.


## Outward surface normal from the SDF gradient at [param point].
## The SDF is negative in rock and positive in air, so the gradient points
## out of the surface. Central differences with half-cell spacing.
static func _gradient_normal(point: Vector3, h: float) -> Vector3:
	var gradient := Vector3(
		TerrainSdf.sample(point + Vector3(h, 0, 0)) - TerrainSdf.sample(point - Vector3(h, 0, 0)),
		TerrainSdf.sample(point + Vector3(0, h, 0)) - TerrainSdf.sample(point - Vector3(0, h, 0)),
		TerrainSdf.sample(point + Vector3(0, 0, h)) - TerrainSdf.sample(point - Vector3(0, 0, h))
	)
	if gradient.length_squared() < 1e-12:
		return Vector3.UP  # Degenerate flat spot; arbitrary but unit length.
	return gradient.normalized()


## Sums unnormalized face cross products into each vertex (the cross product's
## length is twice the face area, giving area weighting for free), then normalizes.
static func _accumulate_area_weighted_normals(
	vertices: PackedVector3Array, indices: PackedInt32Array, normals: PackedVector3Array
) -> void:
	for i in range(0, indices.size(), 3):
		var a := indices[i]
		var b := indices[i + 1]
		var c := indices[i + 2]
		var face := (vertices[b] - vertices[a]).cross(vertices[c] - vertices[a])
		normals[a] += face
		normals[b] += face
		normals[c] += face
	for i in normals.size():
		var n := normals[i]
		normals[i] = n.normalized() if n.length_squared() > 1e-12 else Vector3.UP


## True when the surface cannot pass through the cube, so the cube can be skipped.
## First the whole-cube centre test; if that fails, a 4x4x4 sub-cube test. Every
## sub-cube must be provably all-air or all-rock with one shared sign: the SDF is a
## conservative distance, so |value| beyond a sub-cube's half-diagonal proves its
## sign everywhere inside. Mixed or uncertain sub-cubes mean the leaf gets meshed.
static func _is_too_far_from_surface(bounds: AABB) -> bool:
	var half_diagonal := bounds.size.length() * 0.5
	if absf(TerrainSdf.sample(bounds.get_center())) > half_diagonal:
		return true

	const SUB_CELLS := 4
	var sub_size := bounds.size.x / SUB_CELLS
	var sub_half_diagonal := sub_size * sqrt(3.0) * 0.5
	var leaf_sign := 0
	for z in SUB_CELLS:
		for y in SUB_CELLS:
			for x in SUB_CELLS:
				var center := bounds.position + (Vector3(x, y, z) + Vector3.ONE * 0.5) * sub_size
				var value := TerrainSdf.sample(center)
				if absf(value) <= sub_half_diagonal:
					return false  # This sub-cube may contain the surface.
				var sign := 1 if value > 0.0 else -1
				if leaf_sign == 0:
					leaf_sign = sign
				elif sign != leaf_sign:
					return false  # Both signs are present: the surface crosses the leaf.
	return true


## Asks the SDF at every grid point of the leaf: ([param cells] + 1) points along each edge.
static func _sample_grid(bounds: AABB, cells: int) -> PackedFloat32Array:
	var points := cells + 1
	var cell_size := bounds.size.x / cells
	var values := PackedFloat32Array()
	values.resize(points * points * points)
	for z in points:
		for y in points:
			for x in points:
				var point := bounds.position + Vector3(x, y, z) * cell_size
				values[_index(Vector3i(x, y, z), cells)] = TerrainSdf.sample(point)
	return values


## Position of a grid point in the flat values array of a leaf with [param cells] cells per edge.
static func _index(grid_point: Vector3i, cells: int) -> int:
	var points := cells + 1
	return grid_point.x + grid_point.y * points + grid_point.z * points * points


## Where the surface crosses the edge from [param a] to [param b].
## [param value_a] and [param value_b] are the SDF values at the two ends:
## one is negative, the other is not.
static func _point_on_edge(a: Vector3, b: Vector3, value_a: float, value_b: float) -> Vector3:
	var t := value_a / (value_a - value_b)
	return a + (b - a) * t
