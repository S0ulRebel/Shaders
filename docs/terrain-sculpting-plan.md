# Terrain Sculpting with Editable SDF Groups

Date: 2026-12-07

Status: proposed design; no sculpting implementation has been approved or built yet.

## Goal

Add a non-destructive terrain-sculpting workflow in which users assemble reusable
SDF shapes into groups, then add each complete group to or subtract it from the
terrain. Authored sculpt groups are the intended terrain-authoring system, not an
addition layered permanently over the current procedural noise terrain.

The recommended first product is a **Godot editor tool**. An in-game sculpting UI
is a separate later scope unless explicitly requested.

## Generic types and base fields

The system defines only mathematical primitives, groups, and operations. It does
not provide content-specific node types, presets, hierarchy rules, or workflows.
The hierarchy and property UI use the actual type names: **Group, Box, Sphere,
Capsule, Cylinder, Profile Sweep, Plane, Empty, Half-Space, and Slab**.

`TerrainSculpt` references an interchangeable base-field resource, followed by
generic additive and subtractive groups. Built-in base types are:

- **Empty:** positive distance everywhere; no initial solid volume.
- **Half-Space:** solid on one side of a plane.
- **Slab:** solid between two parallel planes.

For a horizontal Half-Space at a configurable height:

```text
base_distance = point.y - base_height
```

The field is negative and solid below the height, and positive and empty above
it. Existing world bounds limit its horizontal extent. This is an exact,
inexpensive, conservative distance. A Half-Space is a mathematical field, not a
rendered `PlaneMesh` or a zero-thickness surface.

Users choose the base type, hierarchy, and operations. Optional user labels are
metadata only and never select specialized behaviour.

## Current foundation

The project already has:

- A disposable procedural `TerrainSdf` noise field whose sole purpose is to
  exercise marching cubes, LOD, and Transvoxel with non-trivial geometry. It is
  test input, not a built-in sculpting mode or production dependency.
- Octree LOD, 2:1 face balancing, marching cubes, and Transvoxel transitions.
- Worker-thread mesh generation with immutable per-job settings snapshots.
- Per-leaf mesh caching and deferred surface replacement.
- One-metre sample spacing at the default finest LOD.

The noise field must remain isolated behind a replaceable test/benchmark adapter.
It must not become a dependency of saved sculpts or the sculpting UI. Users
explicitly choose a base field; the noise field remains available only for
explicitly selected meshing tests and benchmarks.

The sculpting work must preserve conservative empty-leaf rejection and must not
let workers read live editor UI, nodes, or resources while those are changing.
The current mesher calls `TerrainSdf.sample` directly, and the builder's existing
rebuild entry point invalidates everything; both need new sculpt-aware paths.

## Core concept: two operation levels

### Inside a group

Shapes and nested groups combine into one composite shape using ordered CSG
operations:

- **Union** adds the child to the group's current shape.
- **Subtract** removes the child from the group's current shape.
- **Intersect** keeps only the overlap with the child.

The first enabled child establishes the group's initial result. Subsequent
children apply in hierarchy order. Empty or fully disabled groups have no effect.

### Group to terrain

Only a top-level sculpt group has a terrain operation:

- **Add to terrain** makes the complete composite shape solid.
- **Subtract from terrain** carves the complete composite shape away.

Children never independently choose how they affect the terrain. They only modify
their parent group's composite shape.

Example using only generic types:

```text
Group — Subtract from terrain
├── Profile Sweep — Union
├── Box — Union
├── Group — Subtract
│   └── Cylinder — Union
└── Plane — Subtract
```

## Shape catalog

### Primitive volumes

- **Box**, with rounded edges as a later enhancement.
- **Sphere**, including elliptical scaling.
- **Capsule**.
- **Cylinder**.

Every primitive supports local position, rotation, and scale, enable/disable,
and the group's internal Union/Subtract/Intersect operation.

### Profile Sweep

A Profile Sweep combines a `Curve3D` path with a 2D cross-section to produce a
solid volume that can participate in CSG like any other shape.

Initial profile types:

- **Circle**.
- **Ellipse**.
- **Rounded Rectangle**.

**Custom Polygon** profiles are deferred until the initial sweep workflow works.

Sweep controls should include:

