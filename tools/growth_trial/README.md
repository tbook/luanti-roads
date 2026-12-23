# Disposable growth trial

With VoxeLibre installed as `mineclone2`, run:

```sh
python3 tools/growth_trial/run.py --luanti /path/to/luanti
```

The runner creates a temporary world, copies the checked-out source modules into
a trial mod, and uses the real engine to build a source road over a one-node rise
and a continuation. It requires the source's preserved seam to contain a real
bottom cobblestone slab and the real terrain survey to classify its column as
`structure`. It derives the exact seam before the source write, checks it after
both writes, and verifies that editing a preserved node prevents another search. The temporary
world and output log are retained at the printed path. UDP port 30126 is used.
The separate lifecycle scenario below verifies retry of a stopped road after a
restart, but its retried seam is flat; it does not demonstrate retry of a road
previously stopped specifically at a shaped seam. The retry operation only
accepts a stopped road with no pending segment, rechecks its saved seam before
reopening it, and runs the normal survey and build guards again. A road in an
uncertain state cannot be retried this way.

## Growth lifecycle phases (two launches of one world)

`run.py` launches the same disposable world twice. Between launches nothing is
rewritten; phase 2 only reads persisted state.

```sh
python3 tools/growth_trial/run.py --luanti /path/to/luanti [--mg-name singlenode|flat|v7] [--interrupt planning|build]
```

Phase 1 (`roads_trial_phase = 1`, fresh world) pre-fills x 160..680, z -40..40
with flat stone (ground y = 0) and four obstacle walls (`layout.lua`, one per
cycle, alternating sides). The real outward service, with scripted Towns and
survey, builds a fresh road recording a growth seed; `/roads_grow` then adopts it
(twice), extends three consecutive cycles (each must bend round its wall, reach
x 344, 440, 536, and inspect as `matches_intended`), edits the endpoint node of
the preserved seam (extension must be refused with `seam_changed`, the node stays
edited, no work starts, `inspect` says `mismatch`), restores it, and starts a
fourth cycle that is cut off:

- `--interrupt planning` (default): the survey never completes, the server shuts
  down while the cycle is planning (zero writes).
- `--interrupt build`: the real builder writes the segment, its completion is
  swallowed, and the server shuts down before the result is saved.

Destinations are the real `towns_destinations` provider and resolver over the real
`towns_adapter`, with a scripted `towns_api` (the Towns mod is not loaded) whose two
published settlements have their exits really built in the world with real
`mcl_core:cobble`, `mcl_stairs:stair_cobble` and `mcl_stairs:slab_cobble` nodes
(`layout.towns`): `steer` is a town 400 nodes ahead of the first seam with a graded,
four-wide, west-facing exit; `away` lies 160 nodes ahead of the second seam, 30 nodes
aside, with an exit that faces east, away from the road. Cycle 1 sees `steer` and
builds a waypoint segment (`built (partial_progress)`, no claim; `GROWTH_TRIAL_STEERING`);
cycle 2 sees only `away`, which is rejected `incompatible_heading` before any write, and
the real 96-node fallback builds (`GROWTH_TRIAL_FALLBACK`); cycle 3 sees no town. The
three trajectories are identical, so the walls and bends are unchanged. The fourth cycle
sees `steer` 112 nodes ahead: a final attachment to the graded exit, which is the cycle
that is cut off.

Phase 2 (`roads_trial_phase = 2`) restarts and checks the persisted registry:
planning interruption must read `stopped` (code `interrupted`, no pending
segment, endpoint node ahead untouched); build interruption must read
`uncertain` (pending segment, source claim and segment entry uncertain).
After 3 s nothing may have been surveyed or built. Planning mode then edits
the seam, requires `retry` to be refused with `seam_changed` (still stopped),
restores it, and retries: the retried cycle is the cut-off final attachment, so it
must end `connected` at the exit (revision 5, a heading facing into the town,
the full exit id claimed `held`, `inspect` matching the intended geometry), an
independent breadth-first walk over the real world's nodes from the seam endpoint
must reach every column of the built exit's first row (`GROWTH_TRIAL_ARRIVAL`), and
`outward:start` from that exit must be refused `already_reserved`. Build mode
requires `extend` to be refused `not_extendable`, `retry` `not_retryable`, the
exit claim to be `uncertain` after the restart, `inspect` to report the exact
exit and transition nodes as matching (`Attachment: checked N`), `outward:start`
to be refused from the persisted claim, the written geometry to be walkable, and the
road to stay unconnected (`GROWTH_TRIAL_ATTACHMENT_INSPECT`).

