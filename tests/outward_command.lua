-- SPDX-License-Identifier: GPL-3.0-or-later
-- /roads_outward, /roads_status and /roads_cancel against the real outward
-- service, store, Towns adapter and job slot. Only the terrain pipeline
-- (survey, search, composition, construction) is scripted.
local commands = dofile('src/commands.lua')
local preview = dofile('src/preview.lua')
local lifecycle = dofile('src/jobs.lua')
local outward = dofile('src/outward.lua')
local outward_store = dofile('src/outward_store.lua')
local adapter = dofile('src/towns_adapter.lua')
local policy = dofile('src/outward_policy.lua')
local cardinal = dofile('src/outward_cardinal.lua')
local surface = dofile('src/surface.lua')
local towns_fixture = dofile('tests/towns_fixture.lua')
local fx = dofile('tests/outward_fixture.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('outward command '..name..': '..tostring(err)) end
    count = count + 1
end

local SID = 'auto:3:-2'
local EAST, NORTH = '+x:0:0', '+z:9:10'
local CONFIG = {world = {chunksize = 5}, planner = {weights = {slope = 4}, road_material = 'mcl_core:cobble'},
    composition = {road_material = 'mcl_core:cobble'}}

local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end

local function harness(options)
    options = options or {}
    local h = {time = 0, queue = {}, builds = {}, notices = {}, players = {}, cmds = {}, seed = '4242',
        pos = {x = 100, y = 0, z = 0}, hold_survey = options.hold_survey, planner_fail = options.planner_fail}
    h.fake = towns_fixture.new()
    local east = towns_fixture.exit({x = 1, z = 0}, 'flat', 2)
    local north = towns_fixture.exit({x = 0, z = 1}, 'flat', 2)
    for _, c in ipairs(north.columns) do c.x = c.x + 10; c.z = c.z + 10 end
    north.id = '+z:'..north.columns[1].x..':'..north.columns[1].z
    h.settlement = towns_fixture.settlement(SID, {east, north})
    h.fake.records[SID] = h.settlement
    h.fake.others = {h.settlement}
    h.storage = fx.storage()
    h.store = outward_store.new({storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize,
        now = function() return 1000 end})
    h.adapter = adapter.new(function() return h.fake.api end, function() return h.time end)
    local function after(delay, fn) h.queue[#h.queue + 1] = {at = h.time + delay, fn = fn, order = #h.queue} end
    h.terrain = {version = 1, owner = 'roads:outward', bounds = {min_x = -500, max_x = 500, min_y = -50, max_y = 50,
        min_z = -500, max_z = 500}, get_column = function() return {status = 'ok', ground_y = 1, material = 'mcl_core:dirt'} end}
    h.controller = assert(lifecycle.new({now = function() return h.time end, after = after,
        start_survey = function()
            local s = {state = 'running'}
            function s:status() return {status = self.state, metrics = {}} end
            function s:cancel() self.state = 'cancelled' end
            return s
        end,
        resolve_endpoints = function() return nil, {code = 'invalid_endpoint', reason = 'stub'} end,
        new_planner = function() return nil, {code = 'invalid_config', reason = 'stub'} end,
        compose = function() return nil, {code = 'composition_failed', reason = 'stub'} end}))
    local ops = {jobs = h.controller, towns = h.adapter, store = h.store,
        now = function() return h.time end, after = after,
        world_config = function() return CONFIG end,
        survey = {plan = function() return {chunks = {{ix = 0, iy = 0, iz = 0}}, chunk_count = 1} end},
        start_survey = function()
            local s = {state = h.hold_survey and 'running' or 'succeeded'}
            h.survey = s
            function s:status()
                return {status = self.state, terrain = self.state == 'succeeded' and h.terrain or nil, metrics = {}}
            end
            function s:cancel() self.state = 'cancelled' end
            return s
        end,
        exit_endpoints = function(_, descriptor, target)
            local a = descriptor.anchor
            return {start = {requested = {x = a.x, y = a.y + 0.5, z = a.z}, ground = copy(a),
                resolved = {x = a.x + 20, y = 1, z = a.z}, connector = {version = 1,
                    path = {{x = a.x, y = a.y + 0.5, z = a.z}, {x = a.x + 1, y = a.y + 0.5, z = a.z}},
                    transition = {path = {{x = a.x + 2, y = a.y + 0.5, z = a.z},
                        {x = a.x + 3, y = a.y + 0.5, z = a.z}}}}},
                goal = {requested = {x = target.x, y = 1.5, z = target.z}, ground = {x = target.x, y = 1, z = target.z},
                    resolved = {x = target.x, y = 1, z = target.z}}}
        end,
        new_planner = function(_, request)
            local planner = {}
            function planner:step()
                if h.planner_fail then
                    return {status = 'failed', metrics = {expansions = 30, states = 4, heap_peak = 3},
                        error = {code = 'bounded_no_route', reason = 'no route within bounds'}}
                end
                local a, b = request.start, request.goal
                local steps = math.max(1, math.ceil(math.max(math.abs(b.x-a.x), math.abs(b.z-a.z))/4))
                local line = {}
                for i = 0, steps do line[#line+1] = {x = math.floor(a.x+(b.x-a.x)*i/steps+0.5), y = 1,
                    z = math.floor(a.z+(b.z-a.z)*i/steps+0.5)} end
                return {status = 'succeeded', metrics = {expansions = 120, states = 10, heap_peak = 8},
                    route = {request = request, centerline = line, headings = {2}, cost = 5,
                        metrics = {length = 20, ascent = 1, descent = 0, max_grade = 0.1, turn_count = 1, cut_count = 2, fill_count = 3}}}
            end
            function planner:cancel() self.cancelled = true end
            return planner
        end,
        compose = function(terrain, route)
            return {version = 2, connector_version = 1, owner = terrain.owner, endpoints = copy(route.request.provenance),
                request = copy(route.request), centerline = copy(route.centerline), headings = copy(route.headings),
                metrics = copy(route.metrics), writes = {{x = 30, y = 1, z = 0, kind = 'road'}, {x = 30, y = 2, z = 0, kind = 'air'}},
                expectations = {}}
        end,
        start_build = function(plan, done, guard)
            local b = {plan = plan, done = done, guard = guard}
            function b:cancel() self.cancelled = true end
            h.builds[#h.builds + 1] = b; h.build = b
            return b
        end,
        wrap_terrain = adapter.wrap_terrain,
        save_interval = function() return 5.3 end,
        notify = function(name, summary) h.notices[#h.notices + 1] = {name = name, summary = summary} end}
    h.service = assert(outward.new(ops))
    h.restart_service = function()
        h.queue = {}
        h.store = outward_store.new({storage = h.storage, serialize = fx.serialize, deserialize = fx.deserialize, now = function() return 1000 end})
        ops.store = h.store
        h.service = assert(outward.new(ops))
        h.service:recover()
        h.cmds = h.commands_with()
    end
    h.players.alice = {get_pos = function() return h.pos end,
        get_properties = function() return {collisionbox = {-0.3, 0, -0.3, 0.3, 1.7, 0.3}} end}

    -- Commands are registered through the same entry point init.lua uses.
    function h.commands_with(towns_obj, seed, preview)
        local registered = {}
        local engine = {register_chatcommand = function(name, def) registered[name] = def end,
            get_player_by_name = function(name) return h.players[name] end}
        assert(commands.register(engine, h.controller, surface, function() return CONFIG end, preview,
            {service = h.service, towns = towns_obj or h.adapter, policy = policy, cardinal = cardinal,
                registration = h.registration, seed = function() return seed or h.seed end}))
        return registered
    end
    h.cmds = h.commands_with()
    function h.run_cmd(name, player, param)
        local def = assert(h.cmds[name], name)
        return def.func(player or 'alice', param)
    end
    function h.step()
        table.sort(h.queue, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.order < b.order end)
        local task = table.remove(h.queue, 1)
        if not task then return false end
        if task.at > h.time then h.time = task.at end
        task.fn()
        return true
    end
    function h.run_until(predicate, limit)
        for _ = 1, limit or 5000 do
            if predicate() then return true end
            if not h.step() then return predicate() end
        end
        error('condition not reached')
    end
    function h.run(limit)
        for _ = 1, limit or 5000 do if not h.step() then return end end
        error('queue did not drain')
    end
    function h.latest() return h.service:status(SID) end
    return h
end

test('durable outward status by settlement and operation survives restart', function()
    local h = harness()
    assert(h.run_cmd('roads_outward', nil, 'gate '..EAST))
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2})
    local op = assert(h.latest())
    h.registration = {status = function(_, id) assert(id == op.op_id); return {state = 'blocked',
        error = {code = 'seam_changed', reason = 'seam differs'}} end}
    h.restart_service()
    local ok, msg = h.run_cmd('roads_outward', nil, 'status '..SID)
    assert(ok and msg:find('blocked', 1, true) and msg:find('seam differs', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'status '..op.op_id)
    assert(ok and msg:find(op.op_id, 1, true) and msg:find('seam_changed', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find(op.op_id, 1, true), msg)
    local eligibility = h.service.eligibility
    h.service.eligibility = function(self, sid, exit)
        if exit then return 'reserved', {state = 'built', op_id = op.op_id} end
        return eligibility(self, sid, exit)
    end
    ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find(op.op_id, 1, true), msg)
end)

test('list discovers multiple durable operations including a minor exit', function()
    local h = harness()
    h.settlement.exits[1].source = 'wall_postern'
    local function saved(exit)
        local op = h.store:new_op(SID, exit, {settlement_id = SID, requester = 'roads:auto', source = {},
            policy = {}, candidates = {}, attempts = {}, aggregate = {}})
        op.state = 'partial'; op.writes = 'some'; assert(h.store:save(SID, op)); return op.op_id
    end
    local minor, major = saved(EAST), saved(NORTH)
    h.registration = {status = function() return {state = 'blocked', error = {reason = 'partial construction'}} end}
    h.restart_service()
    local ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find(minor, 1, true) and msg:find(major, 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'status '..minor)
    assert(ok and msg:find('partial construction', 1, true), msg)
end)

test('/roads_outward is server-privileged and its help states terrain generation and automatic building', function()
    local h = harness()
    local def = assert(h.cmds.roads_outward)
    assert(def.privs and def.privs.server == true and def.params:find('status <operation-or-settlement-id>', 1, true))
    local description = def.description:lower()
    assert(description:find('may generate terrain', 1, true), description)
    assert(description:find('automatically build', 1, true) and description:find('road', 1, true), description)
    assert(description:find('no endpoint', 1, true), description)
    assert(h.cmds.roads_status.privs.server == true and h.cmds.roads_cancel.privs.server == true)
    -- Without outward dependencies the command is absent and status/cancel stay manual.
    local bare = {}
    assert(commands.register({register_chatcommand = function(name, d) bare[name] = d end,
        get_player_by_name = function() return nil end}, h.controller, surface, function() return CONFIG end, nil))
    assert(bare.roads_outward == nil and bare.roads_status and bare.roads_cancel)
    local bad, why = commands.register({register_chatcommand = function() end}, h.controller, surface,
        function() return CONFIG end, nil, {service = h.service, towns = h.adapter, policy = policy})
    assert(bad == nil and why, 'a missing seed function is rejected')
end)

test('the command needs an online player and a readable world seed; failures write nothing', function()
    local h = harness()
    local ok, msg = h.run_cmd('roads_outward', 'nobody')
    assert(not ok and msg:find('online player', 1, true), msg)
    h.seed = nil
    ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('unavailable: the world seed', 1, true), msg)
    assert(h.storage.sets == 0 and h.service.active == nil and h.controller.active == nil and #h.builds == 0)
end)

test('Towns absence and unsupported integration versions are reported and never reach the service', function()
    local h = harness()
    local absent = h.commands_with(adapter.new(function() return nil end))
    local ok, msg = absent.roads_outward.func('alice')
    assert(not ok and msg:find('towns_unavailable', 1, true), msg)
    h.fake.api.version = 2
    local unsupported = h.commands_with()
    ok, msg = unsupported.roads_outward.func('alice')
    assert(not ok and msg:find('towns_unsupported', 1, true), msg)
    h.fake.api.version = 1
    h.fake.healthy = false
    ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('towns_unavailable', 1, true), msg)
    h.fake.healthy = true
    assert(h.storage.sets == 0 and h.service.active == nil and h.controller.active == nil)
end)

test('default run plans N then E sequentially and reports each direction', function()
    local h = harness({hold_survey = true})
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('exit '..NORTH, 1, true) and msg:find('direction N', 1, true), msg)
    assert(msg:find('N: planned from exit '..NORTH..' (aligned)', 1, true), msg)
    assert(msg:find('E: planned from exit '..EAST..' (aligned)', 1, true), msg)
    h.run_until(function() return h.service:status().stage == 'surveying' end)
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('Current gate '..NORTH, 1, true) and msg:find('N: planned from exit '..NORTH, 1, true), msg)
    h.survey.state = 'succeeded'
    h.run_until(function() return h.build ~= nil end)
    local first = h.build
    first.done(nil, {writes = 2, pause_seconds = 0.01})
    assert(h.service:status().exit_id == EAST)
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('Gate '..NORTH..': built', 1, true) and msg:find('Current gate '..EAST, 1, true), msg)
    h.build = nil
    h.run_until(function() return h.service:status().stage == 'surveying' end)
    h.survey.state = 'succeeded'
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01})
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('complete', 1, true) and msg:find('Gate '..EAST..': built', 1, true), msg)
    assert(msg:find('N: served by exit '..NORTH, 1, true) and msg:find('E: served by exit '..EAST, 1, true), msg)
    assert(msg:find('S: unavailable', 1, true) and msg:find('W: unavailable', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('no_usable_exit', 1, true), msg)
end)