- Viewport Bézier curve-point editing.
- Profile width, height, radius, and corner rounding where applicable.
- Optional per-point scale.
- Open or closed paths where meaningful.
- Flat or rounded end caps.
- Rotation-minimizing frames to avoid uncontrolled profile twisting.

A sweep must not be implemented by evaluating an entire curve at every terrain
sample. Bake it into sufficiently accurate, bounded segments and use those bounds
for broad-phase rejection. A generalized profile sweep is not merely a chain of
capsules unless its profile is circular.

### Plane

A Plane is a generic mathematical shape whose CSG operation determines how it
affects its parent group. It supports:

- Position and rotation.
- Selection of either half-space.
- Optional thickness, producing a slab.
- Hard operations initially and smooth transitions later.
- Bounded rectangular influence by default.

An explicit unbounded mode may be offered, but it can affect all terrain and
therefore require a global rebuild. Bounded Planes permit local invalidation.

## Data model

Use persistent resources rather than destructively baking edits into a mesh.

Logical model:

```text
TerrainSculpt
├── BaseField resource: selected type and its parameters
├── Revision
└── Top-level SculptGroup instances

SculptGroup
├── Stable ID
├── Enabled flag
├── Local transform
├── Ordered children: SculptShape or SculptGroup
├── Conservative local/world bounds
└── Terrain operation when used as a top-level group

SculptShape
├── Stable ID
├── Enabled flag
├── Local transform
├── Internal CSG operation
├── Shape-specific parameters
└── Conservative local/world bounds
```

The selected base field serializes its own type and parameters. Replacing it does
not require changing any authored groups. Test scenes and benchmarks may select
the noise fixture explicitly without making it a production dependency.

Requirements:

- Nested groups are supported from the data model's first version.
- Cyclic group references are rejected.
- Reusable group assets can be instanced with independent transforms.
- Edits report both old and new affected bounds.
- Every edit increments a sculpt revision.
- Resources serialize cleanly and support editor undo/redo.
- The hierarchy remains an ordered tree, not a free-form node graph.
- Base fields and root groups are interchangeable; no content-specific hierarchy
  is imposed by the tool.
- Production sculpt resources have no dependency on the noise test field.

## SDF evaluation

The evaluator is a pure worker-safe implementation. It receives a point and an
immutable compiled snapshot; it does not access the scene tree or mutable editor
state.

Hard CSG uses signed-distance composition while retaining the project convention
that negative values are solid rock and positive values are air. Transforms,
non-uniform scale, smooth operations, and profile approximations must return a
true distance or a conservatively scaled bound suitable for existing rejection.

Smooth union, subtraction, and intersection are a separate stage. Their blending
radius must contribute to affected bounds, and their distance/Lipschitz behaviour
must be validated before enabling the existing early rejection path.

## Compiled worker snapshots

On the main thread, compile the edited hierarchy into an immutable snapshot:

- Explicit base-field parameters, with test fields selected only by test scenes
  or benchmarks.
- Sculpt revision.
- Flattened ordered CSG commands.
- Baked shape parameters and transforms.
- Conservative bounds for groups, shapes, and curve segments.
- Any blend radii and sampling tolerances needed by the evaluator.

For each leaf, include only branches that can affect that leaf. If no sculpt
branch overlaps, use the unchanged-base-field fast path. Add a spatial index when
representative content demonstrates that linear branch filtering is too costly.

Each `LeafMeshJob` receives the snapshot or an immutable leaf-specific view of it.
Results carry the sculpt revision so stale results can be discarded after edits.

Refactor marching-cubes grid sampling, empty-leaf rejection, transition sampling,
and gradient-normal generation to use the same snapshot. They must never sample
different terrain revisions within one result.

## Local remeshing

Add sculpt-aware invalidation to `TerrainMeshBuilder` instead of calling the
existing whole-world rebuild for normal edits.

For every edit:

1. Combine the old and new affected bounds.
2. Expand them for smoothing, approximation tolerances, and gradient-normal
   sampling epsilon.
3. Query current octree leaves overlapping the expanded region.
4. Invalidate only those leaves at the new sculpt revision.
5. Keep their old surfaces visible until replacements are ready.
6. Discard obsolete in-flight or completed results without disturbing unaffected
   leaves.
