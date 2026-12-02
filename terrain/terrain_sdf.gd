@tool
class_name TerrainSdf
extends RefCounted
## The terrain shape as a signed distance function (SDF).
## Below the surface the value is negative (rock), above it positive (air),
## and exactly on the surface it is zero.

## Height of the flat test plane in metres.
## Not 0, so the surface never lies exactly on a grid point.
const PLANE_HEIGHT := 0.3


## Returns how far [param point] is from the terrain surface, with a sign.
static func sample(point: Vector3) -> float:
	return point.y - PLANE_HEIGHT
