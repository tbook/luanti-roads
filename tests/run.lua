-- SPDX-License-Identifier: GPL-3.0-or-later
-- Run from the repository root: lua5.1 tests/run.lua
-- Collect garbage after each top-level suite. Without this the Linux CI runner's
-- incremental collector fell behind the heavy connector and growth suites and the
-- process grew past 8 GB before the runner killed it; the suites themselves are fine.
do
    local run_suite, depth = dofile, 0
    dofile = function(path, ...)
        depth = depth + 1
        local results = {run_suite(path, ...)}
        depth = depth - 1
        if depth == 0 then collectgarbage("collect") end
        return unpack(results)
    end
end
local raster = dofile("src/raster.lua")
local edges = dofile("src/edges.lua")
local terrain_fixture = dofile("tests/terrain.lua")
assert(edges.set_raster(raster))
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error(name .. ": " .. tostring(err)) end
    count = count + 1
end
local function k(x, z) return x .. ":" .. z end
local function map(columns)
    local result = {}
    for i, p in ipairs(columns) do
        assert(not result[k(p.x, p.z)], "duplicate column")
        if i > 1 then
            local q = columns[i - 1]
            assert(q.x < p.x or (q.x == p.x and q.z < p.z), "unstable order")
        end
        result[k(p.x, p.z)] = p.y
    end
    return result
end

-- Independent oracle: a centerline intersects the closed unit square around
-- (x,z) when its parameter interval intersects both square slabs.
local function touches(a, b, x, z)
    local low, high = 0, 1
    for _, axis in ipairs({{a.x, b.x - a.x, x}, {a.z, b.z - a.z, z}}) do
        local start, delta, center = axis[1], axis[2], axis[3]
        if delta == 0 then
            if math.abs(start - center) > 0.5 then return false end
        else
            local t1, t2 = (center - 0.5 - start) / delta, (center + 0.5 - start) / delta
            low, high = math.max(low, math.min(t1, t2)), math.min(high, math.max(t1, t2))
        end
    end
    return low <= high
end
local function expected(a, b)
    local result = {}
    for x = math.min(a.x, b.x) - 1, math.max(a.x, b.x) + 1 do
        for z = math.min(a.z, b.z) - 1, math.max(a.z, b.z) + 1 do
            for ox = -1, 1 do
                for oz = -1, 1 do
                    if touches(a, b, x + ox, z + oz) then result[k(x, z)] = true end
                end
            end
        end
    end
    return result
end
-- Diagonal oracle: four nodes per cross-section, from the centerline node
-- offset by -1, +1 and +2 across it (a fixed half-node bias anchored to the
-- lower-X endpoint), projecting from one node beyond each lattice end.
local function diagonal_expected(a, b)
    local p = b.x < a.x and b or a
    local s = (b.z - a.z) / (b.x - a.x)
    local result = {}
    for x = math.min(a.x, b.x) - 2, math.max(a.x, b.x) + 2 do
        for z = math.min(a.z, b.z) - 2, math.max(a.z, b.z) + 2 do
            local u, w = x - p.x, (z - p.z) * s
            local along, across = u + w, u - w
            local cap = along == -2 or along == 10
            if along >= -2 and along <= 10 and across >= -1 and across <= (cap and 0 or 2) then
                result[k(x, z)] = true
            end
        end
    end
    return result
