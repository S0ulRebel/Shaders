@tool
class_name TerrainSdf
extends RefCounted
## The terrain shape as a signed distance function (SDF).
## Below the surface the value is negative (rock), above it positive (air),
## and exactly on the surface it is zero.

## Test terrain: rolling hills plus 3D noise for caves and overhangs.
## Dividing by SLOPE_BOUND keeps the value a conservative distance in metres,
## so LeafMesher._is_too_far_from_surface() stays correct (no skipped surface).
const BASE_HEIGHT := 40.0
const HEIGHT_AMPLITUDE := 60.0
const CAVE_AMPLITUDE := 25.0
const SLOPE_BOUND := 12.0  # Must exceed the raw field's worst gradient; validated by the benchmark.

static var _hills: FastNoiseLite
static var _caves: FastNoiseLite


static func _make_noise(noise_seed: int) -> FastNoiseLite:
	var noise := FastNoiseLite.new()
	noise.seed = noise_seed
	noise.frequency = 0.02  # ~50 m features
	return noise


## Returns how far [param point] is from the terrain surface, with a sign.
static func sample(point: Vector3) -> float:
	# Lazy init is thread-safe enough here: worst case two workers build
	# identical noise objects and one wins.
	if _hills == null:
		_hills = _make_noise(1234)
		_caves = _make_noise(5678)
	var raw := point.y - BASE_HEIGHT \
		- HEIGHT_AMPLITUDE * _hills.get_noise_2d(point.x, point.z) \
		+ CAVE_AMPLITUDE * _caves.get_noise_3dv(point)
	return raw / SLOPE_BOUND