Pass output: `GROWTH_TRIAL_STEERING`, `GROWTH_TRIAL_FALLBACK`, `GROWTH_TRIAL_BEND` x3,
`GROWTH_TRIAL_SEAM_EDIT_REFUSED`, `GROWTH_TRIAL_INTERRUPT`, `GROWTH_TRIAL_PHASE1_PASS`, then
`GROWTH_TRIAL_RESTART` and `GROWTH_TRIAL_PASS` (plus `GROWTH_TRIAL_ARRIVAL` or
`GROWTH_TRIAL_ATTACHMENT_INSPECT`), and `Trial passed: both phases.` Any
`GROWTH_TRIAL_FAIL` or a nonzero exit is a failure; logs are kept in the world
directory. `--world DIR --phase 2` repeats the restart check on a kept world.

`tests/growth_trial.lua` dry-runs the same logic (layout, bends, seam-edit node,
interruption conversion) in pure Lua; it does not exercise the engine, mod
storage durability or shutdown timing.

## Junction scenario (`--scenario junction`, run by default after `growth`)

A second disposable world (`roads_trial_scenario = junction`, same two launches and
`--interrupt` choice) with four fresh seeded roads built by the real outward service and
adopted, and the registered-road provider as the only destination provider: A runs east
along z = 0 (x 208..248); B comes from the south (x 228) and T-joins A; C comes from the
east and joins A's open endpoint end to end; D comes from the north (x 216) and is the
cut-off cycle. Phase 1 checks after each join: states and `connected.junction`, the
target road byte for byte unchanged, the exact 7-node claim interval, `inspect`
(`matches_intended`, attachment geometry), and an independent breadth-first walk over the
real nodes that reaches every branch (new road start and end, both ends of A, the other
joined roads). Phase 2 restarts: finished junctions and held claims are unchanged, nothing
is replayed, and `planning` mode requires `retry` to build D's T (claims held, walked);
`build` mode requires D `uncertain` with all claims `uncertain`, `extend`/`retry` refused,
`inspect` matching the written geometry (`Attachment: checked`), the written path walkable,
D never promoted, and `retire` keeping every claim. Markers: `GROWTH_TRIAL_T_JUNCTION`,
`GROWTH_TRIAL_END_JUNCTION`, `GROWTH_TRIAL_RESTART`, then `GROWTH_TRIAL_JUNCTION_RETRY` or
`GROWTH_TRIAL_JUNCTION_INSPECT`.

## Scheduler scenario (`--scenario scheduler`, not part of `all`)

Automatic growth by player proximity (#53) in its own disposable world (growth world with
`away`; the `steer` town is 96 nodes further so the final attachment is the fifth cycle).
`roads_growth_automatic = true` is set for the launch (the real `init.lua` logs that it is
enabled), but the trial builds its own real `growth_scheduler` over the trial's growth service:
only the player is scripted. `connected()` returns one scripted name and `sample()` its feet
position; a driver moves it one waypoint per scheduler tick (the scheduler's real 1 s interval,
12-node pace), so a walk is exactly a sequence of samples. No client is involved.

```sh
python3 tools/growth_trial/run.py --luanti /path/to/luanti --scenario scheduler [--mg-name flat|v7] [--interrupt planning|build]
```

