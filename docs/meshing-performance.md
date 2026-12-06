# Meshing and LOD Performance Review

Date: 2026-12-02

## Verdict

The current octree, level-of-detail selection, and marching-cubes pipeline form a good prototype foundation, but they are not yet production-ready for a full game.

The placeholder plane meshes successfully on worker threads and keeps up with sustained fast camera movement. The primary concern is main-thread LOD and mesh-management work. Cross-LOD seams, whole-chunk repacking, and unindexed mesh output also need attention before complex terrain is introduced.

The overall approach is appropriate for terrain that needs caves, overhangs, or other truly three-dimensional features. If the final terrain is only a heightfield, a quadtree with conventional heightmap meshes would be substantially cheaper than a full octree and marching cubes.

## Scope and limitations

The benchmark exercised the existing project using its flat placeholder SDF. It measured:

- Octree updates as the camera moved.
- Background leaf meshing and completion latency.
- Main-thread mesh-builder work.
- Triangle, vertex, chunk, and leaf counts.
- The cost of changing the marching-cubes grid resolution.
- A sustained camera flight with one LOD update per metre.

The tests were headless. They did **not** measure rendering/GPU time, physics, collision generation, AI, gameplay, or a complex production SDF. The results therefore describe the meshing system alone, not whole-game frame rate.

## Test environment

- Engine: Godot 4.7.2 stable
- Processor: AMD Ryzen 7 5800X3D, 8 cores / 16 logical processors
- World size: 4,096 m per edge
- Maximum octree depth: 8
- Smallest leaf size: 16 m
- LOD split factor: `k = 1.5`
- Cells per leaf edge: 16
- Finest nominal sample spacing: 1 m
- Leaves per worker job: 32
- Maximum active jobs: 4

Benchmark script: `_dev_tools/meshing_benchmark.gd`

## Camera-position results

Five camera positions were tested, including the current scene camera and several large position changes.

| Measurement | Observed range |
| --- | ---: |
| Octree leaves | 1,394–2,346 |
| Surface-candidate leaves | 323–596 |
| Terrain triangles | 91,136–155,648 |
| Render chunks | 40–64 |
| Position-only vertex data | 3.1–5.3 MiB |
| Time for cold/large LOD changes to settle | 0.42–0.67 s |
| Single octree update during these changes | 6.21–10.38 ms |
| Largest individual mesh-builder call | Up to 2.81 ms |

The vertex-data figure includes only positions in the final combined meshes. It is not total memory usage: per-leaf caches, temporary arrays, engine overhead, future normals/UVs, and GPU copies add further memory.

The sub-second completion time is asynchronous and is reasonable for loading or occasional large transitions. It can still cause visible LOD catch-up after teleports or other large camera jumps.

## Octree update cost

A separate 200-step test moved the camera in 1 m increments without waiting for meshing between updates.

| Metric | Result |
| --- | ---: |
| Mean update time | 3.27 ms |
| 95th percentile | 3.65 ms |
| Worst observed update | 10.69 ms |
| Final leaf count | 2,430 |

This is a significant recurring main-thread cost. The current octree traverses and collects the tree, then emits `leaves_changed`, whenever the camera tracker reports movement—even if no node actually split or merged.

Relevant files:

- `camera/camera_tracker.gd`
- `lod/lod_octree.gd`
- `lod/lod_node.gd`

## Sustained-movement result

A simulated flight moved the camera for 600 steps at 60 m/s, with a 60 Hz update cadence and one LOD update per metre.

| Metric | Result |
| --- | ---: |
| Mean main-thread LOD and mesh-management time | 5.70 ms |
| 95th percentile | 8.62 ms |
| Worst observed | 11.43 ms |
| Maximum active jobs | 2 |
| Maximum unfinished backlog | 64 leaves |
| Backlog remaining after movement | None |

At 60 FPS, the total frame budget is approximately 16.67 ms. The measured system consumed about 34% of that budget on average and 52% at the 95th percentile, before any rendering or gameplay work.

This is workable for a 60 FPS prototype on the benchmark machine. It does not leave comfortable headroom for a demanding production game, and the 95th percentile already exceeds the 8.33 ms total frame budget of a 120 FPS target.

## Marching-cubes resolution scaling

A 16 m cube known to intersect the placeholder plane was meshed three times at each resolution. Times below are the averages.

| Cells per edge | Average meshing time | Output triangles |
| --- | ---: | ---: |
| 8 | 0.79 ms | 128 |
| 16 | 4.32 ms | 512 |
| 24 | 13.28 ms | 1,152 |
| 32 | 29.32 ms | 2,048 |

Increasing resolution raises sampling and cell-traversal work rapidly. The current value of 16 is a sensible prototype default. Moving to 32 should be deferred until the real terrain demonstrates a need for it, and it may require moving hot meshing code to a faster native implementation.

At 16 cells per edge, a leaf that passes the early rejection test samples a grid of 17³ = 4,913 points and examines up to 4,096 cells. Real noise, biome, erosion, or material calculations will make each sample more expensive than the placeholder plane.

## What is already working well

- Octree nodes persist between camera updates, allowing unchanged leaf meshes to remain cached.
- Split/merge hysteresis reduces repeated changes near LOD boundaries.
- Only leaves without a cached result are scheduled for meshing.
- Marching cubes runs on worker threads and does not create GPU resources there.
- Obsolete job generations are discarded after settings changes.
- The worker pipeline kept up with the placeholder SDF during sustained fast movement.

Relevant files:

- `lod/lod_node.gd`
- `terrain/terrain_mesh_builder.gd`
- `terrain/leaf_mesh_job.gd`
- `terrain/leaf_mesher.gd`

## Production risks and recommendations

### 1. Reduce unnecessary LOD update work

Current priority: highest

The camera tracker emits after every 1 m of movement, and the octree emits a leaf update even when its topology is unchanged.

Recommended changes:

- Make node updates report whether a split or merge actually occurred.
- Emit `leaves_changed` only when the leaf set changes.
- Avoid rebuilding the leaf array and rechecking every cached leaf for unchanged topology.
- Test a larger camera movement threshold or staggered LOD updates.
- Keep the existing hysteresis.

### 2. Handle seams between different LOD levels

Current priority: required before real terrain

Adjacent leaves use different world-space grid spacing when their depths differ. Their shared boundary can therefore produce different intersection points, T-junctions, and cracks. The flat placeholder plane hides this problem because all crossings have the same height.

Possible approaches include transition cells, dedicated stitching meshes, or skirts. Skirts may be a useful short-term solution, but transition/stitching geometry is the more robust long-term option.

