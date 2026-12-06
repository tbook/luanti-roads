# Road shape layout

`src/road_shapes.lua` provides a pure, bounded candidate layout for integer
raster columns. It prefers a bottom slab on the high side of a rise and uses
an oriented stair where needed. It compares both ends of each shared cardinal
edge, limits the difference to half a node, and can lock columns to full
blocks. Its deterministic greedy choices can fail even when a layout exists;
failure is not proof that no solution exists. It has an explicit work limit.

## Integration in composition

`plans.compose` calls the layout over the road surface columns of a route and
stamps `name` and `param2` onto the existing `road` writes. Shapes never change
write positions, kinds, expectations, the write cap, or the Towns guard: the
write set is identical to the full-block composition (the `shapes=false`
case). Full-block road writes carry no explicit `name` or `param2`, as before.

- Enabled by `composition.shapes` (default on when the planner is wired with
  `plans.set_shapes_dependency`; `init.lua` sets `shapes=true`). Tests can pass
  `shapes=false` to compare.
- Only applies when `road_material` is `mcl_core:cobble`.
- Locked (always full cobble) columns: the raster columns of the last two
  centerline edges (the growth tail that `seam.derive` reads); every growth
  seam surface column; every connector transition surface column (start and
  goal); and any column whose surveyed road-height node is already natural
  `mcl_core:cobble`.
- If the layout returns nil, errors, or fails, every road write is a full
  block. A failed layout never fails the plan.

`src/build.lua` accepts allowlisted shaped road writes in plan versions 1 and
3, and in version 2 (connector routes) outside connector transition columns.
Version 3 already rejects shaped writes in arrival transition columns, and
`seam.derive` rejects shaped writes in the growth tail.

## Remaining limits

- **Locked steps.** Two locked columns may differ by one node; they keep full
  blocks, which is today's behavior. A locked column next to an unlocked one
  stays constrained by the half-node rule. A locked step can therefore leave
  the unlocked neighbors with no valid layout (the layout then returns nil and
  the route falls back to full blocks), but a step between locked columns no
  longer blocks shaping elsewhere on the route.
- The growth tail (about eight nodes, the last two edges) is always full
  cobble.
- Growth seam overlap columns are always full cobble.
- Connector transition columns are always full cobble.
- Only `mcl_core:cobble` roads are shaped.
- Stairs are not produced by any plan-level fixture: the planner's grade limit
  and the one-node adjacency rule out the consecutive steps that force a
  stair. The layout tests in `tests/road_shapes.lua` check stair facing for all
  four cardinal directions. The plan tests check that compose stamps every
  facing (0 to 3) onto unlocked road writes only, using a stub layout.
- Surveys, previews, and growth do not yet account for shaped nodes beyond
  what is described above. Seam survey still treats slabs and stairs as
  obstacles, so a growth seam must authenticate its exact shaped nodes before
  activation.
- An in-world walking trial in a disposable VoxeLibre world is still required
  to verify collision, nodebox, and orientation behavior. Pure geometry tests
  cannot verify engine nodeboxes.
