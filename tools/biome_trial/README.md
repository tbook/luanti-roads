# Biome road-material trial

```sh
python3 tools/biome_trial/run.py --luanti /Applications/luanti.app/Contents/MacOS/luanti [--seed 149]
```

Creates a disposable v7 world (VoxeLibre as `mineclone2`), probes `core.get_biome_data`
before and after generation, then builds a real road across the first biome border whose
sides map to different road families. Prints `ROADS_TRIAL_*` lines, including a material
census per 8 columns relative to the border. Other seeds may find no dry crossing and fail.
It never touches an existing world. UDP port 30127 must be free.

Finding a usable border on the probe line depends on the seed: 149 is the default and
works; seed 7 fails with "no border had usable ground".
