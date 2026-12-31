-- SPDX-License-Identifier: GPL-3.0-or-later
-- Local paths (#249, #250): a short two-block-wide footpath from a leftover town exit to one of the same
-- town's built main roads, or to the edge of an outlying building of the town (a rectangle published in
-- `structures`; no door, no type). It never grows, never counts as a main road and bridges nothing.
--
-- The path is a line of "primary" cells, one per step, moving in the four cardinal directions and
-- changing height by at most one node per step. Every primary cell has a buddy cell on its left, as
-- seen in the direction it was entered, at the same height; the two together make the width. The
-- first buddy is the neighbouring exit column, so the path starts as wide as the exit's own ramp.
-- Level cells are mcl_core:grass_path; where the ground rises or falls, cobble stairs and slabs
-- (track.layout) keep every step walkable without jumping.
--
-- Walking rule: a height change needs a straight run of three moves around it (two before, two after),
-- so turns, and the side-by-side cells they create, only ever happen on level ground. This is a
-- bounded, resumable search (the planner's step(slice, clock) interface) plus a composer that writes the
-- plan the ordinary builder takes; surveying, scheduling, persistence and construction are the
-- outward service's (src/outward.lua), to which service_ops plugs in.
local local_path = {}
local dir = debug.getinfo(1, 'S').source:match('^@(.*)[/\\]') or '.'
local materials = dofile(dir .. '/road_materials.lua')
local tracks = dofile(dir .. '/track.lua')
local surface = dofile(dir .. '/surface.lua')
local raster, edges

local_path.NODE = 'mcl_core:grass_path'
local_path.MAX_LENGTH = 96        -- primary cells from the exit to the road
local_path.MAX_EXPANSIONS = 20000 -- search states expanded per exit
local_path.TRUNK_COST = 6         -- per cell whose clearance holds a tree trunk: go round where possible
local_path.TURN_COST = 0.3
local_path.WALL_GAP = 5        -- structures this close to the town core (or closer) are wall features, not buildings
local TALL_TOP = {['mcl_flowers:double_fern'] = 'mcl_flowers:double_fern_top',
    ['mcl_flowers:double_grass'] = 'mcl_flowers:double_grass_top'}
local DIRS = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}}
local OPPOSITE = {2, 1, 4, 3}

function local_path.set_dependencies(raster_module, edges_module)
    if type(raster_module) ~= 'table' or type(raster_module.segment) ~= 'function'
        or type(edges_module) ~= 'table' or type(edges_module.check_surfaces) ~= 'function' then return nil end
    raster, edges = raster_module, edges_module
    return true
end

local function key2(x, z) return x .. ':' .. z end
local function integer(n) return type(n) == 'number' and n == math.floor(n) and math.abs(n) <= 31000 end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}
    for k, x in pairs(v) do r[k] = copy(x) end
    return r
end
local function failure(code, reason, position) return {code = code, reason = reason, position = position} end
local function dir_index(d)
    for i, o in ipairs(DIRS) do if o[1] == d.x and o[2] == d.z then return i end end
end
-- The cell on the left of cell (x, z) entered along DIRS[k].
local function buddy_of(x, z, k) return x - DIRS[k][2], z + DIRS[k][1] end

---------------------------------------------------------------------------- main roads and exits

-- Columns of the built main roads of one settlement as a map "x:z" -> surface height: the swept
-- footprint of the stored centreline of every built, non-local operation.
function local_path.road_columns(operations)
    local map = {}
    for _, op in ipairs(operations or {}) do
        local r = type(op) == 'table' and op.kind ~= 'local_path' and op.state == 'built' and op.road
        if type(r) == 'table' and type(r.centerline) == 'table' then
            for i = 1, #r.centerline - 1 do
                local edge = raster.segment(r.centerline[i], r.centerline[i + 1])
                if edge then for _, c in ipairs(edge.columns) do map[key2(c.x, c.z)] = c.y end end
            end
        end
    end
    return map
end

