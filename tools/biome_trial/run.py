#!/usr/bin/env python3
"""Run the biome road-material trial (issue #149) in a disposable v7 world.

Probes core.get_biome_data before and after generation, finds a biome border whose
sides map to different road families, and builds a real road across it. Needs
VoxeLibre installed as `mineclone2`. Modeled on tools/bridge_trial/run.py.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--seed', default='149')
ap.add_argument('--port', type=int, default=30127)
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-biome-trial-'))
worldmods = world / 'worldmods'
trial = worldmods / 'roads_trial'
trial.mkdir(parents=True)
(worldmods / 'country_roads').symlink_to(ROOT, target_is_directory=True)
(trial / 'init.lua').write_bytes((HERE / 'init.lua').read_bytes())
(trial / 'mod.conf').write_text('name = roads_trial\ndepends = country_roads, mcl_stairs\n')
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\nload_mod_country_roads = true\nload_mod_roads_trial = true\n')
config = world / 'trial.conf'
config.write_text(
    f'mg_name = v7\nserver_announce = false\nport = {args.port}\n'
    'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\n'
    'roads_growth_automatic = false\n')
(world / 'map_meta.txt').write_text(f'mg_name = v7\nseed = {args.seed}\nchunksize = 5\n[end_of_params]\n')
print(f'Disposable v7 world (seed {args.seed}): {world}', flush=True)
# A private user path with only the games directory avoids duplicate "country_roads" mods.
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(Path.home() / 'Library' / 'Application Support' / 'minetest' / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config), '--logfile', ''],
    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1500, env=env)
log = world / 'biome-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'ROADS_TRIAL_' in line or 'ERROR[' in line:
        print(line)
if result.returncode or 'ROADS_TRIAL_PASS' not in result.stdout:
    raise SystemExit(f'trial failed; full output: {log}')
print(f'World retained at {world}')
