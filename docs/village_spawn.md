# Village spawn at road ends (#225, spike #226)

Result: it works. Roads can build an ordinary VoxeLibre village beside a road end
with the same calls `mcl_villages:tool` makes. Living Villages runs its usual hooks
and publishes its record. The trial (`tools/village_spawn_trial/`) built 17 villages
next to simulated roads. All 17 were published within 5 s. No road node was damaged
in the 15 builds where the road was cobble or was protected as recommended below.

One real gap turned up. Living Villages keeps buildings away from cobble roads only
because cobble is "not ground content". Swamp and mangrove roads use
`mcl_mud:mud_bricks`, which is ground content, and the plain `settlements.terraform`
path overwrote 54 and 12 of those road nodes. Roads therefore filters the plan
against its own road columns and terraforms with the road as protected rectangles,
the same way `roadside_service.lua` already does.

## Recommended call sequence

All in one spawn job that holds the shared Roads job slot:

1. Save the attempt (`state = "planning"`) before anything else (see Record).
2. **Emerge the planning box**: each candidate centre ±160 in x and z, and y from
   road-end y − 80 to road-end y + 96 (the union of boxes when there are several
   candidates). This step is required. The planner's first look at each mapchunk calls
   `mcl_vars.get_node(pos, true, 10 s)`, which busy-waits on the server thread for
   unloaded nodes. Its structure scan also treats unloaded columns as structures. With
   too shallow an emerge (y ≥ −32), two ocean sites failed with "center is inside a
   structure (unloaded at y=-34)". Fresh v7 terrain took 5–7 s to emerge.
3. Wait for `towns_api.writer()` to be nil (with `core.after`, up to 180 s, then fail
   `towns_busy`), as `towns/docs/roads_integration.md` prescribes.
4. `plan = settlements.create_site_plan(maxp, minp, pr)`. **maxp comes first.**
   Pass minp/maxp = candidate ±40 in x/z, with `maxp.y` = road-end y + 40 (the planner
   searches down from `maxp.y`). `pr = PseudoRandom(hash of the road-end key)`. A
   false or nil result means "no village here": try the next candidate.
5. Filter the plan. Drop any building whose footprint, widened by 3, contains a
   stored road column (`growth:road_columns`). The footprint is corner `pos` plus
   `hwidth`/`hdepth` from `settlements.schematic_table`, swapped for 90/270 rotations,
   as in `village_terrain.footprint`. If the belltower would be dropped, treat the
   candidate as failed.
6. Compute `vol = living_villages.terrain.volume(plan, settlements.schematic_table)`,
   emerge `vol` (it was already loaded: 1–8 ms in the trial), and re-read the road
   columns in `vol` as protected runs (`roadside_sites.protected_runs`).
7. Save `state = "building"` with the belltower origin. Then, in the same callback,
   with no yield:
   `living_villages.terrain.terraform(plan, pr, {schematic_table = ..., protected = runs})`,
   `settlements.paths(plan)` (Living Villages makes this a no-op), and
   `settlements.place_schematics(plan, pr)`. Placement is asynchronous: each building
   is placed from an `emerge_area` callback.
8. Save `state = "pending"` and release the job slot. Poll for publication (below).

Server stall (observed): planning took 15–149 ms and terraforming 109–1058 ms in a
single step. Natural village generation stalls the server the same way. This is
acceptable at one spawn per road end.

Runner-up: call `settlements.terraform` instead of steps 5–6, exactly as
`build_a_settlement` does. It is simpler, and the trial showed cobble-family roads
intact. It loses because mud-brick roads get overwritten, and the protected path
reuses code that already exists in Roads. It would win only if Roads dropped the
mud-brick family.

## Site offset rule

Define f as the road's `local_heading`, rounded to its dominant cardinal, and l as
the left-hand perpendicular. Candidates are tried in order, and the first plan wins
(at most 3 `create_site_plan` calls):

- `stopped`, from the road end E: `E + 24f`, then `E + 8f + 32l`, then `E + 8f − 32l`.
- `terminal` (dock), from the dock tip E, which is the stored endpoint: `E − 40f + 32l`,
  then `E − 40f − 32l`. The dock runs at most 14 nodes from the shore, so these
  points are inland and beside the arriving road, never on it or out over the water.

The Living Villages planner moves the belltower up to 32 blocks if the centre is
water or uneven (observed: 31 blocks off an ice centre). It also refuses outright
when the centre column itself holds a structure, which is why no candidate sits on
the road line. Village extent: buildings reached 36–61 blocks from the hall
(120 blocks from the candidate in the relocated case). Living Villages draws the
radius as 64 or 80, plus building size. Ahead-of-end placement lets the village
wrap around the last stretch of road. Buildings kept 5–22 blocks clear of cobble
roads.

## Living Villages record and how to find ours

