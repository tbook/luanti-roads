# Four-direction outward road trial (#74)

With VoxeLibre installed as `mineclone2`, run from the repository root:

```sh
python3 tools/outward_trial/run.py --luanti /path/to/luanti --towns ../towns --mode auto --map-seed 2014
python3 tools/outward_trial/run.py --luanti /path/to/luanti --towns ../towns --mode manual --map-seed 7777
```

The runner makes a disposable v7 world in a private Luanti user directory (so mods installed in
your real user directory cannot override the copies under test), copies the real Towns mod
(read only) and the mods listed by `--settings-from/world.mt`, links this Roads checkout, and
installs the scratch helper mod `roads_outward_trial`. The production Towns coordinator builds
a real medieval settlement; a scripted player (visible to Roads only) stands at its centre.

- `--mode auto`: `roads_outward_automatic = true`; the real automatic path builds the roads.
- `--mode manual`: the real `/roads_outward list`, `all`, then `gate <id>` for each remaining
  open major gate.

- `--mode paths`: as `manual` (`/roads_outward list`, `all`), then the real `/roads_outward paths`
  (local paths, #249). The report adds `final.paths`: for each path operation its state and error,
  length, start and finish, metrics, the node types within one node of its centreline, whether a
  node-by-node walk (half-node step rule, stairs by facing) from the exit's last ramp row reaches a
  main road block, the first step that would need a jump, cells without three clear nodes above or
  without a second lane, and (as always) the Towns footprint comparison. Set
  `roads_trial_paths_only = true` in `trial.conf` of a kept world to skip `all` and only re-run the
  paths there.

- `--mode auto` also reports `final.paths` (#250): with `roads_local_paths` on (the default) the automatic
  path phase follows the main roads, so the same per-path report appears, now with each path's
  destination (`candidates` in the order tried, `destination` built to, `attempts` per search) and, for a
  building, whether the walk ends beside its rectangle and whether any path node is inside it.
- `--stop-in-paths` (auto mode): stops the server (as a clean shutdown) as soon as the first local path is
  being planned and writes the part-1 report; run `python3 tools/outward_trial/run.py --resume <kept world>`
  to start the server again on the same world, which finishes the settlement from the saved state
  (part 1 is kept as `outward-part1.json`).

Then the helper reports, per built road, the real operation record, whether every centreline
column carries a road node, a breadth-first walk over road columns from the exit to the road's
end, the first-edge and net bearing against the gate heading and the assigned direction, every
failed operation with its per-target reasons, the Towns exclusion at each exit's seam column,
and a node-by-node before/after comparison of the town's outline (core when none is published) and structures rectangles.
Results go to `<world>/outward-trial.json`; the world and `engine.log` are kept at the printed
path. A run takes about 5 to 8 minutes. UDP port 30126 (`--port`) is used. `--map-seed 2014`,
`7777` and `31337` each produce a medieval settlement within the first few cells.

It does not use a client, restart the server, or cancel a run, and it only inspects a town it
generates itself (never an existing world).
