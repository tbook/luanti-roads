-- SPDX-License-Identifier: GPL-3.0-or-later
-- Shorter and wider directional land targets (#166): the order long targets,
-- bridge, short targets, terminal dock, stop; sideways offsets only where the
-- survey covers them; the budget share of the short phase; and the Towns hold.
-- The real growth, planner, composer and builder run over the simulated world of
-- tests/growth_fixture.lua.
local commands = dofile('src/commands.lua')
local policy = dofile('src/growth_policy.lua')
local adapter = dofile('src/towns_adapter.lua')
local surface = dofile('src/surface.lua')
local fixture = dofile('tests/growth_fixture.lua')
local harness = fixture.harness
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth short targets '..name..': '..tostring(err)) end
    count = count + 1
end
local WATER = {status = 'water', reason = 'obstruction above ground'}
local function fail_job(expansions)
    return {step = function(_, limits) return {status = 'failed', error = {code = 'bounded_no_route', reason = 'scripted'},
        metrics = {expansions = expansions or 5}} end, cancel = function() end}
end

test('the policy lists short targets and lattice aligned offsets, nearest first', function()
    local short = policy.short({x = 10, y = 0, z = 20}, {x = 0, z = -1})
    assert(#short == 2 and short[1].length == 48 and short[1].target.z == -28 and short[1].target.x == 10)
    assert(short[2].length == 32 and short[2].target.z == -12)
    local long = policy.fallback({x = 10, y = 0, z = 20}, {x = 0, z = -1})
    assert(#long == 2 and long[1].length == 96 and long[2].length == 64, 'the long list is unchanged')
    local near = {0, 8, -8, 16, -16, 24, -24}
    local o96 = policy.offsets(96)
    assert(#o96 == #near)
    for i, v in ipairs(near) do assert(o96[i] == v) end
    for _, length in ipairs({64, 48, 32}) do
        local o = policy.offsets(length)
        assert(#o == 13)
        for i, v in ipairs(near) do assert(o[i] == v) end
        local last = 0
        for i = 8, 13 do
            assert(o[i] % 8 == 0 and math.abs(o[i]) >= last and math.abs(o[i]) <= 48)
            last = math.abs(o[i])
        end
    end
end)

-- Seeded road ends at (48, 0, 0). `assigned` gives its preferred direction.
local function planned_goals(pref)
    local h = harness()
    local status = h.seeded_road({policy = {version = 1, seed = 1, assigned = pref}})
    local id = assert(h.growth:adopt(status.op_id, 'admin'))
    local goals = {}
    h.on_planner = function(_, request) goals[#goals + 1] = request.goal end
    h.planner_wrap = function() return fail_job() end
    assert(h.run_cycle(id))
    return h, id, goals
end

test('every direction tries 96, 64, 48 and 32 nodes ahead, in that order, each at least 32 forward', function()
    for _, pref in ipairs({{x = 1, z = 0}, {x = -1, z = 0}, {x = 0, z = 1}, {x = 0, z = -1}}) do
        local h, id, goals = planned_goals(pref)
        local e = h.road(id).endpoint
        -- (Westward, the road's own footprint blocks the 32 node target, so its sideways goals follow.)
        local seen, last = {}, 96
        for _, g in ipairs(goals) do
            local forward = (g.x - e.x) * pref.x + (g.z - e.z) * pref.z
            assert(forward >= 32 and forward <= last, 'goal order for direction '..pref.x..','..pref.z)
            last = forward
            if (g.x - e.x) * pref.z + (g.z - e.z) * pref.x == 0 then seen[#seen + 1] = forward end
        end
        assert(seen[1] == 96 and seen[2] == 64 and seen[3] == 48, 'nominal goals in order')
        local targets = h.road(id).attempts[1].targets
        local kinds = {}
        for i, t in ipairs(targets) do kinds[i] = t.kind..':'..t.length end
        assert(table.concat(kinds, ' ') == 'fallback:96 fallback:64 short:48 short:32', table.concat(kinds, ' '))
        assert(h.road(id).state == 'stopped' and h.builds == 0 and h.writes > 0 and h.surveys == 2)
    end
end)

test('a working long target behaves as before: no bridge, short target or extra survey', function()
    local h = harness()
    local id = h.adopted()
    local bridge_calls = 0
    h.on_planner = function(_, request) assert(request.goal.x == 144) end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open' and road.endpoint.x == 144 and h.builds == 1 and h.surveys == 1)
    assert(#road.attempts[1].targets == 1 and road.attempts[1].targets[1].length == 96)
    assert(road.attempts[1].short.ran == false and road.attempts[1].short.used_expansions == nil)
end)

test('sideways offsets beyond 24 are tried only where the survey covers them, never for the 96 node target', function()
    local h = harness({aligned_bounds = true})
    local id = h.adopted()
    local by_x = {}
    h.column_override = function(x, z) if z == 0 and (x == 144 or x == 112 or x == 96 or x == 80) then return WATER end end
    h.on_planner = function(_, request)
        local list = by_x[request.goal.x] or {}
        by_x[request.goal.x] = list
        list[#list + 1] = request.goal.z
    end
    h.planner_wrap = function() return fail_job() end
    assert(h.run_cycle(id))
    local function join(list) return table.concat(list, ',') end
    assert(join(by_x[144]) == '8,-8,16,-16,24,-24', join(by_x[144]))
    -- Survey rows run from -32 to 47; a goal needs 4 surveyed nodes around it.
    assert(join(by_x[112]) == '8,-8,16,-16,24,-24,32,40', join(by_x[112]))
    assert(join(by_x[96]) == '8,-8,16,-16,24,-24,32,40' and join(by_x[80]) == join(by_x[96]))
    assert(h.surveys == 2, 'the short phase reuses the first fallback survey')
end)

test('a short target is used before a terminal dock and after a bridge attempt', function()
    local order = {}
    local bridge = {new = function() order[#order + 1] = 'bridge_discovery'
        return {step = function() return {status = 'succeeded', metrics = {sites = 3, observations = 3}, candidates = {}} end,
            cancel = function() end} end}
    local dock = {new_cycle = function() return {} end, new = function() order[#order + 1] = 'dock_discovery'
        return {step = function() return {status = 'succeeded', metrics = {sites = 0, observations = 0}, candidates = {}} end,
            cancel = function() end} end}
    local h = harness({bridge_candidates = bridge, dock_candidates = dock})
    local id = h.adopted()
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    h.on_planner = function(_, request) order[#order + 1] = 'plan:'..request.goal.x end
    h.start_build = (function(base) return function(...) order[#order + 1] = 'build'; return base(...) end end)(h.start_build)
    h.restart()
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open' and road.endpoint.x == 96 and h.builds == 1, tostring(road.stop and road.stop.reason))
    assert(table.concat(order, ',') == 'bridge_discovery,plan:96,build', table.concat(order, ','))
    local a = road.attempts[1]
    assert(a.result == 'directional' and a.bridge.ran and a.dock.ran == false and a.short.ran)
    assert(#a.targets == 3 and a.targets[3].kind == 'short' and a.targets[3].length == 48 and a.targets[3].outcome == 'composed')
end)

test('a dry target that cannot be routed does not use the whole short share', function()
    local h = harness()
    local id = h.adopted()
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    local allowances = {}
    h.planner_wrap = function(job, config, request)
        allowances[#allowances + 1] = config.max_expansions
        if request.goal.x == 96 then
            return {step = function() return {status = 'failed', error = {code = 'expansion_budget', reason = 'spent'},
                metrics = {expansions = config.max_expansions}} end, cancel = function() end}
        end
        return job
    end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open' and road.endpoint.x == 80 and h.builds == 1, tostring(road.stop and road.stop.reason))
    assert(allowances[1] == 6000 and allowances[2] == 6000, table.concat(allowances, ','))
    local a = road.attempts[1]
    assert(a.targets[3].length == 48 and a.targets[3].outcome == 'expansion_budget' and a.targets[4].length == 32
        and a.targets[4].outcome == 'composed')
    assert(a.short.used_expansions >= 6000 and a.short.used_expansions <= 12000 and a.expansions <= 150000)
end)

test('the dock is still used when no land target works', function()
    local real = dofile('src/dock_candidates.lua')
    local h = harness({dock_candidates = real})
    local id = h.adopted()
    for x = 61, 180 do for z = -40, 40 do h.set(x, 0, z, {name = 'mcl_core:water_source', param2 = 0}) end end
    h.column_override = function(x) if x >= 61 then return {status = 'water', reason = 'water'} end end
    assert(h.run_cycle(id))
    local s = assert(h.growth:status(id))
    assert(s.state == 'terminal' and s.result == 'port' and h.builds == 1, tostring(s.stop and s.stop.reason))
    local kinds = {}
    for _, t in ipairs(s.attempts[#s.attempts].targets) do kinds[#kinds + 1] = t.kind..':'..tostring(t.length) end
    assert(table.concat(kinds, ' '):find('^fallback:96 fallback:64 short:48 short:32 dock'), table.concat(kinds, ' '))
end)

test('when nothing works nothing is written and every distance tried is listed', function()
    local discovery = {new_cycle = function() return {} end, new = function()
        return {step = function(self) self.status = 'succeeded'; return self end, metrics = {sites = 4, observations = 4},
            candidates = {}, cancel = function() end} end}
    local h = harness({dock_candidates = discovery})
    local id = h.adopted(); h.writes = 0
    h.column_override = function(x) if x >= 61 then return WATER end end
    assert(h.run_cycle(id))
    local s = assert(h.growth:status(id))
    assert(s.state == 'stopped' and s.stop.code == 'invalid_endpoint' and s.stop.reason:find('water') and h.writes == 0 and h.builds == 0)
    local lengths = {}
    for i, e in ipairs(s.stop.attempted) do lengths[i] = e.length end
    assert(table.concat(lengths, ',') == '96,64,48,32')
    local registered = {}
    assert(commands.register({register_chatcommand = function(name, def) registered[name] = def end,
        get_player_by_name = function() return nil end}, h.jobs, surface, nil, nil, {service = h.growth}))
    local _, text = registered.roads_grow.func('admin', 'status '..id)
    for _, n in ipairs({96, 64, 48, 32}) do assert(text:find(n..' node fallback invalid_endpoint', 1, true), text) end
    assert(text:find('Short land targets:', 1, true) and text:find('Dock fallback: ran', 1, true), text)
end)

test('a possible town site is waited out: no short target, bridge or dock', function()
    local towns = {}
    function towns:writer() return nil end
    function towns:overlay(rect)
        return {{x1 = rect.x1, z1 = rect.z1, x2 = rect.x2, z2 = rect.z2}}, {'cand-9'}
    end
    function towns:new_guard() return function() return 'ok' end end
    local discoveries = 0
    local discovery = {new_cycle = function() return {} end, new = function()
        discoveries = discoveries + 1
        return {step = function(self) self.status = 'succeeded'; return self end, metrics = {sites = 0, observations = 0},
            candidates = {}, cancel = function() end} end}
    local h = harness({growth_towns = towns, wrap_terrain = adapter.wrap_terrain, dock_candidates = discovery,
        bridge_candidates = discovery})
    local id = h.adopted(); h.writes, discoveries = 0, 0
    assert(h.run_cycle(id)); h.run()
    local s = h.growth:status(id)
    assert(s.state == 'open' and s.waiting and s.waiting.kind == 'towns' and s.waiting.ids[1] == 'cand-9')
    assert(discoveries == 0 and h.writes == 0 and h.builds == 0)
    local a = s.attempts[#s.attempts]
    assert(a.outcome == 'waiting_towns' and a.short.ran == false and a.dock.ran == false)
    for _, t in ipairs(a.targets) do assert(t.kind == 'fallback', 'no short target was tried: '..tostring(t.kind)) end
end)

print('ok - '..count..' short and wide land target tests')