end
local function connected(columns)
    local seen, pending, all = {}, {columns[1]}, map(columns)
    local n = 0
    while #pending > 0 do
        local p = table.remove(pending)
        local id = k(p.x, p.z)
        if not seen[id] then
            seen[id], n = true, n + 1
            for _, d in ipairs({{1,0}, {-1,0}, {0,1}, {0,-1}}) do
                local x, z = p.x + d[1], p.z + d[2]
                if all[k(x,z)] ~= nil and not seen[k(x,z)] then
                    pending[#pending + 1] = {x=x, z=z}
                end
            end
        end
    end
    assert(n == #columns, "disconnected footprint")
end

test("all orientations, supercover and profiles", function()
    local dirs = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
    for _, d in ipairs(dirs) do
        for _, dy in ipairs({-1, 0, 1}) do
            local a = {x=-7,y=-2,z=3}
            local b = {x=a.x+4*d[1],y=a.y+dy,z=a.z+4*d[2]}
            local segment = assert(raster.segment(a,b))
            local diagonal = d[1] ~= 0 and d[2] ~= 0
            local actual = map(segment.columns)
            local want = diagonal and diagonal_expected(a,b) or expected(a,b)
            assert(#segment.columns == (diagonal and 24 or 21))
            for id in pairs(want) do assert(actual[id] ~= nil, "missing " .. id) end
            for id in pairs(actual) do assert(want[id], "unexpected " .. id) end
            local length2 = (b.x-a.x)^2 + (b.z-a.z)^2
            assert(segment.length == math.sqrt(length2))
            assert(segment.grade == math.abs(dy)/segment.length)
            for _, p in ipairs(segment.columns) do
                local t = math.max(0, math.min(1, ((p.x-a.x)*(b.x-a.x)+(p.z-a.z)*(b.z-a.z))/length2))
                assert(p.y == math.floor(a.y+t*dy+0.5))
            end
            connected(segment.columns)
        end
    end
end)

test("round ties toward positive infinity and clamp caps", function()
    local up = map(assert(raster.segment({x=0,y=-2,z=0},{x=4,y=-1,z=0})).columns)
    assert(up[k(1,0)] == -2 and up[k(2,0)] == -1)
    assert(up[k(-1,0)] == -2 and up[k(5,0)] == -1)
    local down = map(assert(raster.segment({x=0,y=0,z=0},{x=4,y=-1,z=0})).columns)
    assert(down[k(2,0)] == 0 and down[k(3,0)] == -1)
end)

test("flat bends and reversed segments", function()
    local dirs = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
    for i, d in ipairs(dirs) do
        local a, b = {x=0,y=0,z=0}, {x=4*d[1],y=0,z=4*d[2]}
        local first = assert(raster.segment(a,b))
        local reverse = map(assert(raster.segment(b,a)).columns)
        for _, p in ipairs(first.columns) do assert(reverse[k(p.x,p.z)] == p.y) end
        for _, turn in ipairs({-1,0,1}) do
            local nextdir = dirs[(i-1+turn)%8+1]
            local c = {x=b.x+4*nextdir[1],y=0,z=b.z+4*nextdir[2]}
            local joined = assert(raster.join(first, assert(raster.segment(b,c))))
            connected(joined.columns)
        end
    end
    local ab = assert(raster.segment({x=0,y=0,z=0},{x=4,y=0,z=0}))
    local bc = assert(raster.segment({x=4,y=0,z=0},{x=8,y=0,z=4}))
    -- 21 cardinal + 24 diagonal columns, sharing the 8 at the lattice point.
    assert(#assert(raster.join(ab,bc)).columns == 37)
end)

test("diagonal edges are four nodes per row and column, 4-connected, reversal-symmetric", function()
    for _, d in ipairs({{1,1},{-1,1},{-1,-1},{1,-1}}) do
        local a = {x=3,y=0,z=-2}
        local b = {x=a.x+4*d[1],y=0,z=a.z+4*d[2]}
        local segment = assert(raster.segment(a,b))
        local cols, rows = {}, {}
        for _, p in ipairs(segment.columns) do
            cols[p.x] = (cols[p.x] or 0) + 1
            rows[p.z] = (rows[p.z] or 0) + 1
        end
        -- Interior X columns and Z rows across the road hold four nodes each.
        for x = math.min(a.x,b.x)+1, math.max(a.x,b.x)-1 do
            assert(cols[x] == 4, "column width at x=" .. x .. " is " .. tostring(cols[x]))
        end
        for z = math.min(a.z,b.z)+1, math.max(a.z,b.z)-1 do
            assert(rows[z] == 4, "row width at z=" .. z .. " is " .. tostring(rows[z]))
        end
        connected(segment.columns)
        -- Traversing the edge backwards yields the same columns.
        local reverse = assert(raster.segment(b,a)).columns
        assert(#reverse == #segment.columns)
        local forward = map(segment.columns)
        for _, p in ipairs(reverse) do assert(forward[k(p.x,p.z)] ~= nil, "reversal differs at " .. k(p.x,p.z)) end
    end
end)

test("endpoints are covered and every heading pair joins 4-connected", function()
    local dirs = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
    local a = {x=0,y=0,z=0}
    local segments = {}
    for i, d in ipairs(dirs) do
        local b = {x=4*d[1],y=0,z=4*d[2]}
        local segment = assert(raster.segment(a,b))
        local present = map(segment.columns)
        assert(present[k(a.x,a.z)] and present[k(b.x,b.z)], "endpoint missing for heading " .. i)
        segments[i] = segment
    end
    for i, d1 in ipairs(dirs) do
        for j, d2 in ipairs(dirs) do
            -- First edge ends at B=(4*d1); the second starts there with heading j.
            local b = {x=4*d1[1],y=0,z=4*d1[2]}
            local c = {x=b.x+4*d2[1],y=0,z=b.z+4*d2[2]}
            local joined = assert(raster.join(segments[i], assert(raster.segment(b,c))))
            local present = map(joined.columns)
            assert(present[k(b.x,b.z)], "join point missing for headings " .. i .. "," .. j)
            connected(joined.columns)
        end
    end
end)

test("45 degree straight-diagonal junctions leave no protrusion", function()
    local dirs = {{1,0},{1,1},{0,1},{-1,1},{-1,0},{-1,-1},{0,-1},{1,-1}}
    local j = {x=0,y=0,z=0}
    -- Every column within two nodes of the junction must lie on the straight's
    -- footprint or on the diagonal's strip between its two lattice ends.
    local function check(first, second, straight, diagonal)
        local joined = assert(raster.join(first, second))
        local on_straight = map(straight.columns)
        local ends = diagonal.ends
        local len2 = (ends[2].x-ends[1].x)^2 + (ends[2].z-ends[1].z)^2
        local strip = {}
        for _, p in ipairs(diagonal.columns) do
            local t = ((p.x-ends[1].x)*(ends[2].x-ends[1].x)+(p.z-ends[1].z)*(ends[2].z-ends[1].z))/len2
            if t >= 0 and t <= 1 then strip[k(p.x,p.z)] = true end
        end
        for _, p in ipairs(joined.columns) do
            if math.max(math.abs(p.x), math.abs(p.z)) <= 2 then
                assert(on_straight[k(p.x,p.z)] or strip[k(p.x,p.z)],
                    "protrusion at " .. k(p.x,p.z))
            end
        end
    end
    for i, d in ipairs(dirs) do
        if d[1] ~= 0 and d[2] ~= 0 then
            for _, sd in ipairs({dirs[(i-2)%8+1], dirs[i%8+1]}) do
                local straight_out = {x=4*sd[1],y=0,z=4*sd[2]}
                local diagonal_out = {x=4*d[1],y=0,z=4*d[2]}
                local straight_in = {x=-4*sd[1],y=0,z=-4*sd[2]}
                local diagonal_in = {x=-4*d[1],y=0,z=-4*d[2]}
                -- straight -> diagonal
                local s_in = assert(raster.segment(straight_in, j))
                local d_out = assert(raster.segment(j, diagonal_out))
                check(s_in, d_out, s_in, {columns=d_out.columns, ends={j, diagonal_out}})
                -- diagonal -> straight
                local d_in = assert(raster.segment(diagonal_in, j))
                local s_out = assert(raster.segment(j, straight_out))
                check(d_in, s_out, s_out, {columns=d_in.columns, ends={diagonal_in, j}})
            end
        end
    end
end)

test("join rejects conflicting profiles and excessive adjacent steps", function()
    local a = assert(raster.segment({x=0,y=0,z=0},{x=4,y=0,z=0}))
    local b = assert(raster.segment({x=4,y=1,z=0},{x=8,y=1,z=0}))
    local joined, err = raster.join(a,b)
    assert(not joined and err.code == "profile_conflict")
    joined, err = raster.join({columns={{x=0,y=0,z=0}}}, {columns={{x=1,y=2,z=0}}})
    assert(not joined and err.code == "step_height")
end)

test("invalid inputs", function()
    for _, b in ipairs({{x=0,y=0,z=0}, {x=4,y=0,z=2}, {x=8,y=0,z=0}, {x=4,y=0.5,z=0}}) do
        local segment, err = raster.segment({x=0,y=0,z=0},b)
        assert(not segment and err.code == "invalid_endpoint")
    end
    local segment, err = raster.segment(nil, {})
    assert(not segment and err.code == "invalid_endpoint")
end)

local function flat_fixture()
    return terrain_fixture.rectangle(-5, 10, -5, 8, 0)
end

test("edge evaluator accepts flat road and reports exact metrics", function()
    local result = edges.evaluate(flat_fixture(), {x = 0, z = 0},
        {i = 0, j = 0, heading = nil}, 0)
    assert(result.ok)
    assert(result.cost == 4 and result.metrics.length == 4)
    assert(result.metrics.grade == 0 and result.metrics.turn_count == 0)
    assert(result.metrics.cut_count == 0 and result.metrics.fill_count == 0)
    assert(#result.segment.columns == 21)
    assert(result.next_state.i == 1 and result.next_state.j == 0)
end)

test("grade, earthwork, terrain status, and missing samples reject stably", function()
    local t = flat_fixture()
    for x = 4, 10 do
        for z = -5, 8 do t:set_column(x, z, 2) end
    end
    local result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "grade")

    t = flat_fixture()
    t:set_column(2, 1, -3)
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "earthwork")

    t = flat_fixture()
    t:set_column(2, 1, 0, {status = "water"})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "water")

    t = terrain_fixture.rectangle(-1, 4, -1, 1, 0)
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "outside")

    t = flat_fixture()
    t.columns["2:1"] = nil
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "unknown")
end)

test("fill, blocked headroom, and edge-only protection are checked", function()
    local t = flat_fixture()
    t:set_column(2, 1, -2)
    local result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(result.ok and result.metrics.fill_count > 0)
    assert(result.cost >= result.metrics.length)

    t = flat_fixture()
    t:set_node(2, 0, 1, {kind = "obstacle", protected = false})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "clearance")

    t = flat_fixture()
    t:set_node(2, 1, 0, {kind = "natural", material = "stone", protected = true})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "protected")

    t = flat_fixture()
    t:set_column(2, 1, -2)
    t:set_node(2, 1, -1, {kind = "air", protected = true})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "protected")

    t = flat_fixture()
    t:set_node(2, 1, 0, {kind = "air", protected = true})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "protected")

    t = flat_fixture()
    t:set_node(2, 1, 0, {kind = "air"})
    result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(not result.ok and result.code == "unknown")