-- The main road column nearest the first natural node beyond an exit (the survey target), or nil and
-- why not. A path of 96 cells cannot reach a road further than 96 nodes away along both axes.
function local_path.target(roads, desc)
    if not next(roads or {}) then return nil, 'this town has no built main road to join' end
    local d = desc.direction
    local sx, sz = desc.anchor.x + d.x * desc.length, desc.anchor.z + d.z * desc.length
    local best
    for k, y in pairs(roads) do
        local x, z = k:match('^(-?%d+):(-?%d+)$')
        x, z = tonumber(x), tonumber(z)
        local dist = (x - sx) ^ 2 + (z - sz) ^ 2
        if not best or dist < best.dist or (dist == best.dist and (x < best.x or (x == best.x and z < best.z))) then
            best = {x = x, y = y, z = z, dist = dist}
        end
    end
    local far = math.abs(best.x - sx) + math.abs(best.z - sz)
    if far > local_path.MAX_LENGTH then
        return nil, 'the nearest main road is ' .. far .. ' nodes away (limit ' .. local_path.MAX_LENGTH .. ')'
    end
    return {x = best.x, z = best.z}
end

-- The outlying buildings of a settlement: its published structure rectangles more than WALL_GAP nodes
-- (Chebyshev gap) from the core. Wall features and in-town rectangles lie within 2 nodes of it.
function local_path.buildings(settlement)
    local list, c = {}, type(settlement) == 'table' and settlement.core
    if type(c) ~= 'table' then return list end
    for _, r in ipairs(settlement.structures or {}) do
        local dx = math.max(c.x1 - r.x2, r.x1 - c.x2, 0)
        local dz = math.max(c.z1 - r.z2, r.z1 - c.z2, 0)
        if math.max(dx, dz) > local_path.WALL_GAP then
            list[#list + 1] = {x1 = r.x1, z1 = r.z1, x2 = r.x2, z2 = r.z2}
        end
    end
    return list
end

-- The building edge nearest the first natural node beyond an exit (the survey target): the column just
-- outside the rectangle, on the side facing that node. Buildings behind the exit are not considered, nor
-- are those further than a path can reach. Returns {x, z, dest = 'building', rect}, or nil and why not.
function local_path.building_target(rects, desc)
    local d = desc.direction
    local sx, sz = desc.anchor.x + d.x * desc.length, desc.anchor.z + d.z * desc.length
    local best
    for _, r in ipairs(rects or {}) do
        local qx, qz = math.min(math.max(sx, r.x1), r.x2), math.min(math.max(sz, r.z1), r.z2)
        local ex, ez = sx - qx, sz - qz
        if (ex ~= 0 or ez ~= 0) and (qx - sx) * d.x + (qz - sz) * d.z >= 0 then
            local x, z = qx, qz
            if math.abs(ex) >= math.abs(ez) then x = qx + (ex > 0 and 1 or -1) else z = qz + (ez > 0 and 1 or -1) end
            local dist = math.abs(x - sx) + math.abs(z - sz)
            if dist <= local_path.MAX_LENGTH and (not best or dist < best.dist
                or (dist == best.dist and (x < best.x or (x == best.x and z < best.z)))) then
                best = {x = x, z = z, dist = dist, rect = r}
            end
        end
    end
    if not best then return nil, 'no outlying building within ' .. local_path.MAX_LENGTH .. ' nodes' end
    return {x = best.x, z = best.z, dest = 'building', rect = copy(best.rect)}
end

-- A repeatable coin from the world seed, the settlement and the exit (no use of math.random).
local function coin(text)
    local h = 0
    for i = 1, #text do h = (h * 31 + text:byte(i)) % 2147483647 end
    local state = h % 2147483646 + 1
    for _ = 1, 8 do state = (state * 48271) % 2147483647 end
    return state / 2147483647 < 0.5
end

-- Where a leftover exit's path may lead, in the order to try: a seeded coin flip puts the main road or the
-- nearest outlying building first, and the other follows as the fallback (the service tries the next
-- candidate only when the search failed, so nothing has been written). Candidates are
-- {x, z, dest = 'road'|'building', rect?}. Returns the list, or nil and why not.
function local_path.destinations(settlement, desc, roads, seed)
    local road, road_why = local_path.target(roads, desc)
    local building, building_why = local_path.building_target(local_path.buildings(settlement), desc)
    if road then road.dest = 'road' end
    if not road and not building then return nil, tostring(road_why) .. '; ' .. tostring(building_why) end
    if not (road and building) then return {road or building} end
    local first, second = road, building
    if coin(tostring(seed) .. '|' .. tostring(settlement.id) .. '|' .. tostring(desc.exit_id)) then first, second = building, road end
    if first.x == second.x and first.z == second.z then return {first} end
    return {first, second}
end

-- Start pairs (primary cell, buddy on its left) in the row just beyond the exit's ramp, nearest the
-- centre first, and the ramp's own columns (with one node to each side), which a path never enters.
local function exit_geometry(desc)
    local d = desc.direction
    local lat = {x = -d.z, z = d.x}
    local a, L = desc.anchor, desc.length
    local offsets = {}
    for _, c in ipairs(desc.columns or {}) do
        offsets[#offsets + 1] = (c.x - a.x) * lat.x + (c.z - a.z) * lat.z
    end
    table.sort(offsets)
    local blocked = {}
    for n = 0, L - 1 do
        for off = offsets[1] - 1, offsets[#offsets] + 1 do
            blocked[key2(a.x + d.x * n + lat.x * off, a.z + d.z * n + lat.z * off)] = true
        end
    end
    local y = desc.profile[L].y
    local starts = {}
    for i = 1, #offsets - 1 do
        if offsets[i + 1] == offsets[i] + 1 then
            local x, z = a.x + d.x * L + lat.x * offsets[i], a.z + d.z * L + lat.z * offsets[i]
            starts[#starts + 1] = {a = {x = x, y = y, z = z}, b = {x = x + lat.x, y = y, z = z + lat.z},
                rank = math.abs(i + 0.5 - (#offsets + 1) / 2)}
        end
    end
    table.sort(starts, function(p, q) if p.rank ~= q.rank then return p.rank < q.rank end return p.a.x + p.a.z < q.a.x + q.a.z end)
    return starts, blocked
end

---------------------------------------------------------------------------- footprint

-- Cells of a path: every primary cell with its shape and its buddy. `path` is a list of {x, y, z}
-- (the arrival direction of the first cell is `heading`, a unit vector). Returns the cells sorted by
-- (x, z), each {x, y, z, name, param2}, or nil and a reason when the path crosses itself or has two
-- height changes side by side.
function local_path.footprint(path, heading)
    local k = dir_index(heading)
    if not k or #path < 1 then return nil, 'invalid path' end
    local shapes = tracks.layout(path)
    local cells, seen = {}, {}
    local function add(x, y, z, shape, role, i)
        local id = key2(x, z)
        local c = cells[id]
        if c then
            -- Two parts of the path meet in a corner: both must be the same level full block.
            if role == 'p' and c.primary then return nil, 'path reuses a column' end
            if c.y ~= y or c.name ~= shape.name or c.param2 ~= shape.param2 or c.name ~= local_path.NODE then
                return nil, 'path overlaps itself'
            end
            c.roles[#c.roles + 1] = {role, i}
            if role == 'p' then c.primary = true end
            return true
        end
        cells[id] = {x = x, y = y, z = z, name = shape.name, param2 = shape.param2, primary = role == 'p', roles = {{role, i}}}
        return true
    end
    local arrival = k
    for i, p in ipairs(path) do
        if i > 1 then
            local q = path[i - 1]
            arrival = dir_index({x = p.x - q.x, z = p.z - q.z})
            if not arrival or (math.abs(p.x - q.x) + math.abs(p.z - q.z) ~= 1) or math.abs(p.y - q.y) > 1 then
                return nil, 'path is not one node per step'
            end
        end
        local shape = shapes[i]
        if shape.name == materials.default.full then shape = {name = local_path.NODE, param2 = 0} end
        local ok, why = add(p.x, p.y, p.z, shape, 'p', i)
        if not ok then return nil, why end
        local bx, bz = buddy_of(p.x, p.z, arrival)
        ok, why = add(bx, p.y, bz, shape, 'b', i)
        if not ok then return nil, why end
    end
    -- Cells of different height side by side must be neighbours along the path.
    local function neighbours(c, n)
        if c.y == n.y then return true end
        for _, a in ipairs(c.roles) do
            for _, b in ipairs(n.roles) do
                if a[1] == b[1] and math.abs(a[2] - b[2]) == 1 then return true end
            end
        end
        return false
    end
    for _, c in pairs(cells) do
        for _, o in ipairs({{1, 0}, {0, 1}}) do
            local n = cells[key2(c.x + o[1], c.z + o[2])]
            if n and not neighbours(c, n) then return nil, 'path touches itself at another height' end
        end
    end
    local list = {}
    for _, c in pairs(cells) do list[#list + 1] = {x = c.x, y = c.y, z = c.z, name = c.name, param2 = c.param2} end
    table.sort(list, function(a, b) if a.x ~= b.x then return a.x < b.x end return a.z < b.z end)
    return list
end

---------------------------------------------------------------------------- search

-- request.provenance.local_path = {direction, starts = {{a, b}...}, blocked, roads, target, rect?}
function local_path.new(terrain, request, config)
    if not raster or not edges then return nil, failure('invalid_config', 'local path dependencies are missing') end
    local lp = type(request) == 'table' and type(request.provenance) == 'table' and request.provenance.local_path
    if type(terrain) ~= 'table' or type(terrain.get_column) ~= 'function' or type(lp) ~= 'table'
        or type(lp.direction) ~= 'table' or not dir_index(lp.direction) or type(lp.starts) ~= 'table'
        or type(lp.roads) ~= 'table' or type(lp.blocked) ~= 'table' or type(lp.target) ~= 'table'
        or not integer(lp.target.x) or not integer(lp.target.z) then
        return nil, failure('invalid_config', 'local path search needs terrain and a resolved exit')
    end
    config = config or {}
    local limit = math.min(config.max_expansions or local_path.MAX_EXPANSIONS, local_path.MAX_EXPANSIONS)
    local roads, blocked, target = lp.roads, lp.blocked, lp.target
    -- A building goal is a rectangle: the path ends beside it. Otherwise it ends beside a road column.
    local rect = lp.rect
    if rect ~= nil and (type(rect) ~= 'table' or not integer(rect.x1) or not integer(rect.x2) or not integer(rect.z1)
        or not integer(rect.z2)) then
        return nil, failure('invalid_config', 'local path building rectangle is malformed')
    end
    local function in_rect(x, z) return x >= rect.x1 and x <= rect.x2 and z >= rect.z1 and z <= rect.z2 end
    local start_dir = dir_index(lp.direction)

    local columns = {}
    local function column(x, z)
        local id = key2(x, z)
        columns[id] = columns[id] or terrain.get_column(x, z)
        return columns[id]
    end
    -- A cell where a path surface at height y passes every ordinary road check, never over an existing
    -- road block, never beside a road at another height. cost: ground distance and trunks to clear.
    local cache = {}
    local function cell(x, y, z)
        local id = x .. ':' .. y .. ':' .. z
        local v = cache[id]
        if v ~= nil then return v or nil end
        v = false
        local k = key2(x, z)
        local c = column(x, z)
        if not blocked[k] and roads[k] == nil and type(c) == 'table' and c.status == 'ok' and integer(c.ground_y)
            and math.abs(y - c.ground_y) <= 1 and not materials.is_road(c.material) then
            local level = true
            for _, o in ipairs(DIRS) do
                local ry = roads[key2(x + o[1], z + o[2])]
                if ry ~= nil and ry ~= y then level = false end
            end
            if level and edges.check_surfaces(terrain, {{x = x, y = y, z = z}}, nil) then
                local trunks = 0
                for ny = y, y + 3 do
                    local e = c.band[ny - c.ground_y]
                    if type(e) == 'table' and e.kind == 'replaceable' and surface.trunk_nodes[e.material] then trunks = 1 end
                end
                v = {cost = math.abs(y - c.ground_y) + trunks * local_path.TRUNK_COST}
            end
        end
        cache[id] = v
        return v or nil
    end
    -- A road block at the same height beside (x, z) that the main road really has there.
    local joined = {}
    local function joins(x, y, z)
        if rect then
            for _, o in ipairs(DIRS) do
                if in_rect(x + o[1], z + o[2]) then return true end
            end
            return false
        end
        for _, o in ipairs(DIRS) do
            local rx, rz = x + o[1], z + o[2]
            local k = key2(rx, rz)
            if roads[k] == y then
                if joined[k] == nil then
                    local c = column(rx, rz)
                    joined[k] = type(c) == 'table' and c.status == 'ok' and c.ground_y == y and materials.is_road_full(c.material)
                end
                if joined[k] then return true end
            end
        end
        return false
    end

    local heap, serial = {}, 0
    local function less(a, b) if a.f ~= b.f then return a.f < b.f end return a.serial < b.serial end
    local function push(v)
        serial = serial + 1; v.serial = serial
        local n = #heap + 1
        while n > 1 do
            local p = math.floor(n / 2)
            if not less(v, heap[p]) then break end
            heap[n], n = heap[p], p
        end
        heap[n] = v
    end
    local function pop()
        local root, last = heap[1], table.remove(heap)
        if #heap > 0 then
            local n = 1
            while n * 2 <= #heap do
                local c = n * 2
                if c < #heap and less(heap[c + 1], heap[c]) then c = c + 1 end
                if not less(heap[c], last) then break end
                heap[n], n = heap[c], c
            end
            heap[n] = last
        end
        return root
    end
    -- Aim at the nearest road column of any main road (or the building): Manhattan distance to the roads, from a two-pass
    -- distance transform over the square a path can reach (no obstacles considered).
    local x1, x2, z1, z2 = math.huge, -math.huge, math.huge, -math.huge
    for _, s in ipairs(lp.starts) do
        x1, x2 = math.min(x1, s.a.x, s.b.x), math.max(x2, s.a.x, s.b.x)
        z1, z2 = math.min(z1, s.a.z, s.b.z), math.max(z2, s.a.z, s.b.z)
    end
    x1, x2, z1, z2 = x1 - local_path.MAX_LENGTH, x2 + local_path.MAX_LENGTH, z1 - local_path.MAX_LENGTH, z2 + local_path.MAX_LENGTH
    local b = terrain.bounds
    if type(b) == 'table' and integer(b.min_x) and integer(b.max_x) and integer(b.min_z) and integer(b.max_z) then
        x1, x2, z1, z2 = math.max(x1, b.min_x), math.min(x2, b.max_x), math.max(z1, b.min_z), math.min(z2, b.max_z)
    end
    local height, far = z2 - z1 + 1, 1e9
    local field = {}
    for i = 1, math.max(0, (x2 - x1 + 1) * height) do field[i] = far end
    if rect then
        for rx = math.max(rect.x1, x1), math.min(rect.x2, x2) do
            for rz = math.max(rect.z1, z1), math.min(rect.z2, z2) do field[(rx - x1) * height + rz - z1 + 1] = 0 end
        end
    else
        for k in pairs(roads) do
            local rx, rz = k:match('^(-?%d+):(-?%d+)$')
            rx, rz = tonumber(rx), tonumber(rz)
            if rx >= x1 and rx <= x2 and rz >= z1 and rz <= z2 then field[(rx - x1) * height + rz - z1 + 1] = 0 end
        end
    end
    for x = x1, x2 do
        for z = z1, z2 do
            local i = (x - x1) * height + z - z1 + 1
            local d = field[i]
            if x > x1 and field[i - height] + 1 < d then d = field[i - height] + 1 end
            if z > z1 and field[i - 1] + 1 < d then d = field[i - 1] + 1 end
            field[i] = d
        end
    end
    for x = x2, x1, -1 do
        for z = z2, z1, -1 do
            local i = (x - x1) * height + z - z1 + 1
            local d = field[i]
            if x < x2 and field[i + height] + 1 < d then d = field[i + height] + 1 end
            if z < z2 and field[i + 1] + 1 < d then d = field[i + 1] + 1 end
            field[i] = d
        end
    end
    local function distance(x, z)
        if x >= x1 and x <= x2 and z >= z1 and z <= z2 then
            local d = field[(x - x1) * height + z - z1 + 1]
            if d < far then return d end
        end
        return math.abs(x - target.x) + math.abs(z - target.z)
    end
    local best = {}
    local function offer(x, y, z, k, run, hold, g, parent, depth)
        local id = x .. ':' .. y .. ':' .. z .. ':' .. k .. ':' .. run .. ':' .. hold
        if best[id] and best[id] <= g then return end
        best[id] = g
        push({x = x, y = y, z = z, k = k, run = run, hold = hold, g = g, parent = parent, depth = depth, id = id,
            f = g + distance(x, z)})
    end

    -- Start cells: the pairs beyond the exit's ramp, level with its last row.
    local started = 0
    for _, s in ipairs(lp.starts) do
        local a, b = cell(s.a.x, s.a.y, s.a.z), cell(s.b.x, s.b.y, s.b.z)
        if a and b then
            started = started + 1
            offer(s.a.x, s.a.y, s.a.z, start_dir, 2, 0, 1 + a.cost + b.cost, nil, 1)
        end
    end
    if started == 0 then return nil, failure('no_start', 'no usable two-block start beyond the exit') end

    local self = {metrics = {expansions = 0}}
    local closest = math.huge -- nearest to a road column any expanded cell came (for the failure reason)
    local done
    local function finish(status, err, route)
        done = {status = status, metrics = {expansions = self.metrics.expansions, states = #heap, heap_peak = serial}, error = err, route = route}
        return done
    end
    -- The route to state p, if it is a valid path.
    local function route_to(p)
        local path, q = {}, p
        while q do table.insert(path, 1, {x = q.x, y = q.y, z = q.z}); q = q.parent end
        if #path > local_path.MAX_LENGTH then return nil end
        local fp = local_path.footprint(path, lp.direction)
        if not fp then return nil end
        local ascent, descent, turns, last = 0, 0, 0, nil
        for i = 2, #path do
            local dy = path[i].y - path[i - 1].y
            if dy > 0 then ascent = ascent + dy elseif dy < 0 then descent = descent - dy end
        end
        q = p
        while q and q.parent do
            if q.parent.k ~= q.k then turns = turns + 1 end
            q = q.parent
        end
        local start, goal = path[1], path[#path]
        return {request = {start = copy(start), goal = copy(goal), provenance = request.provenance},
            centerline = copy(path), headings = {}, cost = p.g, local_path = {path = path, heading = copy(lp.direction)},
            metrics = {length = #path, ascent = ascent, descent = descent, max_grade = (ascent + descent > 0) and 1 or 0,
                turn_count = turns},
            parameters = {road_material = config.road_material}}
    end

    function self:cancel()
        if not done then finish('cancelled', failure('cancelled', 'search cancelled')) end
        return done
    end
    function self:step(slice, clock)
        if done then return done end
        local used = 0
        while used < slice.max_expansions do
            if #heap == 0 then
                return finish('failed', failure('bounded_no_route', 'no local path of at most ' .. local_path.MAX_LENGTH
                    .. ' cells reaches ' .. (rect and 'the building' or 'a main road') .. ' (closest approach ' .. closest .. ' nodes)'))
            end
            if slice.deadline and clock and clock() >= slice.deadline then break end
            if self.metrics.expansions >= limit then
                return finish('failed', failure('bounded_no_route', 'the local path search gave up after ' .. limit
                    .. ' steps (closest approach ' .. closest .. ' nodes)'))
            end
            local p = pop()
            if best[p.id] == p.g then
                self.metrics.expansions = self.metrics.expansions + 1; used = used + 1
                closest = math.min(closest, distance(p.x, p.z))
                local bx, bz = buddy_of(p.x, p.z, p.k)
                if joins(p.x, p.y, p.z) or joins(bx, p.y, bz) then
                    local route = route_to(p)
                    if route then return finish('succeeded', nil, route) end
                end
                if p.depth < local_path.MAX_LENGTH then
                    for k, o in ipairs(DIRS) do
                        if k ~= OPPOSITE[p.k] and (p.hold == 0 or k == p.k) then
                            local x, z = p.x + o[1], p.z + o[2]
                            local nbx, nbz = buddy_of(x, z, k)
                            for dy = -1, 1 do
                                -- A height change is entered and left straight (see the file header).
                                if dy == 0 or (k == p.k and p.run >= 2) then
                                    local y = p.y + dy
                                    local a = cell(x, y, z)
                                    local b = a and cell(nbx, y, nbz)
                                    if a and b then
                                        local cost = 1 + 0.5 * math.abs(dy) + a.cost + b.cost + (k ~= p.k and local_path.TURN_COST or 0)
                                        offer(x, y, z, k, k == p.k and 2 or 1, dy ~= 0 and 2 or math.max(p.hold - 1, 0),
                                            p.g + cost, p, p.depth + 1)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        return {status = 'running', metrics = {expansions = self.metrics.expansions}}
    end
    return self
end

---------------------------------------------------------------------------- composition

-- A plan for the ordinary builder (version 1, no seam, no connector): the path surface, clearance
-- above it, and fill beneath where it stands over low ground. Every surveyed node it relies on is an
-- expectation the builder rechecks. Grass path and cobble shapes are written as they are: nothing is
-- skinned or worn.
function local_path.compose(terrain, route, config)
    local function fail(code, reason, position) return nil, failure(code, reason, position) end
    local lp = type(route) == 'table' and route.local_path
    if type(terrain) ~= 'table' or type(lp) ~= 'table' or type(lp.path) ~= 'table' or #lp.path < 1
        or type(route.request) ~= 'table' or type(route.request.provenance) ~= 'table' then
        return fail('composition_failed', 'route is incomplete')
    end
    local cells, why = local_path.footprint(lp.path, lp.heading)
    if not cells then return fail('composition_failed', why) end
    local writes, expectations = {}, {}
    local counts = {fill_count = 0, clear_count = 0, cut_count = 0}
    for _, cell in ipairs(cells) do
        local col = terrain.get_column(cell.x, cell.z)
        if type(col) ~= 'table' or col.status ~= 'ok' then return fail('composition_failed', 'path terrain unavailable', cell) end
        local g, r = col.ground_y, cell.y
        local first, last = r <= g and r - 1 or g, r + 3
        local edge, beyond = col.band[r + 3 - g], col.band[r + 4 - g]
        if edge and edge.kind == 'replaceable' and TALL_TOP[edge.material]
            and beyond and beyond.kind == 'replaceable' and beyond.material == TALL_TOP[edge.material] then last = r + 4 end
        for y = first, last do
            local entry = col.band[y - g]
            if type(entry) ~= 'table' then return fail('composition_failed', 'missing semantic expectation', {x = cell.x, y = y, z = cell.z}) end
            expectations[#expectations + 1] = {x = cell.x, y = y, z = cell.z, kind = entry.kind, material = entry.material,
                node_param2 = entry.node_param2, protected = entry.protected}
            local kind, material
            if y == r then kind = 'road'
            elseif y > r then kind = 'air'
            elseif r > g and y > g then kind, material = 'fill', col.fill_material or col.material end
            local noop = kind == 'air' and entry.kind == 'air'
                or kind == 'road' and entry.kind == 'natural' and entry.material == cell.name and cell.name == local_path.NODE
                or kind == 'fill' and entry.kind == 'natural' and entry.material == material
            if kind and not noop then
                local w = {x = cell.x, y = y, z = cell.z, kind = kind, material = material}
                if kind == 'road' then w.name, w.param2 = cell.name, cell.param2 end
                writes[#writes + 1] = w
                if kind == 'air' then
                    counts.clear_count = counts.clear_count + 1
                    if entry.kind == 'natural' then counts.cut_count = counts.cut_count + 1 end
                elseif kind == 'fill' then counts.fill_count = counts.fill_count + 1 end
            end
        end
    end
    local function order(a, b)
        if a.x ~= b.x then return a.x < b.x end
        if a.z ~= b.z then return a.z < b.z end
        return a.y < b.y
    end
    table.sort(writes, order); table.sort(expectations, order)
    local metrics = copy(route.metrics or {})
    for k, v in pairs(counts) do metrics[k] = v end
    metrics.write_count = #writes
    local provenance = route.request.provenance
    local first, final = lp.path[1], lp.path[#lp.path]
    return {version = 1, planner_version = 1, raster_version = 1, owner = terrain.owner,
        request = {start = copy(first), goal = copy(final), provenance = {start = copy(provenance.start), goal = copy(provenance.goal)}},
        endpoints = {start = copy(provenance.start), goal = copy(provenance.goal)},
        survey_bounds = copy(terrain.bounds), centerline = copy(route.centerline), headings = {},
        parameters = {road_material = config and config.road_material}, cost = route.cost, metrics = metrics,
        writes = writes, expectations = expectations, local_path = {width = 2, cells = #cells}}
end

---------------------------------------------------------------------------- service plug-ins

-- The three pieces src/outward.lua takes in place of the main road's: endpoint resolution, search and
-- composition. env = {roads(settlement_id) -> map or nil and why, inspect(descriptor) -> true or nil and why}.
function local_path.service_ops(env)
    local ops = {}
    -- The published exit must still match what Towns recorded. The target is either a main road column of
    -- the town (the survey spans exit and target) or the column beside a building rectangle (dest = 'building').
    function ops.exit_endpoints(terrain, desc, target)
        local ok, err = env.inspect(desc)
        if not ok then return nil, err end
        local roads, why = env.roads(desc.settlement_id)
        if not roads then return nil, failure('no_main_road', tostring(why or 'the main roads cannot be read')) end
        local starts, blocked = exit_geometry(desc)
        if #starts == 0 then return nil, failure('invalid_endpoint', 'the exit has no two adjacent columns') end
        local first = starts[1].a
        local ty, rect
        if type(target) == 'table' and target.dest == 'building' then
            rect = target.rect
            if type(rect) ~= 'table' or not integer(rect.x1) or not integer(rect.x2) or not integer(rect.z1)
                or not integer(rect.z2) or rect.x1 > rect.x2 or rect.z1 > rect.z2 then
                return nil, failure('invalid_endpoint', 'the building rectangle is malformed')
            end
            -- Provenance only: the ground beside the building if it is known, else the exit's own height.
            local c = terrain.get_column(target.x, target.z)
            ty = type(c) == 'table' and c.status == 'ok' and integer(c.ground_y) and c.ground_y or first.y
        else
            ty = type(target) == 'table' and roads[key2(target.x, target.z)]
            if not ty then return nil, failure('invalid_endpoint', 'the target is not a main road column') end
        end
        return {start = {requested = copy(first), ground = copy(first), resolved = copy(first)},
            goal = {requested = {x = target.x, y = ty, z = target.z}, ground = {x = target.x, y = ty, z = target.z},
                resolved = {x = target.x, y = ty, z = target.z}},
            local_path = {direction = copy(desc.direction), starts = starts, blocked = blocked, roads = roads,
                target = {x = target.x, z = target.z}, rect = rect and copy(rect) or nil}}
    end
    function ops.new_planner(terrain, request, config) return local_path.new(terrain, request, config) end
    ops.compose = local_path.compose
    return ops
end

return local_path