test('gate list, selector, invalid choices and deliberate retry', function()
    local h = harness({planner_fail = true})
    local ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find(EAST, 1, true) and msg:find(NORTH, 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'gate missing')
    assert(not ok and msg:find('not published', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..NORTH)
    assert(ok and h.service:status().exit_id == NORTH, msg)
    h.run()
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('Gate '..NORTH..': failed', 1, true) and not msg:find('Gate '..EAST, 1, true), msg)
    assert(h.run_cmd('roads_outward', nil, 'gate '..NORTH))
    assert(h.service:status().exit_id == NORTH)
end)

test('each requester retains their latest run', function()
    local h = harness({planner_fail = true})
    h.players.bob = h.players.alice
    assert(h.run_cmd('roads_outward', 'alice', 'gate '..EAST)); h.run()
    assert(h.run_cmd('roads_outward', 'bob', 'gate '..NORTH)); h.run()
    local ok, msg = h.run_cmd('roads_status', 'alice')
    assert(ok and msg:find('Gate '..EAST..': failed', 1, true) and not msg:find('Gate '..NORTH..':', 1, true), msg)
    ok, msg = h.run_cmd('roads_status', 'bob')
    assert(ok and msg:find('Gate '..NORTH..': failed', 1, true), msg)
end)

test('active manual plan takes precedence over old outward run', function()
    local h = harness({planner_fail = true})
    assert(h.run_cmd('roads_outward', 'alice', 'gate '..EAST)); h.run()
    assert(h.controller:start_endpoint('alice', {x = 0, y = .5, z = 0}))
    assert(h.controller:plan('alice', {x = 8, y = .5, z = 0}, {world = {}, planner = {}, composition = {}}))
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('Road plan', 1, true) and not msg:find('Outward run', 1, true), msg)
end)

