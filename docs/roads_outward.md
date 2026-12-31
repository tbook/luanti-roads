# `/roads_outward`: seeded outward roads (#35, #74)

Status: code complete, pure-tested, and engine-trialled once for the four-direction
behaviour (section 7). Parts of the in-game behaviour remain unverified; section 7 lists
exactly what was and was not observed.

Depends on the outward-road service and Towns adapter in
[`outward_road_service.md`](outward_road_service.md) (#34) and the Towns contract
in `../towns/docs/roads_integration.md` (`towns_api` version 1).

## 1. Command

```
/roads_outward [all|list|gate <exit-id>|paths]
```

- Requires the `server` privilege, like every Roads command.
- With no arguments or `all`, plans one outward road for each of north, east,
  south and west (section 2a) from the nearest open settlement whose plan can start at
  least one direction (minor exits count), and runs the planned directions one at a
  time through the shared slot, aligned directions first, then turns. Each direction is
  planned from one exit: an exit facing it, or a turn from a perpendicular exit.
  Minor exits (postern, opening) can be used. Four is a cap: other open exits get no
  road from `all`.
- A direction gets at most **four attempts** per run: its best exit, then up to three
  fallbacks, each planned without any exit that failed. An exit whose attempt failed is not
  offered again in the same run, to any direction. A failed direction does not stop
  the run. Directions already served by an earlier road (built, partial, building, or
  interrupted with possible writes) are not planned again, and an interrupted road
  with unknown writes keeps its direction and exit reserved ("uncertain").
- `list` shows each published exit with its eligibility, then the per-direction
  plan, for example `N: planned from exit +z:1534:-282 (aligned).`,
  `S: planned from exit -x:1451:-336 (turn).`, or
  `E: unavailable (exits_used) - candidate exits were assigned to other directions.`
- `gate <exit-id>` attempts just that major exit, facing its own direction, with no
  turn and no assignment. Selection chooses the nearest settlement with a usable major
  gate. It does not search farther to find a matching ID. Minor exits are refused by
  `gate`, and an exit already reserved by a road is refused with its state. Use it for
  the gates the four-direction plan did not use (extra gates). The road counts as
  serving the direction the gate faces, so a later `all` will not plan that direction
  again. If no settlement has a usable gate, `list` shows the nearest open
  settlement's exits.
- `paths` gives each leftover exit of the nearest settlement one try at a local path
  (section 9). It needs at least one built main road in that settlement.
- The command may generate terrain and automatically builds roads; no endpoint
  selection or build step is needed. The summary gives each direction's final status
  and reason (served, uncertain, unavailable with the plan code) and each attempted
  gate's outcome. Built, partial, interrupted with uncertain writes, claimed, and
  unreadable reservations remain protected. More than 64 published exits are refused.
- The run is memory-only: cancellation stops the current gate and the rest of
  the run, and a server restart never resumes the remaining directions automatically.
  The per-run attempt counts and the failed-exit exclusions are lost with the run: a
  later `/roads_outward` can deliberately retry a direction that failed without writes.
  What was built persists in the outward store and is honoured by the next plan.

Related commands, extended for outward work:

- `/roads_status` shows the active outward operation (for any `server` player)
  or the current run, its outcomes and the per-direction plan. When idle it
  shows your most recent run in this server session, or the job holding the slot.
- `/roads_cancel` cancels an active outward operation when one is running, and
  releases the shared slot. It also cancels an active growth job.
- `/roads_preview` shows the centreline of your last outward road that reached commit (building, built, or failed after commit),
  using the existing preview renderer.

## 2a. Four-direction assignment (`src/outward_cardinal.lua`, pure, #74)

Directions are N=(0,+1), E=(+1,0), S=(0,-1), W=(-1,0); **`+z` is north**, as in
`src/towns_adapter.lua` and `src/connectors.lua`. Only exits with a cardinal outward
direction and a known source (`wall_gatehouse`, `street`, `wall_postern`,
`wall_opening`) are supported; others are listed as unsupported with a reason and never
assigned.

Inputs: the settlement centre, normalized exits, each exit's state (`open`, `tried`,
`claimed`, `active`, `unreadable`), the stored operations, and the attempts so far per
direction. Output: per direction an `assigned`, `built`/`partial`/`building`
(served), `interrupted`/`uncertain`, or `unavailable` result, and an execution order.

