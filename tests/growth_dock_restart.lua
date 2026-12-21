-- SPDX-License-Identifier: GPL-3.0-or-later
-- Dock restarts (#181) through the real growth service, dock discovery, planner, composer and builder: a road
-- that already ends at the shore finishes with a dock approached from a seam further back on its last segment.
local fixture = dofile('tests/growth_fixture.lua')
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth dock restart '..name..': '..tostring(err)) end
    count = count + 1
end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local WATER = {name = 'mcl_core:water_source', param2 = 0}

-- A grown road (one ordinary segment, so there is road to back up along) whose land routes all fail, with
-- water wherever wet(x, z, end) says. The survey reports the same water.
local function shore(wet, options)
    local h = fixture.harness({dock_candidates = dofile('src/dock_candidates.lua'), dock_restarts = true})
    local id = h.adopted()
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open', tostring(road.stop and road.stop.code))
    local e = copy(road.endpoint)
    local seed = h.growth_store:load_record(road.last_segment_id)
    for x = e.x - 20, e.x + 140 do for z = -70, 70 do
        if wet(x - e.x, z - e.z) then h.set(x, 0, z, WATER) end
    end end
    h.column_override = function(x, z) if wet(x - e.x, z - e.z) then return {status = 'water', reason = 'water'} end end
    local c = {id = id, e = e, seed = seed, terminal = 0, builds0 = h.builds}
    h.planner_wrap = function(job, _, request)
        if request.terminal_dock then c.terminal = c.terminal + 1; return job end
        return {step = function() return {status = 'failed', error = {code = 'bounded_no_route', reason = 'scripted'},
            metrics = {expansions = 1}} end, cancel = function() end}
    end
    return h, c
end
local function deck_built(h, status)
    local tip = status.completion.location
    local n = h.access.get_node({x = tip.x, y = tip.y, z = tip.z})
    return n.name:find('wood') ~= nil or n.name:find('planks') ~= nil
end

test('a road ending at a straight shore finishes with a dock from 8 nodes back', function()
    local h, c = shore(function(dx) return dx >= 6 end)
    assert(h.run_cycle(c.id))
    local s = assert(h.growth:status(c.id))
    assert(s.state == 'terminal', tostring(s.state)..' '..tostring(s.stop and s.stop.code))
    assert(s.dock.restart and s.dock.restart.back == 8 and s.dock.restart.side == 0, 'restart '..tostring(s.dock.restart and s.dock.restart.back))
    assert(s.dock.reasons.landing > 0, 'the first sites were in the water')
    assert(h.builds == c.builds0 + 1 and deck_built(h, s))
    local record = h.growth_store:load_record(h.road(c.id).last_segment_id)
    assert(record.dock and record.start_seam.endpoint.x == c.seed.centerline[#c.seed.centerline - 2].x)
    assert(h.growth_store:load_record(c.seed.id).state == 'built')
end)

test('a slanted shore (one row of shift per four nodes along it)', function()
    local h, c = shore(function(dx, dz) return math.abs(dz) <= 6 and 4 * dx + dz >= 24 end)
    assert(h.run_cycle(c.id))
    local s = assert(h.growth:status(c.id))
    assert(s.state == 'terminal', tostring(s.state)..' '..tostring(s.stop and s.stop.code)..' '..tostring(s.stop and s.stop.reason))
    assert(s.dock.restart and h.builds == c.builds0 + 1)
end)

test('water to the side gives a sideways dock', function()
    local h, c = shore(function(_, dz) return dz >= 10 end)
    assert(h.run_cycle(c.id))
    local s = assert(h.growth:status(c.id))
    assert(s.state == 'terminal', tostring(s.state)..' '..tostring(s.stop and s.stop.code))
    assert(s.dock.restart and s.dock.restart.side ~= 0 and h.builds == c.builds0 + 1)
end)

test('no suitable site leaves the road stopped and unchanged', function()
    local h, c = shore(function(dx, dz) return dx >= 6 and math.abs(dz) <= 1 end)   -- a channel, too narrow
    local registry, writes = copy(h.growth_store:road(c.id)), h.writes
    assert(h.run_cycle(c.id))
    local road = h.road(c.id)
    assert(road.state == 'stopped' and h.builds == c.builds0 and h.writes == writes, tostring(road.state))
    assert(road.endpoint.x == c.e.x and road.revision == registry.revision and road.last_segment_id == registry.last_segment_id)
    local s = assert(h.growth:status(c.id))
    assert(s.dock.restarts.tried == 3 and s.dock.restart == nil and s.dock.used_expansions <= 12000)
end)

test('frozen water is reported as its own reason', function()
    local h, c = shore(function(dx) return dx >= 6 end)
    local wet = h.column_override
    h.column_override = function(x, z)
        local w = wet(x, z)
        if w then return {status = 'structure', reason = 'ice', blockers = {{y = 0, kind = 'obstacle', material = 'mcl_core:ice', param2 = 0}}} end
    end
    assert(h.run_cycle(c.id))
    local s = assert(h.growth:status(c.id))
    assert(s.state == 'stopped' and (s.dock.reasons.frozen or 0) > 0 and h.builds == c.builds0)
end)

test('existing dock choices are unchanged: a shore ahead docks without a restart', function()
    local h, c = shore(function(dx) return dx >= 24 end)
    assert(h.run_cycle(c.id))
    local s = assert(h.growth:status(c.id))
    assert(s.state == 'terminal' and s.dock.restart == nil and (s.dock.restarts == nil or s.dock.restarts.tried == 0), tostring(s.state))
end)
print('ok - '..count..' dock restart tests')
