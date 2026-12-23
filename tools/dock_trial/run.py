#!/usr/bin/env python3
"""Run one deterministic terminal-dock integration trial in a disposable world.

The shoreline itself is written as bounded terrain in a fresh flat or v7 world.
This keeps the four acceptance geometries repeatable while exercising the real
engine-backed survey, growth service, candidate discovery, planner and builder.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / 'tools' / 'growth_trial'

ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument('--luanti', default='/Applications/luanti.app/Contents/MacOS/luanti')
ap.add_argument('--mg-name', choices=('flat', 'v7'), required=True)
ap.add_argument('--case', choices=('beach', 'steep', 'narrow', 'unreachable', 'restart'), required=True)
ap.add_argument('--seed', default='120')
ap.add_argument('--port', type=int, default=30126)
args = ap.parse_args()

world = Path(tempfile.mkdtemp(prefix='roads-dock-trial-'))
worldmods = world / 'worldmods'
trial = worldmods / 'roads_trial'
trial.mkdir(parents=True)
(worldmods / 'country_roads').symlink_to(ROOT, target_is_directory=True)
for name in ('init.lua', 'layout.lua'):
    shutil.copy2(BASE / name, trial / name)
shutil.copytree(ROOT / 'src', trial / 'src')

# Reuse the existing real growth-service engine fixture without changing its
# checked-in files. The injected branch is confined to this new disposable mod.
init_text = (trial / 'init.lua').read_text()
init_text = init_text.replace(
    "or core.settings:get('roads_trial_scenario')=='village' then",
    "or core.settings:get('roads_trial_scenario')=='village' or core.settings:get('roads_trial_scenario')=='dock' then")
(trial / 'init.lua').write_text(init_text)

service_text = (BASE / 'service.lua').read_text()
needle = "return function(phase, done, mod_storage)\n    local scenario = core.settings:get('roads_trial_scenario')"
if needle not in service_text:
    raise SystemExit('growth trial service hook moved; update dock trial injector')
write_hook = "write = function(p, n) core.swap_node(p, n) end"
if write_hook not in service_text:
    raise SystemExit('growth trial builder hook moved; update dock trial write counter')
service_text = service_text.replace(write_hook,
    "write = function(p, n) counters.writes = (counters.writes or 0) + 1; core.swap_node(p, n) end")
service_text = service_text.replace(
    "local function new_planner(terrain, request, config) return planner.new(terrain, request, config) end",
    "local dock_geometry = load('dock_geometry')\n    local function new_planner(terrain, request, config) "
    "config.dock_geometry, config.dock_classify = dock_geometry, surface.classify; return planner.new(terrain, request, config) end")
service_text = service_text.replace(
    "local function compose(terrain, route, config) return plans.compose(terrain, route, config) end",
    "local function compose(terrain, route, config) config.dock_geometry, config.dock_classify = dock_geometry, surface.classify; "
    "return plans.compose(terrain, route, config) end")
service_text = service_text.replace(
    "compose = compose, start_build = start_build, save_interval = interval,",
    "compose = compose, dock_candidates = load('dock_candidates'), start_build = start_build, save_interval = interval,")
service_text = service_text.replace(
    "builder.set_seam_dependencies(seam, raster)",
    "builder.set_seam_dependencies(seam, raster); builder.set_dock_dependency(load('dock_geometry'))")
for hook in ("local function new_planner", "local function compose", "dock_candidates = load('dock_candidates')"):
    if hook not in service_text:
        raise SystemExit('growth trial service hook moved: ' + hook)
scenario = r'''
local function dock_fill(kind)
    local vm = core.get_voxel_manip()
    local fill_max_y = 256
    local emin, emax = vm:read_from_map(a, {x=b.x,y=fill_max_y,z=b.z})
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax})
    local data = vm:get_data()
    local stone = core.get_content_id('mcl_core:stone')
    local dirt = core.get_content_id('mcl_core:dirt')
    local water = core.get_content_id('mcl_core:water_source')
    local air = core.get_content_id('air')
    local function ground_y(x, z)
        if kind == 'steep' and x == 256 and math.abs(z) <= 1 then return 2 end
        return 0
    end
    for z = a.z, b.z do
        for y = a.y, fill_max_y do
            for x = a.x, b.x do
                local gy = ground_y(x, z)
                local id
                if y > math.max(gy, 0) then
                    id = air
                elseif (x <= (kind == 'restart' and 253 or 256) or x >= 300 or (kind == 'narrow' and x >= 267)) and math.abs(z) <= 1 then
                    id = y == gy and dirt or stone
                else
                    id = y >= -3 and water or stone
                end
                data[area:index(x, y, z)] = id
            end
        end
    end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    if core.fix_light then core.fix_light(a, {x=b.x,y=fill_max_y,z=b.z}) end
    if kind == 'unreachable' then
        for x = 251, 254 do for z = -1, 1 do
            core.set_node({x=x,y=1,z=z}, {name='mcl_core:obsidian'})
        end end
    end
end

local function dock_one(done, mod_storage)
    local kind = core.settings:get('roads_trial_dock_case')
    assert(kind == 'beach' or kind == 'steep' or kind == 'narrow' or kind == 'unreachable' or kind == 'restart', 'invalid dock case')
    dock_fill(kind)
    local trap = {mod_storage = mod_storage}
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters, {shapes = kind == 'restart'})
    check(s.outward:start({settlement_id = SID, exit_id = EXIT, requester = 'trial',
        policy = {version = 1, seed = 1}, candidates = {{x = 248, z = 0}}}))
    wait(function() return s.outward:status() == nil end, function()
        local source = check(s.outward:status(SID))
        assert(source.state == 'built' and source.writes == 'all', core.serialize(source.error))
        local op = check(s.outward:operation(source.op_id))
        local road_id = 'growth:v1:' .. source.op_id
        assert(s.grow('adopt ' .. source.op_id):find('is adopted from outward operation', 1, true))
        local endpoint = check(s.service:status(road_id)).endpoint
        counters.builds, counters.writes, counters.surveys = 0, 0, 0
        local global_steps, max_step = 0, 0
        core.register_globalstep(function(dt)
            global_steps = global_steps + 1
            if dt > max_step then max_step = dt end
        end)
        local started = core.get_us_time()
        assert(s.grow('extend ' .. road_id):find('Growth cycle', 1, true))
        wait(function() return s.service.active == nil end, function()
            local status = check(s.service:status(road_id))
            local report = {case=kind, mapgen=core.get_mapgen_setting('mg_name'), seed=args_seed,
                endpoint=endpoint, state=status.state, revision=status.revision, attempts=status.attempts,
                dock=status.dock, stop=status.stop, writes=counters.writes, builds=counters.builds,
                surveys=counters.surveys, elapsed_seconds=(core.get_us_time()-started)/1000000,
                globalsteps=global_steps, max_globalstep_seconds=max_step}
            core.log('action', 'DOCK_TRIAL_RESULT ' .. core.serialize(report))
            if kind == 'beach' or kind == 'restart' then
                assert(status.state == 'terminal' and status.dock and status.dock.ran
                    and status.dock.landing and status.dock.tip and counters.writes > 0,
                    'low beach did not produce a terminal dock: '..core.serialize(report))
                if kind == 'restart' then
                    -- The road ends 6 nodes from the water (x 253 is the last land), so the direct dock and every
                    -- site from 8 ahead fail: the dock comes from the seam 8 nodes back (#181), and a walk over
                    -- the real nodes from the middle of the road must reach the dock tip.
                    assert(status.dock.restart and status.dock.restart.back == 8 and status.dock.restart.side == 0
                        and status.dock.reasons.landing > 0, 'dock did not come from a restart: '..core.serialize(report))
                    FULL_ROAD['mcl_core:wood'] = true
                    local reached = exact_walk(endpoint.x - 20, 0, {x1 = endpoint.x - 40, x2 = 300, z1 = -12, z2 = 12})
                    local tip = status.dock.tip
                    assert(reached[endpoint.x .. ':0'], 'cannot walk to the old road end')
                    assert(reached[tip.x .. ':' .. tip.z], 'cannot walk from the road onto the dock tip: '..core.serialize(report))
                    core.log('action', 'DOCK_TRIAL_WALK ' .. core.serialize({from = endpoint.x - 20, tip = tip, restart = status.dock.restart}))
                end
            else
                assert(status.state == 'stopped' and counters.writes == 0
                    and status.dock and status.dock.ran,
                    kind .. ' shoreline should run dock fallback then stop with zero growth writes: '..core.serialize(report))
                assert(not status.dock.tip, 'rejected shoreline unexpectedly built a dock')
                if kind == 'steep' or kind == 'narrow' then
                    assert(status.dock.qualified == 0 and #status.dock.routes == 0,
                        kind .. ' should reject every dock candidate: '..core.serialize(report))
                elseif kind == 'unreachable' then
                    assert(status.dock.qualified == 1 and #status.dock.routes == 1
                        and status.dock.routes[1].code == 'bounded_no_route',
                        'unreachable case should qualify one candidate and exhaust bounded routing: '..core.serialize(report))
                end
            end
            core.log('action', 'DOCK_TRIAL_PASS '..kind)
            done()
        end)
    end)
end

'''
service_text = service_text.replace(needle, scenario + needle)
service_text = service_text.replace(
    "elseif phase == 1 then phase_one(done, mod_storage) else phase_two(done, mod_storage) end",
    "elseif scenario == 'dock' then dock_one(done, mod_storage)\n            elseif phase == 1 then phase_one(done, mod_storage) else phase_two(done, mod_storage) end")
if "elseif scenario == 'dock' then dock_one" not in service_text:
    raise SystemExit('could not wire injected dock scenario')
(trial / 'service.lua').write_text(service_text)
(trial / 'mod.conf').write_text('name = roads_trial\ndepends = country_roads\n')
(world / 'world.mt').write_text(
    'gameid = mineclone2\nbackend = sqlite3\nplayer_backend = sqlite3\nauth_backend = sqlite3\n'
    'mod_storage_backend = sqlite3\nload_mod_country_roads = true\nload_mod_roads_trial = true\n')
config = world / 'trial.conf'
config.write_text(
    f'mg_name = {args.mg_name}\nserver_announce = false\nport = {args.port}\n'
    'mg_flags = nodecorations,nocaves,nodungeons\nserver_unload_unused_data_timeout = 100000\n'
    'server_map_save_interval = 5.3\nroads_growth_automatic = false\nroads_trial_phase = 1\n'
    'roads_trial_scenario = dock\nroads_trial_dock_case = %s\n' % args.case)
(world / 'map_meta.txt').write_text(f'mg_name = {args.mg_name}\nseed = {args.seed}\nchunksize = 5\n[end_of_params]\n')

# Values interpolated into the Lua helper are data only.
args_seed = args.seed
# Add the seed to the trial settings for the Lua report.
config.write_text(config.read_text() + f'roads_trial_dock_seed = {args.seed}\n')
service_text = (trial / 'service.lua').read_text().replace('seed=args_seed,', "seed=core.settings:get('roads_trial_dock_seed'),")
(trial / 'service.lua').write_text(service_text)

print(f'Disposable {args.mg_name} {args.case} world (seed {args.seed}): {world}', flush=True)
# A private user path with only the games directory, so other checkouts of this mod are not loaded too.
user = world / 'userpath'
user.mkdir()
(user / 'games').symlink_to(Path.home() / 'Library' / 'Application Support' / 'minetest' / 'games', target_is_directory=True)
env = dict(os.environ, LUANTI_USER_PATH=str(user), MINETEST_USER_PATH=str(user))
result = subprocess.run([args.luanti, '--server', '--world', str(world), '--config', str(config),
    '--logfile', ''], env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
log = world / 'dock-trial-output.txt'
log.write_text(result.stdout)
for line in result.stdout.splitlines():
    if 'DOCK_TRIAL_' in line or 'GROWTH_TRIAL_FAIL' in line or 'ERROR[' in line:
        print(line)
if result.returncode or 'DOCK_TRIAL_PASS ' + args.case not in result.stdout:
    raise SystemExit(f'trial failed; full output: {log}')
print(f'World retained for manual inspection at {world}')