test('synchronous terminal callbacks retain results and continue', function()
    local h = harness()
    local calls = 0
    function h.service:start(request)
        calls = calls + 1
        local op = SID..'/'..request.exit_id..'#'..calls
        request.on_done({op_id = op, state = calls == 1 and 'failed' or 'built', error = calls == 1 and {reason = 'schedule failed'} or nil})
        if calls == 1 then return nil, {code = 'survey_failed', reason = 'schedule failed'} end
        return {op_id = op, state = 'planning'}
    end
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and calls == 2 and msg:find('Gate '..NORTH..': failed', 1, true) and msg:find('Gate '..EAST..': built', 1, true), msg)
    assert(msg:find(SID..'/'..NORTH..'#1', 1, true) and msg:find(SID..'/'..EAST..'#2', 1, true), msg)
end)

test('selector does not search farther and reports minor or reserved gates', function()
    local h = harness()
    local far = towns_fixture.exit({x = 1, z = 0}, 'flat', 2)
    for _, c in ipairs(far.columns) do c.x = c.x + 200 end
    far.id = '+x:'..far.columns[1].x..':'..far.columns[1].z
    local other = towns_fixture.settlement('auto:far', {far})
    other.center = {x = 300, y = 1, z = 0}
    h.fake.records[other.id] = other; h.fake.others = {h.settlement, other}
    local ok, msg = h.run_cmd('roads_outward', nil, 'gate '..far.id)
    assert(not ok and msg:find('not published', 1, true), msg)
    h.settlement.exits[1].source = 'wall_postern'
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..EAST)
    assert(not ok and msg:find('minor', 1, true), msg)
    local op = h.store:new_op(SID, NORTH, {settlement_id = SID, requester = 'bob', source = {}, policy = {}, candidates = {}, attempts = {}, aggregate = {}})
    op.state = 'partial'; op.writes = 'some'; assert(h.store:save(SID, op))
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..NORTH)
    -- An open farther settlement is selected, so its ID is not a match.
    assert(not ok and msg:find('not published', 1, true), msg)
