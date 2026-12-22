-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside siting (#196, part of #170). Pure: growth, the site store, players,
-- settlements and the world are all injected, so this runs under plain Lua 5.1.
-- Nothing here writes the world. Any rule that fails skips the building.
--
-- Conventions:
--   leg        an array of centerline points {x, y, z} (a stored segment's centerline)
--   column     {x, y, z, kind}; kind is "road", "bridge", "dock" or "track"
--   candidate  {pos, rotation, rect, road, road_y}: pos is the footprint min corner
--              (pos.y = road_y until the ground is read), rect is the inclusive
--              rotated footprint {x1, z1, x2, z2}, road is the leg point it faces.
--   rect       inclusive {x1, z1, x2, z2}
local sites = {}
local place = dofile((debug.getinfo(1, 'S').source:match('^@(.*)[/\\]') or '.') .. '/roadside_place.lua')

-- Placeholder numbers, kept in one place.
sites.CONSTANTS = {
    SPACING_MIN = 200,               -- D = SPACING_MIN + hash % (SPACING_MAX - SPACING_MIN + 1)
    SPACING_MAX = 320,
    FRACTIONS = {0.25, 0.40, 0.55},  -- leg points, as fractions of the leg's horizontal length
    SETBACK_MIN = 5,                 -- free nodes between the road edge and the footprint
    SETBACK_MAX = 7,
    ROAD_HALF_WIDTH = 1,             -- road columns lie within this many nodes of the centerline
    YARD = 2,                        -- LV yard around the footprint
    VOLUME_MARGIN = 36,              -- horizontal reach of the LV volume past the footprint (about 80 nodes for a 9 wide hut)
    ROAD_COLUMN_LIMIT = 4096,        -- road columns read per query before the caller skips
    PLAYER_RADIUS = 24,
    WORLD_LIMIT = 31000,
    GROUND_SPREAD = 4,
    GROUND_ROAD_DELTA = 3,
    PROTECT_MARGIN = 1,
}
local C = sites.CONSTANTS

-- Stable 32-bit string hash: djb2 plus the final mixing road_materials uses, so ids that
-- differ in one character still spread over a small modulus. Same text, same number.
function sites.hash(text)
    local m = 4294967296
    local h = 5381
    for i = 1, #text do h = (h * 33 + text:byte(i)) % m end
    for _ = 1, 2 do
        h = (h + math.floor(h / 65536)) % m
        h = (h * 40503 + 9461) % m
    end
    return h
end

local function expand(rect, m)
    return {x1 = rect.x1 - m, z1 = rect.z1 - m, x2 = rect.x2 + m, z2 = rect.z2 + m}
end
local function inside(rect, x, z)
    return x >= rect.x1 and x <= rect.x2 and z >= rect.z1 and z <= rect.z2
end
local function rect_distance(rect, p)
    local dx = math.max(rect.x1 - p.x, 0, p.x - rect.x2)
    local dz = math.max(rect.z1 - p.z, 0, p.z - rect.z2)
    return math.sqrt(dx * dx + dz * dz)
end

-- The horizontal box the Living Villages volume is assumed to cover: the footprint
-- plus VOLUME_MARGIN. #197 may replace this with the real volume rect.
function sites.volume_rect(rect, constants)
    return expand(rect, (constants or C).VOLUME_MARGIN)
end

-- Spacing gate for one leg. D is fixed per segment by its hash. `pos` is the leg's
-- reference point (the caller picks it, e.g. the middle of the leg).
-- store_nearest(pos, radius) -> site or nil (nil, err when unreadable), as
--   roadside_store:nearest_within.
-- settlements_nearby(pos, radius) -> true when a town or village lies within radius,
--   false when none does, nil plus a reason when unreadable.
-- Returns true, D when the leg may take a building, else false plus a reason.
function sites.gate(segment_id, pos, store_nearest, settlements_nearby, constants)
    constants = constants or C
    local span = constants.SPACING_MAX - constants.SPACING_MIN + 1
    local d = constants.SPACING_MIN + sites.hash(segment_id) % span
    -- nearest_within returns site, distance on success, nil when none, and nil plus an error when unreadable.
    local site, info = store_nearest(pos, d)
    if site then return false, "site" end
    if info ~= nil then return false, "store_unreadable" end
    local near = settlements_nearby(pos, d)
    if near == nil then return false, "settlements_unreadable" end
    if near then return false, "settlement" end
    return true, d
end

-- Point on the leg at fraction f of its horizontal length, with the local tangent.
local function leg_point(leg, f)
    local lens, total = {}, 0
    for i = 1, #leg - 1 do
        local dx, dz = leg[i + 1].x - leg[i].x, leg[i + 1].z - leg[i].z
        lens[i] = math.sqrt(dx * dx + dz * dz)
        total = total + lens[i]
    end
    if total == 0 then return nil end
    local target, acc = total * f, 0
    for i = 1, #leg - 1 do
        if lens[i] > 0 and acc + lens[i] >= target then
            local t = (target - acc) / lens[i]
            local a, b = leg[i], leg[i + 1]
            local p = {x = math.floor(a.x + (b.x - a.x) * t + 0.5), y = math.floor(a.y + (b.y - a.y) * t + 0.5),
                z = math.floor(a.z + (b.z - a.z) * t + 0.5)}
            return p, {x = b.x - a.x, z = b.z - a.z}
        end
        acc = acc + lens[i]
    end
    return nil
end

local function sign(v) return v < 0 and -1 or 1 end

-- Rotation that puts the canonical -Z front toward the road. `u` is the cardinal
-- direction from the building toward the road.
local function rotation_for(u)
    if u.z == -1 then return 0 end
    if u.x == -1 then return 90 end
    if u.z == 1 then return 180 end
    return 270
end

-- One candidate for the leg point `p` on the side picked by `u`.
local function place_candidate(p, u, entry, setback)
    local rot = rotation_for(u)
    local size = entry.size
    local w, h = size.x, size.z
    if rot == 90 or rot == 270 then w, h = h, w end
    local gap = setback + C.ROAD_HALF_WIDTH + 1 -- from the centerline to the footprint edge
    local minx, minz
    local eo
    if entry.entrance_kind ~= "object" then eo = place.rotate_offset(size, entry.entrance, rot) end
    if u.z ~= 0 then
        -- Road runs along x here; the footprint sits on the far side of the road.
        if u.z == -1 then minz = p.z + gap else minz = p.z - gap - h + 1 end
        minx = eo and (p.x - eo.x) or (p.x - math.floor(w / 2))
    else
        if u.x == -1 then minx = p.x + gap else minx = p.x - gap - w + 1 end
        minz = eo and (p.z - eo.z) or (p.z - math.floor(h / 2))
    end
    return {
        pos = {x = minx, y = p.y, z = minz},
        rotation = rot,
        rect = {x1 = minx, z1 = minz, x2 = minx + w - 1, z2 = minz + h - 1},
        road = {x = p.x, y = p.y, z = p.z},
        road_y = p.y,
    }
end

-- Candidates for one catalog entry beside a leg: up to 3 leg points x 2 sides.
-- The first side and the diagonal axis come from `hash`, as does the setback.
function sites.candidates(leg, entry, hash)
    local out = {}
    if type(leg) ~= "table" or #leg < 2 or type(entry) ~= "table" or type(entry.size) ~= "table" then return out end
    local first = hash % 2 == 0 and 1 or -1
    local diagonal_axis_z = math.floor(hash / 2) % 2 == 1
    local span = C.SETBACK_MAX - C.SETBACK_MIN + 1
    local setback = C.SETBACK_MIN + math.floor(hash / 4) % span
    for _, f in ipairs(C.FRACTIONS) do
        local p, tangent = leg_point(leg, f)
        if p and (tangent.x ~= 0 or tangent.z ~= 0) then
            -- The normal to the leg; the building sits on side s*n, so the road lies along -s*n.
            local nx, nz = -tangent.z, tangent.x
            for _, s in ipairs({first, -first}) do
                local vx, vz = -s * nx, -s * nz
                local u
                if math.abs(vx) > math.abs(vz) then
                    u = {x = sign(vx), z = 0}
                elseif math.abs(vz) > math.abs(vx) then
                    u = {x = 0, z = sign(vz)}
                elseif diagonal_axis_z then
                    u = {x = 0, z = sign(vz)}
                else
                    u = {x = sign(vx), z = 0}
                end
                out[#out + 1] = place_candidate(p, u, entry, setback)
            end
        end
    end
    return out
end

-- Reason the candidate is skipped, or nil when it may be built.
-- road_columns_fn(rect, limit) -> array of columns, or nil plus "budget" or an error
-- (growth:road_columns). players: array of {x, y, z}.
function sites.reject_reason(candidate, road_columns_fn, players, constants)
    local k = constants or C
    local r = candidate.rect
    if math.abs(r.x1) > k.WORLD_LIMIT or math.abs(r.z1) > k.WORLD_LIMIT
        or math.abs(r.x2) > k.WORLD_LIMIT or math.abs(r.z2) > k.WORLD_LIMIT then
        return "beyond_world"
    end
    for _, p in ipairs(players or {}) do
        if rect_distance(r, p) <= k.PLAYER_RADIUS then return "player" end
    end
    local cols, why = road_columns_fn(sites.volume_rect(r, k), k.ROAD_COLUMN_LIMIT)
    if not cols then return why == "budget" and "road_budget" or "road_unreadable" end
    local yard = expand(r, k.YARD)
    for _, c in ipairs(cols) do
        if c.kind ~= "road" then return "non_plain_road" end
        if inside(yard, c.x, c.z) then return "road_overlap" end
    end
    return nil
end

-- LV protected rectangles for the road columns inside `rect` (the LV volume's
-- horizontal box): one x-run per z, {x0, z0, x1, z1, margin}.
function sites.protected_runs(columns, rect)
    local by_z, zs = {}, {}
    for _, c in ipairs(columns) do
        if inside(rect, c.x, c.z) then
            if not by_z[c.z] then by_z[c.z] = {}; zs[#zs + 1] = c.z end
            by_z[c.z][c.x] = true
        end
    end
    table.sort(zs)
    local runs = {}
    for _, z in ipairs(zs) do
        local xs = {}
        for x in pairs(by_z[z]) do xs[#xs + 1] = x end
        table.sort(xs)
        local x0, prev = xs[1], xs[1]
        for i = 2, #xs + 1 do
            if xs[i] ~= prev + 1 then
                runs[#runs + 1] = {x0 = x0, z0 = z, x1 = prev, z1 = z, margin = C.PROTECT_MARGIN}
                x0 = xs[i]
            end
            prev = xs[i]
        end
    end
    return runs
end

-- Ground check over the footprint. get_column(x, z) -> surface y, class, where class is
-- the table surface.classify returns. is_protected(x, y, z) -> bool (optional).
-- Returns the ground y (lower median of the footprint), or nil plus a reason.
function sites.check_site(candidate, road_y, get_column, is_protected)
    local r = candidate.rect
    local ys = {}
    for x = r.x1, r.x2 do
        for z = r.z1, r.z2 do
            local y, class = get_column(x, z)
            if type(y) ~= "number" then return nil, "unknown" end
            local kind = type(class) == "table" and class.kind or nil
            if kind ~= "natural" and kind ~= "replaceable" then return nil, tostring(kind or "unknown") end
            if is_protected and is_protected(x, y, z) then return nil, "protected" end
            ys[#ys + 1] = y
        end
    end
    table.sort(ys)
    if ys[#ys] - ys[1] > C.GROUND_SPREAD then return nil, "spread" end
    local ground = ys[math.ceil(#ys / 2)]
    if math.abs(ground - road_y) > C.GROUND_ROAD_DELTA then return nil, "grade" end
    return ground
end

return sites