`village_records.lua` publishes when the belltower's placement callback finds
`mcl_bells:bell`. The record id is `"v1:" .. belltower plan pos`, and the record
carries `tower_origin`, which is the same position. In every trial village the
record existed at the 5 s check, and its id matched the one predicted from the plan.

To tie the record to our attempt, call `village_adapter:nearby(tower_origin, 16, 5)`
and match `record.tower_origin` against the stored origin. This uses only documented
fields; ids are documented as opaque, so don't parse them. Poll at +5 s, +30 s and
+120 s. If the record has not appeared by then, leave the attempt `pending` (it
still counts for spacing) and log it.

## Failure rate (trial, simulated road heading +x, centre 24 ahead)

| World | Sites | Planned and built | Failures |
| --- | --- | --- | --- |
| flat | 1 | 1 | none |
| v7 seed 226 (Towns automatic on) | 6 | 2 | 3 water/ice centres, 1 returned false in 0 ms with no Living Villages log line (Towns guard suppression, inferred) |
| v7 seed 7 (Towns off) | 8 | 5 | 3 water centres ("no belltower site within 32") |
| v7 seed 7, protected path, Towns automatic on | 7 | 5 | 2 water centres |

Every site with a land centre and no Towns activity produced a plan. The failures
came from open water, which is exactly why dock ends need the inland offset.
A false or nil return from `create_site_plan` is the only signal Roads gets; the
reason appears only in the Living Villages log. Record `code = "no_site"`.

## Spacing centres (for #228)

| Kind | Source | Centre |
| --- | --- | --- |
| Living Villages village | `village_adapter:nearby(E, 150, 50)` | `record.bell`; a truncated result means unknown |
| Towns settlement, complete | `towns_api.settlements(E, 150)` | `center` (published, verified in `towns_api.lua`) |
| Towns settlement, building / interrupted / unsupported | `towns_api.exclusions(E ± 150)`, items with `kind = "settlement"` not returned by `settlements()` | **Not published.** Use the midpoint of the item's single reservation-envelope rect (inferred: the envelope is the plan widened evenly) |
| Possible Towns site | the same `exclusions()` call, items with `kind = "candidate"` | **Not published.** Use the midpoint of `max_rect`, which is the plan rect ± H (`auto_bounds.lua:433`), so it is about the site centre |
| Pending spawned village | spawn store, states planning/building/pending | belltower origin, or the candidate centre before planning |

Querying `exclusions` with the rect E ± 150 is enough: any item whose midpoint lies
within 150 blocks overlaps that rect. If `available()` is false, the result is
`too_many`, or the call raises an error, treat the answer as unknown and skip the
spawn. If Towns is absent, it contributes nothing.

Gap: `towns_api` exposes possible sites only while they are live candidates in the
current session (contacted or inspecting). Lattice sites that were never contacted
are not exposed at all. This is acceptable. Towns activates a site only on freshly
generated chunks (guarantee G1), and the Towns guard inside `create_site_plan`
already refuses a village that overlaps an accepted town or an inspecting candidate.

## Interaction with Living Villages and Towns

- Living Villages hooks run unchanged: the site planner with church reservation, the
  smoothing terraform, the no-op paths, the ground layer and loomless-house wrappers,
  and record publication. Every trial village logged "village planned … church" and
  "smoothed …", then published. Path wear converts only `dirt_with_grass`, so it never
  touches road blocks.
- The Towns guard (`towns/src/auto_villages.lua`) wraps `create_site_plan`. It
  returns false silently when the village's reach overlaps an accepted town envelope
  or a candidate being inspected, and it declines other overlapping candidates for
  the session. This is the behaviour we want, and it needs no Roads code. It does
  not check `writer()`, so step 3 stays. With Towns automatic mode on, `writer()`
  was busy (phase `loading`) at 5 of 7 sites right after our emerge, because the
  emerge itself generated fresh chunks. Expect that wait to happen often. (The
  trial did not wait; the planner declined the contacted candidates and the
  builds still succeeded.)
- Roads growth: hold the shared job slot from the emerge through the
  `place_schematics` call, as roadside does. Buildings that are placed after the slot
  is released are covered by the record's bounds once it is published.
- Village departures (player-proximity driven) pick up the new village like any
  other.

## Where it lives in Roads

- `src/village_spawn_sites.lua` (pure): candidates from the road end, the plan and
  emerge boxes, the building filter against road columns, and
  `axis_for_heading(heading)` (dominant x gives `"NS"`, otherwise `"EW"`).
- `src/village_spawn_store.lua` (pure, durable): the record below.
- `src/village_spawn_service.lua` (construction; engine injected like
  `roadside_service`): queue (max 8), job slot, emerge with timeouts, Towns writer
  wait, the calls above, and publication polling. An optional `gate(road_end)` lets
  #228 inject the spacing check, which runs inside the job just before planning so it
  sees pending villages.
