-- SPDX-License-Identifier: GPL-3.0-or-later
-- Issue #58: seam mapblocks may unload while a growth cycle surveys. The seam
-- must be loaded again, in the same callback, before planning and composition.
local fixture = dofile('tests/growth_fixture.lua')

local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ': ' .. tostring(err)) end
end

test('seam mapblocks unloaded during a survey are reloaded before planning and composition', function()
    local h = fixture.harness()
    local road_id = h.adopted()
    -- The seam is loaded until a survey starts; then the simulated server
    -- unloads it, and only load_area brings it back. Unloaded nodes read as nil.
    local loaded, loads = true, 0
    h.load_area = function() loads = loads + 1; loaded = true; return true end
    h.on_survey = function() loaded = false end
    local get = h.access.get_node
    h.access.get_node = function(p)
        if not loaded then return nil end
        return get(p)
    end
    local before = loads
    assert(h.run_cycle(road_id))
    assert(loads > before, 'the seam must be loaded again after the survey')
    assert(h.builds == 1, 'the cycle must reach construction; builds=' .. h.builds)
    local road = h.road(road_id)
    assert(road.revision == 2, 'the road must extend once; revision=' .. tostring(road.revision))
end)

print('ok - growth seam reloaded before planning and composition')
