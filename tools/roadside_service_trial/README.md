# Roadside service smoke test (#197)

```sh
python3 -I tools/roadside_service_trial/run.py     # --port 30197 by default
```

Runs `src/roadside_service.lua` against a hand-made cobble road on flat ground in a disposable
VoxeLibre world, with the real store, siting, Living Villages terraform and placer. Passes when
one hut is placed facing the road and the road nodes are unchanged (`ROADSIDE_SERVICE_DONE`).
Also checks one `mobs_mc:villager` stands near the hut's bed and the bed's `villager` meta holds its id (#199).
Uses a private user path as `tools/bridge_trial` does. Full growth end to end is #198.
