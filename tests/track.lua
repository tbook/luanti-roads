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

-- Footbridges (#179). Local coordinates (u along the preferred direction, v to its left) are mapped onto the
-- world for each of the four directions. A column's ground comes from ground(u), a gap or water from `kind`.
local DIRECTIONS = {{x = 1, z = 0}, {x = -1, z = 0}, {x = 0, z = 1}, {x = 0, z = -1}}
local WIDE = {min_x = -140, max_x = 140, min_z = -140, max_z = 140}
-- A level road at height 0 to a gap or water from u = from to u = from + width - 1, then level or sloping ground.
local function bridged(d, spec)
    local function local_of(x, z) return x * d.x + z * d.z, -x * d.z + z * d.x end
    local function ground(x, z)
        local u = local_of(x, z)
        if u >= spec.from and u < spec.from + spec.width then return spec.water and -3 or -12 end
        if u < spec.from then return spec.before and spec.before(u) or 0 end
        return spec.after and spec.after(u - spec.from - spec.width) or spec.far or 0
    end
    local edit = function(x, z, g)
        local u = local_of(x, z)
        if spec.water and u >= spec.from and u < spec.from + spec.width then return {status = 'water', reason = 'water', ground_y = g} end
        if spec.structure and u == spec.structure then return {status = 'structure', reason = 'existing road footprint'} end
    end
    local seam = {endpoint = {x = 0, y = spec.seam_y or 0, z = 0}, heading = 0, surfaces = {}}
    for u = -8, 0 do for v = -1, 1 do
        seam.surfaces[#seam.surfaces + 1] = {x = u * d.x - v * d.z, y = spec.seam_y or 0, z = u * d.z + v * d.x}
    end end
    -- The world under the deck: water up to y = -1 over water, otherwise open air.
    local reads = {count = 0}
    local function deck_read(x, y, z)
        reads.count = reads.count + 1
        local u = local_of(x, z)
        if spec.read then local e = spec.read(u, y); if e ~= nil then return e or nil end end
        if u >= spec.from and u < spec.from + spec.width and y <= -1 and spec.water then
            return {kind = 'water', material = 'mcl_core:water_source', protected = false}
        end
        return {kind = 'air', protected = false}
    end
    return terrain(ground, edit, WIDE), seam, deck_read, reads
end
local function bridge_job(d, spec, config)
    local t, seam, deck_read, reads = bridged(d, spec)
    config = config or {}
    config.road_material = COBBLE
    if not spec.no_read then config.deck_read = deck_read end
    local job, err = track.new(t, seam, d, config)
    assert(job, err and err.reason)
    return job, seam, reads
end
-- The deck cells of a result, the cells before and after, and the checks every footbridge must pass.
local function deck_of(result, seam)
    assert(result.status == 'succeeded', tostring(result.error and result.error.reason))
    local route = result.route
    local path = route.request.track.path
    local first, last
    for i, c in ipairs(path) do if c.deck then first = first or i; last = i end end
    assert(first, 'the track has no footbridge')
    local y = path[first].y
    for i = first, last do
        local c = path[i]
        assert(c.deck and c.y == y, 'a deck cell is level')
        assert(i == first or (c.x - path[i - 1].x == path[first].x - path[first - 1].x
            and c.z - path[i - 1].z == path[first].z - path[first - 1].z), 'the deck is straight')
        for dy = -1, 3 do assert(route.deck_nodes[c.x..':'..(c.y + dy)..':'..c.z], 'the nodes under and over the deck are kept') end
    end
    assert(path[first - 1].y == y and path[last + 1].y == y, 'the deck is flush with the cells before and after it')
    assert(track.check(path, track.column_map(seam.surfaces), track.column_map(track.far_columns(route.request.track.far))))
    return path, first, last
end

test('a footbridge crosses a gap in each of the four directions, flush with both banks', function()
    for _, d in ipairs(DIRECTIONS) do
        local job, seam = bridge_job(d, {from = 6, width = 10})
        local result = run(job)
        local path, first, last = deck_of(result, seam)
        assert(last - first + 1 == 10 and path[first].y == 0, 'ten deck nodes at bank height '..d.x..','..d.z)
        assert(track.stats(path).deck == 10)
    end
end)

test('a footbridge crosses water, and may be the full length of 32 nodes but no more', function()
    local d = DIRECTIONS[1]
    local job, seam = bridge_job(d, {from = 6, width = 32, water = true})
    local path, first, last = deck_of(run(job), seam)
    assert(last - first + 1 == 32)
    assert(path[first].deck and run((bridge_job(d, {from = 6, width = 33, water = true}, {max_expansions = 4000}))).status == 'failed')
    assert(run((bridge_job(d, {from = 6, width = 33}, {max_expansions = 4000}))).status == 'failed', 'a 33-node gap is too wide')
end)

test('the banks may differ in slope: the track climbs after the gap and descends before it', function()
    local d = DIRECTIONS[1]
    -- Climbing away from the far bank.
    local job, seam = bridge_job(d, {from = 6, width = 9, after = function(k) return math.min(k, 5) end})
    local path, first, last = deck_of(run(job), seam)
    assert(path[#path].y == 5 and path[first].y == 0)
    -- Descending to the near bank: the road is at height 4 and the ground steps down to the gap's edge.
    local down, dseam = bridge_job(d, {from = 10, width = 9, seam_y = 4, before = function(u) return math.max(0, math.min(4, -u + 6)) end})
    local dpath, dfirst = deck_of(run(down), dseam)
    assert(dpath[1].y == 4 and dpath[dfirst].y == 0 and dpath[dfirst - 1].y == 0)
end)

test('no footbridge without a far bank, without readable nodes or beside another road', function()
    local d = DIRECTIONS[1]
    local wide = bridge_job(d, {from = 6, width = 60}, {max_expansions = 3000})
    local reads = select(3, bridge_job(d, {from = 6, width = 60}))
    assert(run(wide).status == 'failed' and reads.count == 0, 'the survey rules a run out before any node is read')
    assert(run((bridge_job(d, {from = 6, width = 9, no_read = true}, {max_expansions = 3000}))).status == 'failed', 'no reader, no footbridge')
    assert(run((bridge_job(d, {from = 6, width = 9, read = function() return false end}, {max_expansions = 3000}))).status == 'failed', 'unreadable nodes')
    -- Another road's columns (reported as structure) cannot be crossed.
    assert(run((bridge_job(d, {from = 6, width = 9, structure = 10}, {max_expansions = 3000}))).status == 'failed')
end)

test('protected, built-over or blocked deck cells stop a footbridge', function()
    local d = DIRECTIONS[1]
    local function fails(read)
        return run((bridge_job(d, {from = 6, width = 9, read = read}, {max_expansions = 3000}))).status == 'failed'
    end
    local function entry(kind, protected) return {kind = kind, material = kind == 'air' and nil or 'x', protected = protected or false} end
    -- The track may climb a little before it bridges, so a role (-1 below the deck, 0 the plank spot, 1 to 3
    -- headroom) is blocked at every height the deck could have: the node at `role` above any of -2 to 2.
    local function role(r, y) return y >= r - 2 and y <= r + 2 end
    assert(fails(function(u, y) if u == 10 and role(0, y) then return entry('air', true) end end), 'a protected plank spot')
    assert(fails(function(u, y) if u == 10 and role(1, y) then return entry('air', true) end end), 'protected headroom')
    assert(fails(function(u, y) if u == 11 and role(2, y) then return entry('obstacle') end end), 'a structure in the headroom')
    assert(fails(function(u, y) if u == 11 and role(3, y) then return entry('replaceable') end end), 'a plant in the headroom')
    assert(fails(function(u, y) if u == 8 and role(0, y) then return entry('obstacle') end end), 'something where the plank goes')
    assert(fails(function(u, y) if u == 8 and role(-1, y) then return entry('air', true) end end), 'protected below')
    -- The same gap with nothing in the way is crossed at bank height.
    local result = run((bridge_job(d, {from = 6, width = 9})))
    assert(result.status == 'succeeded')
    -- Water in the plank's own place is replaced; water in the headroom is not accepted.
    assert(run((bridge_job(d, {from = 6, width = 9, read = function(u, y) if u == 9 and y == 0 then return entry('water') end end}))).status == 'succeeded')
    assert(fails(function(u, y) if u == 9 and role(1, y) then return entry('water') end end), 'water above the deck')
end)

test('the footbridge reads at most MAX_DECK_READS nodes', function()
    local d = DIRECTIONS[1]
    local saved = track.MAX_DECK_READS
    track.MAX_DECK_READS = 12
    local job, _, reads = bridge_job(d, {from = 6, width = 9}, {max_expansions = 3000})
    local result = run(job)
    track.MAX_DECK_READS = saved
    assert(result.status == 'failed' and reads.count <= 12, reads.count)
end)

test('check enforces footbridge geometry', function()
    local seam, far = {['-1:0'] = 0}, {['8:0'] = 0}
    local function path(deck_from, deck_to, ys)
        local p = {}
        for i = 0, 7 do
            p[#p + 1] = {x = i, y = ys and ys[i + 1] or 0, z = 0, deck = (i >= deck_from and i <= deck_to) or nil}
        end
        return p
    end
    assert(track.check(path(2, 5), seam, far))
    assert(not track.check(path(0, 3), seam, far), 'the first cell is not deck')
    assert(not track.check(path(3, 7), seam, far), 'the last cell is not deck')
    assert(not track.check(path(2, 5, {0, 0, 0, 0, 0, 1, 1, 1}), seam, far), 'deck is level with the cell after it')
    local bent = path(2, 5); bent[4] = {x = 3, y = 0, z = 0, deck = true}; bent[5] = {x = 3, y = 0, z = 1, deck = true}
    assert(not track.check(bent, seam, far), 'deck does not bend')
    local odd = path(2, 5); odd[3].deck = 'planks'
    assert(not track.check(odd, seam, far), 'only true marks deck')
    local long = {}
    for i = 0, 40 do long[#long + 1] = {x = i, y = 0, z = 0, deck = (i >= 2 and i <= 38) or nil} end
    assert(not track.check(long, seam, {['41:0'] = 0}), 'more than 32 deck nodes')
    local layout = track.layout(path(2, 5))
    assert(layout[3].deck and layout[5].deck and not layout[1].deck and not layout[7].deck)
end)

print('ok - '..count..' track tests')
