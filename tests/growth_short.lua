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
    assert(allowances[1] == 3000, 'the nominal goal keeps half of the 6,000 share: '..allowances[1])
    local a = road.attempts[1]
    assert(a.targets[3].length == 48 and a.targets[3].outcome == 'expansion_budget' and a.targets[4].length == 32
        and a.targets[4].outcome == 'composed')
    assert(a.short.used_expansions <= 12000 and a.expansions + 12000 <= 150000)
end)

test('a dry unreachable nominal short goal still lets a sideways goal build the road', function()
    local h = harness()
    local id = h.adopted()
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    local goals, allowances = {}, {}
    h.planner_wrap = function(job, config, request)
        goals[#goals + 1] = request.goal.x..':'..request.goal.z
        allowances[#allowances + 1] = config.max_expansions
        if request.goal.x == 96 and request.goal.z == 0 then
            return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'walled'},
                metrics = {expansions = config.max_expansions}} end, cancel = function() end}
        end
        return job
    end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open' and road.endpoint.x == 96 and road.endpoint.z == 8 and h.builds == 1,
        tostring(road.stop and road.stop.reason))
    assert(goals[1] == '96:0' and goals[2] == '96:8', table.concat(goals, ' '))
    assert(allowances[1] == 3000 and allowances[2] == 500, table.concat(allowances, ' '))
    local a = road.attempts[1]
    assert(a.short.used_expansions <= 12000 and a.expansions + 12000 <= 150000, 'the dock share is intact')
end)

test('the 64 node near alternates keep the shares they had before wide offsets', function()
    local h = harness({aligned_bounds = true})
    local id = h.adopted()
    h.column_override = function(x, z)
        if x == 144 or (x == 112 and z == 0) then return WATER end
    end
    local shares = {}
    h.planner_wrap = function(job, config, request)
        if request.goal.x == 112 then shares[#shares + 1] = {z = request.goal.z, allowance = config.max_expansions} end
        return fail_job(10)
    end
    assert(h.run_cycle(id))
    -- Before #166: remaining / goals left over the seven near goals, the land share being 30,000.
    local remaining = 30000
    local near = {8, -8, 16, -16, 24, -24}
    for i, z in ipairs(near) do
        assert(shares[i].z == z and shares[i].allowance == math.floor(remaining / (#near - i + 1)),
            'near goal '..z..': '..tostring(shares[i].allowance))
        remaining = remaining - 10
    end
    assert(shares[7].z == 32 and shares[7].allowance == math.floor(remaining / 2), 'wide goals use what is left over')
    assert(shares[8].z == 40 and shares[8].allowance == remaining - 10, 'the last wide goal takes the rest')
end)

test('a non-retryable failure in the short phase ends the cycle at once, without a dock', function()
    local dock_calls = 0
    local dock = {new_cycle = function() return {} end, new = function() dock_calls = dock_calls + 1
        return {step = function(self) self.status = 'succeeded'; return self end, metrics = {sites = 0, observations = 0},
            candidates = {}, cancel = function() end} end}
    local h = harness({dock_candidates = dock})
    local id = h.adopted(); h.writes = 0
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    h.planner_wrap = function()
        return {step = function() return {status = 'failed', error = {code = 'planner_exploded', reason = 'scripted'},
            metrics = {expansions = 3}} end, cancel = function() end}
    end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'stopped' and road.stop.code == 'planner_exploded' and h.writes == 0 and h.builds == 0)
    assert(dock_calls == 0 and h.jobs.active == nil)
end)

test('cancelling during a short search releases the slot with zero writes', function()
    local h = harness()
    local id = h.adopted(); h.writes = 0
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    local cancelled = false
    h.planner_wrap = function()
        return {step = function() return {status = 'running', metrics = {expansions = 1}} end,
            cancel = function() cancelled = true end}
    end
    assert(h.growth:extend(id, 'admin'))
    assert(h.run_until(function() return h.growth.active and h.growth.active.attempt
        and h.growth.active.attempt.kind == 'short' and h.growth.active.stage == 'searching' end))
    assert(h.growth:cancel(id, 'admin')); h.run()
    assert(cancelled and h.writes == 0 and h.builds == 0 and h.jobs.active == nil and h.growth.active == nil)
    assert(h.road(id).state == 'stopped')
end)

test('a seam edited before the short phase is refused without writes', function()
    local h
    local bridge = {new = function()
        return {step = function()
            local p = h.growth.active.patch.preserved[1]
            h.set(p.x, p.y, p.z, {name = 'air', param2 = 0})
            return {status = 'succeeded', metrics = {sites = 0, observations = 0}, candidates = {}}
        end, cancel = function() end}
    end}
    h = harness({bridge_candidates = bridge})
    local id = h.adopted(); h.writes = 0
    h.column_override = function(x) if x == 144 or x == 112 then return WATER end end
    local planned_short = false
    h.on_planner = function(_, request) if request.goal.x == 96 then planned_short = true end end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'stopped' and road.stop.code == 'seam_changed' and h.writes == 0 and h.builds == 0 and not planned_short)
end)

test('wide offsets respect the surveyed edge in all four directions', function()
    for _, pref in ipairs({{x = 1, z = 0}, {x = -1, z = 0}, {x = 0, z = 1}, {x = 0, z = -1}}) do
        local h = harness({aligned_bounds = true})
        local status = h.seeded_road({policy = {version = 1, seed = 1, assigned = pref}})
        local id = assert(h.growth:adopt(status.op_id, 'admin'))
        local e = h.road(id).endpoint
        local function side_forward(x, z)
            return (x - e.x) * pref.z + (z - e.z) * pref.x, (x - e.x) * pref.x + (z - e.z) * pref.z
        end
        h.column_override = function(x, z)
            local side, forward = side_forward(x, z)
            if side == 0 and forward >= 32 then return WATER end
        end
        local wide, checked = 0, 0
        h.on_planner = function(terrain, request)
            local g, b = request.goal, terrain.bounds
            local side, forward = side_forward(g.x, g.z)
            assert(forward >= 32)
            if math.abs(side) > 24 then
                wide = wide + 1
                assert(g.x - 4 >= b.min_x and g.x + 4 <= b.max_x and g.z - 4 >= b.min_z and g.z + 4 <= b.max_z,
                    'wide goal '..g.x..','..g.z..' too close to the surveyed edge')
            end
            checked = checked + 1
        end
        h.planner_wrap = function() return fail_job() end
        assert(h.run_cycle(id))
        assert(checked > 10 and wide > 0 and wide < checked, 'direction '..pref.x..','..pref.z..': '..wide..' of '..checked)
    end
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
