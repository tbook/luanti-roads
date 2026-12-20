-- SPDX-License-Identifier: GPL-3.0-or-later
-- Growth integration of the bridge fallback: ordering against ordinary attempts
-- and docks, the real discovery/planner/composer/builder over a simulated gap,
-- and the following cycle growing from the far bank.
local fixture = dofile('tests/growth_fixture.lua')
local WATER = {name = 'mcl_core:water_source', param2 = 0}

local function fail_job(code, expansions)
    return {step = function() return {status = 'failed', error = {code = code or 'bounded_no_route', reason = 'scripted'},
        metrics = {expansions = expansions or 7}} end, cancel = function() end}
end

-- Water gap in the rows [first, last] east of the endpoint. Deck height is the
-- endpoint height 0; the bank is stone, the gap is open air over water.
local function gap(h, endpoint, first, last)
    for x = endpoint.x + first, endpoint.x + last do
        for z = -6, 6 do
            h.set(x, 0, z, {name = 'air', param2 = 0})
            h.set(x, -1, z, WATER)
        end
    end
    h.column_override = function(x)
        if x >= endpoint.x + first and x <= endpoint.x + last then return {status = 'water', reason = 'water'} end
    end
end
-- Ordinary fallback attempts fail; bridge and dock searches run for real.
local function fail_ordinary(h)
    h.planner_wrap = function(job, _, request)
        if request.bridge or request.terminal_dock then return job end
        return fail_job()
    end
end

