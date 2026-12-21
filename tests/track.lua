-- SPDX-License-Identifier: GPL-3.0-or-later
-- Tracks (#177): shapes, walkability rules and the bounded search over synthetic terrain.
local raster = dofile('src/raster.lua')
local edges = dofile('src/edges.lua')
local track = dofile('src/track.lua')
local materials = dofile('src/road_materials.lua')
assert(edges.set_raster(raster)); assert(track.set_dependencies(raster, edges))
local COBBLE = materials.default.full
local count = 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if not ok then error('track '..name..': '..tostring(err)) end
    count = count + 1
end

local walk = dofile('tests/track_walk.lua')
local walkable = walk.step
local function flat(x, y, z, name) return {x = x, y = y, z = z, name = name or COBBLE, param2 = 0} end

-- Walk every cell of `ys` (heights along +x) with road cells of the given shape either side.
local function check_walk(ys, road_name)
    local path = {}
    for i, y in ipairs(ys) do path[i] = {x = i, y = y, z = 0} end
    local layout = track.layout(path)
    local cells = {flat(0, ys[1], 0, road_name)}
    for _, q in ipairs(layout) do cells[#cells + 1] = q end
    cells[#cells + 1] = flat(#ys + 1, ys[#ys], 0, road_name)
    for i = 1, #cells - 1 do
        assert(walkable(cells[i], cells[i + 1]) and walkable(cells[i + 1], cells[i]),
            'step '..i..' of '..table.concat(ys, ',')..' is too high')
    end
    return layout
end

test('shapes follow the neighbours: stairs rise away from a lower neighbour, slabs on peaks, blocks elsewhere', function()
    local layout = check_walk({0, 0, 1, 2, 3, 3})
    assert(materials.kind_of(layout[1].name) == 'full' and materials.kind_of(layout[2].name) == 'full')
    -- Climbing +x: the stairs' high half points to +x (param2 1).
    for i = 3, 5 do assert(materials.kind_of(layout[i].name) == 'stair' and layout[i].param2 == 1, i) end
    assert(materials.kind_of(layout[5].name) == 'stair' and materials.kind_of(layout[6].name) == 'full')
    local down = check_walk({3, 3, 2, 1, 0, 0})
    -- Going down +x: the high half points back to -x (param2 3); the cell above a drop is a stair too.
    assert(materials.kind_of(down[2].name) == 'stair' and down[2].param2 == 3)
    assert(materials.kind_of(down[4].name) == 'stair' and down[4].param2 == 3)
    local peak = check_walk({0, 1, 2, 1, 0})
    assert(materials.kind_of(peak[3].name) == 'slab')
    assert(materials.kind_of(check_walk({2, 1, 0, 1, 2})[3].name) == 'full')
    check_walk({0, 1, 1, 2, 2, 1, 1, 0}); check_walk({0, 1, 2, 3, 4, 5, 6, 7, 8})
    check_walk({0, 1, 2, 1, 2, 1, 0}, materials.default.slab)
end)

test('a turn is fine around a flat cell and the stair is entered straight', function()
    -- up, then a turn on the level, then up again
    local path = {{x = 0, y = 0, z = 0}, {x = 1, y = 1, z = 0}, {x = 1, y = 1, z = 1}, {x = 1, y = 2, z = 2}}
    local layout = track.layout(path)
    for i = 1, 3 do assert(walkable(layout[i], layout[i + 1]) and walkable(layout[i + 1], layout[i]), i) end
    assert(track.check(path, {['-1:0'] = 0}, {['1:3'] = 2}))
end)

test('check enforces the walking rules', function()
    local seam, far = {['-1:0'] = 0}, {['6:0'] = 2}
    local good = {{x = 0, y = 0, z = 0}, {x = 1, y = 0, z = 0}, {x = 2, y = 1, z = 0}, {x = 3, y = 2, z = 0}, {x = 4, y = 2, z = 0}, {x = 5, y = 2, z = 0}}
    assert(track.check(good, seam, far))
    local function bad(edit, message)
        local path = {}
        for i, p in ipairs(good) do path[i] = {x = p.x, y = p.y, z = p.z} end
        edit(path)
        local ok = track.check(path, seam, far)
        assert(not ok, message)
    end
    bad(function(p) p[3].y = 3 end, 'a step of two nodes')
    bad(function(p) p[3] = {x = 4, y = 1, z = 0} end, 'a gap')
    bad(function(p) p[4] = {x = 1, y = 0, z = 0} end, 'a reused column')
    bad(function(p) p[1].y = 1 end, 'not level with the road at the start')
    bad(function(p) p[6].y = 3 end, 'not level with the road at the end')
    bad(function(p) table.remove(p, 1) end, 'does not touch the road end')
    bad(function(p) p[6].x = 6 end, 'overlaps the far road')
    -- a turn between two height changes
    local turning = {{x = 0, y = 0, z = 0}, {x = 1, y = 1, z = 0}, {x = 1, y = 2, z = 1}}
    assert(not track.check(turning, {['-1:0'] = 0}, {['1:2'] = 2}))
    local straight = {{x = 0, y = 0, z = 0}, {x = 1, y = 1, z = 0}, {x = 2, y = 2, z = 0}}
    assert(track.check(straight, {['-1:0'] = 0}, {['3:0'] = 2}))
end)

-- Synthetic terrain: ground height by (x, z); `edit` may replace a column.
local function terrain(ground, edit, bounds)
    bounds = bounds or {min_x = -40, max_x = 140, min_z = -80, max_z = 80}
    local cache = {}
    return {bounds = bounds, owner = 'test', get_column = function(x, z)
        if x < bounds.min_x or x > bounds.max_x or z < bounds.min_z or z > bounds.max_z then return {status = 'outside'} end
        local id = x..':'..z
        if cache[id] then return cache[id] end
        local g = ground(x, z)
        local column = edit and edit(x, z, g)
        if not column then
            local band = {}
            for o = -3, 5 do
                band[o] = o <= 0 and {kind = 'natural', material = 'mcl_core:stone', protected = false} or {kind = 'air', protected = false}
            end
            column = {status = 'ok', ground_y = g, material = 'mcl_core:stone', band = band}
        end
        cache[id] = column
        return column
    end}
end
local function seam_at(y)
    local surfaces = {}
    for x = -8, 0 do for z = -1, 1 do surfaces[#surfaces + 1] = {x = x, y = y, z = z} end end
    return {endpoint = {x = 0, y = y, z = 0}, heading = 0, surfaces = surfaces}
end
local function run(job, slice)
    local result
    repeat result = job:step({max_expansions = slice or 1000}) until result.status ~= 'running'
    return result
end
-- Every step between a track cell and its neighbours (the track itself and the road either side) can be walked.
local function assert_walkable(route, seam)
    local t = route.request.track
    local cells, layout = {}, track.layout(t.path)
    for _, p in ipairs(seam.surfaces) do cells[p.x..':'..p.z] = flat(p.x, p.y, p.z) end
    for _, p in ipairs(track.far_columns(t.far)) do cells[p.x..':'..p.z] = flat(p.x, p.y, p.z) end
    for _, q in ipairs(layout) do cells[q.x..':'..q.z] = q end
    for _, q in ipairs(layout) do
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local n = cells[(q.x + d[1])..':'..(q.z + d[2])]
            if n then assert(walk.step(q, n) and walk.step(n, q), 'not walkable at '..q.x..','..q.z) end
        end
    end
end
local function new(t, seam, config)
    config = config or {}
    config.road_material = COBBLE
    local job, err = track.new(t, seam, {x = 1, z = 0}, config)
    assert(job, err and err.reason)
    return job
end
-- The slopes start right at the road end, so ordinary road cannot resume before them.
local function ridge(x) if x <= 4 then return 0 elseif x <= 12 then return x - 4 else return 8 end end
local function mesa_edge(x) if x <= 4 then return 8 elseif x <= 12 then return 12 - x else return 0 end end

test('a climb: level with the road at both ends, one node per step, stairs on the way up', function()
    local seam = seam_at(0)
    local result = run(new(terrain(function(x) return ridge(x) end), seam))
    assert(result.status == 'succeeded', tostring(result.error and result.error.reason))
    local route, t = result.route, result.route.request.track
    assert(#route.centerline == 1 and #route.headings == 0)
    assert(t.path[1].y == 0 and t.path[#t.path].y == 8, t.path[#t.path].y)
    assert(#t.far.headings == 2 and t.far.centerline[1].y == 8)
    local far = track.column_map(track.far_columns(t.far))
    assert(track.check(t.path, track.column_map(seam.surfaces), far))
    assert_walkable(route, seam)
    local stairs = 0
    for _, q in ipairs(track.layout(t.path)) do if materials.kind_of(q.name) == 'stair' then stairs = stairs + 1 end end
    assert(stairs >= 8, stairs)
    assert(track.stats(t.path).climb == 8)
end)

test('a descent', function()
    local seam = seam_at(8)
    local result = run(new(terrain(function(x) return mesa_edge(x) end), seam))
    assert(result.status == 'succeeded', tostring(result.error and result.error.reason))
    local t = result.route.request.track
    assert(t.path[1].y == 8 and t.path[#t.path].y == 0)
    assert_walkable(result.route, seam)
end)

test('a climb and a descent in one track, and a path that has to turn', function()
    -- A short plateau cannot host two ordinary edges, so the track carries on over the drop.
    local seam = seam_at(0)
    local function ground(x) if x <= 4 then return 0 elseif x <= 12 then return x - 4 elseif x <= 15 then return 8 elseif x <= 23 then return 23 - x else return 0 end end
    local result = run(new(terrain(ground), seam))
    assert(result.status == 'succeeded', tostring(result.error and result.error.reason))
    local t = result.route.request.track
    assert_walkable(result.route, seam)
    assert(t.path[#t.path].y == 0 and t.path[#t.path].x >= 22, t.path[#t.path].x)
    assert(track.stats(t.path).climb == 8)
    -- Diagonal slope: the height depends on x + z, so the path must turn between height changes.
    local diag = run(new(terrain(function(x, z) return math.max(0, math.min(6, math.floor((x + z) / 2) - 8)) end), seam_at(0)))
    if diag.status == 'succeeded' then assert_walkable(diag.route, seam_at(0)) end
end)

test('obstacles: water, protected land and unknown ground are avoided or end the search', function()
    local seam = seam_at(0)
    -- A pond right ahead: the path goes round it.
    local pond = function(x, z, g)
        if x >= 2 and x <= 6 and z >= -3 and z <= 3 then return {status = 'water', reason = 'water'} end
    end
    local result = run(new(terrain(function(x) return ridge(x) end, pond), seam))
    assert(result.status == 'succeeded')
    for _, p in ipairs(result.route.request.track.path) do assert(not (p.x >= 2 and p.x <= 6 and p.z >= -3 and p.z <= 3)) end
    -- A protected strip across the whole width: nothing gets through.
    local protected = function(x, z, g)
        if x >= 6 and x <= 7 then
            local band = {}
            for o = -3, 5 do band[o] = {kind = o <= 0 and 'natural' or 'air', material = o <= 0 and 'mcl_core:stone' or nil, protected = true} end
            return {status = 'ok', ground_y = g, material = 'mcl_core:stone', band = band}
        end
    end
    local failed = run(new(terrain(function() return 0 end, protected), seam, {max_expansions = 3000}))
    assert(failed.status == 'failed' and (failed.error.code == 'expansion_budget' or failed.error.code == 'bounded_no_route'))
    -- The same strip left unprotected is no obstacle.
    assert(run(new(terrain(function() return 0 end), seam)).status == 'succeeded')
end)

test('the expansion allowance is respected', function()
    local result = run(new(terrain(function(x) return ridge(x) end), seam_at(0), {max_expansions = 5}))
    assert(result.status == 'failed' and result.error.code == 'expansion_budget' and result.metrics.expansions <= 5)
end)

test('no track without usable road beyond it', function()
    -- The climb leads to a plateau with water straight ahead: two ordinary edges cannot start anywhere.
    local function ground(x) return ridge(x) end
    local blocked = function(x, z, g) if x >= 17 or z >= 60 or z <= -60 then return {status = 'water', reason = 'water'} end end
    local result = run(new(terrain(ground, blocked, {min_x = -40, max_x = 80, min_z = -70, max_z = 70}), seam_at(0), {max_expansions = 4000}))
    assert(result.status == 'failed', result.status)
end)

print('ok - '..count..' track tests')
