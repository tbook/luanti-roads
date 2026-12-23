# Bridge disposable trial

Runs one case in a new disposable VoxeLibre world (never the live world):

```sh
python3 -I tools/bridge_trial/run.py --case river
python3 -I tools/bridge_trial/run.py --case chasm
python3 -I tools/bridge_trial/run.py --case ragged   # river with ragged banks and plants under the deck
python3 -I tools/bridge_trial/run.py --case lead     # near bank runs on two rows past the cap (planked over)
python3 -I tools/bridge_trial/run.py --case wide     # negative: gap wider than MAX_SPAN
python3 -I tools/bridge_trial/run.py --case probes   # lava under a deck, light under leaves (~5 min)
```

`--mg-name flat|v7` (default flat), `--port` (default 30126), `--luanti PATH`.
VoxeLibre must be installed as `mineclone2`. The runner gives the server a private
user path (games directory only), so sibling checkouts of this mod in the global
mods directory cannot collide on the name `country_roads`.

It reuses the growth trial's real growth service (as the dock trial does), injects
`scenario.lua` into a disposable copy, and does not change checked-in trial files.
river, ragged, lead and chasm: build a seed road, adopt it, cut a gap across the survey width
starting two rows past the seam endpoint, then run `/roads_grow extend` twice and
assert from world nodes: planks and headroom, flush cobble at both ends, a no-jump
walk across (step at most 0.5), and ordinary growth from the far bank in cycle 2.
Results are logged as `BRIDGE_TRIAL_SETUP`, `_CYCLE`, `_VERIFY1`, `_VERIFY2`,
`_LIGHT`, `_LAVA` and `_PASS`. See "Engine trial results" in `docs/bridges.md`.
A person walking the bridge is not part of this trial.
