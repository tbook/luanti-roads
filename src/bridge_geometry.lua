-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure geometry only. This does not validate terrain or authorize construction.
-- Version 1 plain bridge: a flat 3-wide deck from row 2 to row F-1, where row F
-- is the first far-bank row. See docs/bridges.md (Geometry and Crossing rule).
local bridge = {}
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
local LIMIT = 31000
local MAX_SPAN = 16
local MAX_LEAD = 3
local MAX_EXPECTATIONS = 50000
bridge.MAX_SPAN = MAX_SPAN
-- Two-node plants cleared as a pair (canonical materials, see surface.lua).
local TALL_TOP = {['mcl_flowers:double_fern']='mcl_flowers:double_fern_top',
    ['mcl_flowers:double_grass']='mcl_flowers:double_grass_top'}

local function integer(n)
    return type(n) == 'number' and n == math.floor(n) and math.abs(n) <= LIMIT
end
local function key(x, y, z) return x .. ':' .. y .. ':' .. z end
-- Lava has no surface kind, so it is recognized by name.
local function is_lava(name) return name:find('lava', 1, true) ~= nil end
local WATER = {['mcl_core:water_source']=true, ['mcl_core:water_flowing']=true}
local function is_liquid(p)
    return p.kind == 'water' or WATER[p.name] == true or is_lava(p.name)
end

-- Ragged-bank rule, shared by discovery and evidence. Feed deck rows 2..F-1 in
-- order with ground[side] = true where the deck_y node is natural ground. A lane
-- may be ground from row 2 (near bank) and/or from some row through F-1 (far
-- bank); a ground run that starts after an open row must reach F-1, so ground
-- that ends before the far bank is isolated. A row of ground in all three lanes
-- is a deck row only as one of the first MAX_LEAD rows (near bank running on past
-- row 1), otherwise it is the far bank. Returns a tracker: tracker(ground) checks a row and returns
-- true, or nil and a reason. tracker.cross(ground, center_open) then records the
-- row, where center_open means air or water at deck_y-1 in the centre column.
-- tracker.crossed() is true once some row had no ground in any lane and an open
-- centre column, so a pit or trench narrower than the deck is not a gap.
function bridge.ground_tracker()
    local crossed = false
    -- 0: ground since row 2, 1: open row seen, 2: ground run after an open row.
    local state = {[-1] = 0, [0] = 0, [1] = 0}
    local lead, leading = 0, true
    local tracker = {}
    function tracker.leading() return leading end
    function tracker.cross(ground, center_open)
        if center_open and not (ground[-1] or ground[0] or ground[1]) then crossed = true end
    end
    function tracker.crossed() return crossed end
    setmetatable(tracker, {__call = function(_, ground)
        if ground[-1] and ground[0] and ground[1] then
            -- The near bank may run on past row 1 (landings lie on a 4-node grid): up to
            -- MAX_LEAD all-ground rows at the start are planked over as deck.
            lead = lead + 1
            if not leading or lead > MAX_LEAD then return nil, 'bridge deck row is all ground' end
            return true
        end
        leading = false
        for side = -1, 1 do
            if ground[side] then
                if state[side] == 1 then state[side] = 2 end
            else
                if state[side] == 2 then return nil, 'bridge deck has isolated ground' end
                if state[side] == 0 then state[side] = 1 end
            end
        end
        return true
    end})
    return tracker
end