end)

test('failure continues to the next direction; each exit is offered once per run', function()
    local h = harness({planner_fail = true})
    assert(h.run_cmd('roads_outward'))
    h.run()
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('Gate '..NORTH..': failed', 1, true) and msg:find('(direction N)', 1, true), msg)
    assert(msg:find('Gate '..EAST..': failed', 1, true) and msg:find('(direction E)', 1, true), msg)
    assert(msg:find('N: unavailable (no_exit_for_direction)', 1, true) and msg:find('E: unavailable (no_exit_for_direction)', 1, true), msg)
    assert(#h.builds == 0 and h.latest().exit_id == EAST and h.service:eligibility(SID, NORTH) == 'open', msg)
    assert(h.service:eligibility(SID, EAST) == 'open')
end)

test('a failed direction falls back once to another exit facing it', function()
    local h = harness()
    local second = towns_fixture.exit({x = 0, z = 1}, 'flat', 2)
    for _, c in ipairs(second.columns) do c.x = c.x - 30; c.z = c.z + 10 end
    second.id = '+z:'..second.columns[1].x..':'..second.columns[1].z
    table.insert(h.settlement.exits, second)
    local failed
    local start = h.service.start
    function h.service:start(request)
        if not failed and request.exit_id ~= EAST then
            failed = request.exit_id
            return nil, {code = 'bounded_no_route', reason = 'forced'}
        end
        return start(self, request)
    end
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('direction N', 1, true), msg)
    assert(failed and h.service:status().exit_id == second.id and h.service:status().exit_id ~= failed, msg)
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01})
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('Gate '..failed..': unavailable', 1, true) and msg:find('Gate '..second.id..': built', 1, true), msg)
    assert(msg:find('N: served by exit '..second.id, 1, true), msg)
