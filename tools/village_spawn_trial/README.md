# Village spawn spike (#226)

Throwaway engine trial behind `docs/village_spawn.md`. It is not wired into Roads
and loads no Roads code: the road is simulated as a 3-wide strip of one road node
(default cobble) laid on the ground for 100 blocks heading +x.

```sh
python3 tools/village_spawn_trial/run.py [--mg-name flat|v7] [--seed N] [--sites N]
    [--offset 24] [--terraform settlements|protected] [--road-node mcl_core:cobble]
    [--towns-auto off|survey|on] [--no-towns] [--port 30127]
```

For each site (600 blocks apart along x) the trial mod emerges the road and the
centre +-160 blocks (y -64..127), lays the road, and calls
`settlements.create_site_plan(maxp, minp, pr)` with minp/maxp = centre +-40, the
same box `mcl_villages:tool` uses. The centre is `--offset` blocks beyond the road
end. With a plan it builds:

- `settlements`: `settlements.terraform`, `settlements.paths`, `settlements.place_schematics`
  (exactly `build_a_settlement`).
- `protected`: drops buildings within 3 blocks of the road, emerges
  `living_villages.terrain.volume`, runs `living_villages.terrain.terraform` with the
  road as protected rectangles, then `paths` and `place_schematics`.

After 5 s and 40 s it checks every road node (and the 3 air nodes above) and
looks up the Living Villages record by the id predicted from the plan
(`v1:<belltower origin>`). Evidence lines start with `VST_`; the world and the full
log are kept at the printed path. Living Villages, mcl_decor and Towns are linked
read-only as world mods from the user mods directory; Towns automatic mode is off
unless `--towns-auto` says otherwise.
