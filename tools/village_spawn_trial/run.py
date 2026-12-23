#!/usr/bin/env python3
"""Spike #226: spawn VoxeLibre/Living Villages villages beside a simulated road.

Creates a disposable world with Living Villages (and Towns, unless --no-towns) as
world mods plus the trial mod in ./mod, runs a headless server, and prints the
VST_ evidence lines. The world and full log are kept at the printed path.
"""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MODS = Path.home() / 'Library' / 'Application Support' / 'minetest' / 'mods'

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--mg-name', choices=('flat', 'v7'), default='flat')
ap.add_argument('--seed', default='226')
ap.add_argument('--sites', type=int, default=1)
ap.add_argument('--offset', type=int, default=24, help='road end to planned centre, along the heading')
ap.add_argument('--port', type=int, default=30127)
ap.add_argument('--no-towns', action='store_true')
ap.add_argument('--towns-auto', choices=('off', 'survey', 'on'), default='off',
    help='towns_auto_mode; on lets Towns inspect sites (and suppress villages) while the trial runs')
ap.add_argument('--ymin', type=int, default=-64)
ap.add_argument('--terraform', choices=('settlements', 'protected'), default='settlements')
ap.add_argument('--road-node', default='mcl_core:cobble')
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-village-spawn-trial-'))
worldmods = world / 'worldmods'
worldmods.mkdir()
(worldmods / 'village_spawn_trial').symlink_to(HERE / 'mod', target_is_directory=True)
# Living Villages hard-depends on mcl_decor; link both read-only.
for name in ('living_villages', 'mcl_decor'):
    (worldmods / name).symlink_to(MODS / name, target_is_directory=True)
mods = ['village_spawn_trial', 'living_villages', 'mcl_decor']
if not args.no_towns:
    (worldmods / 'towns').symlink_to(MODS / 'towns', target_is_directory=True)
    mods.append('towns')
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\n' + ''.join(f'load_mod_{m} = true\n' for m in mods))
config = world / 'trial.conf'
config.write_text(
    f'mg_name = {args.mg_name}\nserver_announce = false\nport = {args.port}\n'
    'server_unload_unused_data_timeout = 100000\nserver_map_save_interval = 5.3\n'
    f'vst_sites = {args.sites}\nvst_offset = {args.offset}\nvst_ymin = {args.ymin}\ntowns_auto_mode = {args.towns_auto}\nvst_terraform = {args.terraform}\nvst_road_node = {args.road_node}\n')
(world / 'map_meta.txt').write_text(f'mg_name = {args.mg_name}\nseed = {args.seed}\nchunksize = 5\n[end_of_params]\n')
print(f'Disposable {args.mg_name} world (seed {args.seed}): {world}', flush=True)
# Private user path with only the games directory, so no other mod checkouts load.
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(Path.home() / 'Library' / 'Application Support' / 'minetest' / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config), '--logfile', ''],
    text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1500, env=env)
log = world / 'village-spawn-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'VST_' in line or 'ERROR[' in line or '[living_villages] village planned' in line \
            or '[living_villages] no village' in line or '[living_villages] smoothed' in line or 'village guard' in line:
        print(line)
print(f'Full output: {log}')
if 'VST_PASS' not in result.stdout:
    raise SystemExit('trial did not pass')
