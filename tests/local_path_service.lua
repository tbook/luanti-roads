-- SPDX-License-Identifier: GPL-3.0-or-later
-- Local paths (#249) through the real outward service, store, Towns adapter, job slot and
-- /roads_outward paths: the exit is reserved, no direction is served, nothing is registered for growth,
-- a failure leaves the exit open and is logged in one line. Only the terrain survey and the builder are scripted.
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local local_path = dofile('src/local_path.lua')
local commands = dofile('src/commands.lua')
local lifecycle = dofile('src/jobs.lua')
local outward = dofile('src/outward.lua')
local outward_store = dofile('src/outward_store.lua')
local adapter = dofile('src/towns_adapter.lua')
local policy = dofile('src/outward_policy.lua')
local cardinal = dofile('src/outward_cardinal.lua')
local surface = dofile('src/surface.lua')
local towns_fixture = dofile('tests/towns_fixture.lua')
local fx = dofile('tests/outward_fixture.lua')
assert(edges.set_raster(raster)); assert(local_path.set_dependencies(raster, edges))
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('local path service '..name..': '..tostring(err)) end
    count = count + 1
end

local SID = 'auto:3:-2'
local EAST, NORTH = '+x:0:0', '+z:10:10'
local COBBLE, GRASS = 'mcl_core:cobble', 'mcl_core:dirt_with_grass'

local function harness(options)
    options = options or {}
    local h = {time = 0, queue = {}, builds = {}, logs = {}, players = {}, pos = {x = 0, y = 1, z = 0}, claims = {}}
    h.fake = towns_fixture.new()
    local north = towns_fixture.exit({x = 0, z = 1}, 'flat', 2)
    for _, c in ipairs(north.columns) do c.x = c.x + 10; c.z = c.z + 10 end
    north.id = NORTH
    local exits = {towns_fixture.exit({x = 1, z = 0}, 'flat', 2), north}
    -- More east-facing exits, moved to the given z.
    for _, dz in ipairs(options.extra_z or {}) do
        local e = towns_fixture.exit({x = 1, z = 0}, 'flat', 2)
        for _, c in ipairs(e.columns) do c.z = c.z + dz end
        e.id = '+x:0:'..dz
        exits[#exits + 1] = e
    end
    h.settlement = towns_fixture.settlement(SID, exits)
    -- Outlying buildings (#250): published structures, masked as Towns exclusions like the real overlay.
    for _, r in ipairs(options.buildings or {}) do h.settlement.structures[#h.settlement.structures + 1] = r end
    if options.buildings then h.fake.exclude_settlement(h.settlement) end
    h.seed = options.seed or '4242'
    h.fake.records[SID] = h.settlement
    h.fake.others = {h.settlement}
    h.storage = fx.storage()
    h.store = outward_store.new({storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize,
        now = function() return 1000 end})
    h.adapter = adapter.new(function() return h.fake.api end, function() return h.time end)
    -- The north exit already has its main road: a built operation along x = 40.
    local main = h.store:new_op(SID, NORTH, {settlement_id = SID, requester = 'test', policy = {assigned = {x = 0, z = 1}},
        source = {direction = {x = 0, z = 1}}, candidates = {{x = 40, z = 60}}, attempts = {}, aggregate = {}})
    local line = {}
    for z = -20, 20, 4 do line[#line + 1] = {x = 40, y = 1, z = z} end
    main.state, main.writes = 'built', 'all'
    main.road = {centerline = line, headings = {}, terminal = line[#line], write_count = 10}
    assert(h.store:save(SID, main))
    local road_map = local_path.road_columns(h.store:doc(SID).operations)
    h.lake = options.lake
    h.pending = options.pending
    h.terrain = {version = 1, owner = 'country_roads:outward',
        bounds = {min_x = -60, max_x = 100, min_y = -50, max_y = 50, min_z = -90, max_z = 90}}
    local cache = {}
    function h.terrain.get_column(x, z)
        if x < -60 or x > 100 or z < -90 or z > 90 then return {status = 'outside'} end
        local id = x..':'..z
        if cache[id] then return cache[id] end
        if h.lake and h.lake(x, z) then cache[id] = {status = 'water'}; return cache[id] end
        local material = road_map[id] and COBBLE or GRASS
        local band = {}
        for o = -3, 5 do
            band[o] = o < 0 and {kind = 'natural', material = 'mcl_core:dirt', protected = false}
                or o == 0 and {kind = 'natural', material = material, protected = false} or {kind = 'air', protected = false}
        end
        cache[id] = {status = 'ok', ground_y = 1, material = material, fill_material = 'mcl_core:dirt', band = band}
        return cache[id]
    end
    h.controller = assert(lifecycle.new())
    local path_ops = local_path.service_ops({
        roads = function(id) local doc = h.store:doc(id); return local_path.road_columns(doc.operations) end,
        inspect = function() return true end})
    local function after(delay, fn) h.queue[#h.queue + 1] = {at = h.time + delay, fn = fn, order = #h.queue} end
    local ops = {jobs = h.controller, towns = h.adapter, store = h.store, now = function() return h.time end, after = after,
        world_config = function() return {world = {chunksize = 5}, planner = {weights = {slope = 4}, road_material = COBBLE},
            composition = {road_material = COBBLE}} end,
        survey = {plan = function() return {chunks = {{ix = 0, iy = 0, iz = 0}}, chunk_count = 1} end},
        start_survey = function(a, b)
            h.survey_span = {first = a, second = b}
            local s = {state = h.hold_survey and 'running' or 'succeeded'}
            h.survey = s
            function s:status() return {status = self.state, terrain = self.state == 'succeeded' and h.terrain or nil, metrics = {}} end
            function s:cancel() self.state = 'cancelled' end
            return s
        end,
        exit_endpoints = path_ops.exit_endpoints, new_planner = path_ops.new_planner, compose = path_ops.compose,
        start_build = function(plan, done, guard)
            local b = {plan = plan, done = done, guard = guard}
            function b:cancel() self.cancelled = true end
            h.builds[#h.builds + 1] = b; h.build = b
            return b
        end,
        wrap_terrain = adapter.wrap_terrain, save_interval = function() return 5.3 end,
        growth = {claim = function(sid, eid) h.claim_calls = (h.claim_calls or 0) + 1; return h.claims[eid] end},
        log = function(level, message) h.logs[#h.logs + 1] = level..': '..message end}
    h.ops = ops
    h.paths = assert(outward.new(ops))
    -- The main service (never started here) is what /roads_outward consults for the four directions.
    local main_ops = {}
    for k, v in pairs(ops) do main_ops[k] = v end
    main_ops.growth = nil
    h.main = assert(outward.new(main_ops))
    h.players.alice = {get_pos = function() return h.pos end,
        get_properties = function() return {collisionbox = {-0.3, 0, -0.3, 0.3, 1.7, 0.3}} end}
    local registered = {}
    local engine = {register_chatcommand = function(name, def) registered[name] = def end,
        get_player_by_name = function(name) return h.players[name] end,
        chat_send_player = function(name, text) h.chat = (h.chat or '')..text.."\n" end,
        log = function(level, text) h.logs[#h.logs + 1] = level..': '..text end}
    assert(commands.register(engine, h.controller, surface, nil,
        {service = h.main, towns = h.adapter,
            auto = options.pending ~= nil and {is_pending = function(_, sid) return h.pending == sid end} or nil, policy = policy, cardinal = cardinal, seed = function() return '4242' end,
            paths = {service = h.paths, destinations = function(settlement, desc)
                return local_path.destinations(settlement, desc, local_path.road_columns(h.store:doc(settlement.id).operations), h.seed)
            end}}))
    function h.cmd(name, param) return registered[name].func('alice', param) end
    function h.step()
        table.sort(h.queue, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.order < b.order end)
        local task = table.remove(h.queue, 1)
        if not task then return false end
        if task.at > h.time then h.time = task.at end
        task.fn()
        return true
    end
    function h.run_until(predicate)
        for _ = 1, 5000 do
            if predicate() then return true end
            if not h.step() then return predicate() end
        end
        error('condition not reached')
    end
    function h.latest_path()
        local doc = h.store:doc(SID)
        for i = #doc.operations, 1, -1 do if doc.operations[i].kind == 'local_path' then return doc.operations[i] end end
    end
    return h
end

test('paths: a leftover exit gets a built local path that reserves it and serves no direction', function()
    local h = harness()
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok and msg:find('Local path', 1, true) and msg:find(EAST, 1, true), msg)
    -- The north exit is reserved by its main road and is not retried.
    assert(msg:find('Exit '..NORTH..': skipped', 1, true), msg)
    h.run_until(function() return h.build ~= nil end)
    local plan = h.build.plan
    assert(plan.version == 1 and plan.local_path and #plan.writes > 0)
    -- Starts beyond the ramp (x = 6) and ends beside the road at x = 38.
    local x1, x2 = math.huge, -math.huge
    for _, w in ipairs(plan.writes) do x1, x2 = math.min(x1, w.x), math.max(x2, w.x) end
    assert(x1 == 6 and x2 == 38, x1..' '..x2)
    -- The survey spans the exit and the road column it aims at.
    assert(h.survey_span.first.x == 0 and h.survey_span.second.x == 39, h.survey_span.second.x)
    h.build.done(nil, {writes = #plan.writes})
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.kind == 'local_path' and op.state == 'built' and op.writes == 'all' and op.exit_id == EAST)
    assert(op.growth == nil and op.road.metrics.length == 33)
    -- Reserved: never retried; not one of the four main roads; the main service sees only the north road.
    assert(h.paths:eligibility(SID, EAST) == 'reserved' and h.main:eligibility(SID, EAST) == 'reserved')
    local served = h.main:served(SID)
    assert(served.N and served.N.exit_id == NORTH and served.E == nil and served.S == nil and served.W == nil)
    assert(h.main:status(SID).kind == 'local_path', 'the latest record of the settlement is the path')
    local started, err = h.paths:start({settlement_id = SID, exit_id = EAST, requester = 'x', kind = 'local_path',
        candidates = {{x = 39, z = 0}}})
    assert(not started and err.code == 'already_reserved')
    local logged
    for _, l in ipairs(h.logs) do if l:find('local path '..op.op_id..' to road: built', 1, true) then logged = l end end
    assert(logged, table.concat(h.logs, '\n'))
    -- A second run finds nothing left to try; the plan still shows east unserved by that exit.
    ok, msg = h.cmd('roads_outward', 'paths')
    assert(not ok and msg:find('Exit '..EAST..': skipped', 1, true) and msg:find('reserved', 1, true), msg)
    assert(h.paths.active == nil and #h.builds == 1)
    ok, msg = h.cmd('roads_outward', 'list')
    assert(ok and not msg:find('E: built by exit', 1, true), msg)
    ok, msg = h.cmd('roads_outward', 'status '..op.op_id)
    assert(ok and msg:find('Local path '..op.op_id, 1, true) and not msg:find('growth registration', 1, true), msg)
end)

test('paths are refused while the settlement still has automatic roads pending (main phase or path phase)', function()
    local h = harness({pending = SID})
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(not ok and msg:find('not finished yet', 1, true) and msg:find('main roads, then local paths', 1, true), msg)
    assert(h.paths.active == nil and h.store:doc(SID).operations[2] == nil)
    -- Once the queue entry is gone (done, or automatic roads off or paused), the command runs.
    h.pending = nil
    ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok and msg:find('Local path', 1, true), msg)
end)

test('automatic roads off: no queue service means paths are never held back', function()
    local h = harness()
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok, msg)
end)

test('one run over several exits: a failure, then successes that join main roads only', function()
    -- Exits at z = -12 (start columns under water), -24 and 0 (sorted in that order).
    local h = harness({extra_z = {-12, -24},
        lake = function(x, z) return x == 6 and z >= -14 and z <= -9 end})
    local before = 0
    for _ in pairs(local_path.road_columns(h.store:doc(SID).operations)) do before = before + 1 end
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok, msg)
    h.run_until(function() return h.build ~= nil end)
    assert(h.build.plan.local_path)
    h.build.done(nil, {writes = #h.build.plan.writes})
    -- The next exit is tried after the failure and builds a second path in the same run.
    h.run_until(function() return #h.builds == 2 end)
    h.build.done(nil, {writes = #h.build.plan.writes})
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil and h.chat ~= nil end)
    local built, failed = {}, {}
    for _, op in ipairs(h.store:doc(SID).operations) do
        if op.kind == 'local_path' then
            if op.state == 'built' then built[#built + 1] = op.exit_id else failed[#failed + 1] = op.exit_id end
        end
    end
    assert(#built == 2 and #failed == 1 and failed[1] == '+x:0:-12', table.concat(built, ',')..' | '..table.concat(failed, ','))
    assert(h.paths:eligibility(SID, '+x:0:-12') == 'open')
    -- Join targets are main roads only: the paths never became road columns.
    local n = 0
    for _ in pairs(local_path.road_columns(h.store:doc(SID).operations)) do n = n + 1 end
    assert(n == before, n..' vs '..before)
    assert(h.survey_span.second.x == 39, 'the last path aimed at the main road, not an earlier path')
    -- A path never serves a direction.
    local served = h.main:served(SID)
    assert(served.E == nil and served.N and served.S == nil and served.W == nil)
end)

test('a failed search leaves the exit open and logs one line with the reason', function()
    local h = harness({lake = function(x, z) return x >= 16 and x <= 18 and z >= -85 and z <= 85 end})
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok or msg, msg)
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.state == 'failed' and op.writes == 'none' and op.error.code == 'bounded_no_route', op.state)
    assert(#h.builds == 0)
    assert(h.paths:eligibility(SID, EAST) == 'open', 'bare: the exit stays open')
    local lines = 0
    for _, l in ipairs(h.logs) do
        if l:find('local path '..op.op_id, 1, true) then
            lines = lines + 1
            assert(l:find('failed', 1, true) and l:find('bounded_no_route', 1, true), l)
        end
    end
    assert(lines == 1, lines)
    local status = h.cmd('roads_status')
    assert(status)
    assert(h.main:served(SID).E == nil)
end)

test('without a built main road nothing is started and the reason is logged', function()
    local h = harness()
    local doc = h.store:doc(SID)
    doc.operations[1].state = 'failed'
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(not ok and msg:find('no built main road', 1, true), msg)
    assert(h.paths.active == nil and h.controller.active == nil)
    local found
    for _, l in ipairs(h.logs) do if l:find('local path '..SID..'/'..EAST..': skipped', 1, true) then found = true end end
    assert(found, table.concat(h.logs, '\n'))
end)

test('an exit claimed by incoming growth is refused and no growth seed is ever prepared', function()
    local h = harness()
    h.claims[EAST] = {road_id = 'growth:v1:other'}
    local started, err = h.paths:start({settlement_id = SID, exit_id = EAST, requester = 'x', kind = 'local_path',
        candidates = {{x = 39, z = 0}}})
    assert(not started and err.code == 'already_reserved' and h.claim_calls >= 1)
    h.claims[EAST] = nil
    started = assert(h.paths:start({settlement_id = SID, exit_id = EAST, requester = 'x', kind = 'local_path',
        candidates = {{x = 39, z = 0}}}))
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 1})
    local op = h.latest_path()
    assert(op.state == 'built' and op.growth == nil)
    -- The main service refuses the marker: only a path service takes a local path.
    local bad = h.main:start({settlement_id = SID, exit_id = NORTH, requester = 'x', kind = 'main', candidates = {{x = 1, z = 1}}})
    assert(not bad)
end)

test('/roads_cancel stops a local path run through its own service', function()
    local h = harness()
    h.hold_survey = true
    assert(h.cmd('roads_outward', 'paths'))
    h.run_until(function() return h.paths.active and h.paths.active.stage == 'surveying' end)
    local ok, status = h.cmd('roads_status')
    assert(ok and status:find('Local path run', 1, true), status)
    ok = h.cmd('roads_cancel')
    assert(ok and h.paths.active == nil and h.controller.active == nil)
    assert(h.paths:eligibility(SID, EAST) == 'open')
    assert(h.cmd('roads_outward', 'paths'), 'a new run can start after a cancel')
end)

---------------------------------------------------------------------------- buildings (#250)

local BUILDING = {x1 = 20, z1 = 30, x2 = 28, z2 = 38} -- gap 32 from the core, north-east of the exit; ring cell (20, 29)
-- A world seed that puts the given kind first for the east exit.
local function seed_for(kind)
    local settlement = {id = SID, core = {x1 = -50, z1 = -50, x2 = -12, z2 = 50}, structures = {BUILDING}}
    local desc = {exit_id = EAST, direction = {x = 1, z = 0}, anchor = {x = 0, y = 1, z = 0}, length = 6}
    local roads = {['39:0'] = 1}
    for n = 1, 200 do
        local list = assert(local_path.destinations(settlement, desc, roads, tostring(n)))
        if list[1].dest == kind then return tostring(n) end
    end
    error('no seed gives '..kind..' first')
end
local function logged(h, text)
    for _, l in ipairs(h.logs) do if l:find(text, 1, true) then return l end end
end
local function inside(rect, x, z) return x >= rect.x1 and x <= rect.x2 and z >= rect.z1 and z <= rect.z2 end

test('paths: a building first leads to its edge, is reserved like any path and survives a restart', function()
    local h = harness({buildings = {BUILDING}, seed = seed_for('building')})
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok and msg:find('Local path', 1, true), msg)
    h.run_until(function() return h.build ~= nil end)
    local plan = h.build.plan
    -- The survey aims at the column beside the building and every write stays outside it.
    assert(h.survey_span.second.x == 20 and h.survey_span.second.z == 29, h.survey_span.second.x..','..h.survey_span.second.z)
    local touching = false
    for _, w in ipairs(plan.writes) do
        assert(not inside(BUILDING, w.x, w.z), 'write inside the building')
        if w.kind == 'road' and (inside(BUILDING, w.x, w.z + 1) or inside(BUILDING, w.x - 1, w.z) or inside(BUILDING, w.x, w.z - 1)) then touching = true end
    end
    assert(touching, 'the path ends beside the building')
    h.build.done(nil, {writes = #plan.writes})
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.state == 'built' and op.writes == 'all' and op.growth == nil)
    assert(op.candidates[1].dest == 'building' and op.road.requested_target.dest == 'building'
        and op.road.requested_target.rect.x1 == 20)
    assert(h.paths:eligibility(SID, EAST) == 'reserved')
    local served = h.main:served(SID)
    assert(served.E == nil and served.N and served.S == nil and served.W == nil, 'a path serves no direction')
    assert(logged(h, 'local path '..op.op_id..' to building: built'), table.concat(h.logs, '\n'))
    -- A restart: the stored record (with the building target) still loads and still reserves the exit.
    local again = outward_store.new({storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize,
        now = function() return 2000 end})
    local doc = assert(again:doc(SID))
    local reloaded
    for _, o in ipairs(doc.operations) do if o.kind == 'local_path' then reloaded = o end end
    assert(reloaded and reloaded.candidates[1].rect.z2 == 38 and reloaded.state == 'built')
    assert(again:eligibility(SID, EAST) == 'reserved')
    assert(not local_path.road_columns(doc.operations)[reloaded.road.terminal.x..':'..reloaded.road.terminal.z],
        'a path is never a main road column')
end)

test('paths: an operation planned with a building target and interrupted by a restart loads as no writes', function()
    local h = harness({buildings = {BUILDING}, seed = seed_for('building')})
    h.hold_survey = true
    assert(h.cmd('roads_outward', 'paths'))
    h.run_until(function() return h.paths.active and h.paths.active.stage == 'surveying' end)
    local again = outward_store.new({storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize,
        now = function() return 2000 end})
    local doc = assert(again:doc(SID), 'the record with a building target is valid')
    local op = doc.operations[#doc.operations]
    assert(op.kind == 'local_path' and op.state == 'interrupted' and op.writes == 'none', op.state)
    assert(op.candidates[1].dest == 'building' and op.candidates[1].rect.x1 == 20)
    assert(again:eligibility(SID, EAST) == 'open')
end)

test('paths: the building is the fallback when the road search fails, in the same operation, with no writes between', function()
    -- A lake across x = 30..32 cuts the road (x = 39) off from the exit but not the building.
    local h = harness({buildings = {BUILDING}, seed = seed_for('road'),
        lake = function(x) return x >= 30 and x <= 32 end})
    assert(h.cmd('roads_outward', 'paths'))
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = #h.build.plan.writes})
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.state == 'built' and op.candidates[1].dest == 'road' and op.candidates[2].dest == 'building')
    assert(op.road.chosen_index == 2 and op.road.requested_target.dest == 'building')
    assert(#op.attempts == 2 and op.attempts[1].target.dest == 'road' and op.attempts[1].outcome == 'bounded_no_route' and op.attempts[2].outcome == 'composed')
    assert(#h.builds == 1, 'one build only')
    assert(logged(h, 'to building: built'))
end)

test('paths: the road is the fallback when the building search fails', function()
    -- Water all round the building's edge leaves it unreachable; the road is still open.
    local ring = function(x, z)
        return x >= BUILDING.x1 - 1 and x <= BUILDING.x2 + 1 and z >= BUILDING.z1 - 1 and z <= BUILDING.z2 + 1
            and not inside(BUILDING, x, z)
    end
    local h = harness({buildings = {BUILDING}, seed = seed_for('building'), lake = ring})
    assert(h.cmd('roads_outward', 'paths'))
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = #h.build.plan.writes})
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.state == 'built' and op.candidates[1].dest == 'building' and op.road.chosen_index == 2)
    assert(op.road.requested_target.dest == 'road' and op.attempts[1].outcome ~= nil)
    assert(logged(h, 'to road: built'))
end)

test('paths: both destinations failing leaves the exit open and logs both kinds in one line', function()
    local h = harness({buildings = {BUILDING}, seed = seed_for('building'), lake = function(x) return x >= 16 and x <= 18 end})
    h.cmd('roads_outward', 'paths')
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local op = h.latest_path()
    assert(op.state == 'failed' and op.writes == 'none' and #op.attempts == 2 and #h.builds == 0)
    assert(h.paths:eligibility(SID, EAST) == 'open')
    local lines = 0
    for _, l in ipairs(h.logs) do
        if l:find('local path '..op.op_id, 1, true) then lines = lines + 1; assert(l:find('to building+road: failed', 1, true), l) end
    end
    assert(lines == 1, lines)
end)

test('paths: a town without built main roads leads to its buildings only', function()
    local h = harness({buildings = {BUILDING}})
    h.store:doc(SID).operations[1].state = 'failed'
    local ok, msg = h.cmd('roads_outward', 'paths')
    assert(ok and msg:find('Local path', 1, true), msg)
    -- Both open exits (east and the former road's north exit) get a path to the building, nothing else.
    for n = 1, 2 do
        h.run_until(function() return #h.builds == n end)
        h.build.done(nil, {writes = 1})
    end
    h.run_until(function() return h.controller.active == nil and h.paths.active == nil end)
    local count_paths = 0
    for _, op in ipairs(h.store:doc(SID).operations) do
        if op.kind == 'local_path' then
            count_paths = count_paths + 1
            assert(#op.candidates == 1 and op.candidates[1].dest == 'building' and op.state == 'built', op.state)
        end
    end
    assert(count_paths == 2)
end)

print('local path service tests passed: '..count)
