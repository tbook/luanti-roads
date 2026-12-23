-- SPDX-License-Identifier: GPL-3.0-or-later
-- Engine phases of the growth trial. Towns and terrain surveying are scripted;
-- construction, node reads, metadata, protection, timers, map storage and mod
-- storage are the real engine's. The growth steps go through the registered
-- /roads_grow definition.
--
-- Destinations are the real towns_destinations provider and resolver over the real
-- towns_adapter and a scripted towns_api (the Towns mod itself is not loaded): the
-- published exits are really built in the world (layout.towns), so cycle 1 steers by
-- waypoint toward a distant town (partial_progress), cycle 2 meets a town whose exit
-- faces away from the road (rejected before any write; the real 96-node fallback
-- builds), cycle 3 sees no town, and the fourth cycle is a final attachment to the
-- graded width-4 exit, which is the cycle that is cut off. In phase 2 that
-- attachment is retried (planning cut: connected, walked) or inspected (build cut:
-- uncertain, claim kept, geometry compared). The straight trajectory is the same.
--
-- Phase 1 (fresh world): pre-fill a flat stone area with obstacle walls
-- (layout.lua), build a fresh outward road that records a growth seed, adopt it,
-- walk three consecutive continuation cycles that each bend round a wall, edit the
-- seam (extension is refused, nothing is repaired), restore it, then start a
-- fourth cycle that is deliberately cut off (roads_trial_interrupt = planning or
-- build) and shut the server down.
-- Phase 2 (second launch of the SAME world; nothing is rewritten): check what
-- the restart made of the persisted registry, that nothing was replayed, and
-- then exercise the road that the interrupted state allows.
-- Returns function(phase, done, mod_storage); mod_storage must be obtained at
-- mod load time (core.get_mod_storage is not available later).
local root = core.get_modpath('roads_trial')
local function load(n) return dofile(root .. '/src/' .. n .. '.lua') end
local layout = dofile(root .. '/layout.lua')
local surface, raster, edges, planner, plans, builder, seam =
    load('surface'), load('raster'), load('edges'), load('planner'), load('plans'), load('build'), load('seam')
edges.set_raster(raster); planner.set_edges(edges); plans.set_dependencies(raster, edges)
seam.set_classify(surface.classify)
planner.set_seam_dependencies(seam, raster); plans.set_seam_dependency(seam); builder.set_seam_dependencies(seam, raster)
local outward, outward_store, growth, growth_store = load('outward'), load('outward_store'), load('growth'), load('growth_store')
local commands = load('commands')
local growth_policy = load('growth_policy')
local connectors, towns_adapter, towns_destinations = load('connectors'), load('towns_adapter'), load('towns_destinations')
local road_destinations = load('road_destinations')
local village_adapter, village_destinations = load('village_adapter'), load('village_destinations')
local natural_ground, village_departures, village_departures_auto = load('natural_ground'), load('village_departures'), load('village_departures_auto')
local growth_scheduler = load('growth_scheduler')
local growth_registration = load('growth_registration')
local track = load('track')
assert(track.set_dependencies(raster, edges))
plans.set_shapes_dependency(load('road_shapes'))
local access = surface.engine_access(core)
local SID, EXIT = 'trial:0:0', '+x:200:0'
local COBBLE, DIRT = 'mcl_core:cobble', 'mcl_core:dirt'
-- Full road blocks: cobble, or a worn family (road_materials WEAR).
local FULL_ROAD = {['mcl_core:cobble']=true, ['mcl_core:mossycobble']=true, ['mcl_core:andesite_smooth']=true, ['mcl_core:stonebrick']=true}
local ORIGIN_X, CYCLE = 248, layout.CYCLE_LENGTH   -- seed endpoint x; nodes per continuation cycle
local TOWNS = layout.towns(ORIGIN_X)
local STEER = TOWNS.steer.exits[1]               -- the exit the road finally attaches to
local STEER_FULL_ID = TOWNS.steer.id .. '/' .. STEER.id
local EXPECT_KEY = 'trial_expect'
local function timer(p) return core.get_node_timer(p):is_started() end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function check(v, e) assert(v, core.serialize(e)); return v end
local function fail(err)
    core.log('error', 'GROWTH_TRIAL_FAIL ' .. tostring(err))
    core.request_shutdown('trial failed', false, 0)
end
-- Errors in core.after callbacks would abort the server without a marker line.
local function guarded(fn)
    return function(...)
        local ok, err = xpcall(fn, debug.traceback, ...)
        if not ok then fail(err) end
    end
end

-- The area must cover every survey window: 4 cycles of 96 nodes plus 32 margin.
local a, b = {x = 160, y = -32, z = -40}, {x = 680, y = 31, z = 70}

local function fill_area()
    local vm = core.get_voxel_manip()
    local emin, emax = vm:read_from_map(a, b)
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax}); local data = vm:get_data()
    local stone, air = core.get_content_id('mcl_core:stone'), core.get_content_id('air')
    for z = a.z, b.z do for y = a.y, b.y do for x = a.x, b.x do data[area:index(x, y, z)] = y <= 0 and stone or air end end end
    local wall = core.get_content_id(layout.WALL_NODE)
    layout.each_wall_node(ORIGIN_X, function(x, y, z) data[area:index(x, y, z)] = wall end)
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    -- Really built published exits (real stair and slab nodes with their facedirs).
    for _, town in pairs(TOWNS) do
        layout.each_exit_node(town.exits[1], function(x, y, z, name, param2)
            core.set_node({x = x, y = y, z = z}, {name = name, param2 = param2})
        end)
    end
end