### 3. Avoid repacking whole render chunks for each changed leaf

Current priority: high for complex terrain

Render chunks are fixed at depth 3, making them 512 m across in the current 4,096 m world. When one leaf changes, the builder concatenates all cached leaf vertices in that render chunk and creates a replacement `ArrayMesh`.

This was inexpensive for the plane, but copying and upload costs will increase with denser and more varied terrain. Consider smaller render chunks, incremental surface updates, or retaining one render surface per leaf until profiling demonstrates a draw-call problem.

Relevant file: `terrain/terrain_mesh_builder.gd`

### 4. Generate indexed meshes and required vertex attributes

Current priority: high before final rendering

The current output is an unindexed triangle list containing positions only. It has no indices, normals, or UVs. Shared marching-cubes edge vertices should be indexed within each leaf to reduce memory and vertex-processing cost.

Normals and UVs should be prepared as part of the worker result where practical, rather than added through expensive main-thread post-processing.

Relevant files:

- `terrain/leaf_mesher.gd`
- `terrain/terrain_mesh_builder.gd`

### 5. Preserve the empty-leaf rejection guarantee

Current priority: required when replacing the SDF

The early rejection test compares the absolute SDF value at a cube's centre with the cube's half-diagonal. For a true signed Euclidean distance field, a centre distance greater than that radius guarantees that no surface point can lie inside the cube, so rejecting the cube is safe.

A height difference, arbitrary noise value, or poorly normalized field does not necessarily provide that guarantee and can cause visible terrain to be skipped. The production SDF must either maintain a suitable distance/Lipschitz bound or use a conservative interval/min-max rejection method.

Relevant file: `terrain/leaf_mesher.gd`

## Recommended order of work

1. Suppress unchanged-topology LOD notifications and reduce unnecessary tree/leaf processing.
2. Add a cross-LOD seam strategy.
3. Add indexed vertices, normals, and UVs to worker-generated mesh results.
4. Replace whole-chunk repacking if profiling with real terrain shows significant main-thread cost.
5. Integrate the real SDF and rerun this benchmark with representative terrain.
6. Test whole-game frame time on the minimum target hardware, including rendering and collision.

## Reproducing the benchmark

From the project directory on the benchmark machine:

```sh
"D:/Godot/Godot_v4.7.2-stable_win64_console.exe" --headless --path . --script res://_dev_tools/meshing_benchmark.gd
```

The benchmark drives the scene without modifying the production mesher. Results will vary with hardware, engine build, camera position, SDF complexity, and mesh resolution.

---

# Update: 2026-12-03 — noise-terrain stress test and performance fixes

The original review above describes the flat-plane prototype. Since then the
pipeline was stress-tested with realistic geometry and optimized. All results
below are from the same benchmark script on the same machine, so ratios matter
more than absolute milliseconds.

## Changes made

- **No-op LOD gating** (commit `9c0e80e`): `LodNode.update` reports real
  split/merge changes; `leaves_changed` fires only when topology changes.
- **Noise test terrain**: `TerrainSdf.sample` now returns rolling hills plus
  3D cave/overhang noise, divided by a validated slope bound
  (`SLOPE_BOUND = 12`) so empty-leaf rejection remains conservative.
- **Sub-cube rejection**: `LeafMesher._is_too_far_from_surface` adds a 4×4×4
  sub-cube test. The global slope bound alone made almost every leaf a surface
  candidate; sub-cubes restored most rejection power.
- **Per-leaf surfaces**: `TerrainMeshBuilder` keeps one persistent `ArrayMesh`
  per render chunk with one surface per leaf. Changed leaves swap only their
  own surface; whole-chunk repacking is gone.
- **256 m render chunks** (`RENDER_CHUNK_DEPTH = 4`): a 512 m chunk approached
  Godot's 256-surfaces-per-mesh limit (`MAX_MESH_SURFACES`), which silently
  dropped new surfaces and left permanent holes. Smaller chunks plus a
  consistency guard fixed this.

## Validation

- Measured SDF gradient: 0.787 (must stay ≤ 1.0 for the distance guarantee).
- Brute-force rejection audit: 1,194 of 2,000 random cubes rejected, **zero**
  wrongly rejected.
- Triangle counts are identical before and after every optimization.

## Results with noise terrain (sustained 60 m/s flight)

| Metric | Plane, original code | Noise, before fixes | Noise, all fixes |
| --- | ---: | ---: | ---: |
| Main-thread mean | ~7 ms | 29.3 ms | **6.4 ms** |
| Main-thread p95 | ~14 ms | 86.3 ms | **11.4 ms** |
| Worst frame | ~32 ms | 144.4 ms | **15.5 ms** |
| Backlog drain after flight | none | 16.7 s | **0.04 s** |
| Teleport settle | 0.4–0.7 s | 5–25 s | **2.6–4.0 s** |

World totals with noise terrain: ~343k–588k triangles, 100–197 active chunks,
12–20 MiB position-only vertex data.

**60 FPS is plausible with dense terrain without a native mesher**: the mean
leaves ~10 ms of frame budget for rendering and gameplay. Rendering/GPU cost
is still unmeasured (the benchmark is headless).

## Deferred-swap implementation

The builder keeps outgoing non-empty surfaces visible until every current leaf
covering their bounds has finished meshing. Unfinished-work counters are tracked
per render chunk, so retirement checks run only for spatially affected stale
surfaces rather than scanning the whole deferred set after every update.

When a stale leaf becomes ready, a localized octree traversal collects its exact
replacement coverage. Replacement uploads and stale-surface removals are queued
together, with removals processed before additions inside each render chunk.
Empty replacement leaves count as completed coverage.

The benchmark asserts that readiness counters, deferred results, and stale
surfaces all drain after settling. It also records peak stale-surface and
deferred-result counts so their memory and bookkeeping costs can be evaluated.
Dirty operations are grouped by render chunk before upload, avoiding a
dirty-leaves × dirty-chunks scan during large swaps.

All settlement assertions passed, no surface-limit errors occurred, and final
triangle counts matched the baseline at every tested camera position. Two short
paired continuous-flight comparisons produced these ranges:

| Main-thread metric | Baseline | Deferred swaps |
| --- | ---: | ---: |
| Mean | 6.68–7.00 ms | 8.04–8.11 ms |
| p95 | 12.41–13.35 ms | 14.40–17.53 ms |

The deferred runs held at most 249–343 stale surfaces and 430–562 finished
results awaiting swaps. Machine load caused substantial timing variation during
longer runs, so these figures are engineering checks, not rigorous benchmarks.
The headless test does not measure rendering or isolate specific visual artifacts.
A subsequent manual run in Godot was reported as satisfactory.