7. Preserve existing deferred-swap and cross-LOD transition behaviour.

Moving or deleting a shape must invalidate its previous location as well as its
new location. Infinite edits and changes to the selected base field may use a
full rebuild explicitly.

## Editor workflow

Implement an `EditorPlugin` with a dock and 3D gizmos.

### Dock and hierarchy

- Create, select, duplicate, reorder, enable/disable, and delete groups/shapes.
- Display top-level Add/Subtract terrain operations separately from internal CSG.
- Edit shape, profile, group-transform, snapping, and blending properties.
- Make operation order and nesting visible.
- Prevent invalid nesting and cyclic references.

### Viewport

- Translucent shape previews with distinct add/subtract/cut colours.
- Selection outlines and move/rotate/scale handles.
- Group transforms that move the complete composite shape.
- Curve-point and profile-sweep editing.
- Plane orientation, removed-side indication, and optional cut thickness.
- SDF raymarching for placement against the actual procedural/sculpted surface.

Physics raycasts are not the placement foundation because the current terrain
view does not create terrain colliders.

During a transform drag, update previews continuously but defer mesh invalidation
until mouse release. A later live-preview mode may use throttled commits if its
performance is acceptable.

### Persistence and undo

Every completed operation is one undoable editor action. Save sculpt resources
with stable IDs and validate reload, reuse, and scene ownership. Avoid saving
runtime preview meshes or generated terrain surfaces into the scene.

## LOD and feature-size policy

At default settings the finest sample spacing is 1 m; distant leaves sample more
coarsely. Shapes, thin cuts, and profile details below the available sampling
resolution can disappear or change with LOD.

The tool needs an explicit policy:

- Show feature-size warnings and enforce suitable minimum dimensions initially.
- Add forced finer refinement around the active sculpt region if interactive
  detail requires it.
- If small features must remain at a distance, persistent LOD constraints need a
  separate design and performance evaluation.

## Reference tools

These references are for studying specific mechanisms, not for adopting either
product's architecture wholesale. Our model remains a generic ordered hierarchy
of mathematical shapes and Groups. No domain-specific brush types, presets,
hierarchy rules, or behaviours are imported from these tools.

### MudBun — Group semantics and authoring workflow

