-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn geometry (#227): candidates, boxes and the road filter.
local sites = dofile('src/village_spawn_sites.lua')
local count = 0
local function test(name, f)
    local ok, err = pcall(f)
    if not ok then error('village spawn sites ' .. name .. ': ' .. tostring(err)) end
    count = count + 1
end
local function eq(c, x, y, z) assert(c.x == x and c.y == y and c.z == z, c.x .. ',' .. c.y .. ',' .. c.z) end

test('a stopped end tries 24 ahead, then 8 ahead and 32 left, then right', function()
    local c = sites.candidates({kind = 'stopped', pos = {x = 100, y = 10, z = 50}, heading = {x = 1, z = 0}})
    assert(#c == 3)
    eq(c[1], 124, 10, 50)
    eq(c[2], 108, 10, 82)   -- left of +x is +z
    eq(c[3], 108, 10, 18)
end)

test('headings round to the dominant cardinal and sign', function()
    local c = sites.candidates({kind = 'stopped', pos = {x = 0, y = 0, z = 0}, heading = {x = -1, z = 3}})
    eq(c[1], 0, 0, 24)
    eq(c[2], -32, 0, 8)
    eq(c[3], 32, 0, 8)
    c = sites.candidates({kind = 'stopped', pos = {x = 0, y = 0, z = 0}, heading = {x = -5, z = 0}})
    eq(c[1], -24, 0, 0)
    assert(sites.candidates({kind = 'stopped', pos = {x = 0, y = 0, z = 0}, heading = {x = 0, z = 0}}) == nil)
    assert(sites.candidates({kind = 'stopped', pos = {x = 0, y = 0, z = 0}}) == nil)
end)

test('a dock end tries 40 back from the tip and 32 to either side', function()
    local c = sites.candidates({kind = 'terminal', pos = {x = 100, y = 5, z = 50}, heading = {x = 1, z = 0}})
    assert(#c == 2)
    eq(c[1], 60, 5, 82)
    eq(c[2], 60, 5, 18)
end)

test('the axis is perpendicular to the arriving road', function()
    assert(sites.axis_for_heading({x = 1, z = 0}) == 'NS' and sites.axis_for_heading({x = 0, z = -1}) == 'EW')
    assert(sites.axis_for_heading({x = 0, z = 0}) == nil)
end)

test('boxes: plan box is the candidate +-40 and the emerge box is the union', function()
    local minp, maxp = sites.plan_box({x = 100, y = 10, z = 50})
    assert(minp.x == 60 and maxp.x == 140 and minp.z == 10 and maxp.z == 90 and maxp.y == 50)
    local e = {pos = {x = 0, y = 10, z = 0}}
    local lo, hi = sites.emerge_box(e, {{x = 24, y = 10, z = 0}, {x = 8, y = 10, z = 32}})
    assert(lo.x == 8 - 160 and hi.x == 24 + 160 and lo.z == -160 and hi.z == 32 + 160)
    assert(lo.y == -70 and hi.y == 106)
end)

local table_ = {{name = 'belltower', hwidth = 6, hdepth = 6}, {name = 'hut', hwidth = 10, hdepth = 4}}
test('the filter drops buildings within 3 of a road column and reports the belltower', function()
    local plan = {{name = 'belltower', pos = {x = 0, y = 0, z = 0}, rotat = '0'}, {name = 'hut', pos = {x = 20, y = 0, z = 0}, rotat = '0'}}
    local kept, dropped, tower = sites.filter(plan, table_, {})
    assert(#kept == 2 and dropped == 0 and not tower)
    -- Column 3 east of the hut (x 20..29): inside the margin.
    kept, dropped, tower = sites.filter(plan, table_, {{x = 32, z = 1}})
    assert(#kept == 1 and dropped == 1 and not tower and kept[1].name == 'belltower')
    -- 4 away: kept.
    kept = sites.filter(plan, table_, {{x = 33, z = 1}})
    assert(#kept == 2)
    kept, dropped, tower = sites.filter(plan, table_, {{x = 8, z = 5}})
    assert(tower and dropped == 1 and #kept == 1 and kept[1].name == 'hut')
end)

test('a 90 degree rotation swaps the footprint', function()
    local plan = {{name = 'hut', pos = {x = 0, y = 0, z = 0}, rotat = '90'}}   -- 4 wide, 10 deep
    assert(#sites.filter(plan, table_, {{x = 6, z = 0}}) == 0)
    assert(#sites.filter(plan, table_, {{x = 7, z = 0}}) == 1)
    assert(#sites.filter({{name = 'mystery', pos = {x = 0, y = 0, z = 0}}}, table_, {}) == 0)
end)

test('key and seed are stable', function()
    assert(sites.key('road:1', 4) == 'road:1@4')
    assert(sites.seed('a') == sites.seed('a') and sites.seed('a') ~= sites.seed('b'))
end)
print('village_spawn_sites: ' .. count .. ' tests passed')
