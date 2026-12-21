# Terminal dock disposable trial

Run one scenario in a new disposable VoxeLibre world:

```sh
python3 tools/dock_trial/run.py --mg-name flat --case beach
python3 tools/dock_trial/run.py --mg-name v7 --case beach
```

Repeat with `--case steep`, `--case narrow`, and `--case unreachable` for each
mapgen. Every run uses a fresh world and leaves it at the printed temporary path.
The helper reuses the existing growth trial's real growth service, outward seed,
engine survey, dock discovery, planner, composer, and builder. It creates the
seed road, adopts it, and invokes the same `/roads_grow extend` command path.
The disposable helper is assembled in the temporary world, so this harness
does not change the shared growth trial or production files.

The four cases use a deliberately controlled terrain patch inside the selected
flat or v7 mapgen world. Land is a three-node corridor ending at x=256, with
source water beginning at x=257. `beach` leaves a broad, level water body;
`steep` raises the three landing columns above deck height; `narrow` inserts
only ten water rows before land returns; `unreachable` puts an impassable
barrier between the source road and otherwise qualifying broad water. The
remainder of the patch is water to keep ordinary land continuations from
finding an alternate route. This isolates candidate geometry and the combined
growth path; it does not claim to survey untouched generated shorelines.

The `DOCK_TRIAL_RESULT` log records seed, mapgen, endpoint, terminal/stopped
state, attempt and dock diagnostics, write/build/survey counts, and cycle time.
The beach case requires a terminal state, landing and tip, and positive writes.
Every negative case also asserts that dock fallback ran and produced no dock tip.
Steep and narrow assert zero qualified candidates and zero route attempts. The
unreachable case asserts one qualified candidate and one route with
`bounded_no_route`, followed by a stopped road and zero growth writes.

The runner uses a server process and a scripted operation; it does not start a
client or perform on-foot visual inspection. The retained world can be opened
in Luanti for that manual check. Find the source endpoint and dock coordinates
in `DOCK_TRIAL_RESULT` and inspect the world at those positions.

## Recorded run set

The initial eight runs and six strengthened negative-case reruns used seed
`120`. The controlled setup passed the beach case in both mapgens. Each beach
run selected one candidate and rejected 194
sites, observed 58,176 dock nodes, used 3 dock expansions (7 total search
expansions), wrote 51 nodes in one growth build, and completed in about 12–13
seconds. The landing was `(256, 1, 0)` and the dock tip `(266, 1, 0)`.

Steep and narrow cases each rejected all 195 sites, made zero growth writes,
and stopped after 4 total search expansions. The unreachable case qualified
one of 195 sites, rejected 194, and stopped with zero writes after the road
planner found that the approach was blocked by the placed structure; it used
one dock expansion and 3 total expansions. Dock discovery observed 51,968
nodes for steep, 60,800 for narrow, and 58,176 for unreachable. Each rejection
case completed in about 5–6.5 seconds. All eight cases used 2 growth surveys
after the source-road setup.

| Mapgen | Case | Result | Retained world |
| --- | --- | --- | --- |
| flat | beach | terminal dock built | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-f_3xo4fd` |
| flat | steep | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-7w0jt60p` |
| flat | narrow | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-64lvo8jl` |
| flat | unreachable | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-stf0o121` |
| v7 | beach | terminal dock built | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-njthovek` |
| v7 | steep | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-fl_di1fe` |
| v7 | narrow | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-myed_20o` |
| v7 | unreachable | stopped, 0 writes | `/var/folders/nf/h9p5hfvs7jj6vs6q252mzhw00000gn/T/roads-dock-trial-clj4xuti` |

The strengthened rejection reruns recorded 63–83 global steps and maximum
global-step `dt` values of 1.465–1.556 seconds over 6.08–7.34 second growth
cycles. By case, flat/v7 steep measured 1.465/1.557 seconds, narrow
1.515/1.554 seconds, and unreachable 1.512/1.555 seconds. One instrumented
flat beach rerun recorded 192 global steps and a maximum global-step `dt` of
0.888 seconds over 12.02 seconds. The earlier seven original trial logs
predated this measurement hook. These are engine-step intervals, not a
controlled latency benchmark. The disposable scenarios were not inspected on
foot. The product owner subsequently tested the dock in Testlandia and accepted
that playtest as completing the walking check.

## Restart case (#181)

`--case restart` ends the land corridor at x=253 (water from x=254), so the road end is 6
nodes from the water: the direct dock and every site from 8 nodes ahead fail. The trial requires a
terminal state, a dock that came from a restart 8 nodes back (`dock.restart`, a `landing` rejection
reason), and an exact walk over the real nodes (`growth_trial`'s walking oracle, road shapes on,
the deck counts as a full block) from the middle of the road to the dock tip (`DOCK_TRIAL_WALK`).
The server runs with a private user path so a worktree checkout does not clash with the main one.