References: [MudBun](http://longbunnylabs.com/mudbun/) and the
[MudBun manual](http://longbunnylabs.com/mudbun-manual/). This review covers its
public documentation, not its implementation internals.

Relevant findings:

- Brushes are processed in hierarchy order, matching our ordered-CSG model.
- A Brush Group scopes and collapses its children into a compound result. The
  parent then treats that result as one brush in its Boolean operation. This is
  the closest reference for our nested Group semantics.
- Every custom brush supplies an AABB. Oversized bounds are safe but wasteful;
  undersized bounds skip voxels and can create holes. This reinforces the
  requirement for conservative shape, Group, and sweep-segment bounds.
- Curves may expand into multiple evaluated primitives during brush-data
  compilation. This is a useful reference for baking Profile Sweeps into bounded
  worker-snapshot pieces rather than evaluating a whole curve at every sample.
- Its API includes SDF evaluation, gradient/normal queries, raymarching, surface
  snapping, and asynchronous variants. These are relevant editor and worker
  workflows to compare against our compiled-snapshot design.
- It demonstrates primitives, curves, Boolean operations, smooth blending, and
  editor/runtime authoring with marching-cubes meshing.

Use MudBun primarily as a reference for Group behaviour, brush bounds, curve
compilation, and editor interaction. It is a Unity/GPU reference; Transvoxel is
not among its documented meshing modes. Do not copy its specialized brush types
or distortion features into our generic type model.

### Voxel Tools — Godot integration, workers, and Transvoxel

References: [Zylann/godot_voxel](https://github.com/Zylann/godot_voxel), its
[generator documentation](https://voxel-tools.readthedocs.io/en/latest/generators/),
and [smooth-terrain documentation](https://voxel-tools.readthedocs.io/en/latest/smooth_terrain/).
The following repository paths are the concrete reading shortlist; no local clone
is required for this planning stage.

#### Ordered modifiers and SDF math

- `modifiers/voxel_modifier.h` — modifier interface, including spans of positions
  and SDF values, transforms, AABBs, and read/write locking.
- `modifiers/voxel_modifier_stack.h` and
  `modifiers/voxel_modifier_stack.cpp` — ordered application, AABB intersection
  filtering, block and point-cloud evaluation, and locking. The stack contains a
  TODO for a future AABB/BVH acceleration structure, supporting our decision to
  add spatial indexing only when measurements justify it.
- `modifiers/voxel_modifier_sdf.h` — Add/Subtract operations and smoothness.
- `modifiers/voxel_modifier_sdf.cpp` — SDF modifier evaluation details.
- `modifiers/voxel_modifier_sphere.cpp` — concrete SDF evaluation, smooth
  operations, and bounds updates. Its sphere-specific bounds margin is not a
  generic rule for our other shapes.
- `util/math/sdf.h` — box, sphere, plane, hard union/subtraction, smooth
  operations, interval overloads, and interval-based branch pruning. Some smooth
  interval code is explicitly marked `TODO Not tested`; it is not evidence that
  our conservative-distance validation can be skipped.

Study the batching, bounds filtering, interval pruning, and operation formulas,
but retain our nested ordered Groups and immutable worker snapshots rather than
adopting its modifier-stack data model.

#### Godot node and editor integration

- `modifiers/godot/voxel_modifier_gd.cpp` — Godot Node bridge. Transform and
  smoothness changes post both old and new AABBs; parenting adds or removes
  modifiers. This directly informs old/new-region invalidation and scene-tree
  lifetime handling.
- `terrain/variable_lod/voxel_lod_terrain.cpp` — terrain integration and
  modifier-bounds debug drawing.
- `edition/voxel_tool_lod_terrain.cpp` — SDF graph brush-edit integration.
- `edition/raycast.cpp` — voxel broad-phase followed by binary-search isosurface
  refinement and gradient normals. Our analytic CSG raymarch can differ; this is
  an alternative placement/reference implementation, not a required algorithm.
- `generators/graph/voxel_generator_graph.cpp` — graph evaluator.
- `editor/terrain/voxel_terrain_editor_plugin.cpp` — terrain editor integration.
- `editor/graph/voxel_graph_editor_plugin.cpp` — graph editor integration.

The Godot modifier bridge requires direct terrain parenting and contains a
nesting TODO. Treat it as an integration reference, not as our hierarchy model:
our ordered tree explicitly supports nested Groups and cycle rejection.

#### Transvoxel, jobs, and LOD

- `meshers/transvoxel/transvoxel.cpp` — core Transvoxel algorithm.
- `meshers/transvoxel/voxel_mesher_transvoxel.h` and
  `meshers/transvoxel/voxel_mesher_transvoxel.cpp` — mesher adapter, transitions,
  output, and options.
- `meshers/mesh_block_task.cpp` — padded neighbour gathering, generation and
  modifier application, meshing, cancellation/dependency validity checks, and
  result application.
- `terrain/variable_lod/voxel_lod_terrain_update_task.h` and
  `terrain/variable_lod/voxel_lod_terrain_update_task.cpp` — LOD scheduling and
  transition masks. Its worker code explicitly avoids Godot server calls,
  reinforcing our prohibition on workers reading live scene/editor state.
- `terrain/variable_lod/lod_octree.h` — LOD octree structure.

Use these files to compare worker-job lifetime, padded sampling, result validity,
transition handling, and editor/thread boundaries. They do not replace targeted
tests against this project's existing marching-cubes and Transvoxel code.

### What to take into the vertical slice

1. MudBun-style Group collapsing: a nested Group produces one compound SDF for
   its parent's next ordered operation.
2. Conservative AABBs everywhere, with old and new bounds posted after an edit.
3. Precompiled, bounded curve pieces and immutable data for worker evaluation.
4. Broad-phase bounds filtering before expensive CSG or sweep evaluation.
5. Strict separation between main-thread Godot/editor access and worker math.
6. Existing Transvoxel transition and stale-result handling must remain intact.

These are design references only. No performance comparison, implementation
reuse, or source-code execution has been performed for this review.

## Delivery stages

### Stage 1 — Core model and hard CSG

- Persistent sculpt/group/shape resources.
- Ordered nested Union/Subtract/Intersect evaluation.
- Stable IDs, bounds, revisions, serialization, and cycle rejection.
- Box first, then sphere/ellipsoid, capsule, cylinder, and bounded plane math.
- Focused evaluator and conservative-distance tests.

### Stage 2 — Meshing integration

- Immutable compiled snapshots in worker jobs.
- One consistent SDF path for rejection, samples, transitions, and normals.
- Per-leaf sculpt revisions and stale-result handling.
- Local old/new-region invalidation while old surfaces remain visible.
- Base-only fast path and regression benchmarks.

### Stage 3 — Editor vertical slice

- Editor dock, hierarchy, top-level terrain operation, and internal CSG controls.
- Box/group creation, selection, transforms, previews, and SDF placement.
- Commit-on-release remeshing, undo/redo, and save/reload.
- Add the remaining primitive and bounded-plane controls after the box workflow
  is solid.

### Stage 4 — Profile Sweep

- Circle, Ellipse, and Rounded Rectangle profiles.
- Bounded curve-segment baking and worker snapshots.
- Curve, cap, per-point scale, and frame controls in the editor.
- Open/closed path, cap, scale, self-intersection, and CSG validation cases.

### Stage 5 — Advanced sculpting

- Smooth CSG and rounded Box edges.
- Optional unbounded Plane influence with explicit global invalidation.
- Live drag previews if profiling permits.
- Custom Polygon profiles.
- Persistent or active-region LOD refinement where required.

### Stage 6 — Hardening

- Broad-phase optimization based on representative CSG hierarchies.
- Rendered visual inspection, including LOD edges and corners.
- Whole-editor frame-time and memory measurements.
- Documentation and reusable Groups.

## Validation requirements

### Mathematics and data

- Add/subtract signs and terrain-operation direction.
- Ordered Union/Subtract/Intersect, nesting, empty Groups, and disabled branches.
- Rotated and non-uniformly scaled shapes.
- Plane side, thickness, and bounded influence.
- Profile type, caps, per-point scale, and frame stability.
- Undo/redo, stable IDs, save/reload, reuse, and cycle rejection.

### Meshing

- Randomized conservative-rejection audits with no missed surface crossings.
- Normal orientation and finite values.
- Existing Transvoxel directed-edge closure checks.
- Edits during active worker jobs and during LOD transitions.
- Only affected leaves rebuild; old surfaces remain until replacements activate.
- Deletion and movement invalidate both old and new regions.

### Performance and visuals

- Benchmark representative primitive Groups and dense Profile Sweeps.
- Compare base-only, hard-CSG, and smooth-CSG sampling costs.
- Measure worker time, main-thread invalidation/upload time, backlog, and memory.
- Inspect every shape type, nested Groups, and LOD transitions in the rendered
  scene.
- Test collision separately if runtime use requires it.

## Decisions and remaining questions

Confirmed design direction:

- The current noise SDF is only a marching-cubes and Transvoxel test fixture. It
  is not retained as a permanent layer beneath authored sculpts.
- Persistent Groups, shapes, base fields, and CSG operations form the complete
  authoring model.
- All types are generic and use their mathematical names. There are no
  domain-specific types, presets, root nodes, hierarchy rules, or behaviours.
- Users select the base field and construct arbitrary Group hierarchies.

Recommended defaults still awaiting confirmation:

1. Build the Godot editor workflow before any in-game sculpting UI.
2. Use persistent, reusable, nested Groups with ordered hard CSG first.
3. Start Profile Sweeps with Circle, Ellipse, and Rounded Rectangle profiles;
   defer Custom Polygon.
4. Default Planes to bounded influence.
5. Treat runtime collision updates and networking as separate requirements.
6. Confirm the smallest sculptable feature before choosing an LOD override policy.

## First implementation milestone

The first usable milestone is deliberately narrow:

- Implement selectable Empty, Half-Space, and Slab base fields.
- Create a persistent Group.
- Add a Box and combine additional primitives with hard CSG.
- Apply the complete Group additively or subtractively to the selected base field.
- Transform the Group in the editor.
- Remesh only affected leaves.
- Undo/redo and save/reload the result without any dependency on the noise test
  field.

Profile Sweep, smooth blending, and advanced LOD behaviour build on that verified
foundation rather than being combined into the first change.
