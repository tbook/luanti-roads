#!/usr/bin/env python3
"""Run the growth trial in a new disposable VoxeLibre world, in two launches.

Phase 1 builds the world, walks consecutive bends, edits a seam and interrupts a
fourth cycle. Phase 2 starts the same world again without rewriting anything and
checks what restart did to the persisted state.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--luanti', required=True)
parser.add_argument('--mg-name', default='singlenode', choices=['singlenode', 'flat', 'v7'],
    help='mapgen for the disposable world; the trial area is pre-filled with stone either way')
parser.add_argument('--interrupt', default='planning', choices=['planning', 'build'],
    help='where the fourth cycle is cut off before the restart: during planning (zero writes, '
         'expect stopped) or right after construction (expect uncertain)')
parser.add_argument('--port', type=int, default=30126, help='server port for the disposable world')
parser.add_argument('--scenario', default='all', choices=['growth', 'junction', 'scheduler', 'walking', 'village', 'village_departures', 'partial', 'track', 'footbridge', 'roadside', 'village_spawn', 'all'],
    help='growth: bends, Towns attachment and interruption; junction: roads joining roads (T and end to end, '
         'interruption in a second disposable world); scheduler: automatic growth by scripted player proximity '
         '(own disposable world, not part of all); village_departures: #113 automatic village '
         'departures (own world, single phase, not part of all); roadside: #198 roadside buildings beside really grown '
         'legs (two phases, natural terrain, lowered spacing, not part of all); all runs growth and junction')
parser.add_argument('--cycles', type=int, default=8, help='roadside scenario: growth cycles in phase 1 (at least)')
parser.add_argument('--seed', type=int, default=198, help='roadside scenario: map seed')
parser.add_argument('--world', help='reuse this existing trial world instead of creating one (use with --phase 2 and one --scenario)')
parser.add_argument('--phase', type=int, choices=[1, 2], help='run only this phase (2 needs --world)')
args = parser.parse_args()
if args.phase == 2 and not args.world:
    parser.error('--phase 2 needs --world from an earlier phase 1')
if args.world and args.scenario == 'all':
    parser.error('--world needs one --scenario (growth or junction)')
root = Path(__file__).resolve().parents[2]
here = Path(__file__).parent


MODS = Path.home() / 'Library' / 'Application Support' / 'minetest' / 'mods'


def make_world(scenario=None):
    world = Path(tempfile.mkdtemp(prefix='roads-growth-trial-'))
    trial = world / 'worldmods' / 'roads_trial'
    trial.mkdir(parents=True)
    (world / 'worldmods' / 'country_roads').symlink_to(root, target_is_directory=True)
    for name in ('init.lua', 'service.lua', 'layout.lua'):
        (trial / name).write_bytes((here / name).read_bytes())
    shutil.copytree(root / 'src', trial / 'src')
    shutil.copytree(root / 'schematics' / 'roadside', trial / 'schematics' / 'roadside')
    # roads hard-depends on Living Villages (and it on mcl_decor); link them read-only.
    for name in ('living_villages', 'mcl_decor'):
        (world / 'worldmods' / name).symlink_to(MODS / name, target_is_directory=True)
    (trial / 'mod.conf').write_text('name = roads_trial\ndepends = country_roads\n')
    (world / 'world.mt').write_text('gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\n'
        'auth_backend = sqlite3\nmod_storage_backend = sqlite3\nload_mod_country_roads = true\nload_mod_roads_trial = true\n'
        'load_mod_living_villages = true\nload_mod_mcl_decor = true\n')
    if scenario in ('roadside', 'village_spawn'):
        # Natural terrain (the trial's survey band is y -32..31): flat ground at 0, or default v7 with the sea pushed down.
        extra = 'mgflat_ground_level = 0\n' if args.mg_name == 'flat' else 'mgv7_spflags = nomountains,noridges,nofloatlands\n'
        (world / 'map_meta.txt').write_text(f'mg_name = {args.mg_name}\nseed = {args.seed}\nwater_level = -30\nchunksize = 5\n{extra}[end_of_params]\n')
    return world


def launch(world, phase, pass_marker, scenario):
    config = world / f'trial-phase{phase}.conf'
    config.write_text(f'mg_name = {args.mg_name}\nserver_announce = false\nport = {args.port}\n'
        'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\nserver_map_save_interval = 5.3\n'
        + ('roads_roadside_buildings = true\nroads_roadside_spacing_min = 40\nroads_roadside_spacing_max = 60\n' if scenario == 'roadside' else '') +
        f'roads_growth_automatic = {str(scenario in ("scheduler", "walking")).lower()}\nroads_trial_phase = {phase}\nroads_trial_interrupt = {args.interrupt}\nroads_trial_scenario = {scenario}\nroads_trial_roadside_cycles = {args.cycles}\n')
    # A private user path with only the games directory: other checkouts of this mod in the
    # global mods directory would otherwise collide on the mod name "country_roads".
    user = world / 'userpath'
    if not user.exists():
        user.mkdir()
        (user / 'games').symlink_to(Path.home() / 'Library' / 'Application Support' / 'minetest' / 'games', target_is_directory=True)
    env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
    result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config),
        '--logfile', ''], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900, env=env)
    log = world / f'trial-phase{phase}-output.txt'
    log.write_text(result.stdout)
    print(f'--- phase {phase} ---', flush=True)
    for line in result.stdout.splitlines():
        if 'GROWTH_TRIAL_' in line or 'ERROR[' in line or '[roads] roadside' in line or '[roads] village spawn' in line:
            print(line)
    if result.returncode or pass_marker not in result.stdout or 'GROWTH_TRIAL_FAIL' in result.stdout:
        raise SystemExit(f'Phase {phase} failed; full output: {log}')


scenarios = ['growth', 'junction'] if args.scenario == 'all' else [args.scenario]
for scenario in scenarios:
    world = Path(args.world) if args.world else make_world(scenario)
    print(f'Disposable world ({scenario}): {world}', flush=True)
    if args.phase != 2:
        launch(world, 1, 'GROWTH_TRIAL_PHASE1_PASS', scenario)
    if args.phase != 1 and scenario not in ("walking", "village", "village_departures", "partial", "track", "footbridge", "village_spawn"):
        launch(world, 2, 'GROWTH_TRIAL_PASS', scenario)
        print(f'Trial passed: both phases ({scenario}).')