Phase 1: a player first seen inside 48 nodes never arms (no start); automatic cycle 1 and cycle 2
(`GROWTH_TRIAL_SCHEDULER_AUTO`, directional and the rejected-`away` fallback) each start at the
first sample inside 48 after samples beyond 56, and the walk continues forward from the previous
trigger point to the next endpoint without backtracking (a start before the last waypoint fails the
trial); after the seam endpoint node is edited the next automatic start is refused `seam_changed`, is
not repeated while the player stands inside, and nothing is repaired
(`GROWTH_TRIAL_SCHEDULER_SEAM_REFUSED`); after restoring it, a scripted survey failure stops cycle 3
(road `stopped`, `status` says automatic growth never retries), two further leave-and-return
approaches and standing inside start nothing (`GROWTH_TRIAL_SCHEDULER_BLOCKED`), and a deliberate
`retry` builds it with no scheduler involvement; cycle 4 is started by the scheduler and cut off
(`GROWTH_TRIAL_INTERRUPT`, planning or build).
Phase 2 (restart): with the scheduler running and a player standing at the endpoint for 10 ticks, nothing
is started, surveyed or built and the interrupted state is unchanged (`GROWTH_TRIAL_SCHEDULER_NO_REPLAY`).
`planning` then retries cycle 4 deliberately and cycle 5 is an automatic final attachment to the built
exit (`GROWTH_TRIAL_SCHEDULER_ARRIVAL`: connected, walkable by the breadth-first oracle, exit claim held,
inspect matches; a connected road does not grow again). `build` only covers the no-replay and refusal checks.

Not covered by the scheduler scenario: real clients (login, teleport, leaving), several players,
queue overflow/expiry and busy-slot behavior (pure Lua tests in `tests/growth_scheduler.lua`),
a destination arrival onto a registered road (junction scenario has no scheduler), the real
`init.lua` scheduler instance (the trial builds its own over the trial service; init only proves
the setting enables the wiring), restart after a hard crash. The blocked stop is a scripted survey
failure, not a naturally unroutable terrain.

## Continuous walking scenario

Run `python3 tools/growth_trial/run.py --luanti /path/to/luanti --scenario walking`.
This single-phase disposable trial moves a scripted player at four nodes per
second while growth runs, stopping at the current road end until it extends.
It logs trigger-to-publication time, sampled stage totals and time spent waiting
at the end for each completed cycle, and stops after three cycles or 120 seconds.
The player is simulated; terrain, planning, storage and building use the real
engine and growth service. The timeout reports how many cycles actually finished.

Not verified (growth and junction scenarios): player traversal, restart after a hard crash, partial writes
inside one builder tick, or the real Towns API.

## Village departures scenario (#113)

`python3 tools/growth_trial/run.py --luanti /path/to/luanti --scenario village_departures [--mg-name flat]`
runs one phase in its own disposable world. Scripted Living Villages records (the real
`village_adapter`, `village_departures` adapter and resolver, `village_departures_auto`
step, outward service, builder and growth service; players are scripted) cover:
village one departs east and west once a scripted player stands near its bell
(`GROWTH_TRIAL_DEPARTURE_BUILT`), the building nodes are byte for byte unchanged, both seeds are
verified, growth adopts and extends the east road (`GROWTH_TRIAL_DEPARTURE_GROWTH`); village two has
non-natural ground at its east edge, so that side reports `blocked_departure` with zero writes while
the west side departs (`GROWTH_TRIAL_DEPARTURE_BLOCKED`); a second service set over the same mod
storage, standing the player at the village, starts nothing (`GROWTH_TRIAL_DEPARTURE_NO_REPLAY`).
Not covered: a real Living Villages mod, Towns present, real players and logins, hard crashes.

## Partial route scenario (#176)

`--scenario partial` (single launch, not part of `all`) fills the junction area with flat
stone and puts a two-node wall of obstacle blocks across all of it 54 nodes beyond a
fresh road's end, so no target can be reached. The first growth cycle must build a partial
route (`partial = true` on its target, `(partial route)` in `/roads_grow status`) that
ends short of the wall and is walkable from the road's start. The wall is then removed and
the second cycle must grow on from that segment, inspect as `matches_intended`, and be
walkable end to end. The server runs with a private user path so a worktree checkout does
not collide with another `roads` mod.

