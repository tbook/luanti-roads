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
- Locked (always full cobble) columns: every connector transition surface
  column (start and goal) and any column whose surveyed road-height node is
  already natural `mcl_core:cobble`. The route tail is not locked: it shapes
  like the rest of the route, and `seam.derive` records the shaped nodes.
- Growth seam surface columns are locked to their recorded node. A plain
  cobble seam column is a full block; a slab or stair seam column is passed to
  the layout as a fixed shape `{locked=true, name=..., param2=...}`, so new
  columns beside it shape to fit. Seam columns are never written: an exact seam
  road whose surveyed material equals the exact allowlisted name and param2 is
  a no-op.
- A growth seam with a fixed slab or stair also fails composition when shaping
  is unavailable (`shapes=false`, non-cobble road, or no layout dependency).
- The strict half-node layout is tried first. If it returns nil (not on an
  error), composition calls the layout again with `{relaxed=true}`. The relaxed
  layout also accepts a step of at most one full block (two half-nodes, at
  both ends of the shared edge) between a locked ordinary full block (plain
  cobble, or a full fixed name) and an unlocked column, in either direction.
  The unlocked column still has to fit its other neighbours under the strict
  half-node rule, so a descent past the join continues with a stair facing the
  locked block rather than a slab. A fixed slab or stair never takes this exception, so a
  rise beside it still needs the half-node rule. Seam nodes are never rewritten.
- If both layouts return nil, error, or fail, every road write is a full
  block and the plan still composes. The exception is a growth seam with a
  fixed slab or stair: full blocks beside it could leave a step above half a
  node, so composition fails with `composition_failed` ("no road shape fits the
  fixed growth seam shapes").

`src/build.lua` accepts allowlisted shaped road writes in plan versions 1 and
3, and in version 2 (connector routes) outside connector transition columns.
Version 3 rejects shaped writes in arrival transition columns, and
`seam.derive` records allowlisted shaped nodes in the growth tail. Version 6 (#177 tracks)
writes the stairs and slabs `track.layout` dictates along a one-node path, and the builder
refuses any other shape on those cells.

## Remaining limits

- **Locked steps.** Two locked columns may differ by one node; they keep full
  blocks. A locked full block next to an unlocked column may differ by one full
  block only in the relaxed layout, which leaves one full-block step at the join. A
  fixed seam slab or stair is a single-candidate column and always meets the
  half-node rule. A route that rises right beside a fixed seam slab (a column
  at y+1 next to a slab at y) has no compatible shape and fails composition for
  that route; the greedy layout can also fail a rise one or two columns further
  away. The planner does not yet avoid such routes during search, and it does
  not yet prefer a level first few nodes after a seam.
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
