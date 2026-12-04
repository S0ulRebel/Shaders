@tool
class_name LeafMesher
extends RefCounted
## Runs marching cubes for one octree leaf and returns ArrayMesh-compatible arrays.
## Safe to run on a worker thread: it touches no nodes and creates no GPU resources.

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
## [param neighbor_depths] holds the coarsest face-neighbor depth per
## LodOctree.FACE_DIRECTIONS face (-1 at the world boundary). Reserved for
## Transvoxel transition cells in sub-stage 3; intentionally unused here.
static func build(bounds: AABB, cells: int, normal_method: int = NormalCalculationMethod.GRADIENT, world_size: float = 4096.0, neighbor_depths: PackedInt32Array = PackedInt32Array()) -> Array:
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

	if normal_method == NormalCalculationMethod.AREA_WEIGHTED:
		_accumulate_area_weighted_normals(vertices, indices, normals)

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	return arrays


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
