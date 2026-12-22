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
   protection, metadata or timer. The one exception is natural ground at
   `deck_y` in a ragged bank column (see "Ragged banks" below). That column's
   plank replaces the ground node, and its protection, metadata and timer rules
   still apply.
2. The node at `deck_y-1` is air, water, natural ground or a plant. Where it is
   ground, the deck simply rests on it. A plant (single-node, or the top half of
   a two-node plant) stays where it is. Trunks and leaves are replaceable too
   but are rejected here. Apart from the paired-plant case below, nothing is
   written below the deck.
3. Nodes `deck_y-2` through `deck_y-4` contain no lava. This is the only deeper
   read; it protects a flammable deck. A chasm floor need not be known.
4. Outdoor exposure is checked as for docks: the column is all air from above
   the headroom to the top of the window, and the top has full daylight.
   Bridges are never built in caves.
5. No liquid at `deck_y` or `deck_y+1` on sides ±2. This stops flowing water
   spilling onto the deck.

At least one deck row must have no natural ground at `deck_y` in any of its
three lanes and air or water at `deck_y-1` in its centre column, both in the same
row. Otherwise the site is ordinary ground (or a pit or trench narrower than the
deck) and needs no bridge. Square banks always satisfy the ground half.

### Ragged banks and plants under the deck (#155)

Banks are rarely square to the road. Natural ground may stand at `deck_y` in one
or two of a deck row's three lanes, and the plank replaces that ground node, so
the deck stays a flat 3-wide rectangle. For each lane the ground must be
continuous from the near bank (starting at row 2) or reach the far bank (through
row F-1). Ground that appears and then stops mid-span rejects the site. A row
with ground at `deck_y` in all three lanes is never a deck row: from row 3 on it
is the far bank F, and at row 2 it rejects the site.

The rule lives in `bridge_geometry.ground_tracker`, which discovery calls row by
row and `bridge_geometry.evidence` calls over the candidate's observations, so
the two cannot drift apart. The same tracker records which rows qualify as a
crossing row (`tracker.cross`, `tracker.crossed`).
The near landing itself is unchanged: in the #155
fixture the landing cap's side lane sits two nodes below deck level and is still
accepted by discovery, routing, composition and construction.

A two-node plant (double fern or double grass, including the seasons variants)
at `deck_y-1` has its top half at `deck_y`, where the plank goes. The bottom half
would be orphaned, so it is cleared: `bridge_geometry.paired_clears` lists those
positions, `evidence.clears` returns them, composition writes `air` there,
and `build.lua` accepts exactly those writes below the deck. They are not saved
for `inspect`, because nearby water may later flow into them. A bottom half whose
node at `deck_y` is not its matching top rejects the site. The cleared half is
a written node, so evidence holds it to the same protection, metadata and timer
rules as the deck and headroom.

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
the crossing rule, and a failing node ends that site only. Each row reads its
three `deck_y` nodes first, so an all-ground row or ground that ends mid-span
stops the site before the taller columns are read. Ragged-bank ground costs more
reads than a square cut: the real riverbank behind #155 rose from 12,266 to
15,527 observations across its 57 sites (cap 40,000). Rows past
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

Ranking: direct first, then forward-reachable landings, then landings that need
a loop. Within each group: shortest span, then distance from the endpoint
(forward squared plus lateral squared), then lateral, x and z. A landing is
forward-reachable if, ignoring terrain, a route of 4-node steps from the endpoint
reaches it: the first step is within 45 degrees of the seam heading, each step
turns at most 45 degrees, no step is more than 90 degrees from the deck direction,
and the last step is in the deck direction. The set is computed once per job by
`bridge.reachable_set`, from `patch.heading`. With the seam equal to the deck
direction, the landings that need a loop are (forward, |lateral|) 4/4, 4/8, 4/12,
8/8 and 8/12 on both sides. A seam 90 degrees toward one side reaches (8,8) in
three steps. Loop landings are ranked last, not rejected. If the seam heading is
missing or invalid, every landing counts as reachable. If the seam faces
backwards, none does, and the order is by span as before. Discovery never stops
early, so the ranking stays exact. Only the top 3 are kept.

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
- Ragged banks are accepted only where the ground is level with the deck
  (`deck_y`). Ground that rises above or falls below deck height in a deck lane
  is not handled. Neither are diagonal decks. A slot narrower than the deck (a
1x1 pit, or a 1-wide trench along the travel direction) is not a crossing, however
long.
- Only straight crossings in the current or preferred direction are tried.
- A Towns exclusion over the deck is caught only by the build guard. The cycle
  then ends with no writes instead of trying a dock, as docks do today.