## Array transport isolated result

The mesher, worker jobs, deferred-result cache, and builder now transport
`ArrayMesh`-compatible arrays. At this stage the arrays still contain only the
original unindexed positions: normals, UVs, and indices are absent. The marching
cubes traversal and interpolation code are unchanged.

The cell-scaling benchmark previously used a hard-coded cube that contained no
surface with the current noise terrain. It now selects an actually rendered
depth-8 leaf. That leaf produces no triangles at 8 cells per edge because the
coarser sampling finds no crossing; higher resolutions produce real geometry.

At all six measured camera positions, triangle counts and position-only payload
totals matched the baseline exactly. All settlement assertions and vertex-only
format checks passed in the final run. The payload metric does not include the
small array containers or total process/GPU memory.

| Metric | Baseline | Transport, first passing run | Transport, later run |
| --- | ---: | ---: | ---: |
| Continuous-flight main-thread mean | 33.53 ms | 40.88 ms | 10.75 ms |
| Continuous-flight main-thread p95 | 61.16 ms | 77.80 ms | 20.00 ms |
| Backlog drain after flight | 11.77 s | 13.12 s | 2.13 s |
| Cell scaling, 8 cells, mean | 3.41 ms | 2.95 ms | 3.19 ms |
| Cell scaling, 16 cells, mean | 23.67 ms | 26.10 ms | 24.30 ms |
| Cell scaling, 24 cells, mean | 81.60 ms | 90.48 ms | 76.83 ms |
| Cell scaling, 32 cells, mean | 176.92 ms | 192.14 ms | 178.49 ms |

The early runs coincided with a reported video call and showed substantial
timing variation. A later run after the call was dramatically faster and again
passed every validation, with identical geometry and position payload. There is
no matching later baseline, so these measurements still do not isolate a precise
array-transport cost. They are engineering checks, not proof of a regression or
improvement.

## Indexing isolated result

Marching-cubes intersections are now deduplicated within each leaf using the
flattened, sorted grid-edge endpoints as a canonical key. Triangles reference
these unique vertices through a `PackedInt32Array`. Separate leaves are not
welded together, and cross-LOD boundaries are unchanged.

Normals and UVs remain absent. The only mesh payload changes are the reduction
in duplicated positions and the addition of four-byte indices. The per-leaf
edge dictionary and per-cell edge cache are temporary meshing allocations and
are not retained in the deferred-result cache.

The benchmark validates complete triangles, index ranges, and that every
unique vertex is referenced. Its indexed-payload metric counts 12 bytes per
unique position plus 4 bytes per index, excluding array containers, engine
overhead, temporary meshing allocations, and GPU overhead.

Two complete runs passed every validation. All six camera positions retained
exactly the same triangle counts as the unindexed baseline. Unique-vertex counts
fell by approximately 81.5%, and position-plus-index payload fell by
approximately 48%. For example, the origin view changed from 1,763,196
unindexed positions and 20.178 MiB to 326,332 unique vertices, 6.726 MiB of
indices, and 10.461 MiB total indexed payload.

| Metric | Latest array transport | Indexed run 1 | Indexed run 2 |
| --- | ---: | ---: | ---: |
| Continuous-flight main-thread mean | 10.75 ms | 13.80 ms | 25.84 ms |
| Continuous-flight main-thread p95 | 20.00 ms | 25.60 ms | 48.53 ms |
| Backlog drain after flight | 2.13 s | 4.15 s | 10.16 s |
| Cell scaling, 8 cells, mean | 3.19 ms | 1.42 ms | 2.52 ms |
| Cell scaling, 16 cells, mean | 24.30 ms | 11.08 ms | 20.25 ms |
| Cell scaling, 24 cells, mean | 76.83 ms | 35.60 ms | 66.33 ms |
| Cell scaling, 32 cells, mean | 178.49 ms | 82.34 ms | 143.65 ms |

Direct meshing was faster in both runs, but machine-load variation was again
substantial. Flight main-thread and drain timings were higher in both pairs;
these variable runs do not isolate the cause. The reliable results are the
identical triangle counts, large vertex-count reduction, and lower mesh payload.
Rendering/GPU savings remain unmeasured and require visual and rendered testing.

## 128 m render-chunk overflow fix

A manual Godot run at camera `(381.24454, 73.11685, 834.54913)` exposed five
occurrences of the 256-surfaces-per-mesh error in chunk `(9, 8, 11)`. That camera
position was absent from the earlier fixed benchmark positions. Indexing did not
cause the overflow: it changes vertex storage, not leaf or surface counts.

`RENDER_CHUNK_DEPTH` is now 5, producing 128 m render chunks instead of 256 m.
The failing camera position was added to the benchmark. A 600-frame headless run
of the actual scene and the complete benchmark both finished without the surface
limit error. All settlement and indexed-mesh validations passed.

At the six pre-existing test positions, triangle counts, unique-vertex counts,
and indexed payload remained identical. The newly covered position produced
510,598 triangles from 283,818 unique vertices, with 9.091 MiB indexed payload.
Render-chunk counts increased by approximately 31–62% at the common positions;
for example, the origin changed from 190 to 259 chunks and the flight start from
197 to 265.

| Flight metric with 128 m chunks | Result |
| --- | ---: |
| Main-thread mean | 7.95 ms |
| Main-thread p95 | 15.11 ms |
| Main-thread worst frame | 29.31 ms |
| Backlog drain after flight | 0.107 s |

This was a strong run, but machine-load variation remains substantial and the
benchmark is headless. It does not isolate how much of the improvement came from
smaller chunks or measure rendering with the increased chunk-instance count.
Adding the new camera position also changed the leaf selected by the cell-scaling
test, so those direct-meshing figures are not compared with the earlier runs.

The existing capacity guard still skips a surface if a chunk reaches the limit.
No automatic overflow recovery was added; other camera positions and production
SDFs must still be tested for capacity.

## Remaining work, updated priorities

1. Cross-LOD seams (unchanged; required before real terrain; visual issue).
2. Worker-generated normals/UVs (attribute memory and generation cost).
3. Teleport settle of a few seconds still causes visible LOD catch-up.
4. Re-run the benchmark with the production SDF; measure rendered frame rate.
5. Consider a native mesher only if real terrain demands more headroom.

## Continuation notes for a new session — 2026-12-03

### Current implementation state

- Array transport is complete and was committed as `d3da4bc` (`Transport leaf
  meshes as array data`). `LeafMesher.build(bounds, cells)` returns an
  `ArrayMesh`-compatible `Array`; jobs carry `arrays_by_leaf`, and the builder's
  deferred cache stores `_pending_arrays`.
