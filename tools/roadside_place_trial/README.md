# Roadside placer engine check (#194)

```sh
python3 -I tools/roadside_place_trial/run.py     # --port 30194 by default
```

Places each entry in `schematics/roadside/catalog.lua` at 0, 90, 180 and 270 degrees in a
disposable VoxeLibre world (`mineclone2`, flat terrain written by the trial). Each hut
placement checks the door's offset, param2 and facing against the table in #194, and logs
the floor level (non-air layers under the door and a per-layer census of the box).
Results are `ROADSIDE_PLACE_*` log lines; `ROADSIDE_PLACE_DONE` means the run finished.

The trial copies `src/roadside_place.lua` and `schematics/roadside/` into its own mod, since
engine mod security refuses reads from sibling mods. It symlinks `living_villages` and
`mcl_decor` read-only and runs with a private user path (games directory only), as
`tools/bridge_trial` does.
