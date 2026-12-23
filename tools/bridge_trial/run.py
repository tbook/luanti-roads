#!/usr/bin/env python3
"""Run one bridge integration trial in a disposable VoxeLibre world.

Cases: river (steep banks, water below), ragged (river with ground jutting into the deck lanes and plants under the deck), chasm (dry), wide (river wider than MAX_SPAN, must not
bridge), probes (lava under a plank deck and
daylight under leaves; no road). The terrain is written as bounded, controlled geometry in a
fresh flat or v7 world; the survey, growth service, bridge discovery, planner, composer and
builder are the real ones. Modeled on tools/dock_trial/run.py.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / 'tools' / 'growth_trial'
HERE = Path(__file__).resolve().parent

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--mg-name', choices=('flat', 'v7'), default='flat')
ap.add_argument('--case', choices=('river', 'chasm', 'wide', 'probes', 'ragged', 'lead'), required=True)
ap.add_argument('--seed', default='120')
ap.add_argument('--port', type=int, default=30126)
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-bridge-trial-'))
worldmods = world / 'worldmods'
trial = worldmods / 'roads_trial'
trial.mkdir(parents=True)
(worldmods / 'country_roads').symlink_to(ROOT, target_is_directory=True)
for name in ('init.lua', 'layout.lua'):
    shutil.copy2(BASE / name, trial / name)
shutil.copytree(ROOT / 'src', trial / 'src')


def replace(text, old, new):
    if old not in text:
        raise SystemExit('growth trial hook moved; update bridge trial injector: ' + old[:60])
    return text.replace(old, new)


init_text = (trial / 'init.lua').read_text()
init_text = replace(init_text,
    "or core.settings:get('roads_trial_scenario')=='track' then",
    "or core.settings:get('roads_trial_scenario')=='track' or core.settings:get('roads_trial_scenario')=='bridge' then")
(trial / 'init.lua').write_text(init_text)

t = (BASE / 'service.lua').read_text()
t = replace(t, "write = function(p, n) core.swap_node(p, n) end",
    "write = function(p, n) counters.writes = (counters.writes or 0) + 1; core.swap_node(p, n) end")
t = replace(t, "local function new_planner(terrain, request, config) return planner.new(terrain, request, config) end",
    "local dock_geometry, bridge_geometry = load('dock_geometry'), load('bridge_geometry')\n"
    "    local function new_planner(terrain, request, config) config.dock_geometry, config.dock_classify = dock_geometry, surface.classify; "
    "return planner.new(terrain, request, config) end")
t = replace(t, "local function compose(terrain, route, config) return plans.compose(terrain, route, config) end",
    "local function compose(terrain, route, config) config.dock_geometry, config.dock_classify = dock_geometry, surface.classify; "
    "config.bridge_geometry, config.bridge_classify = bridge_geometry, surface.classify; "
    "return plans.compose(terrain, route, config) end")
t = replace(t, "compose = compose, start_build = start_build, save_interval = interval,",
    "compose = compose, dock_candidates = load('dock_candidates'), bridge_candidates = load('bridge_candidates'), "
    "bridge_geometry = bridge_geometry, start_build = start_build, save_interval = interval,")
# Same dependency wiring as init.lua for what these cases touch.
t = replace(t, "builder.set_seam_dependencies(seam, raster)\nlocal outward,",
    "builder.set_seam_dependencies(seam, raster)\n"
    "builder.set_dock_dependency(load('dock_geometry')); builder.set_bridge_dependency(load('bridge_geometry'))\n"
    "plans.set_shapes_dependency(load('road_shapes'))\nlocal outward,")
needle = "return function(phase, done, mod_storage)\n    local scenario = core.settings:get('roads_trial_scenario')"
t = replace(t, needle, (HERE / 'scenario.lua').read_text() + needle)
t = replace(t, "elseif phase == 1 then phase_one(done, mod_storage) else phase_two(done, mod_storage) end",
    "elseif scenario == 'bridge' then bridge_one(done, mod_storage)\n"
    "            elseif phase == 1 then phase_one(done, mod_storage) else phase_two(done, mod_storage) end")
(trial / 'service.lua').write_text(t)
(trial / 'mod.conf').write_text('name = roads_trial\ndepends = country_roads\n')
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\nload_mod_country_roads = true\nload_mod_roads_trial = true\n')
config = world / 'trial.conf'
config.write_text(
    f'mg_name = {args.mg_name}\nserver_announce = false\nport = {args.port}\n'
    'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\n'
    'server_map_save_interval = 5.3\nroads_growth_automatic = false\nroads_trial_phase = 1\n'
    f'roads_trial_scenario = bridge\nroads_trial_bridge_case = {args.case}\n')
(world / 'map_meta.txt').write_text(f'mg_name = {args.mg_name}\nseed = {args.seed}\nchunksize = 5\n[end_of_params]\n')

print(f'Disposable {args.mg_name} {args.case} world (seed {args.seed}): {world}', flush=True)
# A private user path with only the games directory: other checkouts of this mod in the
# global mods directory would otherwise collide on the mod name "country_roads".
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(Path.home() / 'Library' / 'Application Support' / 'minetest' / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config),
    '--logfile', ''], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900, env=env)
log = world / 'bridge-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'BRIDGE_TRIAL_' in line or 'GROWTH_TRIAL_FAIL' in line or 'ERROR[' in line:
        print(line)
if result.returncode or 'BRIDGE_TRIAL_PASS ' + args.case not in result.stdout:
    raise SystemExit(f'trial failed; full output: {log}')
print(f'World retained for manual inspection at {world}')