- An "end" join onto a road whose latest segment is a bridge is offered in the same
  cycle: `road_destinations.lua` reads `bridge.far` for the far step.
- No railings, supports or decoration.
- A footbridge (see above) crosses uneven banks and spans up to 32 where this bridge cannot, but
  only one node wide, and only as part of a track.

## Plank footbridges in tracks (#179)

Where a stuck road's one-node-wide track (#177, `docs/road_growth_design.md`) meets a gap
or water, it may cross on a plank footbridge instead of the three-wide bridge's uneven
banks and 32-node spans. This is the simple answer to the "uneven banks and longer
spans" items above:

- One node wide, straight, level, at most 32 nodes, from a cell of the track over air
  or water to a cell where ordinary road could stand at the same height. The track
  itself may climb or descend on either bank; the deck is flush with both cells it
  joins, so crossing needs no jump.
- Planks are `mcl_core:wood`, as in the three-wide bridge. No railings, no supports,
  nothing is written below the deck, and boats cannot pass under.
- A deck node stands over air or water (the plank's place may be water), has three
  clear nodes above and is not protected; those nodes and the one below are read from
  the world (the survey keeps only a band around the ground, which the deck floats
  above) and revalidated like every other expectation of the plan. One footbridge per
  track.
- The wide bridge is still tried first; the footbridge is only found when the track
  search runs, after the short targets and before the dock.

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

### Ragged-bank trial (#155)

`--case ragged` (flat mapgen, seed 120, direct bridge, span 6) uses the river gap
but raises grass-topped ground to deck level in the near lane z=+1 (rows 2 and 3)
and the far lane z=-1 (rows F-2 and F-1), puts a double grass under the deck
(bottom at `deck_y-1`) and a dandelion under it. Cycle 1 built a direct bridge
with 18 planks (the ground nodes replaced), the double grass bottom was cleared
(air, or water that flowed in from the river, as it stands at water level in this
fixture), the dandelion stayed, both ends were flush cobble, the no-jump walk
reached every deck column and the new endpoint (261,0,0), and cycle 2 grew on
from the far bank to (357,0,0). Result line `BRIDGE_TRIAL_PASS ragged`. The
`river` case still passes. `tests/bridge_riverbank.lua` additionally replays
the real riverbank nodes from the playtest (discovery, route, composition and the
real builder) as a pure Lua test.

### Alignment fix and measurements (#179)

Rejection counters (`metrics.rejections`, shown by `tools/growth_sim`) on 129
bridge-discovery cycles in 120 simulated starts found 7,083 sites. The top
reasons were a landing that is blocked (2,205), has no ground (890) or is not
open above (1,469), and a deck row of ground in all three lanes (1,501). The last
one was an alignment defect: the near bank often runs on past the approach cap,
so row 2 was solid ground and the site was refused. Up to three leading
all-ground rows (`MAX_LEAD`) are now planked over as deck (the bank is level, so
the walk is unchanged). The sky-column reads, the costliest, now happen only
after a site is otherwise sound; without that the deeper walks exhausted the
observation budget in the simulator. After the fix the all-ground rejections fall
from 1,501 to 701 (the rest are four or more rows of ground, which is plain
land), and the engine case `--case lead` builds such a bridge.

Still not built in the simulator on natural terrain: 5 sites qualified, 4 routed
attempts followed and all ended in the planner (`bounded_no_route`, 1 to 11
expansions), because a routed landing lies beyond the terrain that stopped the
road. On a made-up 6-wide chasm (`chasm=6`) bridges are built (3 before, 4 after
the fix). Uneven banks (up to 3) would add candidate sites in 34 of 77 roads, but
only 5 roads had a direct site (the kind that does not depend on the planner);
uneven decks and spans to 32 were not built for that reason.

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
