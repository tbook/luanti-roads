-- SPDX-License-Identifier: GPL-3.0-or-later
-- Tracks (#177): a one-node-wide path that carries a stalled road through terrain
-- too steep for a three-wide road, and hands over to an ordinary road again.
--
-- A track starts beside the end of the current road (level with it), moves one
-- node at a time in the four cardinal directions, changes height by at most one
-- node per step, and ends on natural ground where two ordinary road edges can be
-- laid (the "far road"). Pure geometry plus a bounded, resumable search; surveying,
-- composition, construction and persistence live elsewhere.
--
-- Walking rules (both directions, no jumping): the first and last cells are level
-- with the adjoining road, and a path never turns between two height changes (so
-- every stair is entered straight on). Shapes then follow from the neighbours
-- along the path (see track.layout).
local track = {}
local raster, edges
local materials = dofile((debug.getinfo(1, 'S').source:match('^@(.*)[/\\]') or '.') .. '/road_materials.lua')

track.MAX_AHEAD = 96     -- nodes along the preferred direction, from the road end
track.MAX_SIDE = 64      -- nodes to either side
track.MAX_BACK = 24      -- nodes behind the road end (a switchback may swing back)
track.MIN_ADVANCE = 16   -- the far road starts at least this far ahead
track.MAX_PATH = 400

function track.set_dependencies(raster_module, edges_module)
    raster, edges = raster_module, edges_module
    return true
end

local DIRS = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}}
local HEADINGS = {{1, 0}, {1, 1}, {0, 1}, {-1, 1}, {-1, 0}, {-1, -1}, {0, -1}, {1, -1}}
local function integer(n) return type(n) == 'number' and n == math.floor(n) and math.abs(n) <= 31000 end
local function point(p) return type(p) == 'table' and integer(p.x) and integer(p.y) and integer(p.z) end
local function key2(x, z) return x .. ':' .. z end
local function copy(v)
    if type(v) ~= 'table' then return v end
    local r = {}
    for k, x in pairs(v) do r[k] = copy(x) end
    return r
end
local function failure(code, reason) return {code = code, reason = reason} end

-- Columns of a list of surfaces as a map "x:z" -> y.
function track.column_map(surfaces)
    local map = {}
    for _, p in ipairs(surfaces or {}) do map[key2(p.x, p.z)] = p.y end
    return map
end

-- Validate a path against the road on either side. `seam` and `far` map "x:z" to
-- the surface height of the road before and after the track. Returns true, or nil
-- and a reason. Used by the search, composition and the builder alike.
function track.check(path, seam, far)
    if type(path) ~= 'table' or #path < 1 or #path > track.MAX_PATH then return nil, 'invalid track length' end
    local seen = {}
    for i, p in ipairs(path) do
        if not point(p) then return nil, 'invalid track cell' end
        local k = key2(p.x, p.z)
        if seen[k] or seam[k] or far[k] then return nil, 'track reuses or overlaps a column' end
        seen[k] = true
        local q = path[i - 1]
        if q and (math.abs(p.x - q.x) + math.abs(p.z - q.z) ~= 1 or math.abs(p.y - q.y) > 1) then
            return nil, 'track is not one node per step with at most one node of height change'
        end
    end
    for i = 2, #path - 1 do
        local a, b, c = path[i - 1], path[i], path[i + 1]
        if a.y ~= b.y and b.y ~= c.y and (b.x - a.x ~= c.x - b.x or b.z - a.z ~= c.z - b.z) then
            return nil, 'track turns between two height changes'
        end
    end
    -- Every contact with the road is level, so no step exceeds half a node whatever
    -- shapes the road uses there; both ends touch the road they join.
    local function contact(p, road)
        local touches = false
        for _, d in ipairs(DIRS) do
            local y = road[key2(p.x + d[1], p.z + d[2])]
            if y ~= nil then
                if y ~= p.y then return nil end
                touches = true
            end
        end
        return touches
    end
    for i, p in ipairs(path) do
        local s, f = contact(p, seam), contact(p, far)
        if s == nil or f == nil then return nil, 'track meets the road at another height' end
        if i == 1 and not s then return nil, 'track does not start at the road end' end
        if i == #path and not f then return nil, 'track does not reach the far road' end
    end
    return true
end

