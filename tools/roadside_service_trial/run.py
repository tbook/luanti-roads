#!/usr/bin/env python3
"""Engine check of src/roadside_place.lua (#197) in a disposable VoxeLibre world.

Runs the service on a hand-made road leg over flat ground and checks one hut appears facing the road
with the road untouched. The placer, catalog and schematics are copied into a trial mod, because engine mod
security refuses reads from sibling mods. Living Villages and mcl_decor are symlinked
read-only from the global mods directory, as the roadside terraform trial does.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
MODS = Path.home() / 'Library' / 'Application Support' / 'minetest' / 'mods'

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--port', type=int, default=30197)
ap.add_argument('--residents', action='store_true', help='#218: inn, wayside hut and garrison tower over game days')
ap.add_argument('--days', type=int, default=3)
ap.add_argument('--time-speed', type=int, default=360)
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-roadside-service-trial-'))
worldmods = world / 'worldmods'
trial = worldmods / 'roadside_service_trial'
trial.mkdir(parents=True)
shutil.copytree(HERE / 'mod', trial, dirs_exist_ok=True)
(trial / 'src').mkdir()
for name in ('roadside_place', 'roadside_sites', 'roadside_catalog', 'roadside_store', 'roadside_service',
             'roadside_residents', 'jobs', 'surface', 'road_materials'):
    shutil.copy2(ROOT / 'src' / (name + '.lua'), trial / 'src' / (name + '.lua'))
shutil.copytree(ROOT / 'schematics' / 'roadside', trial / 'schematics' / 'roadside')
for name in ('living_villages', 'mcl_decor'):
    (worldmods / name).symlink_to(MODS / name, target_is_directory=True)
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\nload_mod_living_villages = true\nload_mod_mcl_decor = true\n'
    'load_mod_roadside_service_trial = true\n')
(world / 'map_meta.txt').write_text('mg_name = flat\nseed = 197\nmgflat_ground_level = 0\nwater_level = -30\nchunksize = 5\n[end_of_params]\n')
config = world / 'trial.conf'
config.write_text(f'mg_name = flat\nserver_announce = false\nport = {args.port}\n'
    'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\n'
    + (f'roadside_trial_mode = residents\nroadside_trial_days = {args.days}\ntime_speed = {args.time_speed}\nmax_forceloaded_blocks = 2000\n' if args.residents else ''))
print(f'Disposable world: {world}', flush=True)
# Private user path with only the games directory: sibling checkouts of this mod in the
# global mods directory would otherwise collide on the mod name "country_roads".
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(MODS.parent / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config),
    '--logfile', ''], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=3600 if args.residents else 900, env=env)
log = world / 'roadside-service-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'ROADSIDE_SERVICE_' in line or 'ROADSIDE_RES_' in line or 'ERROR[' in line:
        print(line)
if result.returncode or ('ROADSIDE_RES_DONE' if args.residents else 'ROADSIDE_SERVICE_DONE') not in result.stdout or 'ROADSIDE_SERVICE_FAIL' in result.stdout or 'ROADSIDE_RES_NOTE FAIL' in result.stdout:
    raise SystemExit(f'trial failed; full output: {log}')
print(f'World retained for manual inspection at {world}')