end)

test('gate <exit-id> attempts that exit facing its own direction without planning the others', function()
    local h = harness()
    local ok, msg = h.run_cmd('roads_outward', nil, 'gate '..EAST)
    assert(ok and h.latest().exit_id == EAST and not msg:find('direction', 1, true), msg)
    local doc = h.store:doc(SID)
    local op = doc.operations[#doc.operations]
    assert(op.exit_id == EAST and op.policy.assigned.x == 1 and op.policy.assigned.z == 0 and op.policy.relation == 'aligned')
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01}); h.build = nil
    h.run()
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..NORTH)
    assert(ok and h.latest().exit_id == NORTH and not msg:find('(direction', 1, true), msg)
end)

test('list shows the four-direction plan and the reason for each direction', function()
    local h = harness()
    local south = towns_fixture.exit({x = 0, z = -1}, 'flat', 2)
    local west = towns_fixture.exit({x = -1, z = 0}, 'flat', 2)
    table.insert(h.settlement.exits, south); table.insert(h.settlement.exits, west)
    local ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find('Plan:', 1, true), msg)
    assert(msg:find('N: planned from exit '..NORTH..' (aligned).', 1, true), msg)
    assert(msg:find('E: planned from exit '..EAST..' (aligned).', 1, true), msg)
    assert(msg:find('S: planned from exit '..south.id..' (aligned).', 1, true), msg)
    assert(msg:find('W: planned from exit '..west.id..' (aligned).', 1, true), msg)
    local lonely = harness()
    ok, msg = lonely.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find('S: unavailable (exits_used)', 1, true) and msg:find('W: unavailable (exits_used)', 1, true), msg)
end)

test('a town with four facing gates builds N, E, S and W in order', function()
    local h = harness()
    local south = towns_fixture.exit({x = 0, z = -1}, 'flat', 2)
    local west = towns_fixture.exit({x = -1, z = 0}, 'flat', 2)
    table.insert(h.settlement.exits, south); table.insert(h.settlement.exits, west)
    assert(h.run_cmd('roads_outward'))
    local order = {}
    for i = 1, 4 do
        h.run_until(function() return h.build ~= nil end)
        order[i] = h.service:status().exit_id
        h.build.done(nil, {writes = 2, pause_seconds = 0.01})
        h.build = nil
    end
    assert(order[1] == NORTH and order[2] == EAST and order[3] == south.id and order[4] == west.id, table.concat(order, ' '))
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('complete', 1, true) and msg:find('W: served by exit '..west.id, 1, true), msg)
end)

test('a claim appearing during the run skips that gate', function()
    local h = harness({hold_survey = true})
    local eligibility = h.service.eligibility
    local claimed = false
    function h.service:eligibility(sid, eid)
        if claimed and eid == EAST then return 'claimed' end
        return eligibility(self, sid, eid)
    end
    assert(h.run_cmd('roads_outward'))
    h.run_until(function() return h.service:status().stage == 'surveying' end)
    h.survey.state = 'succeeded'
    h.run_until(function() return h.build ~= nil end)
    claimed = true
    h.build.done(nil, {writes = 2})
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('E: unavailable (blocked)', 1, true) and not msg:find('Gate '..EAST..':', 1, true), msg)
    assert(h.service:status() == nil and #h.builds == 1)
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..EAST)
    assert(not ok and msg:find('claimed', 1, true), msg)
end)

test('shared-slot cancellation also stops the run', function()
    local h = harness({hold_survey = true})
    assert(h.run_cmd('roads_outward'))
    assert(h.controller:cancel('admin'))
    h.run()
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('cancelled', 1, true) and #h.builds == 0, msg)
    assert(h.service:status() == nil)
end)

test('restart does not resume remaining gates', function()
    local h = harness({hold_survey = true})
    assert(h.run_cmd('roads_outward'))
    h.run_until(function() return h.service:status().stage == 'surveying' end)
    h.controller.active = nil -- a restarted server has a fresh shared job slot
    h.restart_service()
    h.run()
    assert(h.service:status() == nil and #h.builds == 0)
    assert(h.service:status(SID).state == 'interrupted')
end)

test('minor exits take part in the plan; gate <minor-id> is still refused', function()
    local h = harness()
    h.settlement.exits[1].source = 'wall_postern'
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('exit '..NORTH, 1, true) and msg:find('E: planned from exit '..EAST..' (aligned)', 1, true), msg)
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01}); h.build = nil
    h.run_until(function() return h.service:status() and h.service:status().exit_id == EAST end)
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01}); h.build = nil
    h.run()
    ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('no_usable_exit', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward', nil, 'gate '..EAST)
    assert(not ok and msg:find('minor', 1, true), msg)
end)