1. **Existing operations fix directions.** A reserving operation (built, partial,
   building) serves its assigned direction (or, for a `gate` road or an older record
   with no assignment, the exit's facing). An interrupted operation with unknown writes
   is "uncertain" for its direction. Its exit is reserved either way. If several exits
   claim one direction, served beats uncertain, then the smaller exit id: the loser
   stays reserved and serves nothing. A fixed direction is never re-planned.
2. **Attempts.** A direction with four attempts already used is
   `unavailable (attempts_exhausted)`.
3. **Candidates per remaining direction.** Open, supported, unreserved exits that are
   not opposite the direction (an exit facing away is never used: `opposite` exits are
   unused). An exit is **aligned** if it faces the direction and a **turn** if it is
   perpendicular. Candidates are ordered, and only the best **four** are kept:
   - aligned first, then major before minor, then nearest the centre line across the
     road (the lateral offset of the exit anchor from the settlement centre);
   - turns after, furthest forward along the direction first (largest projection of
     anchor minus centre on it), then major before minor;
   - the exit id as the final tie-break.
4. **Search.** Exhaustive over at most 5^4 combinations (each direction takes one
   candidate or none, exits distinct). The winner serves the most directions, then
   uses the fewest turns, then has the least summed turn deficit (how far back the
   chosen exits lie), then the smallest keys in N, E, S, W order. The result is
   deterministic and independent of input order.
5. **Unavailable reasons** for a direction with no pick: `exits_used` (its candidates
   went to other directions), `blocked` (usable exits are claimed, active or
   unreadable; temporary), or `no_exit_for_direction` (no open supported exit faces or
   turns toward it; the reason lists opposite-facing, in-use and unsupported exits).
6. **Execution order:** aligned assignments first, then turns, each in N, E, S, W order.
   Aligned roads go first so they claim their exits before any turn is attempted; the
   next step recomputes the plan from the stored operations, so a failure re-plans
   the remaining directions (a failed exit becomes `tried` and cannot serve any
   direction again in that run or automatic entry).

## 2. Selection policy (`src/outward_policy.lua`, pure)

The policy runs synchronously before the service is called. It never starts work
and never touches the service lifecycle. It validates one exit and draws targets for
it; which exit serves which direction is decided first by the cardinal planner
(section 2a), which passes the chosen `exit_id` and the `assigned` direction in.
Without those inputs (`gate <exit-id>` and older callers) the policy picks the first
eligible major gate and aims it along its own facing, exactly as before.

1. **Settlement.** Completed settlements are listed with
   `towns_api.settlements` within **512 horizontal nodes** of the requester (by
   the adapter's `nearby`, which returns at most 32). They are considered
   nearest first, with ties broken by settlement id. Settlements that are
   `unreadable` or `active` are skipped and reported; a built road no longer
   blocks a settlement. Among open settlements, the nearest one with an
   eligible major gate is chosen.
2. **Exit.** Open settlements' exits are considered in id order. Towns publishes
   no major/minor flag, so Roads derives "major gate" from the exit's published
   `source` (`policy.is_major_exit`): `wall_gatehouse` and `street` are major;
   `wall_postern` and `wall_opening` are minor. Without `exit_id`, minor exits are
   skipped and the first major exit that normalizes (`towns_adapter.exit`) and is
   `open` for the service is chosen. With `exit_id` (set by the four-direction
   planner), only that exit is considered and a minor exit is allowed. Built,
   partial, interrupted, claimed or uncertain exits, and unsupported exits, are
   skipped and reported with the reason. No exit is invented, and four cardinal
   gates are not required. `policy.exits({settlement, exit, eligibility, exit_id?})`
   returns the eligible exits and the skipped ones with reasons without starting
   anything. If no exit is usable, selection continues to the next
   open settlement. If none has a usable exit, the command reports
   `no_usable_exit` with the checked settlement and exit reasons, including
   settlements with no published exits.
3. **Nominal planning landing.** The first node beyond the exit's built length,
   on the lateral centre of its columns:
   `anchor + (length + 1) * direction + centre * lateral`. `centre` is the
   rounded midpoint of the exit's lateral offsets.
4. **Candidates.** Up to four integer targets, in generation order:
   - distance from the nominal landing in **64 to 128** nodes;
   - **aligned** (assigned direction equals the exit's facing, or none given): within
     **45 degrees** of the exit's outward direction, checked exactly in integer
     arithmetic after rounding. **Turn** (assigned direction perpendicular to the
     exit): the bearing from the landing to the target lies **45 to 80 degrees** from
     the exit's direction, toward the assigned direction (float test, drawn uniformly
     in that sector). So a turn target lies beyond 45 degrees, never straight along
     the exit, and never 90 degrees or more. An assignment opposite the exit is
     refused (`opposite_direction`);
   - outside the source settlement's footprint, meaning its published `outline` (or `core`
     when none is published) and `structures` rectangles (the unbuilt outskirts belt of the reservation is
     allowed);
   - requested separation (anchor to target) at most **192** nodes;
   - resolved separation bounded by `distance + 11 + 3 <= 192`. The 11 covers the
     start moving to its landing, and the 3 covers the goal snapping.

   A draw that breaks any bound is dropped and another is drawn, up to 64 draws.
   Nothing is clamped or relaxed. If no candidate survives, the command reports
   `no_target`.

   **Departure cone.** Independently of how targets are drawn, a road that starts
   from a published exit may only leave its landing along the exit's outward
   heading or the two neighbouring 45-degree headings (three of the eight grid
   headings, `departure_headings` in `src/planner.lua` and `src/connectors.lua`). The
   planner's root expansion and the connector's landing check both enforce it.
   The road therefore leaves the gate within +-45 degrees of the gate heading and
   makes its turn later, which the 45-80 degree turn targets need: they are reached
   by the road bending after the exit, not by starting sideways. Other starts keep all eight headings. Arrival
   (the connector end of a growth attachment) is unchanged.

5. **Randomness.** A local Park-Miller generator, seeded from
   `world seed | settlement id | exit id | policy version (1)`, followed by
   `|turn:<N|E|S|W>` for a turn so that aligned draws are unchanged. It never reads or
   changes `math.random` or any shared state. A given identity, seed and exit
   geometry always produce the same targets. The world seed is used as the text
   Luanti reports (`core.get_mapgen_setting("seed")`), up to 64 characters and
   without `|`. It is never parsed as a double, so 64-bit and negative seeds are
   exact. Numbers are accepted only when a double holds them exactly (up to
   2^53).
6. **Persistence.** The chosen inputs (`version`, `seed`, requester, settlement
   distance, direction, assigned direction and relation, nominal landing, distance
   range, angle, draw count) are
   stored in the operation's `policy` field. The service persists it verbatim.

The chosen operation then goes through the unchanged service: survey budget,
Towns writer waiting, endpoint resolution, search, composition, durable
`building` record, durability wait, and construction. Its aggregate retry
budgets (96 chunks, 150,000 expansions) apply.

## 3. Reported outcomes

Every failure is a single clear line with a code. Examples:

| Situation | Code | Notes |
| --- | --- | --- |
| Towns mod absent | `towns_unavailable` | Village departures are unaffected. |
| Unsupported `towns_api` version | `towns_unsupported` | |
| Registry unhealthy | `towns_unavailable` | |
| Nothing open within 512 nodes | `no_eligible_settlement` | If none is found nearby, the plain text. If some are found but all are skipped, lists each settlement and why (built road, in progress, unreadable record). |
| No open settlement has a usable exit | `no_usable_exit` | Lists each checked settlement exit and why; at most 32 settlements are checked. |
| No seeded target survives the bounds | `no_target` | Reports the settlement and exit. |
| Operation or slot busy | `busy` | Also when another road job holds the slot. |
| Built or uncertain prior work | `already_reserved` | Only reachable on a race; selection avoids it. |
| World seed unreadable | `unavailable` | No work is started. |
| Blocked terrain (every target) | the last attempt's code, e.g. `bounded_no_route` | Each attempt is listed in `/roads_status`. |
| Exit has no seeded target for its assigned direction | `no_target` | The exit is tried, the direction's attempt is spent, and a fallback exit may be planned. |
| Assigned direction opposite the exit | `opposite_direction` | The planner never assigns this; policy refuses it if forced. |
| Direction already has four attempts | `attempts_exhausted` | Per direction, plan status `unavailable`. |
| Direction's candidate exits went to other directions | `exits_used` | Plan status `unavailable`. |
| Usable exits are claimed, active or unreadable | `blocked` | Temporary; automatic roads wait and retry (section 8). |
| No open supported exit faces or turns toward the direction | `no_exit_for_direction` | Lists opposite-facing, in-use and unsupported exits. |

Per-direction results are shown by `list`, `/roads_status`, the run summary, and
`/roads_outward_auto status`. A direction is `served` (a road was built, partly built or
is building), `uncertain` (interrupted with unknown writes: protected, not re-planned),
or `unavailable` with one of the plan codes above or the failing operation's code
(for example `bounded_no_route`).

On success the reply names the first operation, settlement and gate. Status reports each gate and its outcome, and the active operation includes its targets.

`/roads_status` (for an active or most recent outward operation) shows:

- the operation id, state and stage (`planning`, `surveying`, `waiting_towns`,
  `resolving`, `searching`, `composing`, `committing`, `durability_wait`,
  `building`), and whether it is persisted;
- settlement, exit and requester, the targets, and the target currently tried;
- each attempt's target, outcome and reason;
- the chosen road: requested and resolved target, terminal, and metrics (length,
  ascent, descent, max grade, turns, cuts, fills, writes);
- route geometry: the landing, the outward direction, the number of centreline
  nodes, up to eight waypoints (the start, about every 16th node, and the end,
  or eight evenly spaced nodes when a route is longer), the terminal and its
  heading as a direction vector;
- aggregate metrics: distinct chunks and chunk requests, expansions, survey and
  search seconds, longest slice, peak states and heap entries, and any exhausted
  shared budget with its limit and observed value;
- writes (`none`, `unknown`, `some`, `all`), construction pause, cancellation
  and the precise error with its position, limit or observed value where
  applicable.

The live aggregate was previously empty until commit. The service's status now
reads the running aggregate (`src/outward.lua`, `summarize`).

## 4. Coverage

Pure Lua 5.1, run with `lua5.1 tests/run.lua` (about 2 minutes):

- `tests/outward_policy.lua` (12 tests): nearest choice, identity ties and input
  order, blocked records, horizontal radius (inclusive at 512, y ignored), exit
  order with reserved and unsupported skips, no fall-through to another
  settlement, candidate bounds for every direction, shape, and width against an
  independent float oracle, reservation rejection, reproducibility, seed and exit
  sensitivity, count prefix property, global `math.random` unchanged, invalid
  requests and caps, `no_target`, exact separation limits, persisted policy,
  realistic 64-bit and negative seed text (reproducible, distinct per seed,
  refused when a number cannot be exact, `|` and over-length refused).
- `tests/outward_command.lua`: privilege and help text, online
  player, unreadable seed, Towns absent and unsupported, a multi-gate run with live status, failed-gate continuation, selection and retry,
  claims, cancellation and restart, repeat refused after built, busy against another
  plan and against an outward run, no eligible settlement beyond the radius, a
  partial exit skipped, cancellation with the exit reopened, blocked terrain
  with per-attempt report and zero writes, presentation of budgets and
  positions, bounded route geometry (at most eight waypoints, start and end
  included, terminal heading), the outward preview fallback, and a 64-bit seed
  through the command path. The command, service, store, adapter and job slot are real. Only
  the terrain pipeline is scripted.
- `tests/outward_cardinal.lua` (#74): the assignment on towns with four facing gates, minor
  exits only, a turn from a differently facing gate, too few or unusable exits, competing
  claims, tie-breaks and input-order independence, existing operations (served,
  uncertain, bare), attempts, and failure reporting. `tests/outward_policy.lua` covers
  the turn sector and its seed, `tests/connectors.lua` and `tests/outward.lua` the
  departure cone and served directions, `tests/outward_auto.lua` per-direction
  orchestration and restart, and `tests/outward_command.lua` the four-direction
  manual run.
- `tests/towns_adapter.lua`: `nearby` keeps Towns order, drops incomplete or
  malformed records, returns copies, and classifies unavailable and unsupported.

Developer-run mutation checks, in a scratch copy and not independently verified:
reverting the live aggregate, widening the angle draw without the check, using
`math.random`, reversing the identity tie break, making the radius exclusive,
removing the reservation check, and removing the outward busy pre-check were each
reported as caught by at least one of these suites. A reviewer should rerun them
before relying on them.

**Not covered by tests:** real Luanti (mod storage commit timing, emerge,
`core.get_mapgen_setting("seed")`, chat command behaviour, protection owner
interaction) and real VoxeLibre geometry.

## 5. Limitations

- **Towns returns at most 32 settlements** per query. If those are all blocked
  or have no usable exit, the command reports the checked settlements even if a
  farther open settlement exists.
- **Targets ignore Towns exclusions at selection time.** Only the source's
  footprint (outline or core, and structures) is checked when generating targets. Exclusions, other settlements
  and the connector's own rules are enforced later by the service's overlay,
  endpoint resolution, and build guard.
- **Route geometry is a sample, not the full world view.** `/roads_status` shows
  the landing, up to eight centreline waypoints, the terminal and its heading.
  The preview shows the full centreline and the preserved approach and transition
  connector geometry at the exit for the requester while the server retains that
  operation in memory. Connector preview data is not persisted and is unavailable
  after a server restart. It does not inspect later world changes; the journey must
  still be checked on foot.
- **Memory-only "last request".** `/roads_status` recalls the settlement a player
  last requested only for the current server session. Other players' finished
  runs are reachable through `roads.outward:status(settlement_id)` (Lua), not
  through a command.
- **Retries are explicit and deterministic.** Each `/roads_outward` repeats
  selection with the same identity, so unchanged terrain produces the same
  targets and probably the same failure. Nothing retries automatically.
- **Per-exit reservations.** A built, partial or uncertain road blocks its own exit.
- **Versioned targets.** Changing `policy.VERSION` changes every target for every
  settlement.
- **Four directions at most.** Extra published exits get no road from `all` or from
  automatic roads. Use `gate <exit-id>` for a major extra gate; minor extras cannot be
  forced.
- **Opposite exits are unused.** An exit facing away from a direction is never used
  for it, so a town whose only exits face one way serves at most that way and the
  two perpendicular directions.
- **Turns are bounded, not guaranteed.** A turn target lies 45 to 80 degrees from the
  gate and 64 to 128 nodes out, and the departure cone keeps the first edge within 45
  degrees of the gate. Terrain may defeat it (`bounded_no_route` and friends); a
  direction then falls back once, and otherwise is reported unavailable.
  The road's net bearing is toward the assigned direction only approximately.
- **Towns exclusions are not known to target drawing.** A turn target may fall in
  another settlement's reservation; the service rejects it later.
- **Attempt budget.** Four attempts per direction, sixteen starts per settlement.
  Manual attempt counts are memory-only; automatic ones persist.
- **No backfill.** Settlements completed before four-direction roads existed are never
  planned automatically (completion tracking, section 8). The manual command can still
  plan them. Roads built earlier by the major-gates-only logic count as serving the
  direction their exit faced.
- **Assignment is not globally optimal for terrain.** It is deterministic from exit
  geometry only; it does not know which exit's terrain is easier.

## 6. Trial procedure (for a human, disposable world)

Record the outputs of each step. Do not treat this document as evidence that a
trial has passed.

**Setup**

1. Create a disposable VoxeLibre world with Towns and Roads enabled. Note the
   world seed from the world's creation settings (or `map_meta.txt`).
2. Explore until an automatic Towns settlement completes. It must be published
   (`towns_api.settlements` lists it). Confirm with server Lua if available, for
   example `/lua return towns_api.settlements({x=0,z=0}, 512)`.
3. Note each published exit (id, direction, width, length, profile kind: flat
   full-block or graded stair/slab).

**Sloped exit, then flat exit**

4. Stand within 512 nodes of the settlement and run `/roads_outward` once. Record
   the reply: settlement id, exit id, requester distance and targets.
5. Repeat `/roads_status` until the stage is `building` or the state is terminal.
   Record stages and times.
6. On completion, record from `/roads_status`: chosen target (requested and
   resolved), terminal, length, ascent, descent, max grade, turns, cuts, fills,
   writes, chunks, expansions, peak states and heap, survey seconds, search
   seconds, longest slice and pause seconds.
7. Walk the road from the exit to the target. Check that it is continuous,
   that the approach orientation and stair/slab supports at the exit match what
   the settlement built, and that no settlement structure was cut.
8. Repeat with a second settlement or exit of the other kind, so that both a
   sloped (stair/slab) departure and a flat full-block departure are inspected.

**Repeat and restart**

9. Run `/roads_outward` again on the same settlement. Once every major gate
   has a road it must be refused with `no_usable_exit`, naming each gate and why
   it was skipped (for example `reserved (outward road built)` or `minor`).
   Record the replies.
10. Restart the server during `surveying` or `building`. After restart,
    `/roads_status` must show the operation as interrupted (with writes
    `none` or `unknown`) and must not replay the build. Record the state. A
    `building` record with unknown writes reserves its exit only.

**Blocked terrain**

11. In a second disposable world, surround one exit with obstacles (stone walls)
    that make every target unreachable, or raise a cliff across the approach.
    Run `/roads_outward`. Expect `bounded_no_route` (or `earthwork`, `clearance`
    or `grade`) reported for each attempt, and the error precise. Record the
    reply, the attempts, the chunks and expansions.
12. Confirm zero writes: no road or cobblestone appears near the exit, and the
    status reads `Writes: none`. Repeat `/roads_outward`: the exit is open again
    and the same failure is expected.

**Four directions (#74)**

13. In a town with minor exits or exits not facing every direction, run
    `/roads_outward list`. Record which exit each of N (`+z`), E, S, W was planned from and
    whether it is aligned or a turn, plus the reason for any `unavailable` direction.
14. Run `/roads_outward` (or let automatic roads run). For each built road check, in
    the world, that it leaves the exit within 45 degrees of the gate heading, that a
    turn happens outside the walls, that it ends towards its assigned side, and that no
    town structure or town road changed.
15. Run `/roads_outward` again: served directions must not be planned again and any
    failed direction must report its code.

An automated, headless version of steps 13 to 15 for the automatic and manual paths,
using a real Towns settlement, is `tools/outward_trial/run.py` (see its docstring).

**Recording**

16. For every run record: world seed, settlement id, exit id, exit kind and
    width, chosen target, the metrics listed in step 6, the observed stages and
    times, any Luanti log lines starting with `[roads]`, and the server
    save-interval setting. Note anything that differs from this document.

## 7. Trial results

Section 7 records the 2026-11-17 single-gate run; section 7b records the 2026-12-04
four-direction trials. Anything not listed under "Observed" or in 7b has not been run
in the engine.

**Observed in Luanti 5.18, 2026-11-17, world Testlandia:**

- An automatic medieval town, `auto:-1:2` (center -326, 2556, town seed
  718373748), was published by Towns.
- The first `/roads_outward` selected exit `+x:-273:2554` (wall_gatehouse,
  width 4, graded cobble/slab profile). It failed with `no_target`, because
  targets had to lie outside the whole settlement reservation. This was fixed
  afterwards: targets now have to lie outside the source footprint only (core
  and structures), as section 2 describes.
- The second run built a road. The first candidate target (-166, 2482) resolved
  to (-164, 7, 2483). Metrics: about 144 nodes long, ascent 2, descent 9, turns
  10, cuts 18, fills 0, max grade 0.25, 691 writes, 2990 expectations, 1154
  expansions, 18 new chunks, survey 5.9 s, search 8.2 s.
- The player confirmed that the road looked good and connected to the exit.
- The road's landing was about 4 to 5 blocks sideways from the gate's centre.
  The cause is the landing candidate ordering in `connectors.landing_options`.
  This was fixed after the trial. The fix has not been re-run in the engine.
- A repeat `/roads_outward` was refused with `no_eligible_settlement`, which
  confirmed the repeat check. That run used the wording from before the
  per-reason presentation change, so the new wording has not been seen in the
  engine.
- The other published exits got no road in that run, by design at the time: one
  successful road per settlement. Since #41 each usable major gate may get one
  road; this has not been run in the engine.

**Not run in the engine (unit tests only; 7b adds failed-target reporting for real terrain):**

- A flat full-block exit.
- Deliberately blocked terrain (7b shows only naturally unreachable targets).
- Restart and replay safety.
- Storage-failure paths.
- Cancellation.

Pure or scripted unit tests cover parts of these (for example in
`tests/outward_policy.lua`, `tests/outward_command.lua`, `tests/outward_store.lua`,
`tests/outward.lua` and `tests/connectors.lua`). They are not evidence of engine
behaviour.

### 7b. Four-direction engine trials (#74 T7, 2026-12-04, Luanti 5.18)

Harness: `tools/outward_trial/run.py` (helper mod `tools/outward_trial/init.lua`). It makes a
disposable v7 world (private Luanti user directory, so no installed mod can override
the copies under test), copies the real Towns mod read-only, links this Roads checkout, and lets
the production Towns first-touch coordinator build a real medieval settlement
(`towns_auto_mode = on`). A scripted player (Roads sees it through
`core.get_connected_players` and `core.get_player_by_name` only) stands at the
settlement centre; no client connects. The same code path as in play then runs:
`roads_outward_automatic = true` with real Towns completion tracking (`auto` runs), or
the real `/roads_outward list`, then `all`, then `gate <id>` chat command functions (`manual` runs).
The helper then inspects each built road in the real world: the real service operation
record (exit, assigned direction, centreline), whether every centreline column carries a
cobble, stair or slab road node, a breadth-first walk over road columns (4-neighbours, step
at most 1 node) from the exit's outer row to the centreline end, the angle between the
road's first edge and the gate heading, the angle of the net displacement (start to
terminal) against the gate heading and against the assigned direction, and a before/after
comparison of every node in the settlement's published core and structures rectangles
(35,000 columns, `y` from centre-12 to centre+40).

Three real settlements (map seeds 2014, 7777, 31337; one run each unless noted; results are
deterministic, repeated runs on the same seed gave identical operations):

| Seed, settlement, mode | Direction | Exit (source, facing) | Result |
| --- | --- | --- | --- |
| 2014 `auto:1:-1` auto and manual | N | `+z:1534:-302` (gatehouse, N) aligned | built; net bearing 31.6 deg from N; first edge 0 deg from the gate; 36 centreline nodes all road; walk reached the end |
| | W | `-x:1455:-324` (postern, W) aligned | built after 3 target rejections; net 33.7 deg from W; first edge at the 45 deg cone limit; walk reached |
| | E | `+x:1614:-324`, then `+x:1614:-386` (wall openings, E) | `unavailable (attempts_exhausted)`; every target of both exits failed with `invalid_endpoint` ("approach support is missing or unsupported", "invalid requested goal ground"; Towns' own log for this town reports water at some wall approaches, and the requested targets probably fell in water, which was not checked) |
| | S | `-x:1451:-356` (gatehouse, W) as a turn | failed `invalid_endpoint: no natural landing fits the exit ... surface height 8.5 (landing ground y 8)`; no exit left, so `unavailable (no_exit_for_direction)`; the same gate, run aligned with `gate -x:1451:-356` in the manual run, fails the same way, so this is the gate's landing, not the turn |
| 7777 `auto:1:0` auto and manual | N | `+z:1380:400` (gatehouse, N) aligned | built; net 15.6 deg from N; walk reached |
| | W | `-x:1297:346` (gatehouse, W) aligned | built after one target rejection; net 21.8 deg from W; walk reached |
| | **S** | `-x:1303:316` (wall opening facing W, length 11) **turn** | built, first try; first edge 45 deg from the gate (cone limit), 59.3 deg net from the gate (inside 45-80), 30.7 deg from S; 34 centreline nodes all road; no centreline node inside the town footprint; walk reached the end |
| | E | `+x:1460:378` (opening), `+x:1462:316` (postern) | `unavailable (attempts_exhausted)`: `no natural landing fits the exit ... seam row ground heights ?,?` for both. The first column beyond each exit lies inside the settlement's own Towns exclusion (`towns_api.exclusions` at (1464, 378) and (1466, 316) returns `settlement:auto:1:0`), so those columns are unknown to Roads |
| 31337 `auto:1:0` auto (unwalled, `street` exits) | N | `+z:1374:585` (street, N) aligned | built; net 16.3 deg from N; walk reached |
| | **E** | `+z:1406:585` (street facing N, width 2) **turn** | built after one failed aligned attempt; net 47.5 deg from the gate and 42.5 deg from E; first edge 0 deg; walk reached |
| | S | `-z:1344:428`, `-z:1406:428` (street, S) | `unavailable (attempts_exhausted)`, no landing (`?,?` seam row) |
| | W | `+z:1344:585` (street facing N) turn | failed `invalid requested goal ground`; then `unavailable (no_exit_for_direction)` |

Observed in every run:

- The assignment shown by `/roads_outward list` before the run matched the first attempts
  (aligned exits for N and W, a minor exit turned for S in 7777). After a failure the plan
  was recomputed: a failed exit became `tried`, so an exit a failed direction used was not
  available to a later one (2014: the two E openings failed, leaving no exit for S's
  first choice, and S then took the W gatehouse, which also failed).
- Every built road left its exit within the +-45 deg cone: first edges of 0 or 45 deg from
  the gate heading, never beyond. The two turn roads that were built (7777 S, 31337 E) first
  bent more than 45 deg from the gate after 9 and 10 centreline nodes. The only other turn attempt (2014 S) failed at the exit. No centreline node lay inside the published core or
  structures rectangles (`nodes_inside_footprint` 0), so every turn happened outside the town.
- `/roads_outward_auto status` showed each direction's final result afterwards, for example
  `N: served by +z:1380:400 (aligned), 1 attempt(s) E: unavailable [attempts_exhausted], 2 attempt(s) ... S: served by -x:1303:316 (turn) ... W: served ...`
  (this per-direction listing was added in T7 after the first run, which showed only
  `Last: ..., complete`). Failure reasons per attempt were visible through
  `/roads_status` (manual) and in the stored operation records (automatic).
- Town damage: zero changed nodes in the footprint in both 7777 runs and the 31337 run.
  In the 2014 runs 63 to 72 columns changed, all `air` to `mcl_core:water_flowing`
  at the south-east corner (x 1626-1631, z -452..-457), more than 150 nodes from either
  built road: Towns' own water spreading, not Roads writes. No cobble, stair or slab
  node changed inside any footprint.
- Time: 285 to 375 s per settlement (2 or 3 built roads and 2 to 4 failed operations);
  individual surveys took about 15 to 50 s.
- The manual `all` (2014 and 7777) built the same roads as automatic from the same operations
  (deterministic), and `gate <id>` on the remaining open major gate (2014 W gatehouse) failed
  with the same landing error, reporting `failed ... invalid_endpoint` in the run summary and
  leaving the gate open for another try. `list` after the run showed served directions as
  `served by exit ...` and the failed ones as `planned` again (the manual plan has no memory
  of the earlier run's attempts).

Defects and notable behaviour found:

1. **Minor exits and street exits whose approach ends inside the settlement's own
   exclusion cannot be used** (7777 E, 31337 S). Two of three settlements lost a whole
   direction to the same symptom, and the failure text is `no natural landing fits the exit ...
   seam row ground heights ?,?`, which does not say the cause is Towns' own exclusion.
   This is a Roads/Towns geometry mismatch (published exit length versus
   exclusion), not a defect of the four-direction code. For 7777 E the exclusion was
   confirmed; 31337 S shows the same `?,?` symptom but its exclusion was not probed. This is
   a likely reason a town ends with fewer than four roads.
2. **The wall gatehouse `-x:1451:-356` (2014) never produces a landing**
   (`ends at surface height 8.5`, ground y 8), whatever direction. Not investigated.
3. A direction's fallback can take an exit another direction needed (2014 S). This follows from
   the documented rule (a failed exit is never offered again), not a bug, but means two failed
   directions can starve a third.
4. The automatic status did not list per-direction results after completion. Fixed in T7
   (`commands.auto_summary`, with a test).

Not validated by these trials:

- Restart or cancellation mid-run, in either mode; the claimed, active and unreadable waits.
- Growth claims on exits, the shared slot against another holder, and chain-guard behaviour.
- Flat full-block exits (all published exits here were graded), Roman towns, towns with four
  facing gates, a town with only one facing exit, and a settlement with more than one
  built road reservation before the run.
- Any client behaviour (real player walking, messages, particles). The walk is the helper's
  own search over real nodes, not a player.
- Whether a turn road's final bearing is useful in play: the net bearing was 30 to 42 deg
  off the assigned direction, as the 45-80 deg turn sector implies, not on it.

## 8. Automatic initial roads for newly completed towns (#42, #74)

Each newly completed town gets up to four roads (north, east, south, west), planned as
in section 2a. Module `src/outward_auto.lua`, wired in `init.lua`. Setting
`roads_outward_automatic` (boolean) is **default `true`**. Existing towns get nothing when it
first takes effect: the completion floor starts at the current head. With the setting off there
is no globalstep and no polling; `/roads_outward` is unchanged.

**Detection.** Roads requires the additive `towns_api.completion_head()` and
`completion_seq` contract from Towns issue #72. On enable, Roads saves the current
head before any player poll; settlements with a higher sequence are eligible,
including those completed before the first poll. Older or unsequenced settlements
are baseline. On an active restart the floor is retained. Starting with the setting
off or switching off clears it; switching on establishes a new floor, excluding
completions while disabled. Migrating existing Roads state establishes a fresh
floor, retaining seen and pending work; old Towns records without sequences are
never backfilled. Missing or unhealthy completion support pauses automatic work
and reports the problem; manual commands still work. If the initial head cannot
be saved, the eventual successful floor excludes completions that occurred while
tracking was unavailable. A head below the saved head
fails closed: restore matching world data, or deliberately switch off and on to
rebaseline after accepting that intermediate completions will not be backfilled.

Every 10 seconds Roads scans within 512 nodes of up to two players (at most 32
positions read), with at most 32 Towns results per scan. There is no global cursor:
a town is found only when a player returns within range and it appears in the
capped results. Dense clusters can hide more distant results. At 4096 seen ids
detection stops instead of forgetting old towns.

**Accepted work.** A new settlement id is added, in one storage write with the seen
set, to a persisted pending list (at most 16). When the list is full the town stays
unseen and is found again on a later poll; `deferred` in the status counts this.
Storage key `outward_auto/v1` holds the completion floor and last head, seen ids, pending entries (id,
centre, gates already tried, gates started) and the last result. Per-exit outcomes
remain in the outward store; an unreadable automatic state disables the feature
without overwriting it.

**Processing.** Once a second, when the shared job slot is free and a connected
player is within 512 nodes of a pending settlement, the next direction is chosen in
three steps, all recomputed from persisted facts (no per-run memory):

1. The cardinal plan (section 2a) is built from the settlement's exits, each exit's
   eligibility, the outward store's operations and the entry's per-direction attempts.
2. The first direction in its execution order (aligned assignments first, then turns,
   N, E, S, W within each) is started through `policy.select` with that exit and the
   assigned direction, then `service:start` (same slot, claims, caps and pipeline as
   the command). An exit that policy refuses for this direction is skipped for this
   step only and the plan is recomputed (at most 64 times).
3. The exit is recorded as tried and the direction's attempt count is incremented and
   saved **before** `start`, so no exit is attempted twice from one accepted
   settlement and no direction exceeds **four attempts**, even across a restart.
   `no_target` spends an attempt and the exit. An operation's result (built, partial,
   failed) is saved in the entry's per-direction record (`dirs[L]`: attempts, last
   exit, outcome, code).

Roads are built one at a time. Each direction gets its best exit, then up to three
fallbacks planned without the failed exits; a direction that still fails after four
attempts is reported unavailable and the next direction continues. At most 16 starts
per settlement (`auto.MAX_STARTS`). The settlement is complete when every direction is served,
uncertain, out of attempts or unavailable; its report lists every direction with its
status, exit, relation (aligned or turn), attempts and code. Partial or failed
directions are never retried automatically; use `/roads_outward`. Exits beyond the four
used are not touched; use `/roads_outward gate <exit-id>`. An administrator cancel
stops that settlement. Transient start failures (slot busy, Towns or storage
unavailable) wait 30 seconds, then retry, and the settlement is abandoned after 5 of
them.

**Restart.** Pending entries, their tried exits and their `dirs` records are persisted
in `outward_auto/v1`; entries saved before four-direction roads existed have no `dirs`
and start with empty records (their tried exits stay tried). After a restart the
next step recomputes the plan from the store, so a road that was `building` stays
reserved and its direction is served or uncertain. An attempt interrupted by the
restart is looked at once, before any new start (#243): the direction still says
`started`, and the store says what happened to that operation.

- **Interrupted with no writes** (a normal exit during survey, search, composition or the
  durability wait, or a crash during planning; also an attempt whose operation record was
  never saved) gives the attempt back: the exit is no longer tried, the direction's
  attempt and the start count go down by one, and the settlement's saved `restarts` count
  goes up by one. That save happens before the exit is started again, so a crash that
  repeats still counts. At most `auto.MAX_RESTARTS` (3) attempts per settlement are given
  back; after that the exit stays tried and the fallback gate is used as before.
- **Interrupted with writes `unknown` or `some`**, which includes a crash during the
  durability wait and a build that was running, keeps the exit reserved: it is never
  replayed and its direction is uncertain or served.
- **Finished before the restart but not collected** records its real outcome and is not
  retried.

`restarts` is optional in the saved entry, so documents saved earlier still load. In
worlds that already have such records, a pending settlement whose direction still says
`started` and whose operation was interrupted with writes `none` gets its attempt back
the same way. Interrupted/unknown records, and settlements already finished or served
by another gate in the meantime, are left as they are: there is no migration and the
world is not compared with the saved road.

**Log lines.** Each automatic outward road logs one line when it ends, with settlement,
side, exit, outcome and reason, for example
`outward road from auto:1:2 side S exit -z:10:20: failed (bounded_no_route: ...)`
(`action` level when built, `warning` otherwise), including operations found
interrupted after a restart, and a direction whose exit ended without an operation
starting (`no_target`, or `refused` by the service), once per exit. Exits skipped as unsupported are logged once per settlement
and session, with the reason Towns gave.

**No backfill:** settlements completed
before this change, or before the completion floor, are never planned
automatically; settlements that were pending under the major-gates-only logic simply
continue under the cardinal plan.

**Chain guard.** Roads cannot tell which town was caused by a road job, so it is
conservative. The module records the last time the shared job slot was held by ANY
road job (growth cycle, outward road, automatic road), sampled once a
second. A town first seen while the slot is held, or within 300 seconds
(`auto.QUIET`, generous because Towns completes in stages) after it was last held,
is still accepted but waits until a player is within 128 nodes of it. Completions
already present at an active restart and discovered later use the same guard,
because the previous session’s road-job timing is unknown. Roads also saves a
conservative sequence ceiling when the head advances during a road job or its
quiet window or after an interrupted head read/save, so delayed discoveries retain
the guard. This can guard an older
unseen completion that was unrelated to the job. Guaranteed:
such a town starts only with a player nearby, and road terrain loading alone never
triggers detection. Not guaranteed: a job shorter than the one-second sampling, or a
town completing more than 300 seconds after the job, is not recognised as
road-caused and is treated as an ordinary new town (player within 512 nodes).

**Blocked and unsaved states.** A town is reported complete only when no direction
is still waiting. Directions whose usable exits are claimed by growth, active or
unreadable (`blocked`) wait 30 seconds and retry, at most 5 times, then the town ends
as `blocked`. A cancel, drop or completion is saved
before it takes effect; if the save fails the town stays pending, starts no further
gate, and the save is retried. If storage stays broken across a restart the
unsaved cancel is lost.

**Admin.** `/roads_outward_auto [status|on|off]` (server privilege) shows enabled
state, seen/pending counts, completion floor and head, current gate, last result and
last problem, and pauses or resumes persistently. `off` clears the floor.

## 9. Local paths (#249, #250, `src/local_path.lua`)

A built local path reserves its exit, so the main roads should be tried first: `/roads_outward paths`
is refused while the settlement is still in the automatic outward queue, in its main phase or in its
automatic path phase (when automatic roads are on and not paused). Once both are finished, exits whose
main road failed are offered a path too.

`/roads_outward paths` takes the nearest completed settlement and gives each of its open,
supported exits one try at a **local path**: a short footpath from the exit to one of the same
town's built main roads (built, non-path operations with a stored centreline) or to the edge of
one of its outlying buildings (below). It is meant for the posterns and other exits the four main
roads leave bare.

- **One try per exit per run**, one exit at a time through the shared slot, in exit-id order.
  Exits that are reserved, claimed or unsupported are skipped, as is any exit when the town has
  no built main road and no outlying building in reach (96 nodes, Manhattan). Every skip
  and every outcome is one `[roads] local path ...` line in the log, and failure leaves the exit
  bare (open), so a later run tries it again.
- **Route.** A node-by-node bounded search (at most 20,000 expansions) from the first natural row
  beyond the exit's ramp, in the four cardinal directions, height changing by at most one node a
  step, at most 96 cells, no bridges and no water. It may wander. It ends when a cell is level
  with, and beside, a full road block of one of the town's main roads, or (building goal) when a
  cell is beside the building's rectangle; the distance field and `joins` take either goal set, so
  there is one search. It never enters the exit's
  own ramp, never writes over road blocks, and a cell beside a main road at another height is not
  used. The usual surface checks (water, protection, support, headroom, at most one node of cut or
  fill) apply, and Towns exclusions mask the survey as for main roads.
- **Two blocks wide.** Every cell of the path has a buddy on its left, so the path starts as wide
  as the exit's centre pair and stays two wide. A right turn leaves one corner cell out (a clipped
  corner). A height change must sit in a straight run (two straight moves before and after), so
  turns and side-by-side cells are always on level ground.
- **Surface.** `mcl_core:grass_path` on level ground; cobble stairs and slabs (`track.layout`)
  where the height changes, so every step is half a node or less (a path block is 15/16 high, so
  the first step up from one is 9/16, still below a player's step height). Path cells are not
  skinned or worn. A cell whose clearance holds a tree trunk costs six extra, so the path goes
  round trunks where it can and clears them (the builder's usual trunk clearing) where it must.
- **Lifecycle.** A third outward service (init.lua) shares the store and job slot but uses
  `local_path` for endpoint resolution, search and composition. The operation is a normal
  durable record with `kind = "local_path"`: a built path reserves its exit, is never one of the
  four directions (`served` ignores it and the cardinal plan treats the exit as reserved without a
  direction), records no growth seed, and can never be adopted for growth. Incoming growth claims
  on the exit are still honoured. The plan is an ordinary version 1 plan checked and built by
  `src/build.lua`, which accepts path blocks only in such a plan.

Limits: only the initial legs of main roads are joined (not growth extensions); a later local path
can cross an earlier one on level ground.

### Buildings and the choice (#250)

- **Buildings.** Towns publishes the farms, huts, chapels and villas around a town as plain
  rectangles in `structures` (no type, no door). Rectangles within 5 nodes (Chebyshev gap) of the
  town `core` are wall features or in-town buildings and are skipped; measured on three real towns
  those are all within 2, and every outlying building is 10 to 49 away. A building goal is the
  column just outside the rectangle on the side facing the exit's first natural node (buildings
  behind the exit are ignored, as are those more than 96 nodes away); the path ends beside the
  rectangle on ground at a sensible height. The rectangle is masked as a structure in the terrain
  wrapper, so the path never enters it. The nearest building is used.
- **Choice** (`local_path.destinations`, shared by the command and the automatic phase). A seeded
  coin flip over world seed, settlement id and exit id puts the main road or the building first;
  the other is the fallback. They are two candidates of one operation: the service searches the
  second only when the first search failed, which is before anything is written, so there are at
  most two searches per exit and one record. A town without built main roads gets buildings only; a
  town with no building in reach gets the road only. The candidates are stored in the operation with
  `dest = "road"|"building"` (and `rect`); the finish line reads
  `local path <op> to building|road|building+road: <outcome>`.
- **Automatic phase** (`src/outward_auto.lua`, setting `roads_local_paths`, default on; only where
  automatic main roads run). When the main phase ends (every direction served, uncertain, out of
  attempts or unavailable; four successes are not needed) the pending entry becomes
  `phase = "paths"` with `paths = {tried, starts, last}`, then each leftover open exit gets one
  path, one at a time through the shared slot and yielding to other road jobs. An exit is saved as
  tried before it starts; after a restart one that may have written is never tried again, one that
  wrote nothing is given back (bounded by the entry's `restarts`). Entries saved before this have
  no `phase` and are in the main phase; towns already completed are not backfilled. With the
  setting off an entry finishes after its main phase (or at once if saved in the path phase).
  `/roads_outward_auto off` pauses both phases. `is_pending` holds in both, so the command
  refuses both. `/roads_outward_auto status` shows "main roads done, N local path exit(s) tried".

Engine trial (2026-12-30, Luanti 5.18, disposable worlds from `tools/outward_trial/run.py --mode paths`,
four medieval towns from map seeds 2014, 7777, 31337 and 99; `/roads_outward all`, then `paths`):
7 exits tried, 4 paths built, 3 failed, and 3 more exits skipped for distance (nearest main road 109,
110 and 120 nodes away). The built paths were 36, 28, 31 and 39 cells long (two blocks wide, so
about 56 to 78 cells of surface). One was all grass path on level ground; the others climbed or
dropped 2 to 9 nodes with cobble stairs. In the real world each built path was walked node by node
with the half-node step rule (stairs by facing): the walk from the exit's last ramp row reached a main
road block every time, no step needed a jump, every path cell had three clear nodes above it, and all
but one cell had a second lane beside it (a clipped corner). The three failures ("gave up after
20000 steps (closest approach 57 to 60 nodes)") were posterns on the far side of the wall from every main
road, where the way round is longer than 96 cells; the same exits had also failed as main roads
("frontier exhausted"). No Towns outline or structure node was changed by a path (one trial reported
25 flowing-water nodes in the town rectangle, 200 nodes from any path; Roads did not write them).
Not observed: a path through a forest, along a river bank, in a desert or snow biome, or from the
3-wide exits of older towns.

Engine trial of the automatic path phase (#250, 2026-12-30, `tools/outward_trial/run.py --mode auto`,
disposable worlds, map seeds 2014, 7777 and 31337, one medieval town each): after the main phase each
town's leftover open exits got one path. Seed 2014: one exit, destination building, failed (the exit
itself has "approach support is missing", as it had as a main road). Seed 7777: two paths built, 65 and 80
cells, both ending beside a building; the first tried the road, found no route and fell back to the
building in the same operation. A clean server stop while the first path was being planned (no
writes) was followed by a restart: the exit was given back and built. Seed 31337: three paths built (21, 28
and 30 cells), two to buildings and one to a main road. Every built path was walked node by node
without a jump from the exit ramp to a road block or to a column beside the building's rectangle,
had three clear nodes above every cell, and no path node was inside a building. No Towns footprint
node changed in any trial.