end)

test("natural excavation is counted once across cut and headroom ranges", function()
    local t = flat_fixture()
    t:set_column(2, 0, 2)
    local result = edges.evaluate(t, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    assert(result.ok)
    assert(result.metrics.cut_count == 2)
end)

test("joins validate prior terrain and add turn cost", function()
    local t = flat_fixture()
    local result = edges.evaluate(t, {x = 0, z = 0},
        {i = 1, j = 0, heading = 0}, 1)
    assert(result.ok)
    assert(result.metrics.turn_count == 1)
    assert(result.cost == math.sqrt(32) + 2)

    t:set_node(0, 0, 1, {kind = "obstacle", protected = false})
    result = edges.evaluate(t, {x = 0, z = 0},
        {i = 1, j = 0, heading = 0}, 1)
    assert(not result.ok and result.code == "clearance")
end)

test("cost weights affect only their intended terms and reject invalid values", function()
    local flat = edges.evaluate(flat_fixture(), {x = 0, z = 0}, {i = 0, j = 0}, 0)
    local turned = edges.evaluate(flat_fixture(), {x = 0, z = 0},
        {i = 0, j = 0, heading = 0}, 1)
    local no_turn = edges.evaluate(flat_fixture(), {x = 0, z = 0},
        {i = 0, j = 0, heading = 0}, 1, {weights = {turn = 0}})
    assert(flat.cost == 4 and turned.cost == math.sqrt(32) + 2)
    assert(no_turn.cost == math.sqrt(32))
    local bad = edges.evaluate(flat_fixture(), {x = 0, z = 0},
        {i = 0, j = 0}, 0, {weights = {cut = -1}})
    assert(not bad.ok and bad.code == "invalid_config")
    bad = edges.evaluate(flat_fixture(), {x = 0, z = 0},
        {i = 0, j = 0}, 0, {weights = false})
    assert(not bad.ok and bad.code == "invalid_config")

    local slope = flat_fixture()
    for x = -5, 10 do
        for z = -5, 8 do
            local y = math.floor(math.max(0, math.min(1, x / 4)) + 0.5)
            slope:set_column(x, z, y)
        end
    end
    local weighted = edges.evaluate(slope, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    local unweighted = edges.evaluate(slope, {x = 0, z = 0}, {i = 0, j = 0}, 0,
        {weights = {slope = 0}})
    assert(weighted.ok and unweighted.ok and weighted.cost - unweighted.cost == 16)

    local cut = flat_fixture()
    cut:set_column(2, 0, 2)
    weighted = edges.evaluate(cut, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    unweighted = edges.evaluate(cut, {x = 0, z = 0}, {i = 0, j = 0}, 0,
        {weights = {cut = 0}})
    assert(weighted.ok and unweighted.ok)
    assert(weighted.cost - unweighted.cost == weighted.metrics.cut_count)

    local fill = flat_fixture()
    local fill_column = fill:set_column(2, 0, -2)
    fill_column.material = {interned = "fixture-stone"}
    weighted = edges.evaluate(fill, {x = 0, z = 0}, {i = 0, j = 0}, 0)
    unweighted = edges.evaluate(fill, {x = 0, z = 0}, {i = 0, j = 0}, 0,
        {weights = {fill = 0}})
    assert(weighted.ok and unweighted.ok)
    assert(weighted.cost - unweighted.cost == weighted.metrics.fill_count)
end)

print("ok - " .. count .. " planner geometry/edge tests")
dofile("tests/road_materials.lua")
dofile("tests/road_shapes.lua")
dofile("tests/planner.lua")
dofile("tests/planner_memo.lua")
dofile("tests/planner_partial.lua")
dofile("tests/track.lua")
dofile("tests/local_path.lua")
dofile("tests/plans.lua")
dofile("tests/surface.lua")
dofile("tests/dock_candidates.lua")
dofile("tests/dock_geometry.lua")
dofile("tests/bridge_geometry.lua")
dofile("tests/bridge_candidates.lua")
dofile("tests/dock_construction.lua")
dofile("tests/direct_dock_construction.lua")
dofile("tests/bridge_construction.lua")
dofile("tests/bridge_riverbank.lua")

dofile("tests/forest.lua")
dofile("tests/connectors.lua")
dofile("tests/towns_adapter.lua")
dofile("tests/three_wide_exits.lua")
dofile("tests/outward_store.lua")
dofile("tests/outward.lua")
dofile("tests/outward_policy.lua")
dofile("tests/outward_command.lua")
dofile("tests/local_path_service.lua")
dofile("tests/outward_auto.lua")
dofile("tests/outward_cardinal.lua")
dofile("tests/survey.lua")

dofile("tests/survey_job.lua")
dofile("tests/jobs.lua")
dofile("tests/preview.lua")

dofile("tests/build.lua")
dofile("tests/seam.lua")
dofile("tests/seasons_metadata.lua")
dofile("tests/growth_seam.lua")
dofile("tests/growth_seam_load.lua")
dofile("tests/growth_geometry.lua")
dofile("tests/growth_store.lua")
dofile("tests/roadside_store.lua")
dofile("tests/growth.lua")
dofile("tests/growth_registration.lua")
dofile("tests/growth_command.lua")
dofile("tests/growth_destination.lua")
dofile("tests/growth_dock.lua")
dofile("tests/growth_dock_restart.lua")
dofile("tests/growth_bridge.lua")
dofile("tests/growth_short.lua")
dofile("tests/growth_partial.lua")
dofile("tests/growth_track.lua")
dofile("tests/growth_trial.lua")
dofile("tests/growth_policy.lua")
dofile("tests/growth_scheduler.lua")
dofile("tests/growth_temporary.lua")
dofile("tests/towns_destinations.lua")
dofile("tests/road_destinations.lua")
dofile("tests/village_adapter.lua")
dofile("tests/village_destinations.lua")
dofile("tests/village_growth.lua")
dofile("tests/village_departures.lua")
dofile("tests/village_arrival.lua")
dofile("tests/village_arrival_growth.lua")
dofile("tests/mason.lua")
dofile("tests/mile_marker.lua")
dofile("tests/roadside_catalog.lua")
dofile("tests/roadside_place.lua")
dofile("tests/roadside_sites.lua")
dofile("tests/roadside_service.lua")
dofile("tests/roadside_residents.lua")
dofile("tests/village_spawn_sites.lua")
dofile("tests/village_spawn_store.lua")
dofile("tests/village_spawn_service.lua")
dofile("tests/village_spawn_spacing.lua")