test('an unrelated player has no outward record and an idle request reports no plan', function()
    local h = harness()
    local ok, msg = h.run_cmd('roads_status')
    assert(ok and msg == 'No road plan is active.', msg)
end)

test('a busy slot from a manual plan or an outward run is reported and nothing new starts', function()
    local h = harness({hold_survey = true})
    assert(h.controller:start_endpoint('alice', {x = 0, y = .5, z = 0}))
    assert(h.controller:plan('alice', {x = 8, y = .5, z = 0}, {world = {}, planner = {}, composition = {}}))
    local ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('busy', 1, true), msg)
    assert(h.storage.sets == 0 and h.service.active == nil)
    h.controller:cancel('alice')
    ok, msg = h.run_cmd('roads_outward')
    assert(ok, msg)
    ok, msg = h.run_cmd('roads_outward', 'alice')
    assert(not ok and msg:find('busy: an outward run is active', 1, true), msg)
    assert(h.service.active and #h.builds == 0)
end)

test('a request far from every settlement reports no eligible settlement with the search radius', function()
    local h = harness()
    h.pos = {x = 5000, y = 0, z = 0}
    local ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('no_eligible_settlement', 1, true) and msg:find('512', 1, true), msg)
    assert(msg == 'no_eligible_settlement: no completed settlement within 512 nodes.', msg)
    assert(h.storage.sets == 0 and h.service.active == nil)
end)

test('no_usable_exit reports an open settlement with no published exits', function()
    local h = harness()
    local empty = towns_fixture.settlement('auto:empty:0', {})
    empty.center = {x = 100, y = 1, z = 0}
    h.fake.others = {empty}
    local ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('no_usable_exit', 1, true), msg)
    assert(msg:find('Settlement auto:empty:0 has no published exits.', 1, true), msg)
    assert(h.storage.sets == 0 and h.service.active == nil)
end)

test('a partial or uncertain exit is skipped and the other exit is used', function()
    local h = harness()
    local op = h.store:new_op(SID, EAST, {settlement_id = SID, requester = 'bob', source = {}, policy = {}, candidates = {},
        attempts = {}, aggregate = {}})
    op.state = 'partial'; op.writes = 'some'
    assert(h.store:save(SID, op))
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok, msg)
    assert(msg:find('exit '..NORTH, 1, true) and not msg:find('exit '..EAST, 1, true), msg)
    assert(msg:find('exits in use by existing road: '..EAST, 1, true), msg)
end)

test('cancellation releases the slot, records who cancelled, and the exit is open again', function()
    local h = harness({hold_survey = true})
    assert(h.run_cmd('roads_outward'))
    h.run_until(function() return h.service:status() and h.service:status().stage == 'surveying' end)
    local ok, msg = h.run_cmd('roads_cancel', 'alice')
    assert(ok and msg:find('Outward road cancelled', 1, true), msg)
    assert(h.service:status() == nil and h.controller.active == nil and h.service:eligibility(SID, EAST) == 'open')
    ok, msg = h.run_cmd('roads_status')
    assert(msg:find('cancelled', 1, true) and msg:find('Cancelled by alice', 1, true) and msg:find('Error cancelled', 1, true), msg)
    ok, msg = h.run_cmd('roads_cancel')
    assert(not ok and msg == 'there is no active road plan', msg)
    h.run()
    assert(#h.builds == 0 and h.latest().state == 'cancelled' and h.latest().writes == 'none')
    -- A fresh request after cancellation is allowed and gets a new sequence number.
    ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('#2 started', 1, true), msg)
end)