-- Plants standing at deck_y-1 stay, except the bottom half of a two-node plant:
-- its top half is the node the plank replaces, so the bottom is cleared too.
-- get(x, y, z) returns an observed node {name, param2, has_metadata} or nil.
-- Returns the positions to clear, or nil and a reason when the pair is broken.
function bridge.paired_clears(deck, get, classify)
    local clears = {}
    local function class(p)
        if not p then return nil end
        local ok, c = pcall(classify, {name = p.name, param2 = p.param2}, p.has_metadata)
        return ok and type(c) == 'table' and c or nil
    end
    for _, d in ipairs(deck) do
        local below = class(get(d.x, d.y - 1, d.z))
        if below and below.kind == 'replaceable' and TALL_TOP[below.material] then
            local top = class(get(d.x, d.y, d.z))
            if not top or top.kind ~= 'replaceable' or top.material ~= TALL_TOP[below.material] then
                return nil, 'bridge support invalid'
            end
            clears[#clears + 1] = {x = d.x, y = d.y - 1, z = d.z}
        end
    end
    return clears
end

-- Derive the deck, far-edge points and every node the crossing rule must read
-- from the candidate's landing, direction and span. Never trust a supplied
-- footprint or heading. Each inspected node carries its rule name and row.
function bridge.footprints(candidate)
    if type(candidate) ~= 'table' or candidate.version ~= 1
        or candidate.material ~= 'mcl_core:wood' or candidate.width ~= 3
        or (candidate.kind ~= 'direct' and candidate.kind ~= 'routed')
        or candidate.deck_start_row ~= 2
        or not integer(candidate.deck_y)
        or not integer(candidate.length) or candidate.length < 1 or candidate.length > MAX_SPAN
        or type(candidate.landing) ~= 'table' or not integer(candidate.landing.x)
        or not integer(candidate.landing.y) or not integer(candidate.landing.z)
        or candidate.landing.y ~= candidate.deck_y
        or type(candidate.direction) ~= 'table' then
        return nil, 'invalid bridge geometry'
    end
    local dx, dz = candidate.direction.x, candidate.direction.z
    local heading
    if dx == 1 and dz == 0 then heading = 0
    elseif dx == 0 and dz == 1 then heading = 2
    elseif dx == -1 and dz == 0 then heading = 4
    elseif dx == 0 and dz == -1 then heading = 6
    else return nil, 'invalid bridge direction' end
    if candidate.heading ~= heading then return nil, 'invalid bridge heading' end

    local deck_y, span = candidate.deck_y, candidate.length
    local far_row = span + 2
    local failed = false
    -- Lateral offset is perpendicular to the direction: (-dz, dx), as in dock.
    local function place(row, side, y)
        local x = candidate.landing.x + dx * row - dz * side
        local z = candidate.landing.z + dz * row + dx * side
        if not integer(x) or not integer(z) then failed = true; return nil end
        return {x=x, y=y, z=z}
    end
    local deck, inspect = {}, {}
    local function observe(row, side, y, rule)
        local p = place(row, side, y)
        if p then
            p.rule, p.row, p.side = rule, row, side
            inspect[#inspect + 1] = p
        end
    end
    for row = 2, far_row - 1 do
        for side = -1, 1 do
            local d = place(row, side, deck_y)
            if d then deck[#deck + 1] = d end
            for dy = 0, 3 do observe(row, side, deck_y + dy, 'headroom') end
            observe(row, side, deck_y - 1, 'support')
            for dy = 2, 4 do observe(row, side, deck_y - dy, 'lava') end
        end
        for _, side in ipairs({-2, 2}) do
            observe(row, side, deck_y, 'liquid')
            observe(row, side, deck_y + 1, 'liquid')
        end
    end
    for side = -1, 1 do
        observe(far_row, side, deck_y, 'far_ground')
        observe(far_row, side, deck_y + 1, 'far_air')
    end
    -- P = L + (F+1)·dir and P+4, so the far edge's back cap covers row F.
    local P, P4 = place(far_row + 1, 0, deck_y), place(far_row + 5, 0, deck_y)
    if failed then return nil, 'bridge outside coordinate limits' end
    return {deck=deck, far={P, P4}, inspect=inspect}
end

-- Independently check the crossing rule against observed nodes and return a
-- bounded set of exact expectations plus light-check positions. Missing,
-- protected, or unclassifiable observations fail closed.
function bridge.evidence(candidate, bounds, classify)
    local footprint, why = bridge.footprints(candidate)
    if not footprint then return nil, why end
    local deck_y = candidate.deck_y
    if type(bounds) ~= 'table' or not integer(bounds.min_y) or not integer(bounds.max_y)
        or bounds.min_y > deck_y - 4 or bounds.max_y < deck_y + 4
        or type(classify) ~= 'function' or type(candidate.observations) ~= 'table'
        or #candidate.observations > 200000 then return nil, 'invalid bridge evidence bounds' end
    for _, axis in ipairs({'x', 'z'}) do
        if not integer(bounds['min_' .. axis]) or not integer(bounds['max_' .. axis])
            or bounds['min_' .. axis] > bounds['max_' .. axis] then return nil, 'invalid bridge evidence bounds' end
    end
    local function inside(p)
        return p.x >= bounds.min_x and p.x <= bounds.max_x and p.z >= bounds.min_z and p.z <= bounds.max_z
    end
    for _, list in ipairs({footprint.deck, footprint.far, footprint.inspect}) do
        for _, p in ipairs(list) do
            if not inside(p) then return nil, 'bridge evidence outside bounds' end
        end
    end

    local count = 0
    for k in pairs(candidate.observations) do
        if type(k) ~= 'number' or k ~= math.floor(k) or k < 1 or k > #candidate.observations then
            return nil, 'invalid bridge observation array'
        end
        count = count + 1
    end
    if count ~= #candidate.observations then return nil, 'invalid bridge observation array' end
    local observations = {}
    for _, p in ipairs(candidate.observations) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z)
            or type(p.name) ~= 'string' or not integer(p.param2) or p.param2 < 0 or p.param2 > 255
            or type(p.has_metadata) ~= 'boolean' or type(p.has_timer) ~= 'boolean'
            or type(p.protected) ~= 'boolean' then return nil, 'invalid bridge observation' end
        local id = key(p.x, p.y, p.z)
        if observations[id] then return nil, 'duplicate bridge observation' end
        observations[id] = p
    end

    local selected, selected_index = {}, {}
    -- Writable nodes (deck and headroom) must be unprotected and carry no
    -- metadata or timer. Other reads only need their observed kind.
    local function read(x, y, z, writable)
        local id = key(x, y, z)
        local p = observations[id]
        if not p or (writable and (p.has_metadata or p.has_timer or p.protected)) then return nil end
        local ok, c = pcall(classify, {name=p.name, param2=p.param2}, p.has_metadata)
        if not ok or type(c) ~= 'table' or c.kind ~= p.kind or c.material ~= p.material then return nil end
        if not selected_index[id] then
            if #selected >= MAX_EXPECTATIONS then return nil end
            selected_index[id] = true
            selected[#selected + 1] = {x=x, y=y, z=z, name=p.name, param2=p.param2,
                has_metadata=p.has_metadata, has_timer=p.has_timer, protected=p.protected}
        end
        return p, c
    end

    local ground = {}
    local center_open = {}
    for _, q in ipairs(footprint.inspect) do
        local p, c = read(q.x, q.y, q.z, q.rule == 'headroom')
        if not p then return nil, 'missing or unsafe bridge observation' end
        if q.rule == 'headroom' then
            -- Natural ground is allowed only at deck_y, as a ragged bank column.
            if q.y == deck_y and p.kind == 'natural' then
                ground[q.row] = ground[q.row] or {}
                ground[q.row][q.side] = true
            elseif p.kind ~= 'air' and p.kind ~= 'replaceable' then return nil, 'bridge headroom blocked' end
        elseif q.rule == 'support' then
            -- Plants may stand under the deck. Trunks and leaves are replaceable too
            -- (they carry node_param2) but are never left under or cleared from below it.
            local plant = p.kind == 'replaceable' and c.node_param2 == nil
            if p.kind ~= 'air' and p.kind ~= 'water' and p.kind ~= 'natural' and not plant then
                return nil, 'bridge support invalid'
            end
            -- A deck row counts as crossing a gap only when its centre column
            -- (side 0) is air or water beneath. A single open edge column does
            -- not qualify, so a narrow slot beside solid ground is ordinary ground.
            if q.side == 0 and (p.kind == 'air' or p.kind == 'water') then center_open[q.row] = true end
        elseif q.rule == 'lava' then
            if is_lava(p.name) then return nil, 'bridge lava below deck' end
        elseif q.rule == 'liquid' then
            if is_liquid(p) then return nil, 'bridge liquid beside deck' end
        elseif q.rule == 'far_ground' then
            if p.kind ~= 'natural' then return nil, 'bridge far bank height mismatch' end
        elseif q.rule == 'far_air' then
            if p.kind ~= 'air' and p.kind ~= 'replaceable' then return nil, 'bridge far bank height mismatch' end
        end
    end
    local track = bridge.ground_tracker()
    for row = 2, candidate.length + 1 do
        local ok, reason = track(ground[row] or {})
        if not ok then return nil, reason end
        track.cross(ground[row] or {}, center_open[row])
    end
    if not track.crossed() then return nil, 'bridge has no gap beneath the deck' end
    local clears, cwhy = bridge.paired_clears(footprint.deck, function(x, y, z) return observations[key(x, y, z)] end, classify)
    if not clears then return nil, cwhy end
    -- A cleared plant half is written, so it follows the rules for written nodes.
    for _, c in ipairs(clears) do
        if not read(c.x, c.y, c.z, true) then return nil, 'missing or unsafe bridge observation' end
    end

    local tops = {}
    for _, d in ipairs(footprint.deck) do
        for y = deck_y + 4, bounds.max_y do
            local p = read(d.x, y, d.z, false)
            if not p or p.kind ~= 'air' then return nil, 'bridge light column blocked' end
        end
        tops[#tops + 1] = {x=d.x, y=bounds.max_y, z=d.z}
    end
    return {deck=footprint.deck, far=footprint.far, expectations=selected, light_checks=tops, clears=clears}
end

-- Overlap rules for a direct bridge whose landing is the verified cardinal seam
-- endpoint. Row 1 must be the straight full-cobble cap; the deck starts at row 2
-- and may touch only that cap. Adapted from dock.direct_join.
function bridge.direct_join(candidate, patch)
    local footprint, why = bridge.footprints(candidate)
    if not footprint then return nil, why end
    if candidate.kind ~= 'direct' then return nil, 'not a direct bridge' end
    if type(patch) ~= 'table' or type(patch.endpoint) ~= 'table'
        or patch.endpoint.x ~= candidate.landing.x or patch.endpoint.y ~= candidate.landing.y
        or patch.endpoint.z ~= candidate.landing.z or patch.heading ~= candidate.heading
        or type(patch.surfaces) ~= 'table' or type(patch.preserved) ~= 'table' then
        return nil, 'invalid direct bridge seam'
    end
    local dx, dz = candidate.direction.x, candidate.direction.z
    local surfaces, nodes = {}, {}
    for _, p in ipairs(patch.surfaces) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then
            return nil, 'invalid direct bridge surface'
        end
        surfaces[p.x .. ':' .. p.z] = p
    end
    for _, p in ipairs(patch.preserved) do
        if type(p) ~= 'table' or not integer(p.x) or not integer(p.y) or not integer(p.z) then
            return nil, 'invalid direct bridge node'
        end
        nodes[key(p.x, p.y, p.z)] = p
    end
    local front = {}
    for side = -1, 1 do
        local x = candidate.landing.x + dx - dz * side
        local z = candidate.landing.z + dz + dx * side
        local id = x .. ':' .. z
        local p, n = surfaces[id], nodes[key(x, candidate.landing.y, z)]
        if not p or p.y ~= candidate.landing.y or not n or not materials.is_road_full(n.name)
            or (n.param2 or 0) ~= 0 then return nil, 'direct bridge requires a full road cap' end
        front[id] = true
    end
    for _, p in ipairs(footprint.deck) do
        if surfaces[p.x .. ':' .. p.z] then return nil, 'direct bridge overlaps seam' end
        for _, d in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
            local id = (p.x + d[1]) .. ':' .. (p.z + d[2])
            if surfaces[id] and not front[id] then return nil, 'direct bridge touches seam beyond cap' end
        end
    end
    return true
end

return bridge
