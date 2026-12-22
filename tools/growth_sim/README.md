# growth_sim

A dev tool that gives before/after numbers for growth and routing changes. It
runs the real `src/` outward and growth services (survey, planner, compose,
build, growth store) over terrain captured from real v7 worlds, inside a
`nullgame` Luanti server (LuaJIT) with no VoxeLibre and no real map writes.
Writes go to an in-memory overlay so later segments see earlier ones.

## Run

```
python3 tools/growth_sim/run.py LABEL [--src DIR] [--jobs N] [key=value ...]
python3 tools/growth_sim/summary.py LABEL            # one run
python3 tools/growth_sim/summary.py BASE LABEL       # paired comparison
```

`run.py` defaults to this checkout's `src/`. To test another tree, pass
`--src` (it is snapshotted when the run starts). It uses 120 random starts
(20 in each of 6 worlds, fixed seed 4242), each grown for up to 6 growth
cycles. The full run takes about 75 s on a 10-core Mac (`--jobs`, default 9).
`key=value` extras go to `simhost/sim.lua` (for example `wet=3`).

Terrain and results live outside git, default
`~/Library/Caches/roads-growth-sim/{data,results}`. Override with `--data` /
`--out` or `GROWTH_SIM_DATA` / `GROWTH_SIM_OUT`. Results are one text file per
world and worker, `LABEL.WORLD.PART.txt`; rerunning a label replaces it. The
Luanti binary is `LUANTI` (default `/Applications/luanti.app/...`).

The summary reports roads started, still growing, stopped on land, stopped at
water ("water ahead" = at least 60% water in the area ahead of the final
endpoint), ended in dock, mean nodes grown (paired difference with 95% range
when comparing), share reaching 400 nodes, bridges, tracks (attempts, built, nodes,
climb), footbridges (built, nodes, over water or air) and docks built, stop
reasons, planner rejection counts, and CPU per road (median, p90, max, total).
Paired comparison covers starts that got a road in either run (a start with no road in
both is not a pair). A counter name ending in `*` in `COUNTERS` sums every counter with that prefix.

Adding a counter: call `count('name')` in `simhost/sim.lua` (where each road
is run; `status`/records are in scope). It is written into the `ROAD` line as
`name=N`; add a row to `COUNTERS` in `summary.py`. Names with a `:` are
aggregated as counters (`dock:*` is the dock phase of stopped roads: sites by reason, qualified, routes, and
`dock:built:BACK/SIDE` for docks built from a restart; `dockrej:*` the dock planner's rejections) (`target:KIND:OUTCOME` for every planned target,
`stop:`, `reject:`).

## Terrain data

Each world is a directory with `meta.txt`, `palette.txt` and `nodes.bin`
(80x80x80 chunks, columns of 80 bytes ordered x, z, y; one palette byte per
node), covering x/z -432..447 and y -32..207. `capture/` is the VoxeLibre
mod that dumps it: create a v7 world (`mg_name = v7`, `chunksize = 5`,
`water_level = 1`, flags `mountains, ridges, nofloatlands, caverns`), add
`capture` as a world mod named `dumpmod` with `dump_r = 5` in the config, start
the server, and copy the written `nodes.bin`, `palette.txt` and `meta.txt` to
`DATA/WORLD/`. The seeds used: seed120 = 120, seed777 = 777, testlandia =
2181625769123048988, world5 = 17517639103594608070, world4 =
1653956509573478210, creative = 15829595719794383657. The summary builds
`height.WORLD.bin` (used for land/water classification) from `nodes.bin` on
first use if missing; this is slow.

## What it does not model

- Forks, tracks or any other logic of its own: it only drives the mod's growth
  services. The simulated survey exposes only the real -3..+5 band around the
  ground, as `src/surface.lua` does.
- Real Luanti map generation, emerging, timers, protection or lighting. The
  survey is a fast equivalent of `surface.inspect` on the captured nodes.
- Towns, VoxeLibre blocks beyond what `surface.classify` recognises, trees
  growing, players, mobs, or time passing between cycles.
- Terrain beyond the captured area (a road reaching the edge counts as
  "still growing"); build timing and server load; persistence across restarts.
- Anything unseen in these six worlds; 120 starts leave visible noise, so use the
  paired difference and its range rather than single percentages.