test('blocked terrain fails with a precise per-target report and no construction', function()
    local h = harness({planner_fail = true})
    local ok, msg = h.run_cmd('roads_outward', nil, 'gate '..EAST)
    assert(ok, msg)
    h.run()
    assert(#h.builds == 0 and h.latest().state == 'failed' and h.latest().writes == 'none')
    ok, msg = h.run_cmd('roads_status')
    assert(ok and msg:find('Outward road '..SID..'/'..EAST..'#1: failed.', 1, true), msg)
    assert(msg:find('Error bounded_no_route: no route within bounds.', 1, true), msg)
    assert(msg:find('Attempt 1 to (', 1, true) and msg:find('bounded_no_route - no route within bounds.', 1, true), msg)
    assert(msg:find('Writes: none.', 1, true), msg)
    -- A failed attempt keeps the exit open for an explicit retry.
    assert(h.service:eligibility(SID, EAST) == 'open')
end)

test('presentation shows an exhausted shared budget and a failure position precisely', function()
    local text = commands.outward_summary({op_id = 'auto:3:-2/+x:0:0#1', settlement_id = SID, exit_id = EAST,
        state = 'failed', writes = 'none', requester = 'bob', candidates = {{x = 100, z = 0}},
        aggregate = {chunks = 97, chunk_requests = 120, expansions = 3, limit_reached = 'chunks', limit = 96, observed = 97},
        error = {code = 'survey_budget', reason = 'every target would exceed the shared budget', limit = 96, observed = 97},
        persisted = false})
    assert(text:find('Shared chunks budget reached (limit 96, observed 97).', 1, true), text)
    assert(text:find('Error survey_budget: every target would exceed the shared budget (limit 96, observed 97).', 1, true), text)
    assert(text:find('Warning: the record could not be saved', 1, true), text)
    local at = commands.outward_summary({op_id = 'x', state = 'failed', error = {code = 'towns_conflict',
        reason = 'road write lies inside Towns area', position = {x = 4, y = 2, z = -7}}})
    assert(at:find('towns_conflict: road write lies inside Towns area at (4.0, 2.0, -7.0).', 1, true), at)
    assert(commands.outward_summary(nil) == 'No outward road is active or recorded for this settlement.')
end)

test('a realistic 64-bit world seed from the command path starts a run and persists the text', function()
    local h = harness()
    h.seed = '-8335498217344751253'
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok, msg)
    assert(h.service:status().state == 'planning' and h.service:status().settlement_id == SID)
    assert(h.storage.data['outward/v1/settlement/'..SID]:find('-8335498217344751253', 1, true), 'seed persisted as text')
end)

