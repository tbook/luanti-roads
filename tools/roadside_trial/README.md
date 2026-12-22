# Roadside terraform trial (#192)

```sh
python3 -I tools/roadside_trial/run.py          # about 2 minutes; --port 30192 by default
```

Disposable world; needs no roads code. It symlinks `living_villages` and `mcl_decor` from the
global mods directory (read-only), copies the Towns hut `small_house.mts` into the trial mod
(engine mod security refuses reads outside mod paths) and runs the server with a private user
path (games directory only), as `tools/bridge_trial` does. VoxeLibre must be installed as
`mineclone2`. Results are `ROADSIDE_TRIAL_*` log lines; findings are in `docs/roadside_trial.md`.
All numbers are in the constants block at the top of `mod/init.lua`.
