-- SPDX-License-Identifier: GPL-3.0-or-later
-- Partial routes (#176) through the real growth service: a road blocked ahead is
-- built to the best point its search reached, says so in its status, and the next
-- growth cycle continues from that segment.
local commands = dofile('src/commands.lua')
local surface = dofile('src/surface.lua')
local fixture = dofile('tests/growth_fixture.lua')
local harness = fixture.harness
local WATER = {status = 'water', reason = 'obstruction above ground'}
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('growth partial routes '..name..': '..tostring(err)) end
    count = count + 1
end

test('a blocked long target is built as a partial route and the next cycle continues from it', function()
    local h = harness()
    local id = h.adopted()
    -- A wall of water across the whole survey beyond x = 100: every long and short target is cut off.
    h.column_override = function(x) if x >= 100 and x <= 108 then return WATER end end
    local goals = {}
    h.on_planner = function(_, request) goals[#goals + 1] = request.goal.x end
    assert(h.run_cycle(id))
    local road = h.road(id)
    assert(road.state == 'open', road.state..' '..tostring(road.stop and road.stop.reason))
    assert(road.endpoint.x >= 64 and road.endpoint.x < 100 and h.builds == 1, road.endpoint.x)
    local a = road.attempts[1]
    assert(a.targets[#a.targets].outcome == 'composed' and a.targets[#a.targets].partial == true)
    assert(#a.targets == 1, 'the first long target already gave a partial route')
    local segment = h.growth_store:load_record(road.last_segment_id)
    assert(segment and segment.partial == true)
    -- The status line says so.
    local registered = {}
    assert(commands.register({register_chatcommand = function(name, def) registered[name] = def end,
        get_player_by_name = function() return nil end}, h.jobs, surface, nil, nil, {service = h.growth}))
    local _, text = registered.roads_grow.func('admin', 'status '..id)
    assert(text:find('(partial route) composed', 1, true), text)
    -- The next cycle starts from the partial segment's seam and grows again.
    local from = road.endpoint
    h.column_override = nil
    h.on_planner = function(_, request) assert(request.start.x == from.x and request.start.z == from.z) end
    assert(h.run_cycle(id))
    local after = h.road(id)
    assert(after.state == 'open' and after.revision > road.revision and h.builds == 2, tostring(after.stop and after.stop.reason))
    assert(after.endpoint.x ~= from.x or after.endpoint.z ~= from.z)
    assert(not after.attempts[#after.attempts].targets[1].partial, 'an unobstructed target is not partial')
end)

print('ok - '..count..' growth partial route tests')