test('route geometry is bounded, starts and ends on the road, and shows the terminal heading', function()
    local line = {}
    for i = 1, 150 do line[i] = {x = i, y = 1, z = 0} end
    local text = commands.outward_summary({op_id = 'op#1', state = 'built', writes = 'all', settlement_id = SID,
        exit_id = EAST, requester = 'alice', candidates = {{x = 200, z = 0}},
        road = {requested_target = {x = 200, z = 0}, resolved_target = {x = 200, z = 0}, terminal = {x = 150, y = 1, z = 0},
            landing = {x = 7, y = 1, z = 0}, outward = {x = 1, z = 0}, terminal_heading = 0, centerline = line,
            metrics = {length = 149}, write_count = 3}})
    local segment = text:match('waypoints (.-); terminal')
    assert(segment, text)
    local points = {}
    for x in segment:gmatch('%((%-?%d+%.%d), ') do points[#points + 1] = tonumber(x) end
    assert(#points >= 2 and #points <= 8, #points)
    assert(points[1] == 1.0 and points[#points] == 150.0, 'start and end are included')
    assert(text:find('150 centreline nodes', 1, true), text)
    assert(text:find('landing (7.0, 1.0, 0.0), outward (1, 0)', 1, true), text)
    assert(text:find('terminal (150.0, 1.0, 0.0), heading 0 toward (1, 0).', 1, true), text)
    -- A short route is sampled every node-stride and never padded.
    local short = commands.outward_summary({op_id = 'op#2', state = 'built', road = {landing = {x = 0, y = 0, z = 0},
        outward = {x = 0, z = 1}, terminal = {x = 0, y = 0, z = 3}, terminal_heading = 2,
        centerline = {{x = 0, y = 0, z = 0}, {x = 0, y = 0, z = 1}, {x = 0, y = 0, z = 3}}}})
    assert(short:find('3 centreline nodes, waypoints (0.0, 0.0, 0.0), (0.0, 0.0, 3.0);', 1, true), short)
    -- Operations with no road show no geometry.
    assert(not commands.outward_summary({op_id = 'op#3', state = 'planning'}):find('Route geometry', 1, true))
end)

test('/roads_preview shows the outward centreline when no manual plan exists', function()
    local particles = {}
    local h = harness()
    h.pos = {x = 29, y = 0, z = 0} -- Keep the fixture route within planner edge limits.
    local renderer = assert(preview.new({add_particle = function(def) particles[#particles + 1] = def end},
        function() return h.time end))
    local cmds = h.commands_with(nil, nil, renderer)
    local ok, msg = cmds.roads_outward.func('alice', 'gate '..EAST)
    assert(ok, msg)
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0})
    ok, msg = cmds.roads_preview.func('alice')
    assert(ok and msg:find('temporary route markers', 1, true), msg)
    assert(#particles >= 4)
    local saw_preserved, saw_transition = false, false
    for _, particle in ipairs(particles) do
        if particle.texture:find('55e6ff', 1, true) then saw_preserved = true end
        if particle.texture:find('ff9f43', 1, true) then saw_transition = true end
    end
    assert(saw_preserved and saw_transition, 'real renderer should emit both connector segments')
    -- Someone else has nothing to preview.
    h.players.bob = h.players.alice
    ok, msg = cmds.roads_preview.func('bob')
    assert(not ok and msg ~= nil and #particles >= 4, msg)
end)

test('a direction turns from a differently facing exit when its own gate is taken', function()
    local h = harness()
    local op = h.store:new_op(SID, NORTH, {settlement_id = SID, requester = 'bob', source = {},
        policy = {assigned = {x = 1, z = 0}, relation = 'aligned'}, candidates = {}, attempts = {}, aggregate = {}})
    op.state = 'built'; op.writes = 'some'
    assert(h.store:save(SID, op))
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('N: planned from exit '..EAST..' (turn)', 1, true), msg)
    assert(msg:find('E: served by exit '..NORTH, 1, true), msg)
    h.run_until(function() return h.build ~= nil end)
    local doc = h.store:doc(SID)
    local started = doc.operations[#doc.operations]
    assert(started.exit_id == EAST and started.policy.assigned.x == 0 and started.policy.assigned.z == 1
        and started.policy.relation == 'turn', started.exit_id)
end)

test('two attempts per direction is the cap; the direction is then attempts_exhausted', function()
    local h = harness()
    local second = towns_fixture.exit({x = 0, z = 1}, 'flat', 2)
    for _, c in ipairs(second.columns) do c.x = c.x - 30; c.z = c.z + 10 end
    second.id = '+z:'..second.columns[1].x..':'..second.columns[1].z
    table.insert(h.settlement.exits, second)
    local tried = {}
    local start = h.service.start
    function h.service:start(request)
        if request.exit_id:sub(1, 3) == '+z:' then
            tried[#tried + 1] = request.exit_id
            return nil, {code = 'bounded_no_route', reason = 'forced'}
        end
        return start(self, request)
    end
    local ok, msg = h.run_cmd('roads_outward')
    assert(ok and #tried == 2 and tried[1] ~= tried[2], msg)
    assert(msg:find('N: unavailable (attempts_exhausted)', 1, true) and msg:find('direction E', 1, true), msg)
    h.run_until(function() return h.build ~= nil end)
    local ok2, status = h.run_cmd('roads_status')
    assert(ok2 and #tried == 2 and status:find('N: unavailable (attempts_exhausted)', 1, true), status)
end)

test('cancel during the second direction keeps the first and records the direction', function()
    local h = harness({hold_survey = true})
    assert(h.run_cmd('roads_outward'))
    h.run_until(function() return h.service:status() and h.service:status().stage == 'surveying' end)
    h.survey.state = 'succeeded'
    h.run_until(function() return h.build ~= nil end)
    h.build.done(nil, {writes = 2, pause_seconds = 0.01}); h.build = nil
    h.run_until(function() return h.service:status() and h.service:status().exit_id == EAST and h.service:status().stage == 'surveying' end)
    local ok, msg = h.run_cmd('roads_cancel', 'alice')
    assert(ok and msg:find('Outward road cancelled', 1, true) and msg:find('Gate '..EAST..': cancelled', 1, true), msg)
    assert(msg:find('(direction E)', 1, true) and msg:find('N: served by exit '..NORTH, 1, true), msg)
    assert(h.service:status() == nil and h.controller.active == nil and h.service:eligibility(SID, EAST) == 'open', msg)
    h.run()
    assert(#h.builds == 1 and h.service:eligibility(SID, NORTH) ~= 'open')
end)

test('a planning error during the run ends it with the reason and writes nothing', function()
    local h = harness()
    local served = h.service.served
    local calls = 0
    function h.service:served(sid)
        calls = calls + 1
        if calls > 1 then return nil, {code = 'store_unreadable', reason = 'forced'} end
        return served(self, sid)
    end
    local ok, msg = h.run_cmd('roads_outward')
    assert(not ok and msg:find('Planning stopped: store_unreadable: forced.', 1, true), msg)
    assert(#h.builds == 0 and h.service:status() == nil, msg)
end)

test('a town with only minor exits is planned by all and list alike; gate still refuses them', function()
    local h = harness()
    h.settlement.exits[1].source = 'wall_postern'
    h.settlement.exits[2].source = 'wall_opening'
    local ok, msg = h.run_cmd('roads_outward', nil, 'list')
    assert(ok and msg:find('N: planned from exit '..NORTH..' (aligned).', 1, true)
        and msg:find('E: planned from exit '..EAST..' (aligned).', 1, true), msg)
    ok, msg = h.run_cmd('roads_outward')
    assert(ok and msg:find('exit '..NORTH, 1, true) and msg:find('direction N', 1, true), msg)
    local g = harness()
    g.settlement.exits[1].source = 'wall_postern'
    g.settlement.exits[2].source = 'wall_opening'
    ok, msg = g.run_cmd('roads_outward', nil, 'gate '..NORTH)
    assert(not ok and msg:find('minor', 1, true), msg)
end)

print('ok - ' .. count .. ' outward command tests')
