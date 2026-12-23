-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn geometry (#227, design in docs/village_spawn.md). Pure: candidate
-- centres beside a road end, the Living Villages planning and emerge boxes, and the
-- filter that drops planned buildings standing on or next to road columns.
local sites = {}

sites.CONSTANTS = {
    AHEAD = 24,          -- stopped end: first candidate, straight ahead
    SIDE_AHEAD = 8,      -- stopped end: second and third candidates are this far ahead ...
    SIDE = 32,           -- ... and this far to the left, then to the right
    DOCK_BACK = 40,      -- dock end: back from the tip along the heading ...
    DOCK_SIDE = 32,      -- ... and to either side
    PLAN_HALF = 40,      -- create_site_plan box half size (as mcl_villages:tool)
    EMERGE_HALF = 160,   -- emerge radius around each candidate
    EMERGE_BELOW = 80,   -- emerge below / above the road end
    EMERGE_ABOVE = 96,
    PLAN_ABOVE = 40,     -- the planner searches down from road y + this
    ROAD_MARGIN = 3,     -- buildings closer than this to a road column are dropped
    READ_HALF = 130,     -- road columns are read this far around a candidate
}
local C = sites.CONSTANTS

local function sign(n) return n < 0 and -1 or 1 end

-- The dominant cardinal of a heading {x, z} (x wins ties), or nil for none.
function sites.cardinal(heading)
    local x = type(heading) == "table" and tonumber(heading.x)
    local z = type(heading) == "table" and tonumber(heading.z)
    if not x or not z or (x == 0 and z == 0) then return nil end
    if math.abs(x) >= math.abs(z) then return {x = sign(x), z = 0} end
    return {x = 0, z = sign(z)}
end

-- Departure axis perpendicular to the arriving road: dominant x gives "NS", else "EW".
function sites.axis_for_heading(heading)
    local f = sites.cardinal(heading)
    if not f then return nil end
    return f.x ~= 0 and "NS" or "EW"
end

-- Candidate centres, in the order they are tried. road_end = {kind, pos, heading}.
function sites.candidates(road_end)
    local f = sites.cardinal(road_end.heading)
    if not f then return nil end
    local l = {x = -f.z, z = f.x}
    local p = road_end.pos
    local function at(a, b, side)
        return {x = p.x + f.x * a + l.x * b * side, y = p.y, z = p.z + f.z * a + l.z * b * side}
    end
    if road_end.kind == "terminal" then
        return {at(-C.DOCK_BACK, C.DOCK_SIDE, 1), at(-C.DOCK_BACK, C.DOCK_SIDE, -1)}
    end
    return {at(C.AHEAD, 0, 1), at(C.SIDE_AHEAD, C.SIDE, 1), at(C.SIDE_AHEAD, C.SIDE, -1)}
end

-- minp, maxp for settlements.create_site_plan (the call takes maxp first).
function sites.plan_box(centre)
    return {x = centre.x - C.PLAN_HALF, y = centre.y - C.PLAN_HALF, z = centre.z - C.PLAN_HALF},
        {x = centre.x + C.PLAN_HALF, y = centre.y + C.PLAN_ABOVE, z = centre.z + C.PLAN_HALF}
end

-- The union of the emerge boxes of all candidates.
function sites.emerge_box(road_end, list)
    local minp = {x = math.huge, y = road_end.pos.y - C.EMERGE_BELOW, z = math.huge}
    local maxp = {x = -math.huge, y = road_end.pos.y + C.EMERGE_ABOVE, z = -math.huge}
    for _, c in ipairs(list) do
        minp.x, minp.z = math.min(minp.x, c.x - C.EMERGE_HALF), math.min(minp.z, c.z - C.EMERGE_HALF)
        maxp.x, maxp.z = math.max(maxp.x, c.x + C.EMERGE_HALF), math.max(maxp.z, c.z + C.EMERGE_HALF)
    end
    return minp, maxp
end

-- Horizontal rect in which road columns are read for one candidate.
function sites.read_rect(centre)
    return {x1 = centre.x - C.READ_HALF, z1 = centre.z - C.READ_HALF, x2 = centre.x + C.READ_HALF, z2 = centre.z + C.READ_HALF}
end

-- Footprint of a planned building: corner pos plus hwidth/hdepth, swapped for 90/270.
function sites.footprint(building, by_name)
    local s = by_name[building.name]
    if not s then return nil end
    local rot = building.rotat == "90" or building.rotat == "270"
    local w, d = rot and s.hdepth or s.hwidth, rot and s.hwidth or s.hdepth
    return {x1 = building.pos.x, z1 = building.pos.z, x2 = building.pos.x + w - 1, z2 = building.pos.z + d - 1}
end

-- Drops buildings whose footprint, widened by the margin, holds a road column.
-- columns = array of {x, z}. Returns kept, dropped_count, tower_dropped. A building
-- of an unknown schematic is dropped.
function sites.filter(plan, schematic_table, columns)
    local by_name, set = {}, {}
    for _, s in ipairs(schematic_table) do by_name[s.name] = s end
    for _, c in ipairs(columns) do set[c.x .. ":" .. c.z] = true end
    local kept, dropped, tower = {}, 0, false
    for _, b in ipairs(plan) do
        local r = sites.footprint(b, by_name)
        local hit = r == nil
        if r and next(set) then
            for x = r.x1 - C.ROAD_MARGIN, r.x2 + C.ROAD_MARGIN do
                for z = r.z1 - C.ROAD_MARGIN, r.z2 + C.ROAD_MARGIN do
                    if set[x .. ":" .. z] then hit = true; break end
                end
                if hit then break end
            end
        end
        if hit then
            dropped = dropped + 1
            if b.name == "belltower" then tower = true end
        else
            kept[#kept + 1] = b
        end
    end
    return kept, dropped, tower
end

function sites.belltower(plan)
    for _, b in ipairs(plan) do if b.name == "belltower" then return b end end
    return nil
end

function sites.key(road_id, revision) return road_id .. "@" .. revision end

-- Stable 32-bit seed from text (djb2).
function sites.seed(text)
    local h = 5381
    for i = 1, #text do h = (h * 33 + text:byte(i)) % 4294967296 end
    return h
end

return sites