-- Independent walking oracle over the real world: breadth-first search over columns
-- whose top node is a road, stair or slab with three clear nodes above it; a step to a
-- neighbouring column may rise at most one node. Returns the set of reached "x:z" keys.
local function walk_world(sx, sz, box)
    core.load_area({x = box.x1, y = -8, z = box.z1}, {x = box.x2, y = 8, z = box.z2})
    local function standing(x, z)
        for y = 6, -4, -1 do
            local n = core.get_node({x = x, y = y, z = z})
            if n.name ~= 'air' then
                local height = n.name == 'mcl_stairs:slab_cobble' and y
                    or (FULL_ROAD[n.name] or n.name == 'mcl_stairs:stair_cobble') and y + 0.5
                if not height then return nil end
                for dy = 1, 3 do
                    if core.get_node({x = x, y = y + dy, z = z}).name ~= 'air' then return nil end
                end
                return height
            end
        end
    end
    local seen, queue = {}, {{x = sx, z = sz}}
    local first = standing(sx, sz)
    if not first then return seen end
    seen[sx .. ':' .. sz] = first
    local i = 1
    while i <= #queue do
        local p = queue[i]; i = i + 1
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local x, z = p.x + d[1], p.z + d[2]
            local id = x .. ':' .. z
            if not seen[id] and x >= box.x1 and x <= box.x2 and z >= box.z1 and z <= box.z2 then
                local here = standing(x, z)
                if here and math.abs(here - seen[p.x .. ':' .. p.z]) <= 1 then
                    seen[id] = here; queue[#queue + 1] = {x = x, z = z}
                end
            end
        end
    end
    return seen
end
-- Does the walk from the seam reach every column of the built exit's first row?
local function arrived(from_x)
    local reached = walk_world(from_x, 0, {x1 = from_x - 4, x2 = STEER.columns[1].x + 2, z1 = -20, z2 = 20})
    for _, c in ipairs(STEER.columns) do if not reached[c.x .. ':' .. c.z] then return false end end
    return true
end

-- Logs why a column is or is not known natural ground (diagnostic only).
local function diagnose(x, z)
    local t = surface.inspect({min_x = x, max_x = x, min_y = a.y, max_y = b.y, min_z = z, max_z = z}, 'roads_trial', access)
    local col = t and t.get_column(x, z) or {}
    local odd = {}
    for y = b.y, a.y, -1 do
        local n = core.get_node_or_nil({x = x, y = y, z = z})
        local name = n and n.name or 'nil'
        if name ~= 'air' and name ~= 'mcl_core:stone' then odd[#odd + 1] = y .. '=' .. name end
    end
    core.log('action', 'GROWTH_TRIAL_COLUMN ' .. core.serialize({x = x, z = z, status = col.status, reason = col.reason,
        light = core.get_natural_light({x = x, y = b.y, z = z}, 0.5), odd = odd}))
end

-- opts.roads: the junction scenario. The registered-road provider and resolver are the
-- only destination provider (no Towns), exits are looked up per settlement and exit id.
local function services(trap, counters, opts)
    opts = opts or {}
    local exits, joins_service = {}, nil
    local slot_jobs = {active = nil}
    function slot_jobs:hold(holder)
        if self.active then return nil, {code = 'busy', reason = 'slot busy'} end
        self.active = {holder = holder, external = true}; return self.active
    end
    function slot_jobs:release(t) if self.active == t then self.active = nil end end
    local function now() return core.get_us_time() / 1e6 end
    local function rect(p, q)
        return {min_x = math.min(p.x, q.x) - 32, max_x = math.max(p.x, q.x) + 32, min_y = -32, max_y = 31,
            min_z = math.min(p.z, q.z) - 32, max_z = math.max(p.z, q.z) + 32}
    end
    local survey = {plan = function(p, q)
        local r = rect(p, q)
        return {chunks = {{ix = 0, iy = 0, iz = 0}}, chunk_count = 1, chunk_bounds = r, requested_bounds = r}
    end}
    local function start_survey(p, q, owner)
        counters.surveys = counters.surveys + 1
        local r = rect(p, q)
        check(r.min_x >= a.x and r.max_x <= b.x and r.min_z >= a.z and r.max_z <= b.z, 'trial area too small')
        if trap.fail_survey then
            -- A scripted terrain-survey failure: the cycle stops with zero writes (a blocked road).
            return nil, {code = 'survey_failed', reason = 'scripted survey failure'}
        end
        if trap.survey then
            -- Planning never finishes: the interrupted cycle stays in the surveying stage.
            local job = {}
            function job:status() return {status = 'running'} end
            function job:cancel() end
            trap.fire('planning')
            return job
        end
        -- The scripted survey reads only loaded blocks, and the engine unloads idle ones
        -- (no player is online), so load the surveyed window from the map first.
        check(core.load_area({x = r.min_x, y = r.min_y, z = r.min_z}, {x = r.max_x, y = r.max_y, z = r.max_z}) ~= false,
            'survey window could not be loaded')
        local terrain = check(surface.inspect(r, owner, access))
        local goal_col = terrain.get_column(q.x, q.z)
        core.log('action', 'GROWTH_TRIAL_SURVEY ' .. core.serialize({from = p, to = q, goal_status = goal_col.status, reason = goal_col.reason}))
        if goal_col.status ~= 'ok' then diagnose(q.x, q.z) end
        local job = {state = 'succeeded'}
        function job:status() return {status = self.state, terrain = terrain, metrics = {}} end
        function job:cancel() self.state = 'cancelled' end
        return job
    end
    local function new_planner(terrain, request, config) return planner.new(terrain, request, config) end
    local function compose(terrain, route, config) return plans.compose(terrain, route, config) end
    local function start_build(plan, finished, guard)
        if trap.refuse_build then
            trap.refuse_build = false
            return nil, {code = 'build_failed', reason = 'trial: the build was refused'}
        end
        counters.builds = counters.builds + 1
        if trap.block_village then
            trap.block_village = false
            local prior = guard
            guard = function(p) trap.village.revision=trap.village.revision+1; return prior(p) end
        end
        local callback = finished
        if trap.build then
            -- The real builder writes the segment, but its completion never reaches the
            -- growth service: the shape of a stop right after construction.
            callback = function(err, metrics)
                core.log('action', 'GROWTH_TRIAL_BUILD_SWALLOWED ' .. core.serialize({err = err, writes = metrics and metrics.writes}))
                trap.fire('build')
            end
        end
        return builder.new(plan, {now = now, guard = guard, after = core.after, load = core.load_area,
            access = access, classify = surface.classify, has_timer = timer, write = function(p, n) core.swap_node(p, n) end}, callback)
    end
    local config = {world = {chunksize = 5}, planner = {weights = {slope = 4, turn = 2, cut = 1, fill = 1}, road_material = COBBLE},
        composition = {road_material = COBBLE, shapes = opts.shapes == true}}
    -- Scripted towns_api v1: which published settlements exist is a per-cycle choice.
    local visible = {}
    local api = {version = 1}
    local function sorted_visible()
        local list = {}
        for _, town in pairs(TOWNS) do if visible[town.id] then list[#list + 1] = town end end
        table.sort(list, function(p, q) return p.id < q.id end)
        return list
    end
    function api.available() return true end
    function api.settlement(id)
        for _, town in ipairs(sorted_visible()) do if town.id == id then return copy(town) end end
        return nil, 'not_found', 'no such settlement'
    end
    function api.settlements() local list = {}; for _, t in ipairs(sorted_visible()) do list[#list + 1] = copy(t) end; return list end
    function api.exclusions(rect)
        local list = {}
        for _, town in ipairs(sorted_visible()) do
            local rects = {copy(town.core)}
            for _, r in ipairs(town.structures) do rects[#rects + 1] = copy(r) end
            local hit = false
            for _, r in ipairs(rects) do
                if r.x1 <= rect.x2 and r.x2 >= rect.x1 and r.z1 <= rect.z2 and r.z2 >= rect.z1 then hit = true end
            end
            if hit then list[#list + 1] = {id = town.id, kind = 'settlement', state = 'complete', rects = rects, y_min = -10, y_max = 40} end
        end
        return list
    end
    function api.writer() return nil end
    local adapter = towns_adapter.new(function() return api end, now)
    local outward_service_ref
    local dest = towns_destinations.new({towns = adapter, outward = function() return outward_service_ref end,
        connectors = connectors, edges = edges, raster = raster, surface = surface, access = access,
        load = function(minp, maxp) return core.load_area(minp, maxp) end, has_timer = timer, owner = growth.OWNER})
    local descriptor = {api_version = 1, settlement_id = SID, exit_id = EXIT, source = 'trial', direction = {x = 1, z = 0},
        anchor = {x = 200, y = 0, z = 0}, columns = {{x = 200, z = 0}, {x = 200, z = 1}}, length = 3,
        profile = {{y = 0, name = COBBLE, param2 = 0}}, center = {x = 190, y = 0, z = 0}, town_type = 'village'}
    local towns = {}
    function towns:settlement(id) return {id = id} end
    function towns:exit(settlement, exit_id) return copy(exits[settlement.id .. '/' .. tostring(exit_id)] or descriptor) end
    function towns:writer() return nil end
    function towns:overlay() return {} end
    function towns:recheck() return true end
    function towns:new_guard() return function() return 'ok' end end
    local storage = {get = function(k) local v = trap.mod_storage:get_string(k); if v == '' then return nil end return v end,
        set = function(k, v) trap.mod_storage:set_string(k, v) end, keys = function() return trap.mod_storage:get_keys() end}
    local deserialize = function(t) return core.deserialize(t, true) end
    local gstore = growth_store.new({storage = storage, serialize = core.serialize, deserialize = deserialize, now = os.time})
    local ostore = outward_store.new({storage = storage, serialize = core.serialize, deserialize = deserialize, now = os.time})
    local interval = function() return tonumber(core.settings:get('server_map_save_interval')) or 5.3 end
    local outward_service
    local providers, attachments, unavailable = dest.providers, dest.attachments, dest.unavailable
    if opts.roads then
        local joins = road_destinations.new({store = gstore, digest = towns_destinations.revision, connectors = connectors,
            edges = edges, raster = raster, surface = surface, access = access,
            load = function(minp, maxp) return core.load_area(minp, maxp) end, has_timer = timer, owner = growth.OWNER})
        providers, attachments, unavailable = joins.providers, joins.attachments, joins.unavailable
        joins_service = joins
    end
    if opts.village then
        local api={version=1,get=function(id) if trap.village and trap.village.id==id then return trap.village end end,
            nearby=function() return {records=trap.village and {trap.village} or {},truncated=false} end}
        local villages=village_destinations.new({villages=village_adapter.new(function() return {villages=api} end),
            access=access,surface=surface,owner=growth.OWNER,load=core.load_area})
        providers,attachments,unavailable=villages.providers,villages.attachments,villages.unavailable
    end
    local service = check(growth.new({policy = growth_policy, providers = providers,
        on_segment_built = function(road_id, segment_id) if trap.on_segment_built then trap.on_segment_built(road_id, segment_id) end end, attachments = attachments,
        on_road_ended = function(road_id, info) if trap.on_road_ended then trap.on_road_ended(road_id, info) end end,
        destination_unavailable = unavailable, towns = adapter, wrap_terrain = towns_adapter.wrap_terrain,
        store = gstore, jobs = slot_jobs, now = now, after = core.after, raster = raster, seam = seam, track = track,
        access = access, has_timer = timer, classify = surface.classify, load_area = core.load_area,
        world_config = function() return config end, survey = survey, start_survey = start_survey, new_planner = new_planner,
        compose = compose, start_build = start_build, save_interval = interval,
        find_operation = function(id) return outward_service:operation(id) end,
        log = function(l, m) core.log(l, m) end}))
    outward_service = check(outward.new({jobs = slot_jobs, towns = towns, store = ostore, now = now, after = core.after,
        world_config = function() return config end, survey = survey, start_survey = start_survey,
        exit_endpoints = function(_, d, target)
            local start = {x = d.anchor.x + 8, y = 0, z = d.anchor.z}
            local goal = {x = target.x, y = 0, z = target.z}
            -- Natural terrain (roadside scenario): the ground is wherever the map put it.
            if opts.natural_ground then start.y = opts.natural_ground(start.x, start.z); goal.y = opts.natural_ground(goal.x, goal.z) end
            return {start = {requested = {x = start.x, y = start.y + 0.5, z = start.z}, ground = copy(start), resolved = copy(start)},
                goal = {requested = {x = goal.x, y = goal.y + 0.5, z = goal.z}, ground = copy(goal), resolved = copy(goal)}}
        end,
        new_planner = new_planner, compose = compose, start_build = start_build, wrap_terrain = function(t) return t end,
        save_interval = interval, growth = service.hooks, log = function(l, m) core.log(l, m) end}))
    local function add_exit(spec)
        local d = copy(descriptor)
        d.settlement_id = spec.sid; d.exit_id = spec.exit; d.anchor = copy(spec.anchor); d.direction = copy(spec.direction)
        d.center = {x = spec.anchor.x - 10, y = 0, z = spec.anchor.z}
        exits[spec.sid .. '/' .. spec.exit] = d
    end
    -- Scheduler scenario: the real proximity scheduler over this trial's growth service, with
    -- scripted connected players and positions (players[name] = feet position, or nil).
    local proximity, players, extends = nil, {}, {}
    if opts.scheduler then
        proximity = check(growth_scheduler.new({enabled = true, now = now,
            connected = function()
                local names = {}
                for name, pos in pairs(players) do if pos then names[#names + 1] = name end end
                return names
            end,
            sample = function(name) return players[name] and copy(players[name]) or nil end,
            roads = function()
                local list = {}
                for _, id in ipairs(gstore:road_ids()) do
                    local road = gstore:road(id)
                    if road then
                        list[#list + 1] = {road_id = id, revision = road.revision, endpoint = road.endpoint, state = road.state,
                            activation = road.activation}
                    end
                end
                return list
            end,
            slot_busy = function() return slot_jobs.active ~= nil end,
            extend = function(road_id, actor)
                -- The record is made before the call: a cycle cut off inside extend never returns.
                local road = gstore:road(road_id)
                local who = players.walker
                local record = {road_id = road_id, actor = actor, revision = road and road.revision,
                    dist = who and road and math.sqrt((who.x - road.endpoint.x) ^ 2 + (who.z - road.endpoint.z) ^ 2) or nil}
                extends[#extends + 1] = record
                local id, err = service:extend(road_id, actor)
                record.id, record.err = id, err
                return id, err
            end,
            log = function(l, m) core.log(l, m) end}))
    end
    -- Village departures scenario (#113): a second outward service whose settlements are the
    -- scripted Living Villages records in trap.villages, with the real adapter, resolver and
    -- automatic step; trap.position is the scripted player's feet.
    local departure_service, departure_auto, slots
    if opts.departures then
        local api = {version = 1, get = function(id) return trap.villages and trap.villages[id] end,
            nearby = function()
                local list = {}
                for _, r in pairs(trap.villages or {}) do list[#list + 1] = r end
                table.sort(list, function(p, q) return p.id < q.id end)
                return {records = list, truncated = false}
            end}
        local villages = village_adapter.new(function() return {villages = api} end)
        departure_service = check(outward.new({jobs = slot_jobs, towns = village_departures.new_adapter({villages = villages}),
            store = ostore, now = now, after = core.after, world_config = function() return config end, survey = survey,
            start_survey = start_survey, new_planner = new_planner, compose = compose, start_build = start_build,
            exit_endpoints = village_departures.new_resolver({access = access, surface = surface, ground = natural_ground, owner = outward.OWNER}),
            wrap_terrain = towns_adapter.wrap_terrain, save_interval = interval, growth = service.hooks,
            log = function(l, m) core.log(l, m) end}))
        slots = village_departures.new_slots({served = function(id) return departure_service:served(id) end,
            claims = function(prefix, limit) return gstore:claims_with_prefix(prefix, limit) end})
        departure_auto = check(village_departures_auto.new({enabled = true, now = now, storage = storage,
            serialize = core.serialize, deserialize = deserialize, connected = function() return {'walker'} end,
            sample = function() return trap.position end, villages = villages, service = departure_service, slots = slots,
            slot_busy = function() return slot_jobs.active ~= nil end, departures = village_departures,
            log = function(l, m) core.log(l, m) end}))
    end
    local command_defs = {}
    assert(commands.register({register_chatcommand = function(name, def) command_defs[name] = def end,
        get_player_by_name = function() return nil end}, slot_jobs, surface,
        nil, nil, {service = service, scheduler = proximity}))
    outward_service_ref = outward_service
    -- Same startup order as init.lua.
    outward_service:recover(); service:recover()
    local registration = growth_registration.new({enabled = opts.scheduler == true, now = now, store = gstore,
        adopt = function(id, actor) return service:adopt(id, actor) end})
    local function try(text) return command_defs.roads_grow.func('trial', text) end
    local function grow(text)
        local ok, msg = try(text)
        assert(ok, msg)
        return msg
    end
    local function show(towns) visible = {}; for _, t in ipairs(towns) do visible[t.id] = true end end
    return {service = service, outward = outward_service, gstore = gstore, show = show, slot_jobs = slot_jobs, try = try, grow = grow,
        exits = exits, joins = joins_service, add_exit = add_exit, departure_service = departure_service,
        departure_auto = departure_auto, slots = slots, proximity = proximity, registration = registration, players = players, extends = extends}
end

-- Polls predicate every half second (80 s limit), then calls then_do. Both run guarded.
local function wait(predicate, then_do)
    local started = core.get_us_time() / 1e6
    local poll
    poll = guarded(function()
        if predicate() then return then_do() end
        if core.get_us_time() / 1e6 - started > 80 then error('trial timed out waiting for the service') end
        core.after(0.5, poll)
    end)
    poll()
end

local function node_name(p) return core.get_node(p).name end
local function count_bends(gstore, segment_id)
    local record = check(gstore:load_record(segment_id), 'segment record ' .. tostring(segment_id))
    return layout.bends(record.centerline), record
end

local function phase_one_body(done, mod_storage)
    local mode = core.settings:get('roads_trial_interrupt') or 'planning'
    assert(mode == 'planning' or mode == 'build', 'roads_trial_interrupt must be planning or build')
    local trap = {mod_storage = mod_storage}
    local fired = false
    function trap.fire(kind)
        if fired then return end
        fired = true
        core.log('action', 'GROWTH_TRIAL_INTERRUPT ' .. kind)
        done()   -- logs the phase marker and requests shutdown in this same server step
    end
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters)
    local service, gstore, grow, try = s.service, s.gstore, s.grow, s.try

    check(s.outward:start({settlement_id = SID, exit_id = EXIT, requester = 'trial', policy = {version = 1, seed = 1},
        candidates = {{x = 248, z = 0}}}))
    wait(function() return s.outward:status() == nil end, function()
        local status = check(s.outward:status(SID))
        assert(status.state == 'built' and status.writes == 'all', core.serialize(status.error))
        local op = s.outward:operation(status.op_id)
        assert(op.growth and op.growth.state == 'verified', core.serialize(op.growth))
        local road_id = 'growth:v1:' .. status.op_id
        assert(grow('adopt ' .. status.op_id):find('is adopted from outward operation', 1, true))
        assert(grow('adopt ' .. status.op_id):find('Adopting it again changes nothing', 1, true))
        local before = check(service:status(road_id))
        assert(before.endpoint.x == ORIGIN_X and before.revision == 1)

        local walk
        walk = function(cycle)
            if cycle > 3 then return s.finish_walk() end
            -- cycle 1: a distant compatible town (waypoint); cycle 2: a town whose exit
            -- faces away (rejected, real fallback); cycle 3: none in the world's data.
            s.show(cycle == 1 and {TOWNS.steer} or cycle == 2 and {TOWNS.away} or {})
            assert(grow('extend ' .. road_id):find('Growth cycle ' .. road_id .. ':s' .. (cycle + 1) .. ':r' .. cycle .. ' started', 1, true))
            wait(function() return service.active == nil end, function()
                local now_status = check(service:status(road_id))
                local report = grow('status ' .. road_id)
                if cycle == 1 then
                    assert(report:find('built (partial_progress)', 1, true) and report:find('waypoint attachment, 400 nodes away', 1, true)
                        and report:find('destination ' .. STEER.id .. ' (waypoint) composed', 1, true), report)
                    assert(gstore:claim('exit:' .. STEER_FULL_ID) == nil, 'a waypoint claims nothing')
                    core.log('action', 'GROWTH_TRIAL_STEERING ' .. report)
                elseif cycle == 2 then
                    assert(report:find('built (directional)', 1, true)
                        and report:find('destination ' .. TOWNS.away.exits[1].id .. ' (final) incompatible_heading', 1, true)
                        and report:find('96 node fallback composed', 1, true), report)
                    core.log('action', 'GROWTH_TRIAL_FALLBACK ' .. report)
                else
                    assert(report:find('Selected: none', 1, true) and report:find('built (directional)', 1, true), report)
                end
                assert(now_status.state == 'open' and now_status.revision == cycle + 1
                    and now_status.endpoint.x == ORIGIN_X + CYCLE * cycle, core.serialize(now_status))
                assert(node_name(now_status.endpoint) == COBBLE)
                local bends, record = count_bends(gstore, now_status.last_segment_id)
                assert(bends >= 2, 'cycle ' .. cycle .. ' has only ' .. bends .. ' bends')
                local text = grow('status ' .. road_id)
                assert(text:find(('revision %d, endpoint (%.1f, 0.0, 0.0)'):format(cycle + 1, now_status.endpoint.x), 1, true), text)
                assert(grow('inspect ' .. road_id):find('World: matches_intended', 1, true))
                core.log('action', 'GROWTH_TRIAL_BEND ' .. core.serialize({cycle = cycle, bends = bends,
                    points = #record.centerline, endpoint = now_status.endpoint, heading = now_status.local_heading}))
                walk(cycle + 1)
            end)
        end
        function s.finish_walk()
            local road = check(service:status(road_id))
            local _, record = count_bends(gstore, road.last_segment_id)
            -- Edit the seam endpoint, inside the preserved patch: extension is refused, inspect reports it, nothing is repaired.
            local edit = check(layout.seam_edit_node(record.next_seam.preserved, road.endpoint), 'the endpoint is not in the preserved seam')
            local ahead = {x = road.endpoint.x + 4, y = 0, z = 0}
            local ahead_name = node_name(ahead)
            edit = {x = edit.x, y = edit.y, z = edit.z, name = edit.name}
            core.swap_node(edit, {name = DIRT})
            local ok, refusal = try('extend ' .. road_id)
            assert(not ok and refusal:find('seam_changed', 1, true), tostring(refusal))
            assert(node_name(edit) == DIRT, 'the edit was repaired')
            assert(service.active == nil and counters.builds == 1 + 3 and node_name(ahead) == ahead_name, 'a refused extension did work')
            local after = check(service:status(road_id))
            assert(after.state == 'open' and after.revision == road.revision and after.pending == nil, core.serialize(after))
            assert(grow('inspect ' .. road_id):find('World: mismatch', 1, true))
            core.log('action', 'GROWTH_TRIAL_SEAM_EDIT_REFUSED ' .. refusal)
            core.swap_node(edit, {name = edit.name})
            assert(grow('inspect ' .. road_id):find('World: matches_intended', 1, true))
            -- Interrupted fourth cycle. Everything phase 2 compares with is saved first.
            mod_storage:set_string(EXPECT_KEY, core.serialize({road_id = road_id, revision = road.revision,
                endpoint = road.endpoint, mode = mode, edit = edit,
                ahead = ahead, ahead_name = ahead_name, segments = road.segments}))
            trap.survey, trap.build = mode == 'planning', mode == 'build'
            s.show({TOWNS.steer})   -- 112 nodes ahead: a final attachment, which is what gets cut off
            assert(grow('extend ' .. road_id):find('started', 1, true))
            wait(function() return fired end, function() end)
        end
        walk(1)
    end)
end

local function phase_one(done, mod_storage)
    fill_area()
    phase_one_body(done, mod_storage)
end

local function phase_two(done, mod_storage)
    local raw = mod_storage:get_string(EXPECT_KEY)
    assert(raw ~= '', 'no expectations from phase 1: was the same world used?')
    local expect = check(core.deserialize(raw, true))
    local trap, counters = {mod_storage = mod_storage}, {surveys = 0, builds = 0}
    local s = services(trap, counters)
    local service, gstore, grow, try = s.service, s.gstore, s.grow, s.try
    local road_id = expect.road_id
    local road = check(gstore:road(road_id), 'road ' .. road_id .. ' is not in the persisted registry')
    assert(road.revision == expect.revision and road.endpoint.x == expect.endpoint.x
        and road.endpoint.y == expect.endpoint.y and road.endpoint.z == expect.endpoint.z, core.serialize(road))
    if expect.mode == 'planning' then
        assert(road.state == 'stopped' and road.stop.code == 'interrupted' and road.pending == nil, core.serialize(road))
    else
        assert(road.state == 'uncertain' and road.pending and road.pending.state == 'uncertain'
            and road.stop.code == 'interrupted', core.serialize(road))
        assert(check(gstore:claim('endpoint:' .. road_id .. ':' .. expect.revision)).state == 'uncertain', 'source claim')
        assert(check(gstore:entry(road.pending.segment_id)).state == 'uncertain', 'segment entry')
    end
    local text = grow('status ' .. road_id)
    assert(text:find('Blocked: interrupted', 1, true) or text:find('Stop: interrupted', 1, true), text)
    core.log('action', 'GROWTH_TRIAL_RESTART ' .. core.serialize({mode = expect.mode, state = road.state, stop = road.stop,
        pending = road.pending, revision = road.revision}))
    -- Give any wrongly replayed work time to show itself, then check nothing ran.
    local started = core.get_us_time() / 1e6
    wait(function() return core.get_us_time() / 1e6 - started > 3 end, function()
        assert(service.active == nil and counters.builds == 0 and counters.surveys == 0, 'work was replayed after restart')
        assert(check(gstore:road(road_id)).state == road.state, 'state changed on its own')
        if expect.mode == 'planning' then
            assert(node_name(expect.ahead) == expect.ahead_name, 'the interrupted planning wrote terrain')
            local edit = expect.edit
            core.swap_node(edit, {name = DIRT})
            local ok, refusal = try('retry ' .. road_id)
            assert(not ok and refusal:find('seam_changed', 1, true), tostring(refusal))
            assert(node_name(edit) == DIRT and check(gstore:road(road_id)).state == 'stopped', 'retry repaired or reopened')
            assert(counters.surveys == 0, 'retry surveyed with an edited seam')
            core.swap_node(edit, {name = edit.name})
            s.show({TOWNS.steer})
            assert(grow('retry ' .. road_id):find('Retry started as growth cycle', 1, true))
            wait(function() return service.active == nil end, function()
                -- The retried cycle is the final attachment that was cut off: it connects.
                local after = check(service:status(road_id))
                assert(after.state == 'connected' and after.revision == expect.revision + 1
                    and after.connected.approach_id == STEER.id and after.connected.id == TOWNS.steer.id, core.serialize(after))
                local bends = count_bends(gstore, after.last_segment_id)
                assert(bends >= 2, 'the attachment has only ' .. bends .. ' bends')
                local record = check(gstore:load_record(after.last_segment_id))
                local final = record.headings[#record.headings]
                assert(final == 7 or final == 0 or final == 1, 'arrival heading ' .. final .. ' does not face into the town')
                local claim = check(gstore:claim('exit:' .. STEER_FULL_ID))
                assert(claim.state == 'held' and claim.road_id == road_id, 'the full exit id stays claimed')
                assert(arrived(expect.endpoint.x), 'no walkable path from the seam onto the built exit')
                local inspected = grow('inspect ' .. road_id)
                assert(inspected:find('World: matches_intended', 1, true) and inspected:find('matches the intended geometry', 1, true), inspected)
                local admitted, why = s.outward:start({settlement_id = TOWNS.steer.id, exit_id = STEER.id, requester = 'trial',
                    policy = {version = 1, seed = 1}, candidates = {{x = 700, z = 0}}})
                assert(not admitted and why.code == 'already_reserved' and why.scope == 'exit', 'an outward road may not start from a claimed exit')
                core.log('action', 'GROWTH_TRIAL_ARRIVAL ' .. core.serialize({state = after.state, endpoint = after.endpoint,
                    revision = after.revision, bends = bends, final_heading = final, walkable = true, claim = claim.state}))
                done()
            end)
        else
            local ok, msg = try('extend ' .. road_id)
            assert(not ok and msg:find('not_extendable', 1, true), tostring(msg))
            ok, msg = try('retry ' .. road_id)
            assert(not ok and msg:find('not_retryable', 1, true), tostring(msg))
            local ok2, report = try('inspect ' .. road_id)
            assert(ok2 and report:find('World:', 1, true), tostring(report))
            assert(counters.builds == 0 and counters.surveys == 0 and check(gstore:road(road_id)).state == 'uncertain')
            -- The cut-off final attachment: its reservation, geometry and walkability after a restart.
            assert(check(gstore:claim('exit:' .. STEER_FULL_ID)).state == 'uncertain', 'the exit claim is kept, uncertain')
            assert(report:find('World: matches_intended', 1, true) and report:find('Attachment: checked', 1, true)
                and report:find('matches the intended geometry', 1, true), report)
            local admitted, why = s.outward:start({settlement_id = TOWNS.steer.id, exit_id = STEER.id, requester = 'trial',
                policy = {version = 1, seed = 1}, candidates = {{x = 700, z = 0}}})
            assert(not admitted and why.code == 'already_reserved', 'the persisted incoming claim blocks /roads_outward')
            assert(arrived(expect.endpoint.x), 'the written geometry should be walkable even though it is never promoted')
            assert(not check(gstore:road(road_id)).connected, 'an uncertain attachment is never connected')
            core.log('action', 'GROWTH_TRIAL_ATTACHMENT_INSPECT ' .. report:gsub('\n', ' | '))
            done()
        end
    end)
end

------------------------------------------------------------------ junction scenario
-- Roads joining roads (#52), in its own disposable world (roads_trial_scenario = junction).
-- A flat stone world holds four fresh seeded roads, each built by the real outward
-- service and adopted: A runs east along z = 0 (x 208..248); B comes from the south
-- (x = 228) and joins A in a T; C comes from the east facing A's open endpoint and joins
-- it end to end; D comes from the north (x = 216) and is the cut-off cycle (a second,
-- clear T interval). Towns is absent: the registered-road provider is the only one.
-- Every junction is checked by an independent breadth-first walk over the real nodes,
-- by byte-for-byte comparison of the target road, and by the claims persisted.
local J = {
    a = {x = 160, y = -32, z = -110}, b = {x = 360, y = 31, z = 110},
    A = {sid = 'junction:a', exit = '+x:200:0', anchor = {x = 200, y = 0, z = 0}, direction = {x = 1, z = 0}, target = {x = 248, z = 0}},
    B = {sid = 'junction:b', exit = '+z:220:-60', anchor = {x = 220, y = 0, z = -60}, direction = {x = 0, z = 1}, target = {x = 228, z = -20}},
    C = {sid = 'junction:c', exit = '-x:312:0', anchor = {x = 312, y = 0, z = 0}, direction = {x = -1, z = 0}, target = {x = 280, z = 0}},
    D = {sid = 'junction:d', exit = '-z:208:60', anchor = {x = 208, y = 0, z = 60}, direction = {x = 0, z = -1}, target = {x = 216, z = 20}},
}
local JUNCTION_KEY = 'trial_junction_expect'

local function fill_junction_area()
    local vm = core.get_voxel_manip()
    local emin, emax = vm:read_from_map(J.a, J.b)
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax}); local data = vm:get_data()
    local stone, air = core.get_content_id('mcl_core:stone'), core.get_content_id('air')
    for z = J.a.z, J.b.z do for y = J.a.y, J.b.y do for x = J.a.x, J.b.x do data[area:index(x, y, z)] = y <= 0 and stone or air end end end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
end

-- Names and param2 of every node of a box: the target road must be byte for byte unchanged.
local function signature(x1, x2, z1, z2)
    core.load_area({x = x1, y = -6, z = z1}, {x = x2, y = 6, z = z2})
    local out = {}
    for x = x1, x2 do for z = z1, z2 do for y = -4, 5 do
        local n = core.get_node({x = x, y = y, z = z}); out[#out + 1] = n.name .. '/' .. n.param2
    end end end
    return table.concat(out, ',')
end
local function a_signature() return signature(207, 249, -1, 1) end

-- Every listed "x:z" must be reachable by the walking oracle from (sx, sz).
local function must_reach(sx, sz, box, list, what)
    local reached = walk_world(sx, sz, box)
    for _, key in ipairs(list) do assert(reached[key], what .. ': ' .. key .. ' is not walkable from ' .. sx .. ':' .. sz) end
    return reached
end
local JBOX = {x1 = 190, x2 = 340, z1 = -80, z2 = 80}

local function build_road(s, spec, then_do)
    s.add_exit(spec)
    check(s.outward:start({settlement_id = spec.sid, exit_id = spec.exit, requester = 'trial', policy = {version = 1, seed = 1},
        candidates = {spec.target}}))
    wait(function() return s.outward:status() == nil end, function()
        local status = check(s.outward:status(spec.sid))
        assert(status.state == 'built' and status.writes == 'all', core.serialize(status.error))
        assert(s.grow('adopt ' .. status.op_id):find('is adopted from outward operation', 1, true))
        then_do('growth:v1:' .. status.op_id)
    end)
end
local function cycle(s, road_id, then_do)
    assert(s.grow('extend ' .. road_id):find('started', 1, true))
    wait(function() return s.service.active == nil end, then_do)
end
local function claim_state(gstore, id) local c = gstore:claim(id); return c and c.state end

local function junction_one(done, mod_storage)
    local mode = core.settings:get('roads_trial_interrupt') or 'planning'
    assert(mode == 'planning' or mode == 'build', 'roads_trial_interrupt must be planning or build')
    fill_junction_area()
    local trap, fired = {mod_storage = mod_storage}, false
    function trap.fire(kind)
        if fired then return end
        fired = true
        core.log('action', 'GROWTH_TRIAL_INTERRUPT ' .. kind)
        done()
    end
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters, {roads = true})
    local service, gstore = s.service, s.gstore
    build_road(s, J.A, function(A)
        local target_before = a_signature()
        build_road(s, J.B, function(B)
            cycle(s, B, function()
                -- T junction: B stops, A is untouched and still open, the interval is claimed.
                local st = check(service:status(B))
                assert(st.state == 'connected' and st.connected.kind == 'road' and st.connected.id == A
                    and st.connected.junction == 't', core.serialize(st))
                local text = s.grow('status ' .. B)
                assert(text:find('Connected to road ' .. A .. ' by a T junction', 1, true), text)
                assert(check(service:status(A)).state == 'open' and a_signature() == target_before, 'the T junction touched the target road')
                for u = 225, 231 do assert(claim_state(gstore, 'join:x:0:' .. u) == 'held', 'join claim ' .. u) end
                assert(gstore:claim('join:x:0:224') == nil and gstore:claim('join:x:0:232') == nil, 'the interval is exactly 7 nodes')
                local inspected = s.grow('inspect ' .. B)
                assert(inspected:find('World: matches_intended', 1, true) and inspected:find('Attachment: checked', 1, true)
                    and inspected:find('matches the intended geometry', 1, true), inspected)
                -- Walk every branch: B's start, B's end, onto A and out along both of A's ends.
                must_reach(228, -60, JBOX, {'228:-60', '228:-20', '228:-4', '228:-2', '228:-1', '228:0', '228:1', '208:0', '248:0', '207:1', '249:-1'}, 'T junction')
                core.log('action', 'GROWTH_TRIAL_T_JUNCTION ' .. core.serialize({road = B, target = A, junction = st.connected.junction}))
                build_road(s, J.C, function(C)
                    cycle(s, C, function()
                        -- End to end: both unfinished endpoints stop; A can no longer grow.
                        local ca, cc = check(service:status(A)), check(service:status(C))
                        assert(cc.state == 'connected' and cc.connected.id == A and cc.connected.junction == 'end', core.serialize(cc))
                        assert(ca.state == 'connected' and ca.connected.id == C, core.serialize(ca))
                        assert(claim_state(gstore, 'endjoin:' .. A) == 'held', 'the target endpoint stays claimed')
                        local ok, msg = s.try('extend ' .. A)
                        assert(not ok and msg:find('not_extendable', 1, true), tostring(msg))
                        assert(a_signature() == target_before, 'the end-to-end join touched the target road')
                        local text2 = s.grow('status ' .. C)
                        assert(text2:find('Connected to road ' .. A .. ' end to end', 1, true), text2)
                        local inspected2 = s.grow('inspect ' .. C)
                        assert(inspected2:find('World: matches_intended', 1, true) and inspected2:find('Attachment: checked', 1, true), inspected2)
                        must_reach(320, 0, JBOX, {'320:0', '280:0', '250:0', '249:0', '248:0', '228:0', '208:0', '228:-20', '228:-60'}, 'end-to-end join')
                        core.log('action', 'GROWTH_TRIAL_END_JUNCTION ' .. core.serialize({road = C, target = A, junction = cc.connected.junction}))
                        build_road(s, J.D, function(D)
                            -- The cut-off cycle: a second T onto A, with a clear interval (213..219).
                            mod_storage:set_string(JUNCTION_KEY, core.serialize({mode = mode, A = A, B = B, C = C, D = D,
                                target = target_before}))
                            trap.survey, trap.build = mode == 'planning', mode == 'build'
                            assert(s.grow('extend ' .. D):find('started', 1, true))
                            wait(function() return fired end, function() end)
                        end)
                    end)
                end)
            end)
        end)
    end)
end

local function junction_two(done, mod_storage)
    local raw = mod_storage:get_string(JUNCTION_KEY)
    assert(raw ~= '', 'no junction expectations from phase 1: was the same world used?')
    local expect = check(core.deserialize(raw, true))
    local trap, counters = {mod_storage = mod_storage}, {surveys = 0, builds = 0}
    local s = services(trap, counters, {roads = true})
    local service, gstore = s.service, s.gstore
    local A, B, C, D = expect.A, expect.B, expect.C, expect.D
    -- Earlier junctions survive the restart exactly: states, connections and held claims.
    assert(check(gstore:road(A)).state == 'connected' and check(gstore:road(B)).state == 'connected'
        and check(gstore:road(C)).state == 'connected', 'the finished junction roads changed state')
    assert(gstore:road(B).connected.id == A and gstore:road(C).connected.id == A and gstore:road(A).connected.id == C)
    for u = 225, 231 do assert(claim_state(gstore, 'join:x:0:' .. u) == 'held', 'join claim ' .. u .. ' after restart') end
    assert(claim_state(gstore, 'endjoin:' .. A) == 'held')
    assert(a_signature() == expect.target, 'the target road changed across the restart')
    local road = check(gstore:road(D))
    local joins = gstore:claims_of(D, 64)
    local text = s.grow('status ' .. D)
    assert(text:find('interrupted', 1, true), text)
    if expect.mode == 'planning' then
        assert(road.state == 'stopped' and road.stop.code == 'interrupted' and road.pending == nil, core.serialize(road))
        assert(#joins == 0, 'a cycle interrupted in planning holds no claim')
    else
        assert(road.state == 'uncertain' and road.pending and road.pending.state == 'uncertain' and road.stop.code == 'interrupted', core.serialize(road))
        assert(#joins >= 7, 'the interrupted junction keeps its claims (' .. #joins .. ')')
        for _, c in ipairs(joins) do assert(c.state == 'uncertain', c.id .. ' is ' .. c.state) end
        for u = 213, 219 do assert(claim_state(gstore, 'join:x:0:' .. u) == 'uncertain', 'join claim ' .. u) end
    end
    core.log('action', 'GROWTH_TRIAL_RESTART ' .. core.serialize({mode = expect.mode, state = road.state, claims = #joins}))
    local started = core.get_us_time() / 1e6
    wait(function() return core.get_us_time() / 1e6 - started > 3 end, function()
        assert(service.active == nil and counters.builds == 0 and counters.surveys == 0, 'work was replayed after restart')
        if expect.mode == 'planning' then
            -- Deliberate retry: the cut-off T is built now, claims its interval and is walked.
            assert(s.grow('retry ' .. D):find('Retry started as growth cycle', 1, true))
            wait(function() return service.active == nil end, function()
                local after = check(service:status(D))
                assert(after.state == 'connected' and after.connected.id == A and after.connected.junction == 't', core.serialize(after))
                for u = 213, 219 do assert(claim_state(gstore, 'join:x:0:' .. u) == 'held', 'retried claim ' .. u) end
                assert(a_signature() == expect.target, 'the retried junction touched the target road')
                local inspected = s.grow('inspect ' .. D)
                assert(inspected:find('World: matches_intended', 1, true) and inspected:find('matches the intended geometry', 1, true), inspected)
                must_reach(216, 60, JBOX, {'216:60', '216:20', '216:2', '216:1', '216:0', '216:-1', '208:0', '248:0', '280:0', '320:0', '228:-60'}, 'retried T junction')
                core.log('action', 'GROWTH_TRIAL_JUNCTION_RETRY ' .. core.serialize({road = D, state = after.state, junction = after.connected.junction}))
                done()
            end)
        else
            local ok, msg = s.try('extend ' .. D)
            assert(not ok and msg:find('not_extendable', 1, true), tostring(msg))
            ok, msg = s.try('retry ' .. D)
            assert(not ok and msg:find('not_retryable', 1, true), tostring(msg))
            local ok2, report = s.try('inspect ' .. D)
            assert(ok2 and report:find('World: matches_intended', 1, true) and report:find('Attachment: checked', 1, true)
                and report:find('matches the intended geometry', 1, true) and report:find('Claims held by this road', 1, true)
                and report:find('Writes may have happened', 1, true), tostring(report))
            assert(counters.builds == 0 and counters.surveys == 0 and check(gstore:road(D)).state == 'uncertain')
            assert(a_signature() == expect.target, 'the interrupted junction touched the target road')
            -- The written geometry is walkable, but an interrupted junction is never promoted.
            must_reach(216, 60, JBOX, {'216:60', '216:20', '216:2', '216:1', '216:0', '216:-1', '208:0', '248:0', '320:0'}, 'interrupted T junction')
            assert(not check(gstore:road(D)).connected, 'an uncertain junction is never connected')
            -- Retire keeps every reservation.
            assert(s.grow('retire ' .. D):find('retired', 1, true))
            assert(claim_state(gstore, 'join:x:0:216') == 'uncertain', 'retire released a claim')
            core.log('action', 'GROWTH_TRIAL_JUNCTION_INSPECT ' .. report:gsub('\n', ' | '))
            done()
        end
    end)
end

------------------------------------------------------------------ scheduler scenario
-- Automatic growth by player proximity (#53). The REAL growth_scheduler runs over this
-- trial's real growth service; only the player is scripted: connected() and sample()
-- return a scripted position that the driver moves one waypoint per scheduler tick (the
-- scheduler's own 1 s sampling interval, real time), so a walk is a sequence of samples
-- exactly as a client's would be. Everything else (growth, planner, builder, claims,
-- storage, the /roads_grow definition) is as in the growth scenario. The world is the growth
-- world (walls, `away`) with the `steer` town moved 96 nodes further so the final
-- attachment is the fifth cycle.
--   phase 1: stationary player inside the radius (no arming); automatic cycles 1 and 2 from
--   the old forward inner edge; an edited seam refuses the next automatic cycle (seam_changed,
--   no retry loop); a scripted survey failure stops cycle 3 (blocked, never retried
--   automatically, deliberate retry builds it); cycle 4 is cut off (planning or build).
--   phase 2 (restart): nothing is replayed with a player standing at the endpoint; planning
--   mode retries cycle 4 deliberately and cycle 5 is the automatic final attachment.
local SCHED_KEY = 'trial_scheduler_expect'
local WALKER = 'walker'
local function sched_towns()
    TOWNS = {steer = layout.towns(ORIGIN_X + CYCLE).steer, away = layout.towns(ORIGIN_X).away}
    STEER = TOWNS.steer.exits[1]
    STEER_FULL_ID = TOWNS.steer.id .. '/' .. STEER.id
end
local function at(x) return {x = x, y = 1, z = 0} end
-- Waypoints ending exactly at `to`, spaced 12 nodes (a walking pace per 1 s sample is slower; the
-- scheduler only sees positions), starting at `from`. Spacing keeps intermediate samples outside 48.
local function walk_path(from, to)
    local list = {}
    local x = to
    while x > from do table.insert(list, 1, at(x)); x = x - 12 end
    table.insert(list, 1, at(from))
    return list
end
local function stay(x, n) local list = {}; for i = 1, n do list[i] = at(x) end; return list end
local function join(...)
    local out = {}
    for _, part in ipairs({...}) do for _, p in ipairs(part) do out[#out + 1] = p end end
    return out
end

-- Moves the scripted player one waypoint per scheduler tick. Growth started by the scheduler is
-- waited out (the player stands where the trigger sample put it); then_do runs once the last
-- waypoint has been sampled and the slot and queue are idle. No cycle may start before the last waypoint.
local function drive(s, trap, positions, then_do, trigger)
    trigger = trigger or #positions   -- the waypoint at which a start is expected; none may happen earlier
    local i, last, before = 1, s.proximity.ticks, #s.extends
    local started = core.get_us_time() / 1e6
    s.players[WALKER] = positions[1]
    local poll
    poll = guarded(function()
        if trap.stop then return end
        s.proximity:step()
        if s.proximity.ticks ~= last then
            last = s.proximity.ticks
            if i < trigger then
                assert(#s.extends == before, 'automatic growth started before waypoint ' .. trigger .. ' (waypoint ' .. i .. ' of ' .. #positions
                    .. ', x ' .. positions[i].x .. ')')
            end
            if s.slot_jobs.active == nil and s.proximity.queue:size() == 0 then
                if i >= #positions then return then_do() end
                i = i + 1
                s.players[WALKER] = positions[i]
            end
        end
        if core.get_us_time() / 1e6 - started > 240 then error('scripted walk timed out') end
        core.after(0.1, poll)
    end)
    poll()
end

local function sched_trap(mod_storage, done, s_ref)
    local trap = {mod_storage = mod_storage}
    function trap.fire(kind)
        if trap.stop then return end
        trap.stop = true
        local rec = s_ref.s.extends[#s_ref.s.extends]
        assert(rec and rec.actor == 'proximity' and rec.dist and rec.dist <= 48,
            'the interrupted cycle was not started by the scheduler: ' .. core.serialize(rec))
        core.log('action', 'GROWTH_TRIAL_INTERRUPT ' .. kind .. ' ' .. core.serialize({actor = rec.actor, dist = rec.dist}))
        done()
    end
    return trap
end

local function sched_one(done, mod_storage)
    local mode = core.settings:get('roads_trial_interrupt') or 'planning'
    assert(mode == 'planning' or mode == 'build', 'roads_trial_interrupt must be planning or build')
    fill_area()
    local ref = {}
    local trap = sched_trap(mod_storage, done, ref)
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters, {scheduler = true})
    ref.s = s
    local service, gstore, grow = s.service, s.gstore, s.grow
    check(s.outward:start({settlement_id = SID, exit_id = EXIT, requester = 'trial', policy = {version = 1, seed = 1},
        candidates = {{x = ORIGIN_X, z = 0}}}))
    wait(function() return s.outward:status() == nil end, function()
        local status = check(s.outward:status(SID))
        assert(status.state == 'built' and status.writes == 'all', core.serialize(status.error))
        s.registration:step()
        assert(s.registration:status(status.op_id, status).state == 'registered', 'automatic registration failed')
        local road_id = 'growth:v1:' .. status.op_id
        local function cur() return check(service:status(road_id)) end
        local first = cur()
        assert(first.endpoint.x == ORIGIN_X and first.revision == 1 and first.state == 'open')
        local report = grow('status ' .. road_id)
        assert(report:find('Automatic growth is enabled', 1, true) and report:find('Waiting for a player', 1, true), report)

        -- One automatic cycle: the player walks on from where the previous trigger left them, with no
        -- backtracking, until the first sample inside 48 of the new endpoint.
        local function advance(towns, from, then_do)
            local st = cur()
            local before = #s.extends
            s.show(towns)
            drive(s, trap, walk_path(from or s.players[WALKER].x, st.endpoint.x - 48), function()
                assert(#s.extends == before + 1, 'expected one automatic start, saw ' .. (#s.extends - before))
                local rec = s.extends[#s.extends]
                assert(rec.id and rec.actor == 'proximity' and rec.dist <= 48 and rec.revision == st.revision, core.serialize(rec))
                local now_status = cur()
                assert(now_status.state == 'open' and now_status.revision == st.revision + 1
                    and now_status.endpoint.x > st.endpoint.x and now_status.endpoint.z == 0, core.serialize(now_status))
                assert(node_name(now_status.endpoint) == COBBLE)
                assert(grow('inspect ' .. road_id):find('World: matches_intended', 1, true))
                core.log('action', 'GROWTH_TRIAL_SCHEDULER_AUTO ' .. core.serialize({from = st.endpoint.x, to = now_status.endpoint.x,
                    revision = now_status.revision, trigger_dist = rec.dist, trigger_x = s.players[WALKER].x}))
                then_do(now_status)
            end)
        end

        -- Ticks with a player already inside the radius never arm: nothing starts.
        local x0 = ORIGIN_X
        drive(s, trap, stay(x0 - 10, 4), function()
            assert(#s.extends == 0 and service.active == nil and counters.builds == 1, 'a player first seen inside started growth')
            local armed = s.proximity:status(road_id)
            assert(armed.armed == 0 and armed.queue.length == 0, core.serialize(armed))
            advance({}, x0 - 60, function(c1)
                local text = grow('status ' .. road_id)
                assert(text:find('Selected: none', 1, true) and text:find('built (directional)', 1, true), text)
                advance({TOWNS.away}, nil, function(c2)
                    local text2 = grow('status ' .. road_id)
                    assert(text2:find('built (directional)', 1, true)
                        and text2:find('destination ' .. TOWNS.away.exits[1].id .. ' (final) incompatible_heading', 1, true)
                        and text2:find('96 node fallback composed', 1, true), text2)
                    core.log('action', 'GROWTH_TRIAL_FALLBACK ' .. text2)
                    -- Edited seam at the c2 endpoint: the automatic start is refused and not repeated.
                    local _, record = count_bends(gstore, c2.last_segment_id)
                    local edit = check(layout.seam_edit_node(record.next_seam.preserved, c2.endpoint), 'endpoint not in the preserved seam')
                    edit = {x = edit.x, y = edit.y, z = edit.z, name = edit.name}
                    local ahead = {x = c2.endpoint.x + 4, y = 0, z = 0}
                    local ahead_name = node_name(ahead)
                    core.swap_node(edit, {name = DIRT})
                    local builds, before = counters.builds, #s.extends
                    local seam_walk = walk_path(s.players[WALKER].x, c2.endpoint.x - 48)
                    drive(s, trap, join(seam_walk, stay(c2.endpoint.x - 48, 4)), function()
                        assert(#s.extends == before + 1, 'the refused cycle was started ' .. (#s.extends - before) .. ' times')
                        local rec = s.extends[#s.extends]
                        assert(not rec.id and rec.err and rec.err.code == 'seam_changed' and rec.actor == 'proximity', core.serialize(rec))
                        assert(node_name(edit) == DIRT and node_name(ahead) == ahead_name and counters.builds == builds
                            and service.active == nil, 'a refused automatic cycle did work or repaired the seam')
                        local after = cur()
                        assert(after.state == 'open' and after.revision == c2.revision and after.pending == nil, core.serialize(after))
                        assert(grow('inspect ' .. road_id):find('World: mismatch', 1, true))
                        core.log('action', 'GROWTH_TRIAL_SCHEDULER_SEAM_REFUSED ' .. core.serialize(rec.err))
                        core.swap_node(edit, {name = edit.name})
                        assert(grow('inspect ' .. road_id):find('World: matches_intended', 1, true))
                        -- Blocked stop: leave and re-approach; the survey fails once, then never again by itself.
                        trap.fail_survey = true
                        s.show({})
                        local x = c2.endpoint.x
                        local count = #s.extends
                        drive(s, trap, walk_path(x - 60, x - 48), function()
                            assert(#s.extends == count + 1, 'expected one blocked start')
                            local rec2 = s.extends[#s.extends]
                            assert(rec2.id and rec2.actor == 'proximity' and rec2.dist <= 48, core.serialize(rec2))
                            local stopped = cur()
                            assert(stopped.state == 'stopped' and stopped.stop and stopped.stop.code == 'survey_failed'
                                and stopped.revision == c2.revision and stopped.pending == nil, core.serialize(stopped))
                            local blocked = grow('status ' .. road_id)
                            assert(blocked:find('Blocked: automatic growth never retries a stopped road', 1, true), blocked)
                            -- Leaving and returning twice (and standing inside): no automatic retry.
                            drive(s, trap, join(walk_path(x - 60, x - 48), stay(x - 20, 2), walk_path(x - 60, x - 48), stay(x - 20, 3)), function()
                                assert(#s.extends == count + 1 and service.active == nil and cur().state == 'stopped',
                                    'a stopped road was retried automatically')
                                core.log('action', 'GROWTH_TRIAL_SCHEDULER_BLOCKED ' .. blocked:gsub('\n', ' | '))
                                trap.fail_survey = false
                                -- Deliberate retry builds the cycle; the scheduler stays out of it.
                                assert(grow('retry ' .. road_id):find('Retry started as growth cycle', 1, true))
                                wait(function() return service.active == nil end, function()
                                    local c3 = cur()
                                    assert(c3.state == 'open' and c3.revision == c2.revision + 1 and c3.endpoint.x > c2.endpoint.x, core.serialize(c3))
                                    assert(#s.extends == count + 1, 'the scheduler took part in a deliberate retry')
                                    -- Cycle 4: the automatic start that is cut off.
                                    local from = s.players[WALKER].x
                                    mod_storage:set_string(SCHED_KEY, core.serialize({road_id = road_id, revision = c3.revision,
                                        endpoint = c3.endpoint, mode = mode, edit = edit, ahead_x = c3.endpoint.x + 4, player_x = c3.endpoint.x - 48,
                                        extends = #s.extends + 1}))
                                    trap.survey, trap.build = mode == 'planning', mode == 'build'
                                    s.show({TOWNS.steer})
                                    drive(s, trap, walk_path(from, c3.endpoint.x - 48), function()
                                        error('the cut-off cycle should have stopped the server')
                                    end)
                                end)
                            end)
                        end)
                    end, #seam_walk)
                end)
            end)
        end)
    end)
end

local function sched_two(done, mod_storage)
    local raw = mod_storage:get_string(SCHED_KEY)
    assert(raw ~= '', 'no scheduler expectations from phase 1: was the same world used?')
    local expect = check(core.deserialize(raw, true))
    local ref = {}
    local trap = sched_trap(mod_storage, done, ref)
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters, {scheduler = true})
    ref.s = s
    local service, gstore, grow, try = s.service, s.gstore, s.grow, s.try
    local road_id = expect.road_id
    local road = check(gstore:road(road_id), 'road ' .. road_id .. ' is not in the persisted registry')
    assert(road.revision == expect.revision and road.endpoint.x == expect.endpoint.x, core.serialize(road))
    if expect.mode == 'planning' then
        assert(road.state == 'stopped' and road.stop.code == 'interrupted' and road.pending == nil, core.serialize(road))
    else
        assert(road.state == 'uncertain' and road.pending and road.pending.state == 'uncertain' and road.stop.code == 'interrupted', core.serialize(road))
    end
    core.log('action', 'GROWTH_TRIAL_RESTART ' .. core.serialize({mode = expect.mode, state = road.state, stop = road.stop, revision = road.revision}))
    -- The scheduler is running and a player stands at the endpoint of the interrupted road, after
    -- a first sample from far away, for several ticks: nothing is replayed, nothing is retried.
    local ex = expect.endpoint.x
    drive(s, trap, join(walk_path(ex - 56, ex - 10), stay(ex - 10, 5)), function()
        assert(#s.extends == 0 and service.active == nil and counters.builds == 0 and counters.surveys == 0,
            'work was started after restart with a player present')
        assert(node_name({x = expect.ahead_x, y = 0, z = 0}) ~= COBBLE, 'the interrupted cycle wrote terrain ahead of the endpoint')
        local report = grow('status ' .. road_id)
        assert(not report:find('Queued for automatic growth', 1, true), report)
        assert(check(gstore:road(road_id)).state == road.state, 'state changed on its own')
        if expect.mode == 'planning' then
            assert(report:find('Blocked: automatic growth never retries a stopped road', 1, true), report)
            core.log('action', 'GROWTH_TRIAL_SCHEDULER_NO_REPLAY ' .. core.serialize({ticks = s.proximity.ticks, extends = #s.extends}))
            s.show({TOWNS.steer})
            assert(grow('retry ' .. road_id):find('Retry started as growth cycle', 1, true))
            wait(function() return service.active == nil end, function()
                local c4 = check(service:status(road_id))
                assert(c4.state == 'open' and c4.revision == expect.revision + 1 and c4.endpoint.x > ex, core.serialize(c4))
                assert(#s.extends == 0, 'the scheduler took part in a deliberate retry')
                -- Cycle 5: the automatic final attachment to the built exit, from the old forward inner edge.
                drive(s, trap, walk_path(s.players[WALKER].x, c4.endpoint.x - 48), function()
                    assert(#s.extends == 1, 'expected one automatic start, saw ' .. #s.extends)
                    local rec = s.extends[1]
                    assert(rec.id and rec.actor == 'proximity' and rec.dist <= 48 and rec.revision == c4.revision, core.serialize(rec))
                    local after = check(service:status(road_id))
                    assert(after.state == 'connected' and after.revision == c4.revision + 1
                        and after.connected.approach_id == STEER.id and after.connected.id == TOWNS.steer.id, core.serialize(after))
                    local record = check(gstore:load_record(after.last_segment_id))
                    local final = record.headings[#record.headings]
                    assert(final == 7 or final == 0 or final == 1, 'arrival heading ' .. final .. ' does not face into the town')
                    local claim = check(gstore:claim('exit:' .. STEER_FULL_ID))
                    assert(claim.state == 'held' and claim.road_id == road_id, 'the full exit id stays claimed')
                    assert(arrived(c4.endpoint.x), 'no walkable path from the seam onto the built exit')
                    local inspected = grow('inspect ' .. road_id)
                    assert(inspected:find('World: matches_intended', 1, true) and inspected:find('matches the intended geometry', 1, true), inspected)
                    -- A connected road never arms again, even with the player at the exit.
                    drive(s, trap, join(walk_path(after.endpoint.x - 60, after.endpoint.x), stay(after.endpoint.x, 3)), function()
                        assert(#s.extends == 1 and service.active == nil, 'a connected road was grown again')
                        core.log('action', 'GROWTH_TRIAL_SCHEDULER_ARRIVAL ' .. core.serialize({state = after.state, endpoint = after.endpoint,
                            revision = after.revision, trigger_dist = rec.dist, final_heading = final, walkable = true, claim = claim.state}))
                        done()
                    end)
                end)
            end)
        else
            local ok, msg = try('extend ' .. road_id)
            assert(not ok and msg:find('not_extendable', 1, true), tostring(msg))
            ok, msg = try('retry ' .. road_id)
            assert(not ok and msg:find('not_retryable', 1, true), tostring(msg))
            assert(counters.builds == 0 and counters.surveys == 0 and check(gstore:road(road_id)).state == 'uncertain')
            core.log('action', 'GROWTH_TRIAL_SCHEDULER_NO_REPLAY ' .. core.serialize({ticks = s.proximity.ticks, extends = #s.extends,
                state = 'uncertain'}))
            done()
        end
    end)
end

-- A separate real-time walk: keep moving at four nodes per second while a
-- cycle runs, stopping only at the currently built endpoint. Timings are sampled
-- from the real service; a timeout reports an incomplete walk as such.
local function walking_one(done, mod_storage)
    fill_area()
    local ref = {}
    local trap = sched_trap(mod_storage, done, ref)
    local counters = {surveys = 0, builds = 0}
    local s = services(trap, counters, {scheduler = true})
    ref.s = s
    s.show({})
    check(s.outward:start({settlement_id = SID, exit_id = EXIT, requester = 'trial', policy = {version = 1, seed = 1},
        candidates = {{x = ORIGIN_X, z = 0}}}))
    wait(function() return s.outward:status() == nil end, function()
        local source = check(s.outward:status(SID))
        assert(source.state == 'built')
        s.grow('adopt ' .. source.op_id)
        local id = 'growth:v1:' .. source.op_id
        local start = core.get_us_time() / 1e6
        local last, x, completed, seen = start, ORIGIN_X - 60, 0, 0
        local cycle_start, cycle_revision, last_active, wait_since = nil, nil, nil, nil
        local poll
        poll = guarded(function()
            local now = core.get_us_time() / 1e6
            local road = check(s.service:status(id))
            x = math.min(road.endpoint.x, x + 4 * (now - last))
            last = now
            if x >= road.endpoint.x and not wait_since then wait_since = now end
            s.players[WALKER] = at(x)
            s.proximity:step()
            if #s.extends > seen then
                seen = #s.extends
                local rec = s.extends[seen]
                assert(rec.id, 'walking trial growth was refused: ' .. core.serialize(rec.err))
                assert(not cycle_start, 'walking trial started overlapping cycles')
                cycle_start = now
                cycle_revision = rec.revision
            end
            road = check(s.service:status(id))
            if road.active then last_active = road end
            if cycle_start and not road.active then
                assert(road.state == 'open' and road.revision == cycle_revision + 1,
                    'walking trial did not publish the expected revision: ' .. core.serialize(road))
                completed = completed + 1
                core.log('action', 'GROWTH_TRIAL_WALK ' .. core.serialize({cycle = completed,
                    elapsed = now - cycle_start, stage_seconds = last_active and last_active.timings,
                    wait_at_end = wait_since and now - wait_since or 0, state = road.state,
                    endpoint = road.endpoint, player_x = x}))
                cycle_start, cycle_revision, last_active, wait_since = nil, nil, nil, nil
            end
            assert(road.state ~= 'stopped', 'walking trial stopped: ' .. core.serialize(road.stop))
            if completed >= 3 or now - start > 120 then
                core.log('action', 'GROWTH_TRIAL_WALK_RESULT ' .. core.serialize({completed = completed,
                    elapsed = now - start, state = road.state, player_x = x, endpoint = road.endpoint,
                    wait_at_end = wait_since and now - wait_since or 0}))
                return done()
            end
            core.after(0.1, poll)
        end)
        poll()
    end)
end

local function village_one(done,mod_storage)
    fill_junction_area()
    local trap={mod_storage=mod_storage}
    local s=services(trap,{surveys=0,builds=0},{village=true})
    local function record(z)
        return {id='v1:320,0,'..z,revision=1,bell={x=324,y=8,z=z+4},
            extent={minp={x=305,y=-20,z=z-10},maxp={x=340,y=30,z=z+20}},
            buildings={{name='belltower',bounds={minp={x=320,y=-20,z=z},maxp={x=328,y=30,z=z+8}}}}}
    end
    build_road(s,J.A,function(id)
        trap.village=record(0)
        local before=signature(320,328,0,8)
        cycle(s,id,function()
            local state=check(s.service:status(id))
            assert(state.state=='connected' and state.connected.kind=='village',core.serialize(state))
            assert(signature(320,328,0,8)==before,'village building bounds changed')
            local claims=s.gstore:claims_of(id,64)
            assert(#claims>0 and claims[1].state=='held','arrival claim missing')
            core.log('action','GROWTH_TRIAL_VILLAGE_ARRIVAL '..core.serialize(state.endpoint))
            local spec={sid='village:blocked',exit='+x:200:60',anchor={x=200,y=0,z=60},direction={x=1,z=0},target={x=248,z=60}}
            trap.village=nil
            build_road(s,spec,function(other)
                trap.village=record(60)
                local prior=signature(250,340,45,80)
                trap.block_village=true
                cycle(s,other,function()
                    local stopped=check(s.service:status(other))
                    assert(stopped.state=='stopped' and stopped.stop.code=='stale_destination',core.serialize(stopped))
                    assert(signature(250,340,45,80)==prior,'blocked arrival wrote nodes')
                    assert(#s.gstore:claims_of(other,64)==0,'blocked arrival retained a claim')
                    core.log('action','GROWTH_TRIAL_VILLAGE_BLOCKED zero writes')
                    trap.village=nil
                    local blocked_spec={sid='village:obstacle',exit='+x:200:-60',anchor={x=200,y=0,z=-60},direction={x=1,z=0},target={x=248,z=-60}}
                    build_road(s,blocked_spec,function(obstructed)
                        trap.village=record(-60)
                        for x=300,340 do for z=-80,-40 do core.set_node({x=x,y=1,z=z},{name=layout.WALL_NODE}) end end
                        local building_before=signature(320,328,-60,-52)
                        cycle(s,obstructed,function()
                            local road=check(s.gstore:road(obstructed))
                            local attempt=road.attempts[#road.attempts]
                            local target=attempt.targets[1]
                            assert(road.state~='connected' and target and target.outcome and target.reason,core.serialize(road))
                            assert(signature(320,328,-60,-52)==building_before,'obstructed village building changed')
                            assert(#s.gstore:claims_of(obstructed,64)==0,'obstructed arrival retained a claim')
                            core.log('action','GROWTH_TRIAL_VILLAGE_OBSTRUCTED '..target.outcome..' '..target.reason)
                            done()
                        end)
                    end)
                end)
            end)
        end)
    end)
end

------------------------------------------------------------ village departures scenario
-- #113 in its own disposable world (roads_trial_scenario = village_departures): the real
-- automatic step, adapter, natural-ground resolver, outward service, builder and growth over
-- scripted Living Villages records. Village one departs both sides, growth adopts and extends
-- the east road, and the village buildings are untouched. Village two has its east edge made
-- non-natural: that side reports blocked_departure with zero writes while the west side
-- departs. A second services() instance over the same mod storage (a restart) starts nothing.
local DEP = {a = {x = 120, y = -32, z = -110}, b = {x = 560, y = 31, z = 130}}
local function fill_departures_area()
    local vm = core.get_voxel_manip()
    local emin, emax = vm:read_from_map(DEP.a, DEP.b)
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax}); local data = vm:get_data()
    local stone, air = core.get_content_id('mcl_core:stone'), core.get_content_id('air')
    for z = DEP.a.z, DEP.b.z do for y = DEP.a.y, DEP.b.y do for x = DEP.a.x, DEP.b.x do data[area:index(x, y, z)] = y <= 0 and stone or air end end end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
end
local function departure_village(id, bx, bz)
    local function box(x1, z1, x2, z2) return {minp = {x = x1, y = -20, z = z1}, maxp = {x = x2, y = 30, z = z2}} end
    local record = {id = id, revision = 1, bell = {x = bx, y = 1, z = bz},
        extent = {minp = {x = bx - 24, y = -20, z = bz - 24}, maxp = {x = bx + 24, y = 30, z = bz + 24}},
        buildings = {{name = 'belltower', bounds = box(bx - 4, bz - 4, bx + 4, bz + 4)}, {name = 'house', bounds = box(bx + 8, bz - 2, bx + 14, bz + 2)}}}
    for _, b in ipairs(record.buildings) do
        for x = b.bounds.minp.x, b.bounds.maxp.x do for z = b.bounds.minp.z, b.bounds.maxp.z do
            for y = 1, 4 do core.set_node({x = x, y = y, z = z}, {name = 'mcl_core:wood'}) end
        end end
    end
    return record
end
-- A record id whose stable axis is east-west, so both scripted villages depart sideways.
local function east_west_id(x, z)
    for i = 0, 200 do
        local id = 'v1:' .. x .. ',' .. z .. ',' .. i
        if village_departures.axis_for(id) == 'EW' then return id end
    end
end
local function departures_one(done, mod_storage)
    fill_departures_area()
    local counters = {surveys = 0, builds = 0}
    local trap = {mod_storage = mod_storage, villages = {}}
    local one_id, two_id = east_west_id(260, 0), east_west_id(260, 80)
    trap.villages[one_id] = departure_village(one_id, 260, 0)
    trap.villages[two_id] = departure_village(two_id, 260, 80)
    local s = services(trap, counters, {departures = true})
    local function sides_done(id)
        local v = s.departure_auto:status(id).village
        if not v then return false end
        local n = 0
        for _, side in pairs(v.sides) do if side.outcome then n = n + 1 end end
        return n == 2
    end
    local before_one = signature(256, 274, -4, 4)
    trap.position = {x = 262, y = 0.5, z = 3}
    wait(function() s.departure_auto:step(); return sides_done(one_id) end, function()
        local status = s.departure_auto:status(one_id)
        for _, letter in ipairs({'E', 'W'}) do
            local side = check(status.village.sides[letter], 'side ' .. letter)
            assert(side.outcome == 'built', core.serialize(status.village))
            local op = check(s.outward:operation(side.op_id))
            assert(op.growth and op.growth.state == 'verified', core.serialize(op.growth))
        end
        assert(signature(256, 274, -4, 4) == before_one, 'village buildings changed')
        assert(s.slots(one_id) == 2)
        core.log('action', 'GROWTH_TRIAL_DEPARTURE_BUILT ' .. core.serialize(status.village))
        local east = status.village.sides.E.op_id
        local road_id = 'growth:v1:' .. east
        assert(s.grow('adopt ' .. east):find('is adopted from outward operation', 1, true))
        local start_x = s.gstore:road(road_id).endpoint.x
        cycle(s, road_id, function()
            local state = check(s.service:status(road_id))
            assert(state.endpoint.x > start_x + 8 and state.state ~= 'stopped', core.serialize(state))
            core.log('action', 'GROWTH_TRIAL_DEPARTURE_GROWTH ' .. core.serialize({from = start_x, to = state.endpoint.x}))
            -- Village two: its east edge is not natural ground, so that side is blocked.
            local two = trap.villages[two_id]
            for _, step in ipairs({0, 4, 8}) do
                local x = village_departures.start_point(two, 'E').x + step
                for dx = -1, 1 do for dz = -1, 1 do core.set_node({x = x + dx, y = 0, z = two.bell.z + dz}, {name = 'mcl_core:wood'})end end
            end
            local writes_before = signature(284, 300, 76, 84)
            trap.position = {x = 262, y = 0.5, z = 83}
            wait(function() s.departure_auto:step(); return sides_done(two_id) end, function()
                local v = s.departure_auto:status(two_id).village
                assert(v.sides.E.outcome == 'failed' and v.sides.E.code == 'blocked_departure', core.serialize(v))
                assert(v.sides.W.outcome == 'built', core.serialize(v))
                assert(signature(284, 300, 76, 84) == writes_before, 'blocked side wrote nodes')
                assert(s.slots(two_id) == 1)
                core.log('action', 'GROWTH_TRIAL_DEPARTURE_BLOCKED ' .. v.sides.E.reason)
                -- Restart: a second service set over the same storage starts nothing.
                local again_counters = {surveys = 0, builds = 0}
                local again = services({mod_storage = mod_storage, villages = trap.villages, position = trap.position}, again_counters, {departures = true})
                local deadline = core.get_us_time() / 1e6 + 6
                wait(function() again.departure_auto:step(); return core.get_us_time() / 1e6 > deadline end, function()
                    assert(again_counters.surveys == 0 and again_counters.builds == 0, 'restart started a departure')
                    assert(again.slots(one_id) == 2 and again.slots(two_id) == 1)
                    core.log('action', 'GROWTH_TRIAL_DEPARTURE_NO_REPLAY')
                    done()
                end)
            end)
        end)
    end)
end


------------------------------------------------------------------ partial route scenario
-- #176 in its own disposable world (roads_trial_scenario = partial): a wall of obstacle
-- blocks across the whole area 52 nodes beyond the road's end, so no target can be
-- reached. The first cycle builds a partial route to where the search ran off the survey;
-- the wall is then removed and the next cycle continues from that segment.
local function partial_one(done, mod_storage)
    fill_junction_area()  -- (the scenario widens J.a/J.b to x 96..520 first, see the entry point)
    local WALL_X = 300
    local PBOX = {x1 = 190, x2 = 420, z1 = -80, z2 = 80}
    for x = WALL_X, WALL_X + 1 do for z = J.a.z, J.b.z do core.set_node({x = x, y = 1, z = z}, {name = layout.WALL_NODE}) end end
    local trap = {mod_storage = mod_storage}
    local s = services(trap, {surveys = 0, builds = 0}, {roads = true})
    build_road(s, J.A, function(A)
        cycle(s, A, function()
            local st = check(s.service:status(A))
            assert(st.state == 'open', core.serialize(st))
            local first = st.endpoint
            local attempt = st.attempts[#st.attempts]
            local target = attempt.targets[#attempt.targets]
            assert(target.partial == true and target.outcome == 'composed', core.serialize(attempt.targets))
            assert(first.x >= 248 + 16 and first.x < WALL_X, 'partial endpoint ' .. core.serialize(first))
            local text = s.grow('status ' .. A)
            assert(text:find('(partial route) composed', 1, true), text)
            must_reach(220, 0, PBOX, {'220:0', '248:0', first.x .. ':' .. first.z}, 'partial segment')
            core.log('action', 'GROWTH_TRIAL_PARTIAL ' .. core.serialize({endpoint = first, status = 'partial route listed'}))
            for x = WALL_X, WALL_X + 1 do for z = J.a.z, J.b.z do core.set_node({x = x, y = 1, z = z}, {name = 'air'}) end end
            cycle(s, A, function()
                local after = check(s.service:status(A))
                assert(after.state == 'open' and after.endpoint.x > first.x, core.serialize(after))
                local later = after.attempts[#after.attempts].targets[1]
                assert(not later.partial and later.outcome == 'composed', core.serialize(later))
                local inspected = s.grow('inspect ' .. A)
                assert(inspected:find('World: matches_intended', 1, true), inspected)
                must_reach(220, 0, PBOX, {'220:0', first.x .. ':' .. first.z, after.endpoint.x .. ':' .. after.endpoint.z},
                    'road continued from the partial segment')
                core.log('action', 'GROWTH_TRIAL_PARTIAL_CONTINUED ' .. core.serialize({from = first, to = after.endpoint}))
                done()
            end)
        end)
    end)
end


------------------------------------------------------------------ track scenario
-- #177 in its own disposable world (roads_trial_scenario = track): a seed road on flat ground
-- runs into a steep ridge (one node up per node ahead, ten high, a forty node plateau, one
-- node down per node) that spans the whole surveyed area, so no ordinary route climbs it. Growth
-- cycles must carry the road over it with one-node-wide tracks, up and down, and then on across
-- the plain beyond. A walking oracle that uses the real node names and facedirs (half-node
-- surface heights along each shared edge, three clear nodes above, no step above half a node)
-- must walk the whole road from its start to its end, and back, so both joins with the
-- three-wide road are covered.
local RIDGE_X = 290   -- first column of the upslope
local function ridge_height(x)
    if x < RIDGE_X then return 0 end
    if x < RIDGE_X + 10 then return x - RIDGE_X + 1 end
    if x < RIDGE_X + 50 then return 10 end
    if x < RIDGE_X + 60 then return 10 - (x - (RIDGE_X + 49)) end
    return 0
end
local STAIR_HIGH = {[0] = {0, 1}, [1] = {1, 0}, [2] = {0, -1}, [3] = {-1, 0}}
local function surface_cell(x, z)
    for y = 14, -4, -1 do
        local n = core.get_node({x = x, y = y, z = z})
        if n.name ~= 'air' then
            local kind
            if FULL_ROAD[n.name] or n.name == 'mcl_core:wood' then kind = 'full'
            elseif n.name == 'mcl_stairs:slab_cobble' and n.param2 < 4 then kind = 'slab'
            elseif n.name == 'mcl_stairs:stair_cobble' and n.param2 < 4 then kind = 'stair' end
            if not kind then return nil end
            for dy = 1, 3 do
                if core.get_node({x = x, y = y + dy, z = z}).name ~= 'air' then return nil end
            end
            return {x = x, y = y, z = z, kind = kind, param2 = n.param2}
        end
    end
end
-- Surface height (in half nodes) of a cell on the side (sx, sz) of its centre.
local function side_height(c, sx, sz)
    if c.kind == 'full' then return 2 * c.y + 1 end
    if c.kind == 'slab' then return 2 * c.y end
    local f = STAIR_HIGH[c.param2]
    return 2 * c.y + ((sx * f[1] + sz * f[2]) > 0 and 1 or 0)
end
local function can_step(a, b)
    local dx, dz = b.x - a.x, b.z - a.z
    for _, t in ipairs({-1, 1}) do
        local ha, hb
        if dx ~= 0 then ha, hb = side_height(a, dx, t), side_height(b, -dx, t)
        else ha, hb = side_height(a, t, dz), side_height(b, t, -dz) end
        if math.abs(ha - hb) > 1 then return false end
    end
    return true
end
-- Exact walk: returns the set of reached "x:z" keys.
local function exact_walk(sx, sz, box)
    core.load_area({x = box.x1, y = -8, z = box.z1}, {x = box.x2, y = 16, z = box.z2})
    local cells, seen, queue = {}, {}, {}
    local function cell(x, z)
        local id = x .. ':' .. z
        if cells[id] == nil then cells[id] = surface_cell(x, z) or false end
        return cells[id]
    end
    local first = cell(sx, sz)
    if not first then return seen end
    seen[sx .. ':' .. sz] = true; queue[1] = first
    local i = 1
    while i <= #queue do
        local c = queue[i]; i = i + 1
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local x, z = c.x + d[1], c.z + d[2]
            local n = x >= box.x1 and x <= box.x2 and z >= box.z1 and z <= box.z2 and cell(x, z)
            if n and not seen[x .. ':' .. z] and can_step(c, n) then seen[x .. ':' .. z] = true; queue[#queue + 1] = n end
        end
    end
    return seen
end
-- #179 footbridge feature of the same scenario world: a 20-wide canyon (sheer walls, 13 deep) and a
-- 24-wide lake (9 deep) across the corridor, wider than the wide bridge's 16, so only a plank deck gets across.
local CANYON_X, CANYON_W, LAKE_X, LAKE_W = 290, 20, 340, 24
local function track_one(done, mod_storage, footbridge)
    fill_junction_area()
    -- The engine's own stair node box must have its high half on +z at facedir 0.
    local box = core.registered_nodes['mcl_stairs:stair_cobble'].node_box
    local high_z = false
    for _, b in ipairs(box and box.fixed or {}) do if b[2] >= 0 and b[3] >= 0 and b[6] > 0.4 then high_z = true end end
    assert(high_z, 'unexpected stair node box ' .. core.serialize(box))
    -- The road runs in a corridor (|z| <= 14) from x 240 on; beyond it every column is an obstacle, so
    -- the only way on is over the ridge across the corridor (and no survey edge is reachable sideways).
    local vm = core.get_voxel_manip()
    local emin, emax = vm:read_from_map(J.a, J.b)
    local area = VoxelArea:new({MinEdge = emin, MaxEdge = emax}); local data = vm:get_data()
    local stone, wall = core.get_content_id('mcl_core:stone'), core.get_content_id(layout.WALL_NODE)
    local air, water = core.get_content_id('air'), core.get_content_id('mcl_core:water_source')
    for x = 240, J.b.x do
        for z = J.a.z, J.b.z do
            if math.abs(z) > 14 then data[area:index(x, 1, z)] = wall
            elseif footbridge then
                local canyon = x >= CANYON_X and x < CANYON_X + CANYON_W
                local lake = x >= LAKE_X and x < LAKE_X + LAKE_W
                if canyon then for y = -12, 0 do data[area:index(x, y, z)] = air end end
                if lake then
                    for y = -8, 0 do data[area:index(x, y, z)] = y < 0 and water or air end
                end
            else for y = 1, ridge_height(x) do data[area:index(x, y, z)] = stone end end
        end
    end
    vm:set_data(data); vm:write_to_map(); vm:update_map()
    local BOX = {x1 = 200, x2 = 500, z1 = -100, z2 = 100}
    local s = services({mod_storage = mod_storage}, {surveys = 0, builds = 0}, {roads = true, shapes = true})
    local tracks, footbridges = {}, {}
    build_road(s, J.A, function(A)
        local function step(n)
            local before = check(s.service:status(A)).endpoint
            cycle(s, A, function()
                local st = check(s.service:status(A))
                assert(st.state == 'open', core.serialize(st))
                local attempt = st.attempts[#st.attempts]
                local last = attempt.targets[#attempt.targets]
                local record = check(s.gstore:load_record(st.last_segment_id))
                local info = {n = n, kind = last.kind, partial = last.partial, from = before.x, to = st.endpoint.x, y = st.endpoint.y}
                if record.track then
                    local path = record.track.path
                    info.track = {length = #path, from_y = path[1].y, to_y = path[#path].y, first = path[1], last = path[#path]}
                    tracks[#tracks + 1] = info.track
                    -- A footbridge: planks level with their banks over canyon or water, nothing written below.
                    local planks, over_water = 0, false
                    for _, c in ipairs(path) do
                        if c.deck then
                            planks = planks + 1
                            assert(core.get_node(c).name == 'mcl_core:wood' and c.y == 0, 'plank at ' .. c.x .. ',' .. c.y .. ',' .. c.z)
                            local below = core.get_node({x = c.x, y = c.y - 1, z = c.z}).name
                            assert(below == 'air' or below == 'mcl_core:water_source', 'a plank over ' .. below)
                            over_water = over_water or below == 'mcl_core:water_source'
                        end
                    end
                    info.track.deck, info.track.water = planks, over_water
                    if planks > 0 then
                        footbridges[#footbridges + 1] = {planks = planks, water = over_water}
                    end
                    -- One node wide: away from both joins, the only road beside a path cell is the path.
                    local own = {}
                    for _, c in ipairs(path) do own[c.x .. ':' .. c.z] = true end
                    for i = 3, #path - 2 do
                        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
                            local x, z = path[i].x + d[1], path[i].z + d[2]
                            assert(own[x .. ':' .. z] or not surface_cell(x, z), 'track is wider than one node at ' .. x .. ',' .. z)
                        end
                    end
                end
                core.log('action', 'GROWTH_TRIAL_TRACK_CYCLE ' .. core.serialize(info))
                local forward = exact_walk(220, 0, BOX)
                if not forward[st.endpoint.x .. ':' .. st.endpoint.z] then
                    for z = st.endpoint.z - 2, st.endpoint.z + 2 do
                        local row = {}
                        for x = 296, st.endpoint.x + 2 do
                            local c = surface_cell(x, z)
                            row[#row + 1] = (forward[x .. ':' .. z] and '+' or '-') .. (c and (c.y .. c.kind:sub(1, 1)) or '.')
                        end
                        core.log('action', 'GROWTH_TRIAL_TRACK_ROW z=' .. z .. ' ' .. table.concat(row, ' '))
                    end
                end
                assert(forward[st.endpoint.x .. ':' .. st.endpoint.z], 'cannot walk from the road start to the endpoint without jumping: ' .. core.serialize(info))
                local back = exact_walk(st.endpoint.x, st.endpoint.z, BOX)
                assert(back['220:0'], 'cannot walk back from the endpoint to the road start without jumping')
                if record.track then
                    for _, c in ipairs(record.track.path) do
                        assert(forward[c.x .. ':' .. c.z] and back[c.x .. ':' .. c.z], 'track cell not walkable both ways ' .. c.x .. ',' .. c.y .. ',' .. c.z)
                    end
                    local inspected = s.grow('inspect ' .. A)
                    assert(inspected:find('World: matches_intended', 1, true), inspected)
                end
                local up, down = false, false
                for _, t in ipairs(tracks) do if t.to_y > t.from_y then up = true elseif t.to_y < t.from_y then down = true end end
                if footbridge then
                    local over_canyon, over_lake = false, false
                    for _, f in ipairs(footbridges) do if f.water then over_lake = true else over_canyon = true end end
                    if over_canyon and over_lake and st.endpoint.x >= LAKE_X + LAKE_W + 16 then
                        core.log('action', 'GROWTH_TRIAL_FOOTBRIDGE_DONE ' .. core.serialize({cycles = n, footbridges = footbridges, endpoint = st.endpoint}))
                        return done()
                    end
                elseif up and down and st.endpoint.x >= RIDGE_X + 60 + 16 then
                    core.log('action', 'GROWTH_TRIAL_TRACK_DONE ' .. core.serialize({cycles = n, tracks = #tracks, endpoint = st.endpoint}))
                    return done()
                end
                assert(n < 12, 'the road did not cross the ridge in 12 cycles: ' .. core.serialize(st.endpoint))
                step(n + 1)
            end)
        end
        step(1)
    end)
end

------------------------------------------------------------------ roadside scenario
-- #198 in its own disposable world (roads_trial_scenario = roadside): real road growth over the
-- map generator's own terrain (flat or v7), with the real roadside service (same wiring as
-- init.lua, spacing lowered by the launcher) hooked on the growth service. Phase 1 grows legs,
-- checks that the road beside each leg is unchanged after the roadside step and that the next
-- cycle's seam still verifies; phase 2 restarts and re-offers every leg.
local ROADSIDE_KEY = 'trial_roadside_expect'
local ROADSIDE_SPEC = {sid = 'roadside:a', exit = '+x:200:0', direction = {x = 1, z = 0}, target = {x = 248, z = 0}}
local ROADSIDE_CYCLES, ROADSIDE_EXTRA = tonumber(core.settings:get('roads_trial_roadside_cycles')) or 8, 2

local function natural_ground(x, z)
    core.load_area({x = x, y = -32, z = z}, {x = x, y = 31, z = z})
    for y = 31, -32, -1 do
        local n = core.get_node({x = x, y = y, z = z})
        local def = core.registered_nodes[n.name]
        if def and def.walkable and def.liquidtype == 'none' then return y end
    end
    error('no ground at ' .. x .. ',' .. z)
end

local function roadside_service_for(s, mod_storage, outcomes)
    local rcat, rsites, rplace = load('roadside_catalog'), load('roadside_sites'), load('roadside_place')
    local rstore, rservice = load('roadside_store'), load('roadside_service')
    local function exists(path) local f = io.open(root .. '/' .. path, 'rb'); if f then f:close() return true end return false end
    local catalog = rcat.load(dofile(root .. '/schematics/roadside/catalog.lua'), {exists = exists,
        sidecar = function(path) local ok, t = pcall(dofile, root .. '/' .. path); return ok and t or nil end,
        registered = function(name) return core.registered_nodes[name] ~= nil end,
        log = function(m) core.log('warning', m) end})
    local sites_db = rstore.new({storage = {get = function(k) local v = mod_storage:get_string(k); if v == '' then return nil end return v end,
        set = function(k, v) mod_storage:set_string(k, v) end}, serialize = core.serialize, deserialize = core.deserialize})
    local min = tonumber(core.settings:get('roads_roadside_spacing_min')) or 200
    local max = tonumber(core.settings:get('roads_roadside_spacing_max')) or 320
    local svc = rservice.new({catalog = catalog, sites = rsites, store = sites_db, place = rplace, modpath = root,
        terrain = living_villages.terrain, jobs = s.slot_jobs, spacing_min = min, spacing_max = max,
        load_record = function(id) return s.gstore:load_record(id) end,
        road_columns = function(rect, limit) return s.service:road_columns(rect, limit) end,
        settlements_nearby = function() return false end,
        players = function() return {} end,
        emerge = function(minp, maxp, cb) core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then cb() end end) end,
        get_node = core.get_node, is_protected = function(pos) return core.is_protected(pos, '') end, classify = surface.classify,
        after = core.after,
        log = function(level, message) outcomes[#outcomes + 1] = message; core.log(level, message) end,
        place_engine = {read_schematic = function(path) return core.read_schematic(path, {}) end,
            load_sidecar = function(path) return dofile(path) end, place_schematic = core.place_schematic,
            get_node = core.get_node, swap_node = core.swap_node, get_meta = core.get_meta,
            get_item_group = core.get_item_group, registered_nodes = core.registered_nodes}})
    return svc
end

local function stored_sites(mod_storage)
    local text = mod_storage:get_string('roadside/v1/sites')
    if text == '' then return {} end
    return core.deserialize(text, true).sites
end

-- Names and param2 of the road columns (centerline, one node each side), and the nodes above and below.
local function leg_snapshot(record)
    local out, seen = {}, {}
    for _, p in ipairs(record.centerline) do
        for dx = -1, 1 do for dz = -1, 1 do
            local x, z = p.x + dx, p.z + dz
            if not seen[x .. ':' .. z] then
                seen[x .. ':' .. z] = true
                core.load_area({x = x, y = p.y - 4, z = z}, {x = x, y = p.y + 5, z = z})
                for y = p.y - 4, p.y + 5 do
                    local n = core.get_node({x = x, y = y, z = z}); out[x .. ':' .. y .. ':' .. z] = n.name .. '/' .. n.param2
                end
            end
        end end
    end
    return out
end
local function snapshot_changes(snap)
    local changed, total = 0, 0
    for key, value in pairs(snap) do
        total = total + 1
        local x, y, z = key:match('(-?%d+):(-?%d+):(-?%d+)')
        local n = core.get_node({x = tonumber(x), y = tonumber(y), z = tonumber(z)})
        if n.name .. '/' .. n.param2 ~= value then changed = changed + 1 end
    end
    return changed, total
end
local function box_signature(box)
    core.load_area(box.min, box.max)
    local out, solid = {}, 0
    for x = box.min.x, box.max.x do for y = box.min.y, box.max.y do for z = box.min.z, box.max.z do
        local n = core.get_node({x = x, y = y, z = z}); out[#out + 1] = n.name .. '/' .. n.param2
        if n.name ~= 'air' then solid = solid + 1 end
    end end end
    return table.concat(out, ','), solid
end

local function roadside_one(done, mod_storage)
    local trap = {mod_storage = mod_storage}
    local s = services(trap, {surveys = 0, builds = 0}, {natural_ground = natural_ground})
    s.show({})
    local outcomes = {}
    local rs = roadside_service_for(s, mod_storage, outcomes)
    local snaps, order = {}, {}
    trap.on_segment_built = function(road_id, segment_id)
        local record = s.gstore:load_record(segment_id)
        if record and record.centerline then snaps[segment_id] = leg_snapshot(record); order[#order + 1] = segment_id end
        rs.enqueue(road_id, segment_id)
    end
    local ay = natural_ground(200, 0)
    local spec = {sid = ROADSIDE_SPEC.sid, exit = ROADSIDE_SPEC.exit, anchor = {x = 200, y = ay, z = 0},
        direction = ROADSIDE_SPEC.direction, target = ROADSIDE_SPEC.target}
    core.log('action', 'GROWTH_TRIAL_ROADSIDE_TERRAIN ' .. core.serialize({anchor_y = ay, goal_y = natural_ground(248, 0), mapgen = core.get_mapgen_setting('mg_name')}))
    build_road(s, spec, function(id)
        local checked, placed_at, after_placed, compared = 0, nil, 0, 0
        local function finish()
            local sites = stored_sites(mod_storage)
            local list, n = {}, 0
            for sid, site in pairs(sites) do
                n = n + 1
                assert(site.state == 'placed', 'site not placed: ' .. core.serialize(site))
                local sig, solid = box_signature(site.box)
                assert(solid > 0, 'no building nodes in ' .. core.serialize(site.box))
                list[#list + 1] = {id = sid, segment_id = site.segment_id, road_id = site.road_id, pos = site.pos, box = site.box,
                    asset = site.asset, signature = sig}
                core.log('action', 'GROWTH_TRIAL_ROADSIDE_BUILDING ' .. core.serialize({id = sid, asset = site.asset, pos = site.pos, rotation = site.rotation,
                    residents = site.residents, box = site.box, nonair_in_box = solid}))
            end
            assert(n >= 1 and after_placed >= 1, 'no roadside building with growth after it (legs: ' .. #order .. ', sites: ' .. n .. ')')
            local inspected = s.grow('inspect ' .. id)
            assert(inspected:find('World: matches_intended', 1, true), inspected)
            mod_storage:set_string(ROADSIDE_KEY, core.serialize({road_id = id, sites = list, legs = order}))
            core.log('action', 'GROWTH_TRIAL_ROADSIDE_PHASE1 ' .. core.serialize({legs = #order, buildings = n, cycles_after_first = after_placed,
                road_nodes_compared = compared}))
            done()
        end
        local function step(n)
            assert(s.grow('extend ' .. id):find('started', 1, true))
            wait(function() return s.service.active == nil end, function()
                local st = check(s.service:status(id))
                assert(st.state == 'open', 'road stopped at cycle ' .. n .. ': ' .. core.serialize(st.stop or st))
                wait(function() return rs.pending() == 0 and s.slot_jobs.active == nil end, function()
                    for _, sid in ipairs(order) do
                        if snaps[sid] and not snaps[sid].checked then
                            local changed, total = snapshot_changes(snaps[sid])
                            assert(changed == 0, 'road beside leg ' .. sid .. ' changed in ' .. changed .. ' of ' .. total .. ' nodes')
                            compared = compared + total
                            checked = checked + 1
                            snaps[sid] = {checked = true}
                        end
                    end
                    local count = 0
                    for _ in pairs(stored_sites(mod_storage)) do count = count + 1 end
                    if count >= 1 and not placed_at then placed_at = n end
                    if placed_at and n > placed_at then after_placed = after_placed + 1 end
                    core.log('action', 'GROWTH_TRIAL_ROADSIDE_CYCLE ' .. core.serialize({cycle = n, endpoint = st.endpoint, revision = st.revision,
                        sites = count, legs_unchanged = checked}))
                    if (placed_at and n >= math.max(ROADSIDE_CYCLES, placed_at + ROADSIDE_EXTRA)) or n >= ROADSIDE_CYCLES + 4 then return finish() end
                    step(n + 1)
                end)
            end)
        end
        step(1)
    end)
end

local function roadside_two(done, mod_storage)
    local expect = core.deserialize(mod_storage:get_string(ROADSIDE_KEY), true)
    assert(expect and #expect.sites >= 1, 'phase 1 left no expectation')
    local trap = {mod_storage = mod_storage}
    local s = services(trap, {surveys = 0, builds = 0}, {natural_ground = natural_ground})
    s.show({})
    local outcomes = {}
    local rs = roadside_service_for(s, mod_storage, outcomes)
    local sites = stored_sites(mod_storage)
    for _, rec in ipairs(expect.sites) do
        assert(sites[rec.id] and sites[rec.id].state == 'placed', 'site not placed after restart: ' .. rec.id .. ' ' .. core.serialize(sites[rec.id]))
        assert(box_signature(rec.box) == rec.signature, 'building changed by restart: ' .. rec.id)
    end
    local before = 0
    for _ in pairs(sites) do before = before + 1 end
    -- Offer every leg again (what a replayed growth hook would do).
    for _, sid in ipairs(expect.legs) do rs.enqueue(expect.road_id, sid) end
    wait(function() return rs.pending() == 0 end, function()
        local after = 0
        for _ in pairs(stored_sites(mod_storage)) do after = after + 1 end
        assert(after == before, 'duplicate placed after restart: ' .. before .. ' -> ' .. after)
        for _, rec in ipairs(expect.sites) do assert(box_signature(rec.box) == rec.signature, 'building changed on replay: ' .. rec.id) end
        for _, m in ipairs(outcomes) do assert(not m:find(' placed ', 1, true), 'replay placed again: ' .. m) end
        core.log('action', 'GROWTH_TRIAL_ROADSIDE_REPLAY ' .. core.serialize({sites_before = before, sites_after = after, offered = #expect.legs}))
        local st0 = check(s.service:status(expect.road_id))
        assert(st0.state == 'open', core.serialize(st0))
        assert(s.grow('extend ' .. expect.road_id):find('started', 1, true))
        wait(function() return s.service.active == nil and rs.pending() == 0 end, function()
            local st = check(s.service:status(expect.road_id))
            assert(st.state == 'open' and st.endpoint.x > st0.endpoint.x, 'growth did not continue after restart: ' .. core.serialize(st.stop or st))
            local inspected = s.grow('inspect ' .. expect.road_id)
            assert(inspected:find('World: matches_intended', 1, true), inspected)
            for _, rec in ipairs(expect.sites) do assert(box_signature(rec.box) == rec.signature, 'building changed by growth: ' .. rec.id) end
            core.log('action', 'GROWTH_TRIAL_ROADSIDE_PHASE2 ' .. core.serialize({from = st0.endpoint, to = st.endpoint}))
            done()
        end)
    end)
end


------------------------------------------------------------ village spawn scenario
-- #227 in its own disposable world (roads_trial_scenario = village_spawn): a road is really grown
-- over natural terrain, then the real village spawn service (same wiring as init.lua) is asked for a
-- village at the road's growth-store end. Reports whether any road node changed and whether the Living
-- Villages record was published and matched.
local function village_spawn_one(done, mod_storage)
    local trap = {mod_storage = mod_storage}
    local s = services(trap, {surveys = 0, builds = 0}, {natural_ground = natural_ground})
    s.show({})
    local sites, sstore_mod, sservice = load('village_spawn_sites'), load('village_spawn_store'), load('village_spawn_service')
    local adapter = load('village_adapter').new(function() return rawget(_G, 'living_villages') end)
    local sstore = sstore_mod.new({storage = {get = function(k) local v = mod_storage:get_string(k); if v == '' then return nil end return v end,
        set = function(k, v) mod_storage:set_string(k, v) end}, serialize = core.serialize,
        deserialize = function(t) return core.deserialize(t, true) end, now = os.time,
        log = function(l, m) core.log(l, m) end})
    assert(not sstore:unreadable())
    local spawn = sservice.new({store = sstore, sites = sites, jobs = s.slot_jobs, terrain = living_villages.terrain, settlements = settlements,
        pseudo_random = function(seed) return PseudoRandom(seed) end,
        towns_writer = function() local api = rawget(_G, 'towns_api'); if type(api) == 'table' and api.writer then return api.writer() end end,
        road_columns = function(rect, limit) return s.service:road_columns(rect, limit) end,
        protected_runs = load('roadside_sites').protected_runs,
        emerge = function(minp, maxp, cb) core.emerge_area(minp, maxp, function(_, _, remaining) if remaining == 0 then cb() end end) end,
        villages_nearby = function(pos, radius, limit) return adapter:nearby(pos, radius, limit) end,
        gate = load('village_spawn_spacing').new({store = sstore, villages = function(pos, radius, limit) return adapter:nearby(pos, radius, limit) end,
            towns_present = function() return type(rawget(_G, 'towns_api')) == 'table' end,
            towns = load('towns_adapter').new(function() return rawget(_G, 'towns_api') end, os.time)}),
        after = core.after, log = function(level, message) core.log(level, message) end})
    local ay = natural_ground(200, 0)
    local spec = {sid = ROADSIDE_SPEC.sid, exit = ROADSIDE_SPEC.exit, anchor = {x = 200, y = ay, z = 0},
        direction = ROADSIDE_SPEC.direction, target = ROADSIDE_SPEC.target}
    build_road(s, spec, function(id)
        local function long_wait(predicate, then_do, limit)
            local started = core.get_us_time() / 1e6
            local poll
            poll = guarded(function()
                if predicate() then return then_do() end
                if core.get_us_time() / 1e6 - started > limit then error('trial timed out') end
                core.after(1, poll)
            end)
            poll()
        end
        local function step(n)
            assert(s.grow('extend ' .. id):find('started', 1, true))
            wait(function() return s.service.active == nil end, function()
                local st = check(s.service:status(id))
                if n <= 3 then assert(st.state == 'open', 'road stopped at cycle ' .. n .. ': ' .. core.serialize(st.stop or st)) end
                if n < 3 then return step(n + 1) end
                if n == 3 then
                    -- Cycle 4 is refused by the builder before any write: the road really stops (#228) and the
                    -- growth hook, wired as in init.lua, asks the spawn service by itself.
                    trap.refuse_build = true
                    trap.on_road_ended = function(road_id, info)
                        local hv = ({{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}})[info.local_heading + 1]
                        core.log('action', 'GROWTH_TRIAL_VSPAWN_HOOK ' .. core.serialize({road_id = road_id, info = info}))
                        local ok, err = spawn:request({road_id = road_id, revision = info.revision, kind = info.kind,
                            pos = info.endpoint, heading = {x = hv[1], z = hv[2]}})
                        assert(ok, 'hook request refused: ' .. tostring(err and err.code))
                    end
                    return step(4)
                end
                assert(st.state == 'stopped', 'cycle 4 did not stop the road: ' .. core.serialize(st))
                -- Snapshot every stored leg, then spawn at the real end.
                local snaps, legs = {}, 0
                local record_id = st.last_segment_id
                for _, sid in ipairs(s.gstore:road(id).segments) do
                    local record = s.gstore:load_record(sid)
                    if record and record.centerline then snaps[#snaps + 1] = leg_snapshot(record); legs = legs + 1 end
                end
                local vectors = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
                local hv = vectors[st.local_heading + 1]
                local road_end = {road_id = id, revision = st.revision, kind = 'stopped', pos = st.endpoint, heading = {x = hv[1], z = hv[2]}}
                core.log('action', 'GROWTH_TRIAL_VSPAWN_REQUEST ' .. core.serialize({road_end = road_end, legs = legs}))
                assert(spawn:pending() == 1, 'the growth hook did not queue the spawn')
                local key = sites.key(id, st.revision)
                long_wait(function() return spawn:pending() == 0 and s.slot_jobs.active == nil and sstore:get(key) end, function()
                    local e = sstore:get(key)
                    local function finish()
                        local e2 = sstore:get(key)
                        local changed, total = 0, 0
                        for _, snap in ipairs(snaps) do local c, t = snapshot_changes(snap); changed, total = changed + c, total + t end
                        core.log('action', 'GROWTH_TRIAL_VSPAWN_RESULT ' .. core.serialize({state = e2.state, code = e2.code, reason = e2.reason,
                            village_id = e2.village_id, tower_origin = e2.tower_origin, centre = e2.centre, road_nodes_changed = changed,
                            road_nodes_compared = total, road_end = st.endpoint, axis = e2.axis,
                            axis_override = e2.tower_origin and sstore:axis_override({tower_origin = e2.tower_origin}) or false}))
                        assert(changed == 0, 'the village build changed ' .. changed .. ' road nodes')
                        assert(e2.state == 'published' or e2.state == 'pending', 'no village: ' .. tostring(e2.code) .. ' ' .. tostring(e2.reason))
                        local again = spawn:request(road_end)
                        assert(again == nil, 'the same road end was accepted twice')
                        if e2.state ~= 'published' then return done() end
                        -- Spacing, live: a second road end 80 blocks from the new village is refused by the gate.
                        local near = {road_id = 'trial:near', revision = 1, kind = 'stopped', heading = {x = 1, z = 0},
                            pos = {x = e2.tower_origin.x + 80, y = e2.tower_origin.y, z = e2.tower_origin.z}}
                        assert(spawn:request(near))
                        local nkey = sites.key('trial:near', 1)
                        long_wait(function() return spawn:pending() == 0 and sstore:get(nkey) and sstore:get(nkey).state ~= 'planning' end, function()
                            local n2 = sstore:get(nkey)
                            core.log('action', 'GROWTH_TRIAL_VSPAWN_REFUSAL ' .. core.serialize({state = n2.state, code = n2.code, reason = n2.reason}))
                            assert(n2.state == 'failed' and n2.code == 'gate', 'the near road end was not refused by the gate')
                            done()
                        end, 120)
                    end
                    if e.state == 'pending' then
                        -- Publication is polled at +5, +30 and +120 s.
                        return long_wait(function() local x = sstore:get(key); return x.state == 'published' end, finish, 150)
                    end
                    finish()
                end, 240)
            end)
        end
        step(1)
    end)
end

return function(phase, done, mod_storage)
    local scenario = core.settings:get('roads_trial_scenario')
    local junction = scenario == 'junction'
    local walking = scenario == 'walking'
    local scheduler = scenario == 'scheduler' or walking
    local village = scenario == 'village'
    local departures = scenario == 'village_departures'
    local partial = scenario == 'partial'
    local ridge = scenario == 'track' or scenario == 'footbridge'
    local roadside = scenario == 'roadside'
    local vspawn = scenario == 'village_spawn'
    -- The partial scenario's 96 node survey reaches past the junction area's east edge.
    if partial or ridge then J.a = {x = 96, y = -32, z = -110}; J.b = {x = 520, y = 31, z = 110} end
    if junction or village or partial or ridge then a, b = J.a, J.b end
    if departures then a, b = DEP.a, DEP.b end
    if vspawn then a, b = {x = 160, y = -32, z = -110}, {x = 248 + 5 * 96 + 40, y = 31, z = 110} end
    if roadside then a, b = {x = 160, y = -32, z = -110}, {x = 248 + (ROADSIDE_CYCLES + 2) * 96 + 40, y = 31, z = 110} end
    if scheduler then b = {x = 800, y = 31, z = 70}; sched_towns() end
    core.emerge_area(a, b, function(_, _, left)
        if left ~= 0 then return end
        core.after(0, guarded(function()
            if vspawn then
                village_spawn_one(done, mod_storage)
            elseif roadside then
                if phase == 1 then roadside_one(done, mod_storage) else roadside_two(done, mod_storage) end
            elseif ridge then
                track_one(done, mod_storage, scenario == 'footbridge')
            elseif partial then
                partial_one(done, mod_storage)
            elseif departures then
                departures_one(done, mod_storage)
            elseif village then
                village_one(done,mod_storage)
            elseif walking then
                walking_one(done, mod_storage)
            elseif scheduler then
                if phase == 1 then sched_one(done, mod_storage) else sched_two(done, mod_storage) end
            elseif junction then
                if phase == 1 then junction_one(done, mod_storage) else junction_two(done, mod_storage) end
            elseif phase == 1 then phase_one(done, mod_storage) else phase_two(done, mod_storage) end
        end))
    end)
end
