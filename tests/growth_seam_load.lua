-- SPDX-License-Identifier: GPL-3.0-or-later
-- Issue #58: seam and footprint mapblocks may unload while a growth cycle
-- surveys and searches. Each planner, composer and snapshot read must load its
-- blocks first, in the same callback. The fake world is unloaded at survey start
-- and again after every planner returns, so each load is exercised. Loads honor
-- the requested bounds at 16-node mapblock granularity.
local fixture = dofile('tests/growth_fixture.lua')
local fx = dofile('tests/road_destinations_fixture.lua')

local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ': ' .. tostring(err)) end
end

local function block(v) return math.floor(v / 16) end
local function block_key(p) return block(p.x) .. ':' .. block(p.y) .. ':' .. block(p.z) end

-- Installs the residency model on h and returns the unload function. Before the
-- first unload every block is resident. Afterwards only blocks named by load_area
-- are, and get_node returns nil for any other node.
local function residency(h)
    local resident, loaded = true, {}
    local get = h.access.get_node
    h.access.get_node = function(p)
        if not resident and not loaded[block_key(p)] then return nil end
        return get(p)
    end
    h.load_area = function(minp, maxp)
        for x = block(minp.x), block(maxp.x) do
            for y = block(minp.y), block(maxp.y) do
                for z = block(minp.z), block(maxp.z) do loaded[x .. ':' .. y .. ':' .. z] = true end
            end
        end
        return true
    end
    return function() resident, loaded = false, {} end
end

test('a directional cycle reloads its seam, footprint and planner blocks after unloads', function()
    local h = fixture.harness()
    local road_id = h.adopted()
    local unload = residency(h)
    h.on_survey = unload
    h.after_planner = unload
    assert(h.run_cycle(road_id))
    assert(h.builds == 1, 'the cycle must reach construction; builds=' .. h.builds)
    assert(h.road(road_id).revision == 2, 'the road must extend once')
end)

test('a refused mapblock load ends the cycle with no writes and releases the slot and road', function()
    local h = fixture.harness()
    local road_id = h.adopted()
    local before = h.road(road_id).revision
    h.writes = 0
    h.on_survey = function() h.load_area = function() return false end end
    assert(h.run_cycle(road_id))
    assert(h.builds == 0 and h.writes == 0, 'a refused load must write nothing')
    assert(h.jobs.active == nil and h.growth.active == nil, 'the job slot must be released')
    local road = h.road(road_id)
    assert(road.state == 'stopped' and road.stop ~= nil, 'the road must stop with a reason; state=' .. tostring(road.state))
    assert(road.revision == before, 'the road revision must be unchanged')
end)

test('a final-mode arrival reloads its seam, footprint and planner blocks after unloads', function()
    local w = fx.setup()
    local h = w.h
    local a = w.target()
    local b = w.incoming(28, -60, -20)
    local unload = residency(h)
    h.on_survey = unload
    h.after_planner = unload
    local builds = h.builds
    assert(h.run_cycle(b))
    local road = h.road(b)
    assert(road.state == 'connected', 'the final arrival must connect; state=' .. tostring(road.state)
        .. ' reason=' .. tostring(road.stop and road.stop.reason))
    assert(road.connected.kind == 'road' and road.connected.id == a, 'the arrival must join the target road')
    assert(h.builds == builds + 1, 'the cycle must reach construction')
end)

print('ok - growth seam, footprint and planner blocks reloaded after unloads')
