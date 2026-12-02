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
