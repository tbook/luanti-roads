-- SPDX-License-Identifier: GPL-3.0-or-later
-- Local paths (#249): the two-block-wide search, shapes and walkability, the length limit, joining a
-- road (or the edge of an outlying building), composition and construction over synthetic terrain.
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local local_path = dofile('src/local_path.lua')
local materials = dofile('src/road_materials.lua')
local surface = dofile('src/surface.lua')
local build = dofile('src/build.lua')
local walk = dofile('tests/track_walk.lua')
local adapter = dofile('src/towns_adapter.lua')
local survey = dofile('src/survey.lua')
assert(edges.set_raster(raster)); assert(local_path.set_dependencies(raster, edges))
local COBBLE, NODE = materials.default.full, local_path.NODE
local GRASS = 'mcl_core:dirt_with_grass'
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('local path '..name..': '..tostring(err)) end
    count = count + 1
end

-- Ground height by (x, z); `special(x, z)` may name a column's material, make it water, or plant a tree.
local function terrain(ground, special, bounds)
    bounds = bounds or {min_x = -10, max_x = 140, min_y = -50, max_y = 50, min_z = -90, max_z = 90}
    local cache = {}
    return {bounds = bounds, owner = 'test', get_column = function(x, z)
        if x < bounds.min_x or x > bounds.max_x or z < bounds.min_z or z > bounds.max_z then return {status = 'outside'} end
        local id = x..':'..z
        if cache[id] then return cache[id] end
        local sp = special and special(x, z) or {}
        if sp.water then cache[id] = {status = 'water', reason = 'water'}; return cache[id] end
        local g = ground(x, z)
        local material = sp.material or GRASS
        local band = {}
        for o = -3, 5 do
            if o < 0 then band[o] = {kind = 'natural', material = 'mcl_core:dirt', protected = false}
            elseif o == 0 then band[o] = {kind = 'natural', material = material, protected = false}
            elseif sp.trunk and o <= 3 then band[o] = {kind = 'replaceable', material = 'mcl_core:tree', node_param2 = 0, protected = false}
            else band[o] = {kind = 'air', protected = false} end
        end
        cache[id] = {status = 'ok', ground_y = g, material = material, fill_material = material == GRASS and 'mcl_core:dirt' or material, band = band}
        return cache[id]
    end}
end
local function flat(y) return function() return y end end

-- An east-facing exit of `width` columns at x = 0 .. 5 (the ramp), flat at height y.
local function exit_desc(width, y)
    local columns, profile = {}, {}
    for z = 0, width - 1 do columns[#columns + 1] = {x = 0, z = z} end
    for n = 1, 6 do profile[n] = {y = y, name = COBBLE, param2 = 0} end
    return {settlement_id = 'S', exit_id = '+x:0:0', direction = {x = 1, z = 0}, anchor = {x = 0, y = y, z = 0},
        columns = columns, length = 6, profile = profile, offsets = {min = 0, max = width - 1}}
end
-- A main road: three columns wide at x = 39 .. 41 along z, at height y.
local function road(y, z1, z2)
    local map = {}
    for x = 39, 41 do for z = z1 or -30, z2 or 30 do map[x..':'..z] = y end end
    return map
end
local function road_columns(map) return function(x, z) if map[x..':'..z] then return {material = COBBLE} end end end
local function with(...)
    local fns = {...}
    return function(x, z)
        local out = {}
        for _, f in ipairs(fns) do for k, v in pairs(f(x, z) or {}) do out[k] = v end end
        return out
    end
end

local function plug(roads)
    return local_path.service_ops({roads = function() return roads end, inspect = function() return true end})
end
-- Run the search from the exit to a road. Returns the route (or nil and the error) and the helper ops.
local function search(t, desc, roads, target, config)
    local ops = plug(roads)
    local prov = assert(ops.exit_endpoints(t, desc, target or assert(local_path.target(roads, desc))))
    local job, err = ops.new_planner(t, {start = prov.start.resolved, goal = prov.goal.resolved, provenance = prov}, config or {})
    if not job then return nil, err, ops end
    local result
    repeat result = job:step({max_expansions = 1000}) until result.status ~= 'running'
    if result.status ~= 'succeeded' then return nil, result.error, ops end
    return result.route, nil, ops, result
end
-- Cells of a composed plan (cobble stands in for path blocks in the walking oracle) plus the ramp end and
-- the road beside which the path ends.
local function cells_of(plan, desc, roads, t)
    local cells = {}
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then
            cells[w.x..':'..w.z] = {x = w.x, y = w.y, z = w.z, name = w.name == NODE and COBBLE or w.name, param2 = w.param2}
        end
    end
    for _, c in ipairs(desc.columns) do cells[(c.x + desc.length - 1)..':'..c.z] = {x = c.x + desc.length - 1, y = desc.profile[1].y, z = c.z, name = COBBLE, param2 = 0} end
    for k, y in pairs(roads) do
        local x, z = k:match('^(-?%d+):(-?%d+)$'); x, z = tonumber(x), tonumber(z)
        cells[k] = {x = x, y = y, z = z, name = COBBLE, param2 = 0}
    end
    return cells
end
local function compose(t, route, ops)
    local plan, err = ops.compose(t, route, {road_material = COBBLE})
    assert(plan, err and err.reason)
    return plan
end
local function roads_touched(plan, roads)
    for _, w in ipairs(plan.writes) do assert(not roads[w.x..':'..w.z], 'wrote on the main road') end
end

test('a flat route is two cells wide, ends beside the road at its height and is walkable', function()
    local t, desc = terrain(flat(1), with(road_columns(road(1)))), exit_desc(2, 1)
    local roads = road(1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    assert(plan.version == 1 and plan.local_path.width == 2 and #plan.headings == 0)
    -- Starts in the row beyond the ramp (x = 6) and reaches x = 38, next to the road at x = 39.
    local cells = cells_of(plan, desc, roads, t)
    for x = 6, 38 do for z = 0, 1 do assert(cells[x..':'..z], 'missing cell '..x..','..z) end end
    assert(route.metrics.length == 33, route.metrics.length)
    local road_writes = 0
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then
            road_writes = road_writes + 1
            assert(w.name == NODE and w.param2 == 0 and w.y == 1, 'level ground is path blocks')
        end
    end
    assert(road_writes == 66)
    roads_touched(plan, roads)
    assert(walk.all(cells))
    -- Nothing is written over the exit ramp (x < 6).
    for _, w in ipairs(plan.writes) do assert(w.x >= 6) end
end)

test('exits facing north, south and west get the same two-wide path ending beside the road', function()
    local bounds = {min_x = -140, max_x = 140, min_y = -50, max_y = 50, min_z = -140, max_z = 140}
    for _, d in ipairs({{x = 0, z = 1}, {x = 0, z = -1}, {x = -1, z = 0}}) do
        local px, pz = -d.z, d.x -- lateral axis of the exit
        local desc = {settlement_id = 'S', exit_id = 'x', direction = d, anchor = {x = 0, y = 1, z = 0},
            columns = {}, length = 6, profile = {}, offsets = {min = 0, max = 1}}
        for l = 0, 1 do desc.columns[#desc.columns + 1] = {x = l * px, z = l * pz} end
        for n = 1, 6 do desc.profile[n] = {y = 1, name = COBBLE, param2 = 0} end
        local roads = {}
        for k = 39, 41 do for l = -30, 30 do roads[(k * d.x + l * px)..':'..(k * d.z + l * pz)] = 1 end end
        local t = terrain(flat(1), with(road_columns(roads)), bounds)
        local route, err, ops = search(t, desc, roads)
        assert(route, (err and err.reason or '?')..' facing '..d.x..','..d.z)
        local plan = compose(t, route, ops)
        assert(plan.local_path.width == 2 and route.metrics.length == 33, route.metrics.length)
        local cells = {}
        for _, w in ipairs(plan.writes) do
            if w.kind == 'road' then
                assert(w.name == NODE and w.y == 1)
                cells[w.x..':'..w.z] = {x = w.x, y = 1, z = w.z, name = COBBLE, param2 = 0}
            end
        end
        -- Rows 6 .. 38 along the heading, both lateral lanes, nothing on the ramp or the road.
        for k = 6, 38 do for l = 0, 1 do assert(cells[(k * d.x + l * px)..':'..(k * d.z + l * pz)], 'missing '..k..','..l) end end
        for k = 0, 5 do for l = 0, 1 do assert(not cells[(k * d.x + l * px)..':'..(k * d.z + l * pz)]) end end
        roads_touched(plan, roads)
    end
end)

test('a three- or four-wide exit starts as wide as its centre pair', function()
    for _, width in ipairs({3, 4}) do
        local t, desc = terrain(flat(1), with(road_columns(road(1)))), exit_desc(width, 1)
        local route, err, ops = search(t, desc, road(1))
        assert(route, err and err.reason)
        local first = route.local_path.path[1]
        assert(first.x == 6 and first.z >= 0 and first.z <= width - 2, 'primary start is an exit column')
        compose(t, route, ops)
    end
end)

test('stairs climb a slope and the whole path can be walked in both directions', function()
    local function ground(x) return 1 + math.floor(math.max(0, x - 8) / 4) end
    local roads = road(8)
    local t = terrain(function(x) return ground(x) end, with(road_columns(roads), function(x, z)
        if roads[x..':'..z] then return {} end end))
    local desc = exit_desc(2, 1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    local stairs = 0
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' and materials.is_road_stair(w.name) then stairs = stairs + 1 end
        if w.kind == 'road' then assert(w.name == NODE or materials.is_road(w.name) and materials.family_of(w.name) == materials.default) end
    end
    assert(stairs >= 4 and route.metrics.ascent == 7, stairs..' stairs, ascent '..route.metrics.ascent)
    assert(walk.all(cells_of(plan, desc, roads, t)))
end)

test('slabs mark a crest and a dip is a path as well', function()
    -- A hump: up two, down two, along the straight run.
    local ys = {[14] = 2, [15] = 2, [16] = 3, [17] = 3, [18] = 2, [19] = 2}
    local function ground(x) return ys[x] or 1 end
    local roads = road(1)
    local t = terrain(ground, with(road_columns(roads)))
    local desc = exit_desc(2, 1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    assert(walk.all(cells_of(plan, desc, roads, t)))
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then assert(w.name == NODE or materials.is_road(w.name)) end
    end
end)

test('turns happen on level ground and go around a lake', function()
    local lake = function(x, z) if x >= 18 and x <= 22 and z >= -12 and z <= 12 then return {water = true} end end
    local t = terrain(flat(1), with(road_columns(road(1)), lake))
    local desc, roads = exit_desc(2, 1), road(1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    assert(route.metrics.turn_count >= 2 and route.metrics.length > 33 and route.metrics.length <= local_path.MAX_LENGTH)
    local plan = compose(t, route, ops)
    roads_touched(plan, roads)
    assert(walk.all(cells_of(plan, desc, roads, t)))
    for _, w in ipairs(plan.writes) do assert(not (w.x >= 18 and w.x <= 22 and w.z >= -12 and w.z <= 12)) end
end)

test('no route: a barrier that needs a detour beyond 96 cells fails with a reason', function()
    local wall = function(x, z) if x == 20 and z >= -70 and z <= 70 then return {water = true} end end
    local t = terrain(flat(1), with(road_columns(road(1)), wall))
    local route, err = search(t, exit_desc(2, 1), road(1))
    assert(not route and err.code == 'bounded_no_route', tostring(err and err.code))
    -- A wholly walled-in exit has no start at all.
    local box = function(x, z) if x >= 6 then return {water = true} end end
    local _, err2 = search(terrain(flat(1), with(road_columns(road(1)), box)), exit_desc(2, 1), road(1), {x = 39, z = 0})
    assert(err2 and err2.code == 'no_start', tostring(err2 and err2.code))
end)

test('the length limit: a road more than 96 nodes away is not tried', function()
    local desc = exit_desc(2, 1)
    local far = {}
    for x = 130, 132 do for z = -5, 5 do far[x..':'..z] = 1 end end
    local target, why = local_path.target(far, desc)
    assert(not target and why:find('limit 96', 1, true), why)
    assert(not local_path.target({}, desc))
    local near = local_path.target(road(1), desc)
    assert(near and near.x == 39 and near.z == 0)
    -- Just in reach along both axes is a candidate; the search then caps the path at 96 cells.
    local edge = {}
    edge['100:0'] = 1
    assert(local_path.target(edge, desc))
end)

test('a path never joins a road at another height', function()
    -- The road stands two nodes above the ground the path crosses: it cannot be reached level.
    local roads = road(3)
    local t = terrain(function(x) return x >= 39 and 3 or 1 end, with(road_columns(roads)))
    local route, err = search(t, exit_desc(2, 1), roads)
    assert(not route and err.code == 'bounded_no_route', tostring(err and err.code))
end)

test('trunks: the path goes round them where it can and clears them where it must', function()
    local trunks = function(x, z) if x == 20 and z >= -2 and z <= 3 then return {trunk = true} end end
    local roads = road(1)
    local t = terrain(flat(1), with(road_columns(roads), trunks))
    local desc = exit_desc(2, 1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    for _, w in ipairs(plan.writes) do assert(not (w.x == 20 and w.z >= -2 and w.z <= 3), 'wrote through a trunk at '..w.z) end
    -- A wall of trunks across the whole survey cannot be avoided: it is cleared (an air write per node).
    local forest = function(x) if x == 20 then return {trunk = true} end end
    t = terrain(flat(1), with(road_columns(roads), forest))
    route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    plan = compose(t, route, ops)
    local clears = 0
    for _, w in ipairs(plan.writes) do if w.x == 20 and w.kind == 'air' then clears = clears + 1 end end
    assert(clears >= 2 * 3, clears)
end)

test('footprint: a corner either way stays connected and a crossing path is refused', function()
    local function path(points) local p = {} for i, q in ipairs(points) do p[i] = {x = q[1], y = q[2] or 1, z = q[3]} end return p end
    local E = {x = 1, z = 0}
    local left = path({{0, 1, 0}, {1, 1, 0}, {2, 1, 0}, {2, 1, 1}, {2, 1, 2}})
    local cells = assert(local_path.footprint(left, E))
    local map = {}
    for _, c in ipairs(cells) do map[c.x..':'..c.z] = c end
    -- East leg is z 0 and 1; north leg is x 1 and 2; they share the corner.
    for _, k in ipairs({'0:0', '0:1', '1:0', '1:1', '2:0', '2:1', '2:2', '1:2'}) do assert(map[k], k) end
    assert(#cells == 8)
    local right = path({{0, 1, 0}, {1, 1, 0}, {2, 1, 0}, {2, 1, -1}, {2, 1, -2}})
    cells = assert(local_path.footprint(right, E))
    map = {}
    for _, c in ipairs(cells) do map[c.x..':'..c.z] = c end
    for _, k in ipairs({'0:0', '0:1', '2:0', '2:1', '2:-1', '2:-2', '3:-1', '3:-2'}) do assert(map[k], k) end
    local loop = path({{0, 1, 0}, {1, 1, 0}, {2, 1, 0}, {2, 1, -1}, {1, 1, -1}, {1, 1, 0}})
    assert(not local_path.footprint(loop, E))
    local jump = path({{0, 1, 0}, {1, 2, 0}, {2, 4, 0}})
    assert(not local_path.footprint(jump, E))
end)

test('composition writes path blocks, cobble stairs and clearance, and the builder lays them', function()
    local function ground(x) return x >= 20 and 2 or 1 end
    local roads = road(2)
    local trunks = function(x, z) if x == 10 and z == 0 then return {trunk = true} end end
    local t = terrain(ground, with(road_columns(roads), trunks))
    local desc = exit_desc(2, 1)
    local route, err, ops = search(t, desc, roads)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    assert(#plan.writes > 0 and #plan.expectations > #plan.writes)
    local world = {}
    local function node_at(x, y, z)
        local k = x..':'..y..':'..z
        if world[k] then return world[k] end
        local col = t.get_column(x, z)
        if col.status ~= 'ok' then return nil end
        local e = col.band[y - col.ground_y]
        if not e then return {name = 'mcl_core:stone', param2 = 0} end
        local name = e.kind == 'air' and 'air' or e.kind == 'replaceable' and e.material or (y == col.ground_y and col.material or 'mcl_core:dirt')
        return {name = name, param2 = 0}
    end
    local queue = {}
    local result
    local job, jerr = build.new(plan, {now = function() return 0 end, after = function(_, fn) queue[#queue + 1] = fn end,
        load = function() end, classify = surface.classify, has_timer = function() return false end, trunks = surface.trunk_nodes,
        access = {get_node = function(p) return node_at(p.x, p.y, p.z) end, has_metadata = function() return false end,
            is_protected = function() return false end},
        write = function(p, node) world[p.x..':'..p.y..':'..p.z] = node end}, function(e) result = e or 'success' end)
    assert(job, jerr and jerr.reason)
    while #queue > 0 do table.remove(queue, 1)() end
    assert(result == 'success', type(result) == 'table' and result.reason or tostring(result))
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then
            local n = world[w.x..':'..w.y..':'..w.z]
            assert(n.name == w.name and n.param2 == w.param2)
        end
    end
    -- Every path cell has three clear nodes above it and the trunk is gone.
    for _, w in ipairs(plan.writes) do
        if w.kind == 'road' then
            for dy = 1, 3 do assert(node_at(w.x, w.y + dy, w.z).name == 'air', 'headroom at '..w.x..','..w.z) end
        end
    end
    -- The builder refuses a path block that a plan has no business writing.
    local bad = {version = 2, owner = 'test', writes = {{x = 0, y = 0, z = 0, kind = 'road', name = NODE, param2 = 0}}, expectations = {}}
    assert(not build.new(bad, {}, function() end))
end)

test('protected ground is never used: a protected line across the survey leaves no route', function()
    local t = terrain(flat(1), with(road_columns(road(1))))
    local base = t.get_column
    t.get_column = function(x, z)
        local c = base(x, z)
        if c.status == 'ok' and x == 20 then
            local copy = {}
            for k, v in pairs(c) do copy[k] = v end
            copy.band = {}
            for o, e in pairs(c.band) do copy.band[o] = {kind = e.kind, material = e.material, protected = true} end
            return copy
        end
        return c
    end
    local route, err = search(t, exit_desc(2, 1), road(1))
    assert(not route and err.code == 'bounded_no_route', tostring(err and err.code))
end)

---------------------------------------------------------------------------- buildings (#250)

-- A town whose core spans x -50..-12, z -50..50; the rectangles are named by their gap to the core.
local function town(structures)
    return {id = 'auto:1:1', core = {x1 = -50, z1 = -50, x2 = -12, z2 = 50}, structures = structures}
end
local function rect(x1, z1, x2, z2) return {x1 = x1, z1 = z1, x2 = x2, z2 = z2} end

test('wall features and in-town rectangles are not buildings; outlying rectangles are', function()
    local list = local_path.buildings(town({
        rect(-55, -5, -50, 5),    -- straddles the core edge (gap 0)
        rect(-40, -10, -30, 0),   -- inside the core
        rect(-11, 0, -7, 5),      -- gap 2
        rect(-6, 0, 0, 5),        -- gap 6 - 1: x1 = -6 is 6 beyond x2 = -12, so gap 6 > 5 -> building
        rect(-8, 10, -3, 15),     -- gap 4 (x1 = -8 is 4 beyond): wall feature
        rect(-7, 20, -1, 25),     -- gap 5: still a wall feature
        rect(40, -4, 48, 6),      -- far east
        rect(-30, 80, -22, 88)})) -- gap 30 to the north
    assert(#list == 3, #list)
    local want = {['-6:0'] = true, ['40:-4'] = true, ['-30:80'] = true}
    for _, r in ipairs(list) do assert(want[r.x1..':'..r.z1], r.x1..':'..r.z1) end
    assert(#local_path.buildings({id = 'x'}) == 0 and #local_path.buildings(town({})) == 0)
end)

test('the building target is the column beside the nearest edge, never inside, never behind or out of reach', function()
    local desc = exit_desc(2, 1) -- east exit; the first natural node is (6, 0)
    local t = assert(local_path.building_target({rect(40, -4, 48, 6)}, desc))
    assert(t.dest == 'building' and t.x == 39 and t.z == 0 and t.rect.x1 == 40, t.x..','..t.z)
    -- The nearer of two; one to the side is approached from its facing edge.
    t = assert(local_path.building_target({rect(40, -4, 48, 6), rect(0, 20, 10, 28)}, desc))
    assert(t.x == 6 and t.z == 19, t.x..','..t.z)
    for _, r in ipairs({rect(40, -4, 48, 6), rect(0, 20, 10, 28), rect(-20, -3, -10, 3), rect(-9, -40, 20, -30)}) do
        local c = local_path.building_target({r}, desc)
        if c then assert(not (c.x >= r.x1 and c.x <= r.x2 and c.z >= r.z1 and c.z <= r.z2), 'target inside') end
    end
    -- Behind the exit and beyond 96 nodes: no target, with a reason.
    local none, why = local_path.building_target({rect(-60, -5, -50, 5), rect(120, 0, 130, 5)}, desc)
    assert(none == nil and why:find('no outlying building', 1, true), tostring(why))
    -- The very first node inside a rectangle is no target either.
    assert(local_path.building_target({rect(0, -3, 12, 3)}, desc) == nil)
end)

test('the destination choice: a repeatable seeded coin flip, with the other as the fallback', function()
    local s = town({rect(60, -4, 68, 6)})
    local roads = road(1)
    local seen = {}
    for i = 1, 40 do
        local desc = exit_desc(2, 1); desc.exit_id = '+x:0:'..i
        local a = assert(local_path.destinations(s, desc, roads, '777'))
        local b = assert(local_path.destinations(s, desc, roads, '777'))
        assert(#a == 2 and a[1].dest ~= a[2].dest and a[1].dest == b[1].dest and a[1].x == b[1].x, 'repeatable, two kinds')
        assert(a[1].dest == 'road' and a[1].x == 39 or a[1].dest == 'building' and a[1].x == 59, a[1].dest)
        seen[a[1].dest] = (seen[a[1].dest] or 0) + 1
    end
    assert(seen.road and seen.building, 'both outcomes occur')
    -- Another world seed or settlement can flip the same exit.
    local flipped = false
    for i = 1, 20 do
        local desc = exit_desc(2, 1); desc.exit_id = '+x:0:'..i
        local a = local_path.destinations(s, desc, roads, '777')
        local b = local_path.destinations(s, desc, roads, '778')
        if a[1].dest ~= b[1].dest then flipped = true end
    end
    assert(flipped)
end)

test('destinations: no main roads means buildings only, no building means the road only, neither says why', function()
    local desc = exit_desc(2, 1)
    local got = assert(local_path.destinations(town({rect(40, -4, 48, 6)}), desc, {}, '1'))
    assert(#got == 1 and got[1].dest == 'building')
    got = assert(local_path.destinations(town({rect(-55, -5, -50, 5)}), desc, road(1), '1'))
    assert(#got == 1 and got[1].dest == 'road' and got[1].x == 39)
    local none, why = local_path.destinations(town({}), desc, {}, '1')
    assert(none == nil and why:find('no built main road', 1, true) and why:find('no outlying building', 1, true), tostring(why))
    -- A building out of reach leaves the road alone.
    got = assert(local_path.destinations(town({rect(150, 0, 160, 5)}), desc, road(1), '1'))
    assert(#got == 1 and got[1].dest == 'road')
end)

-- The terrain as the service sees it: Towns rectangles reported as structures.
local function masked(t, r) return adapter.wrap_terrain(t, {r}) end
-- Cells (as "x:z") of the writes of a plan that are path or stair blocks.
local function written(plan)
    local set = {}
    for _, w in ipairs(plan.writes) do if w.kind == 'road' then set[w.x..':'..w.z] = w end end
    return set
end
local function beside(set, r)
    for k in pairs(set) do
        local x, z = k:match('^(-?%d+):(-?%d+)$'); x, z = tonumber(x), tonumber(z)
        assert(not (x >= r.x1 and x <= r.x2 and z >= r.z1 and z <= r.z2), 'path inside the building at '..k)
        for _, o in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            if x + o[1] >= r.x1 and x + o[1] <= r.x2 and z + o[2] >= r.z1 and z + o[2] <= r.z2 then return true, x, z end
        end
    end
    return false
end

test('a path to a building ends beside its edge, never inside it, and is walkable', function()
    local r = rect(40, -6, 49, 7)
    local t, desc = masked(terrain(flat(1)), r), exit_desc(2, 1)
    local target = assert(local_path.building_target({r}, desc))
    local route, err, ops = search(t, desc, {}, target)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    local set = written(plan)
    assert(beside(set, r), 'ends beside the building')
    for k in pairs(set) do local x = tonumber(k:match('^(-?%d+)')); assert(x <= 39, k) end
    assert(plan.local_path.width == 2 and route.metrics.length >= 30)
    assert(walk.all(cells_of(plan, desc, {}, t)))
    -- The request goal is the target beside the rectangle, at the ground height there.
    assert(route.request.goal.x <= 39)
end)

test('a path to a building on a slope climbs by stairs and ends level with the ground beside it', function()
    local function ground(x) return x < 14 and 1 or x < 30 and 2 or 3 end
    local r = rect(44, -3, 52, 4)
    local t, desc = masked(terrain(ground), r), exit_desc(2, 1)
    local target = assert(local_path.building_target({r}, desc))
    local route, err, ops = search(t, desc, {}, target)
    assert(route, err and err.reason)
    local plan = compose(t, route, ops)
    local set = written(plan)
    local ok, x, z = beside(set, r)
    assert(ok)
    assert(math.abs(set[x..':'..z].y - ground(x)) <= 1, 'ground height beside the building')
    assert(route.metrics.ascent == 2 and walk.all(cells_of(plan, desc, {}, t)))
end)

test('a path to a building goes round main roads and fails when the building is walled in', function()
    local r = rect(60, -4, 69, 5)
    local roads = {}
    for x = 30, 32 do for z = -8, 8 do roads[x..':'..z] = 1 end end
    local t, desc = masked(terrain(flat(1), with(road_columns(roads))), r), exit_desc(2, 1)
    local target = assert(local_path.building_target({r}, desc))
    local route, err, ops = search(t, desc, roads, target)
    assert(route, err and err.reason)
    roads_touched(compose(t, route, ops), roads)
    -- The ring around the building is water on all sides.
    local lake = function(x, z)
        if x >= 58 and x <= 70 and z >= -6 and z <= 7 and not (x >= 60 and x <= 69 and z >= -4 and z <= 5) then return {water = true} end
    end
    t = masked(terrain(flat(1), lake), r)
    route, err = search(t, desc, {}, target)
    assert(not route and err.code == 'bounded_no_route', tostring(err and err.reason))
end)

test('a large building (26 x 46) is approached from the facing edge and the survey covers its target', function()
    local r = rect(60, -20, 85, 25)
    local t, desc = masked(terrain(flat(1), nil, {min_x = -10, max_x = 160, min_y = -50, max_y = 50, min_z = -90, max_z = 90}), r), exit_desc(2, 1)
    local target = assert(local_path.building_target({r}, desc))
    assert(target.x == 59 and target.z == 0)
    local route, err, ops = search(t, desc, {}, target)
    assert(route, err and err.reason)
    assert(beside(written(compose(t, route, ops)), r))
    -- The service surveys from the exit anchor to the target column: the planned mapchunks contain it
    -- and the whole ring cell the search aims at.
    local cfg = {mapgen = 'v7', chunksize = 5, chunk_origin = {x = -32, y = -32, z = -32},
        map_limits = {min_x = -31000, max_x = 31000, min_y = -31000, max_y = 31000, min_z = -31000, max_z = 31000},
        dimension_bounds = {min_x = -31000, max_x = 31000, min_y = -31000, max_y = 31000, min_z = -31000, max_z = 31000},
        safe_generation_bounds = {min_y = -31000, max_y = 31000}}
    local plan = assert(survey.plan({x = 0, y = 1, z = 0}, {x = target.x, y = 1, z = target.z}, cfg))
    local b = plan.chunk_bounds
    assert(target.x >= b.min_x and target.x <= b.max_x and target.z >= b.min_z and target.z <= b.max_z)
end)

test('a malformed building target is refused when the endpoints are resolved', function()
    local ops = plug({})
    local t = terrain(flat(1))
    local prov, err = ops.exit_endpoints(t, exit_desc(2, 1), {x = 39, z = 0, dest = 'building', rect = {x1 = 5}})
    assert(not prov and err.code == 'invalid_endpoint', tostring(err and err.code))
    prov, err = ops.exit_endpoints(t, exit_desc(2, 1), {x = 39, z = 0})
    assert(not prov and err.code == 'invalid_endpoint', 'a plain target must still be a road column')
end)

print('local path tests passed: '..count)