- `src/village_spawn_spacing.lua` (#228, pure): the table above.
- Trigger (#228): `ops.on_road_ended(road_id, info)` in `growth.lua`, called after a
  successful save, wrapped in `pcall` like `on_segment_built`.
- `init.lua` wiring and `roads_village_spawn (Spawn villages at road ends) bool true`.

Roads does no terrain survey of its own here. The Living Villages planner reads the
ground, the sites module only does geometry, and the service only constructs.

## Durable record (`village_spawn/v1`)

```lua
{schema = 1, ends = {
  ["<road_id>@<revision>"] = {
    state = "planning" | "building" | "pending" | "published" | "failed",
    kind = "stopped" | "terminal",
    road_end = {x, y, z}, heading = {x, z},
    axis = "NS" | "EW",              -- departure axis, perpendicular to the arriving road (#229)
    centre = {x, y, z},              -- candidate centre; becomes the belltower origin once planned
    tower_origin = {x, y, z},        -- set when state becomes "building"
    village_id = "v1:...",           -- set on publication, copied from the record
    code = "no_site" | "towns_busy" | "emerge_timeout" | "terraform_failed" | "interrupted" | ...,
    reason = "...", created = <os.time()>, updated = <os.time()>,
}}}
```

- Key: `road_id@revision`. A stopped road can later be retried and grow again,
  which gives it a new end and a new key.
- A key that is present is never attempted again. Save `planning` before the
  emerge, `building` before terraforming, and `pending` after placement.
- On restart: `planning` becomes `failed` with code `interrupted` (nothing was
  written). `building` becomes `pending`, because a half-built village still
  reserves its spacing.
- Bound the store at 1024 ends. An unreadable document disables the feature and is
  never overwritten, as `village_departures/v1` does.

## Risks

- Lag: a stall of up to about 1 s when a village is built. Accepted.
- Skirt smoothing next to a protected road can leave a small step beside the road.
  This is cosmetic.
- Every candidate fails at road ends among water or mountains. Accepted: the road
  stays a dead end.
- Our emerge can trigger Towns activation, mapgen villages, or structures in fresh
  chunks. The writer wait and the Towns guard cover Towns. A mapgen village nearby is
  rare and harmless.
- Not checked: a road on a bridge more than 40 blocks above the village ground,
  which is outside Living Villages' structure scan band. The protected terraform and
  the filter still cover its columns. Also not checked: player-protected areas,
  because `place_schematics` does not consult `is_protected`.

## Ticket adjustments

- **#227**: Terraform through `living_villages.terrain.terraform` with protected road
  runs, after the road filter, instead of `settlements.terraform`. Keep
  `create_site_plan`, `paths` and `place_schematics` from `settlements`. The input
  needs the end kind and heading; a dock end uses its tip plus the heading. Take an
  injected `gate()` for #228. Engine-trial acceptance: reuse `tools/village_spawn_trial`
  ideas with the real growth store.
- **#228**: Hook only live transitions: the non-reopen stop in `release_zero` and
  terminal publication. Restart `convert()`, which turns interrupted planning into
  `stopped` with code `interrupted`, must not trigger anything; this also means no
  backfill. State in the ticket that possible Towns sites are the live candidates
  only, and that the centres of building towns and candidates are envelope midpoints.
  The spacing check runs inside the spawn job, not at enqueue.
- **#229**: The override should be looked up by the published record, matching
  `record.tower_origin`, not only by id. The spawn store knows the origin before the
  village publishes, so departures can never persist `axis_for(id)` first. Suggested
  injection: `axis_override(record) -> "EW" | "NS" | nil`, consulted only when no
  axis is persisted yet.

## Trial evidence

`python3 tools/village_spawn_trial/run.py …` (Luanti on macOS, VoxeLibre
`mineclone2`, Living Villages and Towns from the user mods directory):

| Run | Built | Published | Road nodes changed | Min gap building to road |
| --- | --- | --- | --- | --- |
| flat, cobble, settlements.terraform | 1 | 1 | 0 | 5 |
| v7 226, cobble, settlements.terraform, Towns on | 2 of 6 | 2 | 0, 0 | 22, 8 |
| v7 7, cobble, settlements.terraform | 5 of 8 | 5 | all 0 | 5.8–9.2 |
| v7 7, mud bricks, settlements.terraform | 2 of 3 | 2 | **54, 12** | 0, 1 |
| v7 7, mud bricks, filter + protected terraform | 2 of 3 | 2 | 0, 0 | 2 and 1 buildings dropped |
| v7 7, cobble, filter + protected terraform, Towns on | 5 of 7 | 5 | all 0 | 0 dropped |

Living Villages structure classification observed in the engine: cobble, its slab
and stair, mossy cobble, stone brick, mossy stone brick, smooth red sandstone, and
polished andesite and granite count as structures. `mcl_mud:mud_bricks` and
`mcl_core:grass_path` do not.