- Indexed meshing is implemented in `terrain/leaf_mesher.gd`. Shared grid-edge
  intersections are deduplicated per leaf with sorted flattened-endpoint keys,
  a temporary `Dictionary[int, int]`, and a 12-entry per-cell cache. Output
  contains `Mesh.ARRAY_VERTEX` and `Mesh.ARRAY_INDEX`; normals and UVs are still
  absent. Separate leaves are not welded.
- `RENDER_CHUNK_DEPTH = 5` in `terrain/terrain_mesh_builder.gd`, giving 128 m
  render chunks. The previously failing camera position is included in
  `_dev_tools/meshing_benchmark.gd`.
- Headless scene and benchmark checks pass, including indexed-array validation,
  deferred-swap settlement, and the reproduced surface-overflow position.
  Rendered/GPU performance and a subsequent manual visual check remain pending.

### Next isolated implementation stages

1. **Worker-generated normals only.** Do not add UVs in this stage. The discussed
   design is a `NormalCalculationMethod` enum with `GRADIENT` as the default and
   `AREA_WEIGHTED` as the alternative. The builder should expose the choice, and
   each worker job should receive an immutable snapshot. Changing the setting
   affects newly generated leaves, not already-cached meshes. This design was
   discussed, but exact normals code has not yet been approved or implemented.
2. **Worker-generated UVs only** after normals have been benchmarked and reviewed.
   The proposed starting mapping is normalized world-space XZ; triplanar mapping
   remains separate.
3. Benchmark and document each stage independently. Do not recombine the stages
   or assume that generation time, main-thread time, and rendering cost move in
   the same direction.

On resume, prepare the exact normals-only code for approval before editing. Do
not implement it automatically.

### Validation commands

From `C:\code\Shaders`, using the installed Godot console executable:

```bat
"C:\Godot\Godot_v4.7.2-stable_win64.exe\Godot_v4.7.2-stable_win64_console.exe" --headless --path "C:\code\Shaders" --quit-after 600
```

```bat
"C:\Godot\Godot_v4.7.2-stable_win64.exe\Godot_v4.7.2-stable_win64_console.exe" --headless --path "C:\code\Shaders" --script res://_dev_tools/meshing_benchmark.gd
```

Compare triangle counts, unique vertices, position/index/attribute payload,
settlement assertions, worker timings, and flight timings. Machine load caused
large timing variation during earlier runs, including a video call; repeat
measurements before attributing a performance change.

### Working-tree and approval precautions

- `level/world.tscn` contains the user's camera transform and is intentionally
  excluded from the indexing/chunk-fix commit. Preserve it; do not stage, revert,
  or overwrite it without permission.
- Show the exact files and code for approval before implementation. Commit and
  push only when the user explicitly asks, and keep unrelated working-tree
  changes out of commits.
- The 256-surface capacity guard still skips a surface when its limit is reached.
  The 128 m chunk change fixed the reproduced case, but automatic overflow
  recovery and broader capacity testing remain unresolved.

---

# Update: 2026-12-03 (later) — worker-generated normals

## Implementation

- `LeafMesher.NormalCalculationMethod` enum: `GRADIENT` (default) and
  `AREA_WEIGHTED`. `LeafMesher.build(bounds, cells, normal_method)` keeps a
  default argument, so older two-argument callers still work.
- `GRADIENT`: central-difference SDF gradient at each unique vertex, with
  epsilon = half the leaf's cell size (0.5 m at depth 8). Six SDF samples per
  unique vertex, computed on the worker thread. Degenerate zero gradients fall
  back to `Vector3.UP`.
- `AREA_WEIGHTED`: unnormalized face cross products accumulated per vertex
  (area weighting), normalized after all triangles; zero-length fallback
  `Vector3.UP`.
- `TerrainMeshBuilder.normal_calculation_method` is an exported setting with
  no rebuild side effects: only newly meshed leaves are affected, matching the
  planned design. Each `LeafMeshJob` receives the method as an immutable int
  snapshot at construction; workers never read the builder.
- No UVs in this stage. Marching-cubes traversal, interpolation, and indexing
  are unchanged. `Mesh.ARRAY_NORMAL` is now present in every worker result.

## Validation

- The benchmark now asserts normals exist, match vertex count, and are unit
  length, plus an orientation check: sampled normals must have a positive dot
  product with the SDF gradient at the **same epsilon** used for generation.
  The epsilon is derived per surface from its leaf's cell size. A fixed 0.5 m
  check epsilon was tried first and produced false failures on coarse leaves:
  a 16 m generation epsilon legitimately smooths over cave noise that a 0.5 m
  check resolves differently. Generation itself was correct (dot = 1.0 at
  matching epsilon).
- `AREA_WEIGHTED` was exercised separately at depths 3/5/8: all normals unit
  length; depth 8 had zero negative dots. A few negative dots at coarse depths
  are expected local disagreement between coarse triangle geometry and the
  smoothed field, not inverted winding (inverted winding would flip depth 8
  wholesale).
- Two complete benchmark runs passed every assertion with zero script errors.
  Triangle counts, unique vertices, and indexed payload are **identical** to
  the indexing baseline at every camera position (e.g. origin: 326,332 unique
  vertices, 6.726 MiB indices, 10.461 MiB indexed payload). The only payload
  change is +12 bytes per unique vertex for normals; origin total payload
  including normals is 14.195 MiB.

## Results (two runs, noise terrain, 128 m chunks)

| Metric | Indexed baseline (doc above) | Normals run 1 | Normals run 2 |
| --- | ---: | ---: | ---: |
| Continuous-flight main-thread mean | 7.95 ms (best run) | 7.54 ms | 7.35 ms |
| Continuous-flight main-thread p95 | 15.11 ms | 13.62 ms | 13.82 ms |
| Backlog drain after flight | 0.107 s | 1.91 s | 1.74 s |
| Cell scaling, 8 cells, mean | not compared (leaf changed) | 2.31 ms | 2.20 ms |
| Cell scaling, 16 cells, mean | not compared | 14.58 ms | 11.76 ms |
| Cell scaling, 24 cells, mean | not compared | 38.05 ms | 36.38 ms |
| Cell scaling, 32 cells, mean | not compared | 92.98 ms | 76.42 ms |

Main-thread flight timings are in the same range as the post-fix baseline;
normals generation happens on workers, and the per-surface upload grows only
by the normals array. Drain time varies strongly with machine load, as in
previous stages. Cell-scaling figures include gradient sampling and are not
compared with earlier runs because the selected leaf changed previously.
Rendering/GPU cost and a manual visual check with shaded materials remain
pending; the wireframe default material does not show normals.

