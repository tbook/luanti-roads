#!/usr/bin/env python3
"""Run the roadside terraform/placement trial (#192) in a disposable VoxeLibre world.

Needs no roads code: it tests Living Villages' public terrain API beside hand-built road
surfaces, and places the Towns hut at four rotations. Sibling mods are symlinked read-only.
Modeled on tools/bridge_trial/run.py.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MODS = Path.home() / 'Library' / 'Application Support' / 'minetest' / 'mods'

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--port', type=int, default=30192)
ap.add_argument('--seed', default='192')
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-roadside-trial-'))
worldmods = world / 'worldmods'
worldmods.mkdir()
# Copied (not linked) so the engine's mod security lets place_schematic read the hut.
shutil.copytree(HERE / 'mod', worldmods / 'roadside_trial')
shutil.copy2(MODS / 'towns' / 'schematics' / 'outskirts' / 'small_house.mts', worldmods / 'roadside_trial' / 'small_house.mts')
for name in ('living_villages', 'mcl_decor'):
    (worldmods / name).symlink_to(MODS / name, target_is_directory=True)
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\nload_mod_living_villages = true\nload_mod_mcl_decor = true\n'
    'load_mod_roadside_trial = true\n')
(world / 'map_meta.txt').write_text(f'mg_name = flat\nseed = {args.seed}\nchunksize = 5\n[end_of_params]\n')
config = world / 'trial.conf'
config.write_text(f'mg_name = flat\nserver_announce = false\nport = {args.port}\n'
    'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\n'
    f'roadside_trial_schematic = {worldmods}/roadside_trial/small_house.mts\n')
print(f'Disposable world: {world}', flush=True)
# Private user path with only the games directory (avoids duplicate mod names from worktrees).
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(MODS.parent / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config),
    '--logfile', ''], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1200, env=env)
log = world / 'roadside-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'ROADSIDE_TRIAL_' in line or 'ERROR[' in line:
        print(line)
if result.returncode or 'ROADSIDE_TRIAL_DONE' not in result.stdout:
    raise SystemExit(f'trial failed; full output: {log}')
print(f'World retained at {world}')