-- Shapes of the cells of a path, in cobble names for road_materials.skin. The
-- neighbours along the path decide: only the previous cell lower, a stair that
-- rises away from it; only the next lower, a stair that rises away from the next
-- (so it falls toward it); both lower, a slab; otherwise a full block. The ends
-- count as level. With a straight path at height changes every step is at most
-- half a node.
function track.layout(path)
    local cobble = materials.default
    local param2 = {['1:0'] = 1, ['0:1'] = 0, ['-1:0'] = 3, ['0:-1'] = 2}
    local result = {}
    for i, p in ipairs(path) do
        local a, b = path[i - 1], path[i + 1]
        local before, after = a and a.y < p.y, b and b.y < p.y
        local q = {x = p.x, y = p.y, z = p.z}
        if before and after then
            q.name, q.param2 = cobble.slab, 0
        elseif before or after then
            local from = before and a or b
            q.name, q.param2 = cobble.stair, param2[(p.x - from.x) .. ':' .. (p.z - from.z)]
        else
            q.name, q.param2 = cobble.full, 0
        end
        result[i] = q
    end
    return result
end

-- Length and height range of a path, for status and counters.
function track.stats(path)
    local low, high = math.huge, -math.huge
    for _, p in ipairs(path) do low, high = math.min(low, p.y), math.max(high, p.y) end
    return {length = #path, climb = #path > 0 and high - low or 0}
end

-- Raster columns of the far road: the swept footprint of its edges.
function track.far_columns(far)
    local list = {}
    for i = 1, #far.headings do
        local edge = raster.segment(far.centerline[i], far.centerline[i + 1])
        if not edge then return nil end
        for _, p in ipairs(edge.columns) do list[#list + 1] = p end
    end
    return list
end

-- Two ordinary edges from R along (or within 45 degrees of) the preferred
-- direction, without a start seam. Returns {centerline, headings} or nil.
local function resume(terrain, R, heading, config)
    local cfg = {weights = config.weights, road_material = config.road_material}
    for _, d1 in ipairs({0, 1, -1}) do
        local h1 = (heading + d1) % 8
        local e1 = edges.evaluate(terrain, R, {i = 0, j = 0, heading = nil}, h1, cfg)
        if e1.ok then
            for _, d2 in ipairs({0, 1, -1}) do
                local h2 = (h1 + d2) % 8
                local e2 = edges.evaluate(terrain, R, e1.next_state, h2, cfg)
                if e2.ok then
                    local line = {{x = R.x, y = R.y, z = R.z}}
                    for _, h in ipairs({h1, h2}) do
                        local d, last = HEADINGS[h + 1], line[#line]
                        local x, z = last.x + 4 * d[1], last.z + 4 * d[2]
                        line[#line + 1] = {x = x, y = terrain.get_column(x, z).ground_y, z = z}
                    end
                    return {centerline = line, headings = {h1, h2}}
                end
            end
        end
    end
    return nil
end

-- The search job. `seam` is the start seam patch, `preferred` the road's cardinal
-- preferred direction. config: road_material, weights, max_expansions. The job has
-- the planner's step(slice, clock) interface; a successful result carries a route
-- ready for plans.compose (a single-point centerline plus request.track).
function track.new(terrain, seam, preferred, config)
    if not raster or not edges then return nil, failure('invalid_config', 'track dependencies are missing') end
    if type(terrain) ~= 'table' or type(terrain.get_column) ~= 'function' or type(seam) ~= 'table'
        or type(seam.surfaces) ~= 'table' or not point(seam.endpoint) or type(preferred) ~= 'table'
        or math.abs(preferred.x) + math.abs(preferred.z) ~= 1 then
        return nil, failure('invalid_config', 'track search needs terrain, a seam and a cardinal direction')
    end
    config = config or {}
    local limit = config.max_expansions or 12000
    local E, d = seam.endpoint, preferred
    local base_heading
    for i, h in ipairs(HEADINGS) do if h[1] == d.x and h[2] == d.z then base_heading = i - 1 end end
    local road = track.column_map(seam.surfaces)

    -- A column is usable when a road surface at y passes every ordinary road check
    -- (water, protection, support, headroom, at most two nodes of cut or fill).
    local usable_cache = {}
    local function usable(x, y, z)
        local id = x .. ':' .. y .. ':' .. z
        local v = usable_cache[id]
        if v == nil then
            v = edges.check_surfaces(terrain, {{x = x, y = y, z = z}}, config.road_material) and true or false
            usable_cache[id] = v
        end
        return v
    end
    -- A cell beside the old road must be level with it.
    local function level_with_road(x, y, z)
        for _, o in ipairs(DIRS) do
            local ry = road[key2(x + o[1], z + o[2])]
            if ry ~= nil and ry ~= y then return false end
        end
        return true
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
    local function advance(x, z) return (x - E.x) * d.x + (z - E.z) * d.z end
    -- Not admissible: progress along the road direction counts as much as the cost of a step, which keeps
    -- the search aimed ahead instead of fanning out over the whole foot of a slope.
    local best = {}
    local function offer(x, y, z, g, parent, change)
        local id = x .. ':' .. y .. ':' .. z .. ':' .. change
        if best[id] and best[id] <= g then return end
        best[id] = g
        push({x = x, y = y, z = z, g = g, f = g - advance(x, z), parent = parent, change = change})
    end
    -- Start cells: free neighbours of the road end, level with the road there.
    for _, q in ipairs(seam.surfaces) do
        if math.abs(q.x - E.x) <= 1 and math.abs(q.z - E.z) <= 1 then
            for _, o in ipairs(DIRS) do
                local x, z = q.x + o[1], q.z + o[2]
                if road[key2(x, z)] == nil and level_with_road(x, q.y, z) and usable(x, q.y, z) then
                    offer(x, q.y, z, 1, nil, 0)
                end
            end
        end
    end

    local self = {metrics = {expansions = 0}}
    local done
    local function finish(status, err, route)
        done = {status = status, metrics = {expansions = self.metrics.expansions}, error = err, route = route}
        return done
    end
    local resumed = {}
    -- Is p a place where the ordinary road can take over? Returns the route or nil.
    local function handover(p)
        local g = terrain.get_column(p.x, p.z)
        local parent, grand = p.parent, p.parent and p.parent.parent
        if p.change ~= 0 or advance(p.x, p.z) < track.MIN_ADVANCE or p.y ~= g.ground_y
            or (parent and parent.y ~= p.y) or (grand and grand.y ~= p.y) then return nil end
        local id = key2(p.x, p.z)
        if resumed[id] ~= nil then return nil end
        resumed[id] = false
        local far = resume(terrain, {x = p.x, y = p.y, z = p.z}, base_heading, config)
        if not far then return nil end
        local columns = track.far_columns(far)
        if not columns then return nil end
        local far_map = track.column_map(columns)
        local path = {}
        local q = p
        while q do table.insert(path, 1, {x = q.x, y = q.y, z = q.z}); q = q.parent end
        while #path > 0 and far_map[key2(path[#path].x, path[#path].z)] do path[#path] = nil end
        if #path == 0 or not track.check(path, road, far_map) then return nil end
        resumed[id] = true
        local start = {x = E.x, y = E.y, z = E.z}
        local ground = {requested = {x = E.x, y = E.y + 0.5, z = E.z}, ground = copy(start), resolved = copy(start)}
        local stats = track.stats(path)
        return {request = {start = copy(start), goal = copy(start), start_heading = seam.heading, start_seam = copy(seam),
                track = {version = 1, path = path, far = far},
                provenance = {start = {origin = 'growth_seam', requested = ground.requested, ground = copy(start), resolved = copy(start)},
                    goal = ground}},
            centerline = {copy(start)}, headings = {}, cost = p.g, metrics = {length = stats.length, climb = stats.climb},
            parameters = {weights = copy(config.weights), road_material = config.road_material}}
    end

    function self:cancel()
        if not done then finish('cancelled', failure('cancelled', 'search cancelled')) end
        return done
    end
    function self:step(slice, clock)
        if done then return done end
        local used = 0
        while used < slice.max_expansions do
            if #heap == 0 then return finish('failed', failure('bounded_no_route', 'no track found')) end
            if slice.deadline and clock and clock() >= slice.deadline then break end
            if self.metrics.expansions >= limit then
                return finish('failed', failure('expansion_budget', 'track search allowance exhausted'))
            end
            local p = pop()
            if best[p.x .. ':' .. p.y .. ':' .. p.z .. ':' .. p.change] == p.g then
                self.metrics.expansions = self.metrics.expansions + 1; used = used + 1
                local route = handover(p)
                if route then return finish('succeeded', nil, route) end
                for i, o in ipairs(DIRS) do
                    local x, z = p.x + o[1], p.z + o[2]
                    local a = advance(x, z)
                    local side = math.abs((x - E.x) * d.z - (z - E.z) * d.x)
                    if road[key2(x, z)] == nil and a >= -track.MAX_BACK and a <= track.MAX_AHEAD and side <= track.MAX_SIDE then
                        local col = terrain.get_column(x, z)
                        for dy = -1, 1 do
                            local y = p.y + dy
                            -- A height change follows a height change only in a straight line.
                            if (dy == 0 or p.change == 0 or p.change == i) and level_with_road(x, y, z) and usable(x, y, z) then
                                local cost = 1 + 0.5 * math.abs(dy) + math.abs(y - col.ground_y)
                                offer(x, y, z, p.g + cost, p, dy ~= 0 and i or 0)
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

return track