## Next isolated stage

Worker-generated UVs only, starting with normalized world-space XZ mapping.
Do not recombine with the normals stage. Commit and push only on explicit
request; `level/world.tscn` (camera transform and the user's lighting edits)
stays out of commits.

---

# Update: 2026-12-03 (evening) — worker-generated UVs

## Implementation

- `LeafMesher.build` appends `Mesh.ARRAY_TEX_UV` for every unique vertex:
  `uv = (point.xz + world_size / 2) / world_size`. The whole world spans
  `[0, 1]^2`, centred on the origin. World-derived UVs are continuous across
  leaves and LOD levels and stay fixed when a leaf remeshes at another depth.
  Materials control tiling through `uv1_scale`.
- World size reaches workers as an immutable per-job float snapshot
  (`LeafMeshJob._world_size`, taken from `octree.world.size`); workers never
  touch the octree or the `WorldSettings` resource. The defaulted
  `world_size = 4096.0` parameter keeps two-argument callers working.
- No triplanar mapping, no UV2, no live `WorldSettings.size` change handling.
  Normals and geometry code are unchanged.

## Validation

- The benchmark asserts UVs exist, match vertex count, lie inside `[0, 1]`,
  and equal the mapping recomputed from every vertex position (formula-level
  validation, not self-consistency). Normal and geometry checks are unchanged.
- Two complete benchmark runs passed every assertion with zero script errors.
  Triangle counts, unique vertices, and position/normal/index payload are
  identical to the normals stage at every camera position. The only payload
  change is +8 bytes per unique vertex; origin total payload including UVs is
  16.685 MiB (326,332 unique vertices, 587,732 triangles).

## Results (two runs, noise terrain, 128 m chunks)

| Metric | Normals runs | UV run 1 | UV run 2 |
| --- | ---: | ---: | ---: |
| Continuous-flight main-thread mean | 7.35–7.54 ms | 5.86 ms | 5.70 ms |
| Continuous-flight main-thread p95 | 13.62–13.82 ms | 10.69 ms | 10.23 ms |
| Backlog drain after flight | 1.74–1.91 s | 1.41 s | 1.37 s |
| Cell scaling, 16 cells, mean | 11.76–14.58 ms | 14.89 ms | 11.25 ms |
| Cell scaling, 32 cells, mean | 76.42–92.98 ms | 77.50 ms | 66.41 ms |

UV generation is one `Vector2` per unique vertex, so its direct cost is
negligible; run-to-run machine-load variation still dominates the timings.
Rendering with a textured material and a manual visual check remain pending.

## Remaining work after this stage

1. Cross-LOD seams (required before real terrain; visual issue).
2. Teleport settle of a few seconds still causes visible LOD catch-up.
3. Triplanar mapping, as a separate stage if texturing requires it.
4. Re-run the benchmark with the production SDF; measure rendered frame rate.
5. Consider a native mesher only if real terrain demands more headroom.

---

# Update: 2026-12-04 — cross-LOD seams, sub-stage 1: 2:1 octree balance

Research selected Transvoxel transition cells as the seam strategy (skirts
hide cracks but fail in caves; separate stitch meshes add draw calls).
Transvoxel requires face-adjacent leaves to differ by at most one depth
level, which the distance-only octree did not guarantee.

## Implementation

- `LodNode.update` takes an optional `can_merge` veto Callable and appends
  split nodes to an optional `splits` out-array. Distance logic and merge
  hysteresis are unchanged.
- `LodOctree._can_merge` vetoes any merge that would leave a face-neighbor
  leaf more than one level finer than the merged node. Without the veto, the
  distance merge and the balance split would recreate the same nodes every
  update, destroying cached leaf meshes and remeshing forever at LOD
  boundaries.
- `LodOctree._balance_leaves(splits)` restores balance **incrementally**:
  only splits can create violations (merges are guarded), so a work queue
  seeded from newly split children splits too-coarse face neighbors and
  cascades only through affected regions. No-change updates skip balancing
  entirely.
- Face neighbors (6 directions) only; edge/corner balancing is deferred
  pending visual checks after transition cells exist.
- The benchmark asserts the invariant at every camera position and after the
  flight: for every leaf × 6 faces, finest face-neighbor depth ≤ leaf depth + 1.
  Two runs passed all 8 assertions per run with zero script errors.

## Performance findings

The first implementation rescanned all leaves × 6 face probes after every
camera update. Correct, but catastrophic: 200-step octree mean ~296 ms,
flight main mean ~293 ms. The incremental rewrite fixed steady-state cost:

| Metric | UV-stage baseline | Balance run 1 | Balance run 2 |
| --- | ---: | ---: | ---: |
| Octree 200-step mean | 8.12 ms | 9.92 ms | 9.51 ms |
| Octree 200-step p95 | 18.05 ms | 19.89 ms | 17.94 ms |
| Flight main-thread mean | 5.70–5.86 ms | 7.91 ms | 7.95 ms |
| Flight main-thread p95 | 10.23–10.69 ms | 18.72 ms | 17.96 ms |
| Backlog drain after flight | 1.37–1.41 s | 0.34 s | 0.28 s |

The 200-step max (~363 ms in both runs) is the single cold jump at the test
start. **Cold/large camera jumps now cost ~260–345 ms of octree time**,
because a teleport splits thousands of leaves at once and each new leaf
probes six faces. This is one-off per jump and settles within the existing
multi-second meshing catch-up, but teleport cost remains a known item.
Steady-state flight p95 rose by roughly 7 ms against the UV baseline; part of
that is the larger balanced leaf set, part machine-load variation.

## Geometry impact (new baseline)

Balancing forces extra splits near LOD boundaries, so leaf and triangle
counts increase — geometry comparisons with earlier stages end here.
Example: origin view 2,346 → 2,535 leaves, 587,732 → 677,166 triangles,
total payload 16.685 → 19.252 MiB. Other positions grew similarly (up to
~50% more triangles at (1000, 50, 1000)). No surface-limit errors occurred;
128 m render chunks absorbed the extra per-leaf surfaces.

## Next isolated sub-stages

2. Neighbor-depth snapshots in worker jobs (no geometry change yet).
3. Transition cells on one face (+X), validated against reference data.
4. All six faces plus edge/corner configurations; full benchmark and visual
   check, including whether edge/corner balancing is needed.
`level/world.tscn` remains excluded from commits.

---

# Update: 2026-12-04 (later) — sub-stage 2: neighbor-depth snapshots

## Implementation

- `LodOctree.get_face_neighbor_depths(bounds)` returns the coarsest
  face-neighbor leaf depth per `FACE_DIRECTIONS` face (6 ints, -1 at the
  world boundary). "Coarsest" suffices: the fine side only needs to know
  whether a coarse neighbor exists; balancing guarantees it is exactly one
  level coarser.
- `TerrainMeshBuilder._pump_jobs` computes one snapshot per newly batched
  leaf on the main thread. `LeafMeshJob` stores them as
  `_neighbor_depths_by_leaf` (immutable, parallel to `leaves`) and passes
  them into `LeafMesher.build`, whose new defaulted `neighbor_depths`
  parameter is intentionally unused until sub-stage 3.
- No geometry code changed. Workers never touch the octree.

## Validation (two runs, zero script errors)

- The benchmark's per-position assertion now also checks every leaf's
  snapshot: 6 entries, -1 exactly at world boundaries, coarsest depth never
  below `leaf.depth - 1`, and never above the finest probed depth.
  8/8 positions passed in both runs.
- Geometry is identical to sub-stage 1 at every position (e.g. origin:
  2,535 leaves, 677,166 triangles, 376,915 unique vertices).

## Measured snapshot cost (two consistent runs)

| Metric | Sub-stage 1 | Snapshot run 1 | Snapshot run 2 |
| --- | ---: | ---: | ---: |
| Octree 200-step mean | 9.5–9.9 ms | 11.90 ms | 12.77 ms |
| Flight main-thread mean | 7.91–7.95 ms | 11.62 ms | 11.60 ms |
| Flight main-thread p95 | 17.96–18.72 ms | 30.82 ms | 29.39 ms |
| Backlog drain after flight | 0.28–0.34 s | 1.66 s | 1.65 s |

The ~3.7 ms flight mean increase is consistent across runs and is attributed
to the six main-thread face probes per newly batched leaf (hundreds of new
leaves per frame during flight). This is plumbing sub-stage 3 needs anyway,
but it is now the largest identified main-thread overhead. If measurements
after transition cells still show it, the candidate optimization is caching
neighbor relationships during the octree update instead of probing per batch.

## Next isolated sub-stages

3. Transition cells on one face (+X), validated against reference data.
4. All six faces plus edge/corner configurations; full benchmark and visual
   check, including whether edge/corner balancing is needed.

---

# Update: 2026-12-04 (afternoon) — sub-stage 3: +X Transvoxel transition cells

## Implementation

- `terrain/transvoxel_tables.gd` contains Lengyel's 512 transition cases,
  56 triangulation classes, triangle indices, and vertex edge codes. A one-off
  parser converted the numeric tables from the reference C++; the mesher logic
  was written against the reference algorithm, not mechanically translated.
  Packed arrays are static variables because GDScript does not permit packed
  array constructors in constant expressions.
- `LeafMeshJob` converts each immutable neighbor-depth snapshot into a 6-bit
  coarse-face mask. Bit 0 (+X) is passed to `LeafMesher.build`; world bounds
  produce no mask bit, and balancing guarantees a coarse neighbor is exactly
  one level coarser.
- The finer leaf owns zero-width transition cells on its +X face. Every 2×2
  transition cell reuses existing face samples: samples 0–8 are the fine 3×3
  grid, and low-resolution samples 9/10/11/12 alias corners 0/2/6/8. No
  additional SDF samples are needed for interpolation.
- Transition and regular cells share the same endpoint-keyed vertex cache, so
  crossing vertices are welded inside the fine leaf. Positions, SDF-gradient
  or area-weighted normals, and normalized world-XZ UVs use the existing paths.
  Regular marching-cubes cells are unchanged.
- The reference table's base winding is opposite this Godot pipeline's
  front-face convention. The class reverse flag therefore selects the
  unswapped order here; the directed-edge assertion caught and verified the
  correction.

## Validation (scene check plus two full benchmark runs)

- The scene completed a 600-frame headless smoke test without script errors.
- Both final runs passed all existing SDF, geometry, normal, UV, deferred-swap,
  balance, and neighbor-snapshot assertions with zero script errors.
- A new bounded assertion meshed eight real fine/coarse +X boundaries and
  their same-depth in-plane border neighbors. Across 757 unique shared-plane
  edges per run, every edge was used exactly twice and traversed in opposite
  directions (`bad_edges=0`). Positions were quantized to 0.1 mm across leaves.
- Outer face-perimeter edges can belong to an adjacent fine leaf rather than
  the coarse leaf; the assertion includes those neighbors instead of reporting
  false cracks. Configurations with a third depth around the perimeter are
  deliberately skipped until transition cells exist on all faces.
- Cell-scaling calls retain the default zero mask and produced identical
  geometry in both runs: 124/452/977/1,684 vertices and 164/738/1,708/3,042
  triangles for 8/16/24/32 cells respectively.

## Geometry and performance

Geometry is deterministic across both runs. At the origin, sub-stage 2 had
376,915 vertices and 677,166 triangles; +X transitions produce 377,863
vertices and 679,963 triangles. This adds 948 vertices, 2,797 triangles, and
0.061 MiB total indexed payload (19.252 → 19.313 MiB). Leaf counts are
unchanged. The other camera positions likewise gain only seam geometry; for
example, the last fixed position has 430,580 vertices and 777,972 triangles.

| Metric | Sub-stage 2 | +X run 1 | +X run 2 |
| --- | ---: | ---: | ---: |
| Octree 200-step mean | 11.90–12.77 ms | 11.59 ms | 11.44 ms |
| Flight main-thread mean | 11.60–11.62 ms | 11.58 ms | 11.87 ms |
| Flight main-thread p95 | 29.39–30.82 ms | 30.46 ms | 30.78 ms |
| Backlog drain after flight | 1.65–1.66 s | 1.75 s | 1.74 s |
| Cell scaling, 16 cells, mean | not remeasured | 12.26 ms | 11.82 ms |
| Cell scaling, 32 cells, mean | not remeasured | 71.86 ms | 68.12 ms |

Main-thread flight cost remains in the sub-stage 2 range; transition generation
runs on workers. Drain is about 0.09 s longer in these two runs, but machine
load and multi-second settle timing remain variable. No new main-thread octree
probe was added.

## Known limits / next isolated sub-stage

- Only +X seams are closed. The other five faces still need transition cells.
- Seam validation around edges/corners involving a third depth, and the need
  for edge/corner balancing, remain sub-stage 4 checks.
- Zero-width seams use the original SDF gradient for smooth shading rather than
  the geometric normal of each planar transition triangle. A shaded visual
  check at a +X LOD boundary is still required.
- Teleport settle time, neighbor-probe overhead, and render-chunk surface-limit
  recovery remain separate known items. `level/world.tscn` stays uncommitted.

---

# Update: 2026-12-04 (evening) — sub-stage 4: Transvoxel on all six faces

## Implementation

- The finer leaf still owns each transition. `LeafMeshJob` derives all six
  coarse-face bits from its immutable neighbor-depth snapshot, and
  `LeafMesher.build` runs the existing transition-cell pass for every set bit.
- `_transition_grid_point` maps the reference face-space coordinates onto
  `FACE_DIRECTIONS` in this order: +X `(cells,y,x)`, -X `(0,x,y)`,
  +Y `(x,cells,y)`, -Y `(y,0,x)`, +Z `(y,x,cells)`, -Z `(x,y,0)`.
  These mappings preserve the reference winding convention; the existing Godot
  front-face swap remains unchanged.
- Regular marching-cubes traversal, interpolation, endpoint-keyed vertex
  sharing, normals, UVs, and the generated Transvoxel tables are unchanged.
  Octree balancing is also unchanged: this stage adds no edge/corner balancing.

## Seam and winding validation

The focused assertion now meshes up to eight real fine/coarse pairs per face.
It includes same-depth direct border leaves and diagonal leaves across each
in-plane edge, deduplicates sources, and builds every source with its full
six-bit job mask. Every edge on the tested plane must occur exactly twice with
opposite directed winding after quantizing positions to 0.1 mm.

The first all-face run reported three single-use -X edges. Tracing showed that
the focused test had omitted a diagonal leaf's legitimate transition patch on
its perpendicular coarse face. Building that leaf with its real full mask
resolved the edge ownership; no -X mesher correction was needed. The benchmark
was corrected to reproduce real job ownership rather than weakening the
assertion.

Two final complete benchmark runs produced identical results:

| Face | Non-empty pairs tested | Shared-plane edges | Bad edges |
| --- | ---: | ---: | ---: |
| +X | 8 | 757 | 0 |
| -X | 8 | 725 | 0 |
| +Y | 2 | 71 | 0 |
| -Y | 8 | 509 | 0 |
| +Z | 8 | 684 | 0 |
| -Z | 8 | 751 | 0 |

All existing SDF, indexed-array, normal, UV, deferred-swap, balance, and
neighbor-snapshot assertions also passed with zero script errors. A separate
600-frame headless scene check completed cleanly. Cell-scaling calls retain the
default zero mask and still produce 124/452/977/1,684 vertices and
164/738/1,708/3,042 triangles for 8/16/24/32 cells respectively.

## Geometry and performance

At the origin, both final runs produced 380,969 vertices, 689,214 triangles,
and 19.514 MiB total payload. Versus sub-stage 2, this adds 4,054 vertices,
12,048 triangles, and 0.262 MiB; leaf count remains 2,535. Versus the +X-only
stage, the other five faces add 3,106 vertices, 9,251 triangles, and 0.201 MiB.
Geometry counts were deterministic at every measured camera position.

| Metric | Sub-stage 2 | +X runs | All-face run 1 | All-face run 2 |
| --- | ---: | ---: | ---: | ---: |
| Octree 200-step mean | 11.90–12.77 ms | 11.44–11.59 ms | 11.41 ms | 12.44 ms |
| Flight main-thread mean | 11.60–11.62 ms | 11.58–11.87 ms | 12.44 ms | 11.80 ms |
| Flight main-thread p95 | 29.39–30.82 ms | 30.46–30.78 ms | 32.15 ms | 29.84 ms |
| Backlog drain after flight | 1.65–1.66 s | 1.74–1.75 s | 1.75 s | 1.90 s |
| Cell scaling, 16 cells, mean | not remeasured | 11.82–12.26 ms | 11.42 ms | 12.48 ms |
| Cell scaling, 32 cells, mean | not remeasured | 68.12–71.86 ms | 67.83 ms | 72.18 ms |

Flight mean and p95 remain near the previous two stages; transition generation
stays on worker threads. Small timing differences are not isolated regressions
or improvements given established machine-load variation.

## Remaining visual check

Headless edge closure does not prove that every rendered edge/corner looks
correct. The focused test still skips direct perimeters involving a third
depth, so it is not an exhaustive multi-depth corner proof. Inspect all six
face orientations from multiple angles, especially LOD edges and corners,
before deciding whether edge/corner balancing or another correction is needed.
`level/world.tscn` remains excluded, and this stage remains uncommitted pending
explicit approval.

---

# Update: 2026-12-06 — grid-indexed neighbor snapshots

## Implementation

- `LodOctree` now maintains `_leaf_by_grid_key: Dictionary[Vector4i, LodNode]`.
  Each key contains the leaf's integer grid XYZ at its own depth and its depth
  in `w`. The index is cleared and rebuilt only after an actual split/merge has
  been fully balanced, before `leaves_changed` is emitted. It therefore holds
  only current leaves and has no persistent stale-entry invalidation problem.
- `get_face_neighbor_depths` now accepts a current `LodNode` rather than an
  `AABB`. For each face it checks the possible coarse, equal-depth, and four
  fine candidates using dictionary lookups. Face-only 2:1 balancing guarantees
  that no other neighbor depths are possible. At most 36 candidate lookups are
  needed per leaf, replacing six spatial tree traversals.
- `TerrainMeshBuilder._pump_jobs` uses the indexed lookup, but the job contract
  is unchanged: each worker still receives an immutable six-integer snapshot
  and derives the same coarse-face mask. Workers never read the index or tree.
- The original spatial-probe algorithm remains as
  `_probe_face_neighbor_depths` for independent benchmark verification.
  Balancing, merge vetoes, LOD selection, meshing, materials, and scene files
  are unchanged.

## Probe self-hit found during validation

The first exact comparison failed on negative world-boundary faces. Tracing
showed that the legacy thin AABB probe could include the source leaf itself:
subtracting and adding epsilon at large coordinates rounds the probe's end
slightly past the source face. This did not alter coarse-face masks, because
the source's own depth is never coarser than the source.

The validation oracle now excludes the source leaf, and the benchmark's
finest-neighbor check does the same. Production balancing and merge probes were
deliberately left unchanged to keep this stage geometry-neutral. With a
self-hit-free oracle, every cached depth exactly matches its spatial probe.

## Validation and geometry

Two final complete benchmark runs passed:

- Exact cached/probed depth equality for every leaf and face at all eight
  validation points, plus grid-index size and identity checks.
- All existing SDF, balance, deferred-swap, normal, UV, indexed-array, and
  transition-seam assertions. All six faces again reported `bad_edges=0` with
  the same 42 sampled non-empty pairs and 3,497 shared-plane edges per run.
- A separate 600-frame headless scene check completed without script errors.
- Geometry remained identical at every measured camera position. The origin
  still produces 2,535 leaves, 380,969 vertices, 689,214 triangles, and
  19.514 MiB total payload. Cell-scaling geometry is also unchanged.

## Measured performance

| Metric | All-face baseline | Grid-index run 1 | Grid-index run 2 |
| --- | ---: | ---: | ---: |
| Octree 200-step mean | 11.41–12.44 ms | 11.14 ms | 11.21 ms |
| Octree 200-step p95 | 21.52–24.41 ms | 21.42 ms | 20.53 ms |
| Flight main-thread mean | 11.80–12.44 ms | 11.51 ms | 10.97 ms |
| Flight main-thread p95 | 29.84–32.15 ms | 26.48 ms | 25.63 ms |
| Flight worst frame | 44.87–45.12 ms | 35.08 ms | 33.97 ms |
| Backlog drain after flight | 1.75–1.90 s | 1.89 s | 1.74 s |
| Origin settle, builder total | 501–508 ms | 146.90 ms | 141.97 ms |

Both passing runs improved flight mean and p95. On two-run averages, flight
mean fell by 0.87 ms (7.2%) and p95 fell by 4.94 ms (15.9%). The origin
builder-total reduction is about 71%; this measurement includes the job-pump
snapshot work that the index replaces. The index rebuild is included in the
octree timings, whose mean remains near baseline.

These are engineering comparisons with established machine-load variation,
not controlled benchmarks. Drain time is essentially unchanged. Main-thread
flight work remains around 11 ms, so further profiling is still required.
The visual edge/corner check, teleport catch-up, rendered performance, and
render-chunk capacity recovery remain separate items. This stage is
uncommitted pending explicit approval.

## Parameterized world scale, stage 1 — 2026-12-06

`WorldSettings` now owns the total `world_size`, cubic `root_tile_size`,
`max_depth`, even `cells_per_edge`, and power-of-two
`leaves_per_chunk_edge`. Derived values provide the world origin, root-tile
counts, smallest-leaf size, SDF sample spacing, and render-chunk size.
Validation rejects non-positive or partial root tiles, invalid cell counts,
and chunks that cannot align with the octree.

The defaults preserve the existing configuration:

- World and root tile: 4,096 × 4,096 × 4,096 m, one root tile.
- Maximum depth 8; smallest leaf 16 m.
- Sixteen cells per leaf edge; sample spacing 1 m.
- Eight smallest leaves per render-chunk edge; chunk size 128 m.

This is deliberately still a single-root implementation. A valid multi-root
configuration is rejected explicitly rather than silently padding or building
an unbalanced forest. Terrain heights and noise frequencies are unchanged;
only benchmark coverage is parameterized. Mesh-layout changes rebuild cached
leaf geometry, while heightmap baking listens only for extent changes.

The benchmark retains the six original camera positions and adds four corners
derived from the configured world bounds. Random SDF X/Z coverage, gradient
epsilon, rejection-cube dimensions, sample-leaf depth, direct mesher calls,
and UV expectations now use the shared settings. The continuous flight path
is unchanged. Transition seams are checked after the original sixth position:
an arbitrary corner view need not contain eligible non-empty pairs on every
face, so it is not a valid universal seam-test viewpoint.

### Validation

Two complete default-configuration runs passed. Their geometry matched each
other at all 11 measured positions and in all four cell-scaling cases. The six
original positions also match the preceding grid-cache run exactly. The origin
still has 2,535 leaves, 380,969 vertices, 689,214 triangles, and 19.514 MiB
total payload. All SDF, exact cached/probed neighbor, balance, winding,
normal, UV, indexed-array, deferred-swap, and transition assertions passed.
Each run checked 42 non-empty transition pairs and 3,497 shared-plane edges,
with zero bad edges on all six faces. A separate 600-frame scene check was
clean.

| Continuous-flight metric | Scale run 1 | Scale run 2 |
| --- | ---: | ---: |
| Main-thread mean | 13.932 ms | 14.194 ms |
| Main-thread p95 | 30.594 ms | 31.497 ms |
| Worst frame | 41.125 ms | 39.159 ms |
| Backlog drain | 1.967 s | 1.946 s |

The flight path is unchanged, but the added corner tour changes the topology
history before the microbenchmarks and flight setup. Cell scaling can select
a different maximum-depth leaf, and the 200-step update check starts from a
different tree. These figures are observations, not controlled evidence of a
performance regression or improvement.

An alternate 8,192 m cubic single-root configuration also passed at the origin
and four derived corners. It produced the expected 32 m leaves, 2 m sample
spacing, and 256 m render chunks. Its world-derived SDF checks sampled the
expanded X/Z range, rejected 440 cubes with zero missed sign changes, and all
geometry, normal, UV, balance, and exact-neighbor assertions passed.

Finally, an 8,192 × 4,096 × 8,192 m world with 4,096 m root tiles produced
root counts `(2, 1, 2)` and was rejected with the intended single-root-stage
message; no octree root was created. Multi-root forest construction, global
cross-root balancing, cross-root neighbor snapshots and Transvoxel ownership,
and working-set/view-distance management remain separate stages.

### Session handoff: exact implementation boundary

The only supported world shape is currently **one cube**. Every
`world_size` axis must equal `root_tile_size`, so the derived root count is
`(1, 1, 1)`. Choosing a larger cube enlarges that one root; it does not create
additional roots. Do not describe this stage as supporting arbitrary or
rectangular world dimensions.

For example, `world_size = (40960, 4096, 40960)` with
`root_tile_size = 4096` requires 100 roots and is rejected. Whole-tile
rectangular configurations pass the resource's arithmetic validation but hit
the octree's single-root assertion. Dimensions that are not whole multiples
of the root size are rejected earlier. There is no automatic padding,
rectangular-octree fallback, or procedural terrain generation after rejection.

The current rejection uses Godot `assert` calls. In editor and debug runs the
failed assertion reports an error and stops root initialization. Assertions
are not reliable release-build validation; explicit runtime/editor error
handling must supplement them if invalid configurations need graceful
release-build handling.

The next functional world-scaling stage is the actual forest implementation:
construct the root-tile grid, balance across root boundaries, resolve
cross-root neighbor snapshots and Transvoxel ownership, and add root-crossing
benchmark coverage. Working-set/view-distance management and streaming remain
subsequent work. Stage 1 is settings and benchmark preparation only.
