-- SPDX-License-Identifier: GPL-3.0-or-later
-- Temporary conditions must not stop a growing road for good (#163): a Towns
-- candidate site that masks the survey area, and terrain that changes between
-- the survey and the build. The real growth, planner, composer, builder and seam
-- code run over the simulated world; Towns and the clock are scripted.
local fixture = dofile('tests/growth_fixture.lua')
local adapter = dofile('src/towns_adapter.lua')
local COBBLE = fixture.COBBLE
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth temporary '..name..': '..tostring(err)) end
    count = count + 1
end

-- Scripted Towns: `candidate` / `settlement` mask the whole survey area when set.
local function scripted_towns()
    local t = {guard = nil}
    function t:writer() return nil end
    function t:overlay(rect)
        local rects, holds = {}, {}
        local whole = {x1 = rect.x1, z1 = rect.z1, x2 = rect.x2, z2 = rect.z2}
        if self.candidate then rects[#rects + 1] = whole; holds[#holds + 1] = self.candidate end
        if self.settlement then rects[#rects + 1] = whole end
        self.overlays = (self.overlays or 0) + 1
        return rects, holds
    end
    function t:new_guard() return self.guard or function() return 'ok' end end
    return t
end
local discovery_calls = 0
local discovery = {new_cycle = function() return {} end}
function discovery.new()
    discovery_calls = discovery_calls + 1
    local job = {metrics = {sites = 0, observations = 0}, candidates = {}}
    function job:step() self.status = 'succeeded'; return self end
    function job:cancel() end
    return job
end
local function setup(options)
    options = options or {}
    local towns = scripted_towns()
    local h = fixture.harness({growth_towns = towns, wrap_terrain = adapter.wrap_terrain, dock_candidates = discovery})
    local road_id = h.adopted()
    h.writes, discovery_calls = 0, 0
    return h, road_id, towns
end
local function logged(h, text)
    local n = 0
    for _, line in ipairs(h.logs) do if line:find(text, 1, true) then n = n + 1 end end
    return n
end
local function assert_untouched(h, road_id)
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 1 and road.pending == nil and road.stop == nil
        and road.activation == 'needs_departure' and #road.segments == 1, 'the road is open and unchanged')
    assert(h.writes == 0 and h.builds == 0, 'nothing was written')
    assert(h.growth_store:claim('endpoint:'..road_id..':1') == nil)
end

------------------------------------------------------------------ candidate sites
test('a candidate that masked the survey leaves the road open, names it and does not build a dock', function()
    local h, road_id, towns = setup()
    towns.candidate = 'cand-7'
    assert(h.run_cycle(road_id))
    assert_untouched(h, road_id)
    assert(discovery_calls == 0, 'a candidate must not lead to bridge or dock discovery')
    local status = h.growth:status(road_id)
    assert(status.state == 'open' and status.waiting.kind == 'towns' and status.waiting.ids[1] == 'cand-7'
        and status.waiting.retry_in == 30, 'status reports the wait')
    h.run()
    assert(math.abs(h.growth:wait_until(road_id, 1) - h.time - 30) < 1e-6)
    assert(logged(h, 'cand-7') == 1 and logged(h, 'waiting') == 1, 'one log line naming the candidate')
    assert(status.attempts[#status.attempts].outcome == 'waiting_towns')
    -- Nothing was persisted as a stop and a restart keeps the road open.
    h.restart()
    assert(h.road(road_id).state == 'open' and h.growth:wait_until(road_id, 1) == nil)
end)

test('a settlement alone still stops the road, and so does an incomplete record', function()
    local h, road_id, towns = setup()
    towns.settlement = true
    assert(h.run_cycle(road_id)); h.run()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop and discovery_calls == 1, 'a settlement keeps the old behaviour')
    assert(h.growth:wait_until(road_id, 1) == nil)
end)

test('a settlement with a candidate waits while the candidate lives and stops once it is gone', function()
    local h, road_id, towns = setup()
    towns.candidate, towns.settlement = 'cand-1', true
    assert(h.run_cycle(road_id)); h.run()
    assert_untouched(h, road_id)
    towns.candidate = nil
    assert(h.run_cycle(road_id)); h.run()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop and h.growth:status(road_id).waiting == nil)
end)

test('a candidate that appears during the survey is recorded when the area is masked', function()
    local h, road_id, towns = setup()
    h.on_survey = function() towns.candidate = 'late' end
    assert(h.run_cycle(road_id)); h.run()
    assert_untouched(h, road_id)
    assert(h.growth:status(road_id).waiting.ids[1] == 'late')
end)

test('a candidate released before the retry lets the road grow and clears the wait', function()
    local h, road_id, towns = setup()
    towns.candidate = 'gone-soon'
    assert(h.run_cycle(road_id)); h.run()
    assert_untouched(h, road_id)
    towns.candidate = nil
    assert(h.run_cycle(road_id)); h.run()
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 2 and h.builds == 1 and h.nodes['144:0:0'].name == COBBLE)
    assert(h.growth:wait_until(road_id, 2) == nil and h.growth:status(road_id).waiting == nil)
end)

test('a persistent candidate backs retries off, bounded, without repeating the log line', function()
    local h, road_id, towns = setup()
    towns.candidate = 'stuck'
    local waits = {}
    for _ = 1, 7 do
        assert(h.run_cycle(road_id))
        assert_untouched(h, road_id)
        waits[#waits + 1] = math.floor(h.growth:wait_until(road_id, 1) - h.time + 0.5)
    end
    assert(table.concat(waits, ',') == '30,60,120,240,300,300,300', table.concat(waits, ','))
    assert(logged(h, 'stuck') == 1, 'the same wait is logged once')
    assert(#h.growth:status(road_id).attempts <= 4, 'repeated waits replace one another in the history')
    -- The slot is free between cycles.
    assert(h.jobs.active == nil)
end)

test('a candidate that holds the build guard until it times out is temporary too', function()
    local h, road_id, towns = setup()
    towns.guard = function() return 'fail', {code = 'towns_busy', reason = 'busy', hold = {'cand-9'}} end
    assert(h.run_cycle(road_id)); h.run()
    local road = h.road(road_id)
    assert(road.state == 'open' and road.revision == 1 and road.pending == nil and h.writes == 0)
    assert(h.growth:status(road_id).waiting.ids[1] == 'cand-9')
    -- Without a candidate the same timeout is an ordinary stop.
    h, road_id, towns = setup()
    towns.guard = function() return 'fail', {code = 'towns_busy', reason = 'busy'} end
    assert(h.run_cycle(road_id)); h.run()
    assert(h.road(road_id).state == 'stopped' and h.road(road_id).stop.code == 'towns_busy')
end)

------------------------------------------------------------------ terrain that changed
-- Put a plant where the plan expected air, once the plan exists: at the new end
-- (so the seam derivation sees it) or at the start (only the builder preflight
-- checks it). `when` is 'snapshot' (before the pre-build snapshot) or 'build'.
local function plant_after_compose(h, when)
    local planted = 0
    h.compose_override = function(plan)
        local chosen
        for _, p in ipairs(planted == 0 and plan.expectations or {}) do
            if p.kind == 'air' and not h.nodes[p.x..':'..p.y..':'..p.z] then
                if when == 'build' then chosen = chosen or p
                elseif not chosen or p.x > chosen.x then chosen = p end
            end
        end
        if chosen then
            local function plant() h.set(chosen.x, chosen.y, chosen.z, {name = 'mcl_flowers:tulip_orange', param2 = 0}) end
            if when == 'snapshot' then plant() else h.after(3, plant) end
            planted = planted + 1
        end
        return plan
    end
    return function() return planted end
end

test('a flower that appears between the survey and the snapshot is re-surveyed, not a stop', function()
    local h, road_id = setup()
    local planted = plant_after_compose(h, 'snapshot')
    assert(h.growth:extend(road_id, 'admin')); h.run()
    local road = h.road(road_id)
    assert(planted() == 1 and road.state == 'open' and road.revision == 2 and h.builds == 1, 'the road grew after a fresh plan')
    assert(h.surveys == 2, 'the second cycle surveyed again: '..h.surveys)
    assert(h.growth:wait_until(road_id, 2) == nil)
end)

test('a flower that appears between the snapshot and the build is re-surveyed too', function()
    local h, road_id = setup()
    local planted = plant_after_compose(h, 'build')
    assert(h.growth:extend(road_id, 'admin')); h.run()
    local road = h.road(road_id)
    assert(planted() == 1 and road.state == 'open' and road.revision == 2 and h.surveys == 2 and h.builds == 2,
        'the first build preflight refused and the second cycle built')
    assert(h.writes > 0 and h.road(road_id).stop == nil)
end)

test('a flower that vanishes after the survey is re-surveyed', function()
    local h, road_id = setup()
    -- A plant stands in the route when it is surveyed and is gone by the snapshot.
    for z = -3, 3 do h.set(110, 1, z, {name = 'mcl_flowers:tulip_orange', param2 = 0}) end
    local removed = 0
    h.compose_override = function(plan)
        if removed == 0 then
            for z = -3, 3 do
                if h.nodes['110:1:'..z] then removed = removed + 1 end
                h.nodes['110:1:'..z] = nil
            end
        end
        return plan
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    local road = h.road(road_id)
    assert(removed > 0 and road.state == 'open' and road.revision == 2 and h.builds == 1, 'grew: '..road.state..' '..tostring(road.stop and road.stop.code))
end)

test('terrain that keeps changing leaves the road open, quiet and unwritten after bounded replans', function()
    local h, road_id = setup()
    local n = 0
    h.compose_override = function(plan)
        -- Every cycle's plan is invalidated by a new plant.
        n = n + 1
        local chosen
        for _, p in ipairs(plan.expectations) do
            if p.kind == 'air' and not h.nodes[p.x..':'..p.y..':'..p.z] and (not chosen or p.x > chosen.x) then chosen = p end
        end
        h.set(chosen.x, chosen.y, chosen.z, {name = 'mcl_flowers:tulip_orange', param2 = 0})
        return plan
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert_untouched(h, road_id)
    assert(n == 3 and h.surveys == 3, 'one cycle and two replans: '..n..'/'..h.surveys)
    local status = h.growth:status(road_id)
    assert(status.state == 'open' and status.waiting.kind == 'terrain' and status.waiting.retry_in <= 30
        and status.waiting.retry_in > 20, 'reported state')
    -- A later attempt gets one cycle and waits longer again; no tight loop.
    assert(h.run_cycle(road_id))
    local left = h.growth:wait_until(road_id, 1) - h.time
    assert(n == 4 and math.floor(left + 0.5) == 60, 'a single cycle, then a longer wait: '..n..'/'..left)
end)

test('a changed saved road end is still refused and never replanned', function()
    for _, when in ipairs({'snapshot', 'build'}) do
        local h, road_id = setup()
        local record = assert(h.growth_store:load_record(h.road(road_id).last_segment_id))
        local p = record.next_seam.preserved[1]
        local function edit() h.set(p.x, p.y, p.z, {name = 'mcl_core:dirt', param2 = 0}) end
        h.compose_override = function(plan)
            if when == 'snapshot' then edit() else h.after(3, edit) end
            return plan
        end
        assert(h.growth:extend(road_id, 'admin')); h.run()
        local road = h.road(road_id)
        assert(road.state == 'stopped' and road.stop.code == 'seam_changed' and road.revision == 1, when)
        assert(h.surveys == 1 and h.writes == 0, 'no replan and nothing written: '..when)
    end
end)

test('a protected node and foreign metadata in the plan are still refused', function()
    local h, road_id = setup()
    local meta_at
    h.compose_override = function(plan)
        for _, p in ipairs(plan.expectations) do
            if p.kind == 'air' and not p.name then meta_at = p; break end
        end
        h.meta[meta_at.x..':'..meta_at.y..':'..meta_at.z] = true
        return plan
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    local road = h.road(road_id)
    assert(road.state == 'stopped' and h.surveys == 1 and h.writes == 0, road.state)
    h, road_id = setup()
    h.compose_override = function(plan)
        local original = h.access.is_protected
        h.access.is_protected = function(p) return p.x == plan.expectations[3].x and p.y == plan.expectations[3].y
            and p.z == plan.expectations[3].z end
        return plan
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert(h.road(road_id).state == 'stopped' and h.surveys == 1 and h.writes == 0)
end)

-- Replace the end of the saved seam, as a player edit would.
local function edit_seam(h, road_id)
    local record = assert(h.growth_store:load_record(h.road(road_id).last_segment_id))
    local p = record.next_seam.preserved[1]
    h.set(p.x, p.y, p.z, {name = 'mcl_core:dirt', param2 = 0})
end

test('a replan refused because the slot is busy keeps the road open and tries again later', function()
    local h, road_id = setup()
    local hold = h.jobs.hold
    local planted = plant_after_compose(h, 'snapshot')
    h.jobs.hold = function(self, holder)
        if planted() == 1 then h.jobs.hold = hold; return nil, {code = 'busy', reason = 'another road job owns the server slot'} end
        return hold(self, holder)
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert(h.road(road_id).state == 'open' and h.road(road_id).revision == 1 and h.surveys == 1)
    assert(h.growth:wait_until(road_id, 1), 'a busy refusal keeps a retry time')
    assert(logged(h, 'could not plan again') == 0, 'busy is not reported as a refusal')
end)

test('a replan refused for an edited seam is logged and ends the wait', function()
    local h, road_id = setup()
    local planted = plant_after_compose(h, 'snapshot')
    local compose = h.compose_override
    h.compose_override = function(plan)
        local result = compose(plan)
        h.after(0, function() edit_seam(h, road_id) end)
        return result
    end
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert(planted() == 1 and h.road(road_id).state == 'open' and h.surveys == 1)
    assert(logged(h, 'could not plan again after the terrain changed: seam_changed') == 1, table.concat(h.logs, '\n'))
    assert(h.growth:wait_until(road_id, 1) == nil and h.growth:status(road_id).waiting == nil)
end)

test('a nearby player does not keep retrying a waiting road whose seam was edited', function()
    local scheduler = dofile('src/growth_scheduler.lua')
    local h, road_id, towns = setup()
    local calls, refusals = 0, {}
    local s = assert(scheduler.new({enabled = true, now = function() return h.time end,
        connected = function() return {'alice'} end,
        sample = function() return {x = 60, y = 0, z = 0} end,
        roads = function()
            local list = {}
            for _, id in ipairs(h.growth_store:road_ids()) do
                local r = h.growth_store:road(id)
                list[#list + 1] = {road_id = id, revision = r.revision, endpoint = r.endpoint, state = r.state,
                    activation = r.activation, retry_at = h.growth:wait_until(id, r.revision)}
            end
            return list
        end,
        slot_busy = function() return h.jobs.active ~= nil end,
        extend = function(id, actor) calls = calls + 1; return h.growth:extend(id, actor) end,
        log = function(_, message) refusals[#refusals + 1] = message end}))
    towns.candidate = 'cand-6'
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert(h.growth:wait_until(road_id, 1))
    edit_seam(h, road_id)
    for _ = 1, 200 do s:tick(); h.time = h.time + 1; h.run() end
    assert(calls == 1, 'one refused offer, not one every 30 seconds: '..calls)
    assert(#refusals == 1 and refusals[1]:find('seam_changed', 1, true), 'reported once')
    assert(h.growth:wait_until(road_id, 1) == nil)
end)

------------------------------------------------------------------ scheduling
test('a player waiting at the end sees growth resume after the candidate clears, without a command', function()
    local scheduler = dofile('src/growth_scheduler.lua')
    local h, road_id, towns = setup()
    local players = {alice = {x = 60, y = 0, z = 0}}
    local s = assert(scheduler.new({enabled = true, now = function() return h.time end,
        connected = function() return {'alice'} end,
        sample = function(name) local p = players[name]; return {x = p.x, y = p.y, z = p.z} end,
        roads = function()
            local list = {}
            for _, id in ipairs(h.growth_store:road_ids()) do
                local r = h.growth_store:road(id)
                list[#list + 1] = {road_id = id, revision = r.revision, endpoint = r.endpoint, state = r.state,
                    activation = r.activation, retry_at = h.growth:wait_until(id, r.revision)}
            end
            return list
        end,
        slot_busy = function() return h.jobs.active ~= nil end,
        extend = function(id, actor) return h.growth:extend(id, actor) end}))
    local function tick() s:tick(); h.time = h.time + 1 end
    towns.candidate = 'cand-5'
    assert(h.growth:extend(road_id, 'admin')); h.run()
    assert_untouched(h, road_id)
    local surveys = h.surveys
    -- The candidate stays for a while: the player stands still and nothing repeats early.
    for _ = 1, 25 do tick(); h.run() end
    assert(h.surveys == surveys, 'no repeated survey while the wait lasts')
    towns.candidate = nil
    for _ = 1, 20 do tick(); h.run() end
    assert(h.road(road_id).revision == 2 and h.builds == 1, 'growth resumed on its own')
end)

print('ok - '..count..' growth temporary condition tests')