## Track scenario (#177)

`--scenario track` (single launch, not part of `all`) builds a seed road on flat ground that
runs into a ten-high ridge across a 29-wide corridor (one node up per node ahead, a forty node
plateau, one node down per node; everything beside the corridor is an obstacle, so the only
way on is over the ridge). The real growth cycles must put one-node-wide tracks up and down it
(`GROWTH_TRIAL_TRACK_CYCLE` lines) and then carry the road on beyond. After every cycle an
exact walking oracle over the real nodes (surface height per half node along each shared edge
from the actual node names and facedirs, three clear nodes above, no step above half a node,
so no jump) must walk from the road's start to its end and back, which covers both joins of a
track with the three-wide road. The stair node box facing is also checked against the engine's
registered node. This scenario enables road shapes (`composition.shapes`), as `init.lua` does.
Not covered: terrain that is not an artificial ridge (see `tools/growth_sim` for real v7
terrain), real players walking it, and restart after a track.

## Footbridge scenario (#179)

`--scenario footbridge` (single launch, not part of `all`) uses the track scenario's corridor
and walking oracle, with a 20-wide canyon (13 deep, sheer walls) and a 24-wide lake (9 deep)
cut across it instead of the ridge; both are wider than the three-wide bridge's 16. Growth
cycles must put a plank footbridge over each (`GROWTH_TRIAL_TRACK_CYCLE` lines with `deck`),
level with the banks (y = 0, nothing written below), and carry the road on beyond. After every
cycle the walking oracle (planks count as full blocks) must walk the road from its start to its
end and back, which covers both ends of each deck, and `inspect` must say `matches_intended`
(it compares the planks and their headroom). Ends with `GROWTH_TRIAL_FOOTBRIDGE_DONE`. Not covered:
real players, boats, restart after a footbridge (pure Lua tests cover it).

## Roadside scenario (#198)

`python3 tools/growth_trial/run.py --luanti /path/to/luanti --scenario roadside [--mg-name flat|v7] [--seed N] [--cycles N]`
(two launches of one world, not part of `all`; natural terrain from the map generator, not the stone fill). The
real roadside service (same wiring as `init.lua`, spacing lowered to 40-60, no Towns, no players) is hooked on the
trial's growth service through `on_segment_built`; the real Living Villages terrain API and schematics are used
(`living_villages` and `mcl_decor` are symlinked into the world). Phase 1 grows at least `--cycles` (default 8)
legs; after each, the road columns beside every new leg (centerline plus one node each side, 10 nodes tall) must be
byte for byte what they were when the leg was built, and the next `extend` must still verify the seam. Phase 2
restarts: all sites must still be stored as `placed` with their buildings unchanged, offering every leg again must place
nothing (`skipped: site`), and growth must still continue and `inspect` as `matches_intended`.
v7 uses `nomountains,noridges,nofloatlands` because the harness surveys only y -32..31.

## Village spawn scenario (#227)

```sh
python3 tools/growth_trial/run.py --luanti /path/to/luanti --scenario village_spawn --phase 1 [--mg-name flat|v7] --port 30128
```

Grows a real road over natural terrain for three cycles, then asks the real village spawn
service for a village at the growth-store end. Reports `GROWTH_TRIAL_VSPAWN_RESULT` with the
record state, the Living Villages id, and how many road nodes changed (must be 0).

Since #228 the fourth cycle is refused by the builder before any write, so the road really
stops; the growth `on_road_ended` hook (wired as in `init.lua`) queues the spawn by itself and
the real 150 block spacing gate runs inside the job (`GROWTH_TRIAL_VSPAWN_HOOK`). After the
village is published, a second road end 80 blocks from it must be refused by the gate
(`GROWTH_TRIAL_VSPAWN_REFUSAL`, code `gate`). Towns is not loaded in this world, so its
spacing checks are skipped; those are covered by the pure Lua tests.