-- Order: long land attempts, the bridge, the short land attempts (#166), then the dock.
do
    local order = {}
    local stub_bridge = {new = function()
        order[#order + 1] = 'bridge_discovery'
        return {step = function() return {status = 'succeeded', metrics = {sites = 1, observations = 1}, candidates = {
            {version = 1, kind = 'routed', landing = {x = 8 + 8, y = 0, z = 0}, heading = 0, direction = {x = 1, z = 0},
                deck_y = 0, length = 4, span = 4, material = 'mcl_core:wood'}}} end, cancel = function() end}
    end}
    local stub_dock = {new_cycle = function() return {} end, new = function()
        order[#order + 1] = 'dock_discovery'
        return {step = function() return {status = 'succeeded', metrics = {sites = 1, observations = 1}, candidates = {
            {landing = {x = 60, y = 1, z = 0}}}} end, cancel = function() end}
    end}
    local h = fixture.harness({dock_candidates = stub_dock, bridge_candidates = stub_bridge})
    local id = h.adopted(); h.writes = 0
    local endpoint = h.road(id).endpoint
    stub_bridge.landing_x = endpoint.x + 8
    local bridge_expansions
    h.on_planner = function(_, request, config)
        if request.bridge then
            order[#order + 1] = 'bridge'; bridge_expansions = config.max_expansions
            request.bridge.landing = {x = endpoint.x + 8, y = 0, z = 0}
        elseif request.terminal_dock then order[#order + 1] = 'dock'
        else order[#order + 1] = 'ordinary' end
    end
    h.planner_wrap = function() return fail_job() end
    -- The stub's landing follows the real endpoint.
    local real_new = stub_bridge.new
    stub_bridge.new = function(...)
        local job = real_new(...)
        local step = job.step
        job.step = function(...)
            local r = step(...); r.candidates[1].landing = {x = endpoint.x + 8, y = 0, z = 0}; return r
        end
        return job
    end
    assert(h.run_cycle(id))
    local s = assert(h.growth:status(id))
    local first_bridge, last_ordinary, first_dock
    for i, what in ipairs(order) do
        if what == 'ordinary' then last_ordinary = i end
        if what == 'bridge_discovery' and not first_bridge then first_bridge = i end
        if what == 'dock_discovery' and not first_dock then first_dock = i end
    end
    assert(last_ordinary and first_bridge and first_dock, table.concat(order, ','))
    assert(first_bridge < first_dock, table.concat(order, ','))
    -- Each short target searches its nominal goal and six sideways goals (#166).
    assert(table.concat(order, ',') == 'ordinary,ordinary,bridge_discovery,bridge,'..string.rep('ordinary,', 14)..'dock_discovery,dock', table.concat(order, ','))
    assert(bridge_expansions and bridge_expansions <= 4000)
    assert(s.state == 'stopped' and h.writes == 0 and h.builds == 0)
    assert(s.bridge.ran and s.bridge.qualified == 1 and #s.bridge.routes == 1 and s.bridge.routes[1].code == 'bounded_no_route')
    assert(s.bridge.used_expansions == 7 and s.bridge.remaining_expansions == 8000 - 7)
    assert(s.budgets.bridge_expansions == 8000 and s.dock.ran)
end

-- No bridge discovery is wired: behavior is unchanged and the dock runs.
do
    local ran = false
    local stub_dock = {new_cycle = function() return {} end, new = function()
        ran = true
        return {step = function() return {status = 'succeeded', metrics = {sites = 0, observations = 0}, candidates = {}} end,
            cancel = function() end}
    end}
    local h = fixture.harness({dock_candidates = stub_dock})
    local id = h.adopted()
    h.planner_wrap = function() return fail_job() end
    assert(h.run_cycle(id)); local s = assert(h.growth:status(id))
    assert(ran and s.state == 'stopped' and not s.bridge.ran)
end

-- A direct bridge over a real gap, then a following cycle from the far bank.
local function run_crossing(first, last)
    local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'),
        bridge_candidates = dofile('src/bridge_candidates.lua')})
    local id = h.adopted(); h.writes = 0
    local endpoint = h.road(id).endpoint
    gap(h, endpoint, first, last)
    fail_ordinary(h)
    assert(h.run_cycle(id))
    return h, id, endpoint
end

for _, case in ipairs({{2, 7, 'direct'}, {10, 15, 'routed'}}) do
    local h, id, endpoint = run_crossing(case[1], case[2])
    local s = assert(h.growth:status(id))
    assert(s.state == 'open', tostring(s.stop and s.stop.code)..': '..tostring(s.stop and s.stop.reason))
    assert(s.result == 'directional' and h.builds == 1 and h.writes > 0)
    assert(s.bridge.ran and s.bridge.qualified >= 1 and s.bridge.routes[1].code == 'composed')
    assert(not s.dock.ran or s.dock.routes[1] == nil, 'a bridge success never reaches the dock')
    local record = assert(h.growth_store:load_record(s.last_segment_id))
    local b = record.bridge
    assert(b and b.kind == case[3] and b.material == 'mcl_core:wood' and b.length == 6 and b.deck_start_row == 2)
    assert(record.completion == nil and record.dock == nil, 'a bridge does not end the road')
    assert(#record.centerline == (case[3] == 'direct' and 1 or 3), 'the deck is never part of the centerline')
    local far_x = endpoint.x + case[2] + 2 -- row F is the first bank row; P = row F + 1
    assert(b.far.centerline[1].x == far_x and b.far.centerline[2].x == far_x + 4)
    assert(s.endpoint.x == b.far.centerline[2].x and s.local_heading == 0)
    -- Deck planks, flush at the landing height, and cleared headroom.
    for x = endpoint.x + case[1], endpoint.x + case[2] do
        for z = -1, 1 do
            assert(h.nodes[x..':0:'..z] and h.nodes[x..':0:'..z].name == 'mcl_core:wood', 'deck at '..x..','..z)
            assert(h.nodes[x..':-1:'..z].name == 'mcl_core:water_source', 'nothing is written below the deck')
        end
    end
    assert(#record.verification > 0 and #record.verification <= 192)
    -- The deck is footprint extra, so later cycles see it as an obstacle.
    local extra = {}
    for _, p in ipairs(record.footprint.extra) do extra[p.x..':'..p.z] = true end
    assert(extra[(endpoint.x + case[1])..':0'] and extra[(endpoint.x + case[2])..':1'])
    -- Inspect compares the deck as well as the next seam.
    local report = assert(h.growth:inspect(id, 'admin'))
    assert(report.world.status == 'matches_intended' and report.world.bridge and report.world.bridge.matches)
    h.set(endpoint.x + case[1] + 1, 0, 0, {name = 'air', param2 = 0})
    assert(assert(h.growth:inspect(id, 'admin')).world.status == 'mismatch')
    h.set(endpoint.x + case[1] + 1, 0, 0, {name = 'mcl_core:wood', param2 = 0})

    -- The following cycle grows normally from the far bank, still across the gap.
    h.planner_wrap = nil; h.column_override = nil
    local before = s.endpoint.x
    assert(h.run_cycle(id))
    local after = assert(h.growth:status(id))
    assert(after.state == 'open', tostring(after.stop and after.stop.code)..': '..tostring(after.stop and after.stop.reason))
    assert(after.endpoint.x > before and h.builds == 2 and not after.bridge.ran)
    h.restart(); assert(assert(h.growth:status(id)).state == 'open')
end

-- A ragged riverbank (issue #155): a 14-row river whose banks are not square to
-- the road. Ground juts into the deck lanes at the near and far banks, a
-- two-node plant stands under the deck at the far edge, and the near landing's
-- side lane sits two nodes below deck level. Discovery, the route, composition,
-- the independent builder and the post-build verification all accept it.
do
    local GRASS = {name = 'mcl_core:dirt_with_grass', param2 = 0}
    local function ragged(options)
        local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'),
            bridge_candidates = dofile('src/bridge_candidates.lua')})
        local id = h.adopted(); h.writes = 0
        local endpoint = h.road(id).endpoint
        local first, last = 14, 27
        gap(h, endpoint, first, last)
        for _, row in ipairs({14, 15}) do h.set(endpoint.x + row, 0, -1, GRASS) end   -- near bank, lane -1
        for _, row in ipairs({26, 27}) do h.set(endpoint.x + row, 0, 1, GRASS) end    -- far bank, lane +1
        h.set(endpoint.x + 27, -1, 0, {name = 'mcl_flowers:double_grass', param2 = 0})
        h.set(endpoint.x + 27, 0, 0, {name = 'mcl_flowers:double_grass_top', param2 = 0})
        if options.drop then   -- landing cap row, side lane: ground two nodes below deck level
            h.set(endpoint.x + 13, 0, 1, {name = 'air', param2 = 0})
            h.set(endpoint.x + 13, -1, 1, {name = 'air', param2 = 0})
            h.set(endpoint.x + 13, -2, 1, GRASS)
        end
        if options.isolated then h.set(endpoint.x + 20, 0, 1, GRASS) end
        fail_ordinary(h)
        assert(h.run_cycle(id))
        return h, id, endpoint
    end
    for _, drop in ipairs({false, true}) do
        local h, id, endpoint = ragged({drop = drop})
        local s = assert(h.growth:status(id))
        assert(s.state == 'open', 'drop=' .. tostring(drop) .. ': ' .. tostring(s.stop and s.stop.code) .. ': ' .. tostring(s.stop and s.stop.reason))
        assert(s.bridge.ran and s.bridge.qualified >= 1 and s.bridge.routes[1].code == 'composed' and h.builds == 1)
        local record = assert(h.growth_store:load_record(s.last_segment_id))
        local b = record.bridge
        assert(b.kind == 'routed' and b.length == 14 and b.landing.x == endpoint.x + 12 and b.landing.z == 0)
        for row = 14, 27 do for z = -1, 1 do
            assert(h.nodes[(endpoint.x + row)..':0:'..z].name == 'mcl_core:wood', 'deck at row '..row..' lane '..z)
        end end
        -- The plank replaced the plant's top half, so its bottom half is cleared.
        assert(h.nodes[(endpoint.x + 27)..':-1:0'].name == 'air', 'no orphan plant half')
        assert(h.nodes[(endpoint.x + 20)..':-1:0'].name == 'mcl_core:water_source', 'nothing else is written below the deck')
        local report = assert(h.growth:inspect(id, 'admin'))
        assert(report.world.status == 'matches_intended' and report.world.bridge and report.world.bridge.matches)
        -- Water flowing into the cleared node is not damage to the bridge; a lost plank is.
        h.set(endpoint.x + 27, -1, 0, {name = 'mcl_core:water_flowing', param2 = 7})
        assert(assert(h.growth:inspect(id, 'admin')).world.status == 'matches_intended')
        h.set(endpoint.x + 27, 0, 0, {name = 'air', param2 = 0})
        assert(assert(h.growth:inspect(id, 'admin')).world.status == 'mismatch')
    end
    -- Ground that stops mid-span is not a deck column: the lateral-0 site is refused
    -- and the bridge, if any, lands elsewhere.
    local h, id, endpoint = ragged({isolated = true})
    local s = assert(h.growth:status(id))
    if s.state == 'open' then
        local b = assert(h.growth_store:load_record(s.last_segment_id)).bridge
        assert(b.landing.z ~= 0, 'isolated mid-span ground')
    end
end

-- A gap that is too wide for a bridge falls through to the dock.
do
    local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'),
        bridge_candidates = dofile('src/bridge_candidates.lua')})
    local id = h.adopted(); h.writes = 0
    local endpoint = h.road(id).endpoint
    for x = endpoint.x + 2, endpoint.x + 100 do for z = -40, 40 do h.set(x, 0, z, WATER) end end
    h.column_override = function(x) if x >= endpoint.x + 2 then return {status = 'water', reason = 'water'} end end
    local bridge_planners = 0
    h.on_planner = function(_, request) if request.bridge then bridge_planners = bridge_planners + 1 end end
    assert(h.run_cycle(id))
    local s = assert(h.growth:status(id))
    assert(s.state == 'terminal' and s.result == 'port', tostring(s.stop and s.stop.code))
    assert(s.bridge.ran and s.bridge.qualified == 0 and bridge_planners == 0 and s.bridge.remaining_expansions == 8000)
end

-- A candidate that cannot be committed fails only itself: the next candidate
-- or the dock follows, with no writes from the failed one.
do
    local real = dofile('src/bridge_candidates.lua')
    local function two(duplicate)
        return {new = function(...)
            local job = assert(real.new(...))
            local step = job.step
            job.step = function(...)
                local r = step(...)
                if r.status == 'succeeded' and duplicate then r.candidates[2] = r.candidates[1] end
                return r
            end
            return job
        end}
    end
    local function scenario(duplicate)
        local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'), bridge_candidates = two(duplicate)})
        local id = h.adopted(); h.writes = 0
        local endpoint = h.road(id).endpoint
        gap(h, endpoint, 2, 7); fail_ordinary(h)
        local composed = 0
        h.compose_override = function(plan)
            composed = composed + 1
            if composed == 1 then plan.bridge.far.centerline[2].x = nil end
            return plan
        end
        assert(h.run_cycle(id))
        return h, id, composed
    end
    local h, id, composed = scenario(true)
    local s = assert(h.growth:status(id))
    assert(s.state == 'open' and composed == 2 and h.builds == 1, tostring(s.stop and s.stop.code))
    assert(s.bridge.routes[1].code == 'composition_failed' and s.bridge.routes[2].code == 'composed' and not s.dock.ran)
    h, id, composed = scenario(false)
    s = assert(h.growth:status(id))
    assert(composed == 1 and h.builds == 0 and h.writes == 0 and s.state == 'stopped')
    assert(s.bridge.routes[1].code == 'composition_failed' and s.dock.ran)
end

-- A cancelled cycle cancels the running bridge job; a changed seam stops before any search.
do
    local cancelled = false
    local stub_bridge = {new = function()
        return {step = function(self) self.status = 'running'; self.metrics = {sites = 0, observations = 0}; return self end,
            cancel = function() cancelled = true end}
    end}
    local h = fixture.harness({bridge_candidates = stub_bridge})
    local id = h.adopted(); h.writes = 0
    h.planner_wrap = function() return fail_job() end
    assert(h.growth:extend(id, 'admin'))
    assert(h.run_until(function() return h.growth.active and h.growth.active.stage == 'bridge_discovery' end))
    assert(h.growth:cancel(id, 'admin')); h.run()
    assert(cancelled and h.writes == 0 and h.road(id).state == 'stopped')
end
print('ok - bridge fallback in growth cycles')
