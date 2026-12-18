# Bridges (#107)

Status: engineering design for [issue #107](https://github.com/tbook/luanti-roads/issues/107).
This document specifies future implementation, not shipped behavior.

## Behavior

A growing road can cross a narrow gap, such as a river between steep banks, a
stream or a chasm, on a plain, flat plank bridge. A bridge is a growth-cycle
fallback modeled on the terminal dock (#123): a bridge is a dock that reaches
the far bank. Unlike a dock it does not end the road. It finishes with one
ordinary road edge on the far bank, and the next cycle continues from there as
from any other road end.

Order inside one growth cycle:

```
destinations / directional target -> bridge -> dock -> blocked
```

No cost tuning expresses the preference for ordinary road. A bridge is only
tried after every ordinary attempt in the cycle has failed, so a road detours
when its bounded search can find a detour. A bridge never takes part in a final
attachment to a destination.

The planner (`planner.lua`, `edges.lua`) and the main survey (`surface.lua`)
are not changed, apart from one goal-attachment kind in `seam.lua` (see
Routing).

## Geometry

- **Cardinal only.** The direction is the current seam heading (direct bridge)
  or the preferred outward direction (routed bridge), as in dock discovery.
- **Rows are counted from the near landing L** along the direction. Row 1 is the
  approach road's full-cobble cap. Deck rows are 2 through F-1, where F is the
  first far-bank row. The span is `F - 2` rows, from 1 to `MAX_SPAN = 16`
  (tunable).
- **The deck is flat, 3 wide, `mcl_core:wood`, at `deck_y` = L's road surface
  height.**
- **Far bank:** row F must have natural ground at exactly `deck_y` across the
  3-wide footprint. The far edge is the ordinary lattice edge `[P, P+4]` with
  `P = L + (F+1)·dir`, so its 3×3 back cap covers row F. The edge then follows
  normal edge rules, grade included.
- **Lattice:** only L must lie on the seam's 4-node lattice (`L = E + 4k`).
  P need not, because each cycle re-anchors its planner at its own start
  (`plans.lua:149`). Any span length is allowed.

### Crossing rule (per deck column, side −1..+1)

1. The nodes at `deck_y` through `deck_y+3` are air or replaceable, with no
   protection, metadata or timer.
2. The node at `deck_y-1` is air, water or natural ground. Where it is ground,
   the deck simply rests on it, which allows ragged banks. Nothing is written
   below the deck.
3. Nodes `deck_y-2` through `deck_y-4` contain no lava. This is the only deeper
   read; it protects a flammable deck. A chasm floor need not be known.
4. Outdoor exposure is checked as for docks: the column is all air from above
   the headroom to the top of the window, and the top has full daylight.
   Bridges are never built in caves.
5. No liquid at `deck_y` or `deck_y+1` on sides ±2. This stops flowing water
   spilling onto the deck.

At least one deck row must have air or water at `deck_y-1`. Otherwise the site
is ordinary ground and needs no bridge.

## Two ways to reach the near landing

| Kind | When | Approach |
|---|---|---|
| **direct** | The verified cardinal seam already points at the gap | 1-point approach centerline `{E}`. L = E. Same as the v2 direct dock; reuse its `direct_join` overlap rules (`dock_geometry.lua:165-208`). |
| **routed** | The gap lies ahead but the endpoint is not at the bank | Ordinary planner route to L, with its final heading constrained to the bridge direction. |

For routed bridges, extend `seam.check_goal_attachment` (`seam.lua:469`) to
accept `goal_attachment = {version=1, kind="bridge", headings={h}}` without a
connector, as it does today for `kind="village"`. Do **not** copy the v1
dock's `terminal_dock` hook into `planner.lua`. An ordinary goal L passes
`edges.check_goal_cap` only when its 3×3 cap, row 1 included, is ground, which
is why the deck always starts at row 2.

## Discovery

`src/bridge_candidates.lua` mirrors `dock_candidates.lua`:

- one cycle token
- reuse of the cycle's completed fallback survey (`act.dock_terrain`, `act.dock_mask`)
- tile loading of already-emerged mapblocks only
- a resumable job stepped in bounded work units
- unknown or unloaded nodes fail closed

Unlike docks, it reads **only the nodes the crossing rule names**, not whole
columns. Each site stops at its first failing column. Full-column reads would
cost far more than the 200,000-observation cycle budget across all sites.

Sites:
- The direct site first, when the seam is cardinal. Its patch check is the dock's
  direct check (full cobble cap at row 1 on sides -1..1, no surface beyond row 1).
  Overlap is checked with `bridge.direct_join`.
- Then routed landings ahead in the preferred outward direction, at forward
  offsets 4..32 and lateral offsets -12..12 (multiples of 4, on the seam lattice).

Constants (top of `src/bridge_candidates.lua`): `BRIDGE_MAX_OBSERVATIONS = 40000`,
`FORWARD_MIN/MAX/STEP = 4/32/4`, `LATERAL_MAX/STEP = 12/4`,
`ROUTED_HEIGHT_RANGE = 4`, `MAX_RESULTS = 3`. The span limit is
`bridge_geometry.MAX_SPAN`.

Routed deck height: `deck_y` is the highest natural node in the landing column,
searched from `endpoint.y + 4` down to `endpoint.y - 4`, skipping air and
replaceable nodes. If the first solid node is not natural, or none is found, the
site fails. The node at `deck_y+1` in the landing column must then be air or
replaceable and unprotected, otherwise the site fails. This is one observation.
It rejects a plateau that rises above the scan window. This is the simplest
choice that matches the road surface at L. The planner's arrival height at L is
not yet verified, so integration (#137) must check it.

Each site walks outward row by row. The first row whose three far-bank nodes are
natural at `deck_y`, with air or replaceable above, is F. Any other row must pass
the crossing rule, and a failing node ends that site only. Rows past
`MAX_SPAN + 1` that are not far bank end the site as too wide. Each site yields
at most one candidate, with span F-2. Every candidate is checked by
`bridge_geometry.evidence`, and `direct_join` also applies to the direct site.

Cycle state: the token from `dock_candidates.new_cycle()` is accepted as an
identity only. The bridge job keeps its own per-cycle node memo, bridge
observation counter, and active flag. Dock and bridge jobs therefore do not share
their counters, and a dock job does not block a bridge job. The bridge job takes
`bridge_geometry` as a final argument, because src modules do not load each other.
Dependencies (owner, access, classify, has_timer) and changed bounds are checked
as in dock discovery.

Candidate shape: `{version=1, kind='direct'|'routed', material='mcl_core:wood',
width=3, deck_start_row=2, deck_y, landing={x,y,z}, direction={x,z}, heading,
length=span, span, forward, lateral, observations}`. Observations are the nodes
that `bridge_geometry.evidence` reads (the crossing rule nodes and light columns),
copied from the job's reads.

Ranking: direct first, then shortest span, then distance from the endpoint
(forward squared plus lateral squared), then lateral, x and z. Discovery never
stops early, so the ranking stays exact. Only the top 3 are kept.

Failures: `observation_budget` fails the job with no candidates. Invalid
configuration, dependency changes, and cancellation clear candidates as well.
Unknown or unclassifiable nodes fail only their site.

## Plans and records

**Plan version 5** with `plan.bridge.geometry`. This is not dock geometry v3:
plan v4 is wired as *terminal* throughout `growth.lua` and `build.lua`, and
`dock_geometry.footprints` hard-codes water rules.

Record fields added by a bridge cycle:

```lua
bridge = {
  version = 1, kind = "direct" | "routed", material = "mcl_core:wood",
  landing = L, direction = dir, heading = h, deck_y = y,
  deck_start_row = 2, length = span,
  far = {centerline = {P, P4}, headings = {h}},
}
```

- `centerline` / `headings` hold the approach only (`{E}` for direct). **The
  deck is never part of the centerline.** `L→P` is not one lattice step, so
  `columns_of` and `obstacle_mask` would fail closed for every later cycle near
  the road. Keeping it out also means road junctions can never attach onto a
  deck.
- `footprint.extra` holds the deck columns plus the far-edge raster columns.
- Writes use a new `deck` kind.
- `verification` holds a bounded list of deck and headroom nodes, like
  `terminal_verification`.
- `next_seam` comes from `seam.derive` on a **far-step sub-plan**
  (`centerline={P,P4}`, deck writes filtered out,
  `source_surfaces = raster.segment(P,P4).columns`). `seam.validate` already
  accepts a one-edge tail, and no deck column appears in the seam: planks
  survey as `obstacle`. `seam.lua` needs no change here.
- `growth_store` records are opaque to the store, so no schema bump is needed.
  An older build reading a bridge record fails closed, as with dock v2.

## Composition and construction

- `plans.compose` gains `request.bridge` with these parts:
  - the 1-point exemptions for a direct bridge, as for the direct dock
  - deck writes
  - the far edge, from `edges.evaluate` with `state.heading = nil`. A heading
    would make it re-read the predecessor column over the gap.
  - full-cobble caps locked at rows 1 and F, so the shape layout never places
    a slab against the deck
- The deck may not touch approach surfaces beyond the row-1 cap; use the same
  4-neighbour test as `direct_join`.
- `build.lua` gets an independent v5 preflight. It re-derives the bridge
  evidence, checks deck writes, joins and light, and runs the normal overlap,
  resource and protection safeguards. The seam recheck in `start_builder` is
  unchanged.
- Publishing stays on the non-terminal path. The road remains growing.

## Budgets

- Writes: at most about 48 deck nodes, 144 headroom nodes and about 130 for the
  far edge.
- Add `BRIDGE_EXPANSIONS = 8000` (two candidates × 4000), taken from
  `LAND_FALLBACK_EXPANSIONS`. The ordinary land fallback drops from 38k to 30k.
  This is tunable after trials.

## Known limits

- Bridges are not built where the far bank is lower or higher than the near
  bank. A lateral site may still find a level crossing. Ramps and slab end rows
  are left for later, if playtests show roads stopping at uneven chasms.
- Only straight crossings in the current or preferred direction are tried.
- A Towns exclusion over the deck is caught only by the build guard. The cycle
  then ends with no writes instead of trying a dock, as docks do today.
- An "end" join onto a road whose latest segment is a bridge is offered in the same
  cycle: `road_destinations.lua` reads `bridge.far` for the far step.
- No railings, supports or decoration.

## Engine trial results (#139)

Disposable worlds only (`tools/bridge_trial/`, flat mapgen, seed 120, VoxeLibre
in Luanti server mode, no player). Ground is a dirt top at y=0 over stone. Each
run grows the seed road to a direct seam at (248, 0, 0) heading +x, cuts a gap
across the whole survey width starting at row 2 (x=250), then runs the real
`/roads_grow extend` twice. Rules above are unchanged by these results; the
relaxations below are proposals that need a code ticket.

| Case | Gap | Span | Cycle 1 | Far bank row F, next endpoint | Cycle 2 |
|---|---|---|---|---|---|
| river | x=250..255, water y=-4..-1 (surface 1 below the deck), steep stone banks, bed y=-5 | 6 | direct bridge, deck_y 0, 18 planks, 39 writes | x=256, endpoint (261,0,0) | ordinary growth, endpoint (357,0,0), 288 writes, no bridge |
| chasm | x=250..258, dry, floor y=-21 | 9 | direct bridge, 27 planks, 48 writes | x=259, endpoint (264,0,0) | ordinary growth, endpoint (360,0,0), 288 writes, no bridge |
| wide | river, x=250..269 | 20 | no bridge (57 sites, 0 qualified); dock fallback built a terminal dock | none | n/a |

Checks made from world nodes, all passing:
- Every deck column (span x 3) is `mcl_core:wood` at deck_y, with air for 3 nodes
  above, and no plank at z=+-2.
- Both ends are flush: row 0, row 1 (the approach cap) and rows F, F+1 are
  `mcl_core:cobble` at deck_y with air above, so no step exists at either end.
- A breadth-first walk over road, deck and slab nodes, allowing steps of at most
  0.5 (no jump), reaches every deck column and the new endpoint from the seed
  road, and after cycle 2 reaches the cycle 2 endpoint. (This is a node oracle,
  not a person walking. The river and chasm bridges were also walked by hand in
  copies of the trial worlds and both are walkable.)
- Cycle 2 starts from the far-bank endpoint and is ordinary growth (bridge
  discovery not run); the road stays `open`.

Budgets observed (cycle 1, direct bridge):

| Case | Sites | Bridge observations | Bridge expansions | Total expansions | Ordinary fallbacks before the bridge | Cycle time |
|---|---|---|---|---|---|---|
| river (span 6) | 57 (56 rejected, 1 qualified) | 1006 | 0 | 2 | 2 fallbacks, 1 expansion each | 10.2 s |
| chasm (span 9) | 57 (56 rejected, 1 qualified) | 1374 | 0 | 2 | same | 9.0 s |
| wide (span 20) | 57 (0 qualified) | 2110 | 0 | 2 | same, then dock (130,048 dock observations, 196 sites) | 16.5 s |

A direct bridge needs no planner search (its approach is the seam point), so
`BRIDGE_EXPANSIONS` was never touched. Observations scale at about 150 per deck
row for the one site that walks the gap; all other sites fail on their first
column. The maximum engine-step interval was 1.0 to 2.0 s, the same stall class
as the dock trial's survey step. Not exercised here: routed bridges (the planner
path to a landing), uneven or diagonal banks, and v7 terrain.

### Answers to the open questions

- **Light and leaves.** A single `mcl_core:leaves` node 15 nodes above the deck
  window cuts natural light at the column below to 14 (a trunk node also gives
  14; open sky 15). Light 15 at `deck_y+4` therefore does prove that no leaf or
  trunk lies above in VoxeLibre. It does not prove the column is air, because
  nodes with `sunlight_propagates` (saplings, glass) keep 15. Proposal, not
  implemented: replace the all-air-to-window-top read (about 27 reads per column
  at the trial's window) with "air at `deck_y+4` and light 15 at `deck_y+4`",
  accepting transparent roofs. The implementation keeps the conservative rule.
- **Lava and planks.** With a 3x3 plank deck over nine lava sources, ignition
  occurred only when lava was directly under the planks (d=1: fire after 42 s,
  all planks burned by 240 s). Lava 2, 3 and 4 nodes below (one to three air
  nodes between) never ignited the deck in 240 s, nor did a control deck with no
  lava. VoxeLibre's lava ABM requires a flammable neighbour, so only d=1
  ignites. Lava at `deck_y-1` is already rejected by rule 2 (lava classifies as
  an obstacle), so crossing rule 3 (no lava at `deck_y-2..-4`) is not needed to
  prevent ignition. It stays implemented as cheap insurance; dropping it would
  save three reads per column.

### Tuning proposals

- `MAX_SPAN = 16`: keep. The trial crossed spans of 6 and 9 and rejected 20
  cleanly, at 2110 observations. Raising it only makes sense with a user need.
- `BRIDGE_MAX_OBSERVATIONS = 40000`: keep. A fully walked site costs about
  2500 at span 16. The worst case is many sites that each walk the whole gap
  (for example a long diagonal bank), which would exceed 40000 and fail the
  job with `observation_budget`, discarding even a good direct candidate. If
  playtests show this, make the direct site's result survive the budget error
  before raising the cap.
- `BRIDGE_EXPANSIONS = 8000` (two candidates of 4000): unmeasured, as no routed
  bridge ran. The ordinary fallbacks ended in 1 expansion each in these
  gap-spanning cases, so the 30k land allowance is not the limiting budget here.
  Do not retune until a routed-bridge trial exists.

## Tickets

1. **Bridge geometry module** (#134) (junior). Pure `src/bridge_geometry.lua` with
   `footprints`, `evidence` (exact expectations and light checks) and
   `direct_join`, plus pure Lua tests.
2. **Bridge discovery job** (#135) (junior; depends on 1). `src/bridge_candidates.lua`
   with lateral sites, early termination, ranking and an observation cap.
3. **Compose and build v5** (#136) (senior; depends on 1). `plans.compose` bridge
   request, the `seam.check_goal_attachment` bridge kind, locked caps, the
   independent `build.lua` preflight. Tests modelled on the dock construction
   tests.
4. **Growth integration** (#137) (senior; depends on 2 and 3).
   - `next_bridge` between ordinary attempts and `next_dock`, with budgets
   - the `attempt_failed` branch
   - in `commit`: v5 `columns_of`/`source_surfaces`, the far sub-plan seam,
     deck verification and `record.bridge`
   - publish and inspect
   - tests, including a following cycle that grows from the far bank
5. **Status summary** (#138) (junior; depends on 4). Optionally, the end join onto a
   bridge's far step.
6. **Disposable-world trial** (#139) (agent). One river with steep banks and one dry
   chasm. Walk across, confirm the deck ends are flush, and confirm the next
   cycle grows from the far bank.
