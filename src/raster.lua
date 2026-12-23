-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure geometry for four-node lattice edges. See docs/planner_contract.md.
local raster = {}

local function integer(n)
    return type(n) == "number" and n == n and n ~= math.huge
        and n ~= -math.huge and n == math.floor(n)
end

local function point(p)
    return type(p) == "table" and integer(p.x) and integer(p.y) and integer(p.z)
end

local function key(x, z)
    return x .. ":" .. z
end

local function sort_columns(columns)
    table.sort(columns, function(a, b)
        if a.x ~= b.x then return a.x < b.x end
        if a.z ~= b.z then return a.z < b.z end
        return a.y < b.y
    end)
end

local function failure(code, reason, position)
    return nil, {code = code, reason = reason, position = position}
end

function raster.segment(a, b)
    if not point(a) or not point(b) then
        return failure("invalid_endpoint", "segment endpoints must be integer points")
    end
    local dx, dz = b.x - a.x, b.z - a.z
    if not ((math.abs(dx) == 4 and (math.abs(dz) == 4 or dz == 0))
        or (dx == 0 and math.abs(dz) == 4)) then
        return failure("invalid_endpoint", "segment must be one lattice step")
    end

    local sx = dx == 0 and 0 or dx / 4
    local sz = dz == 0 and 0 or dz / 4
    local footprint = {}
    local function put(px, pz)
        footprint[key(px, pz)] = {x = px, z = pz}
    end
    if sx ~= 0 and sz ~= 0 then
        -- A diagonal edge keeps four nodes per X column or Z row: the centerline
        -- node plus the offsets -1, +1 and +2 across it, a fixed half-node bias.
        -- The bias is anchored to the lower-X endpoint, so a->b and b->a give
        -- identical columns. Along the edge the strip runs from one node beyond
        -- each lattice point (along = -2 .. 10 in X units; the edge spans 8).
        local p = b.x < a.x and b or a
        local s = (b.z - a.z) / (b.x - a.x)
        for x = math.min(a.x, b.x) - 2, math.max(a.x, b.x) + 2 do
            for z = math.min(a.z, b.z) - 2, math.max(a.z, b.z) + 2 do
                local u, w = x - p.x, (z - p.z) * s
                local along, across = u + w, u - w
                -- The +2 offset is dropped at the end caps: there it would stick
                -- out two nodes past the lattice point, opposite the turn.
                local cap = along == -2 or along == 10
                if along >= -2 and along <= 10 and across >= -1 and across <= (cap and 0 or 2) then
                    put(x, z)
                end
            end
        end
    else
        for k = 0, 4 do
            local x, z = a.x + k * sx, a.z + k * sz
            for ox = -1, 1 do
                for oz = -1, 1 do
                    put(x + ox, z + oz)
                end
            end
        end
    end

    local columns = {}
    local length2 = dx * dx + dz * dz
    for _, p in pairs(footprint) do
        local t = ((p.x - a.x) * dx + (p.z - a.z) * dz) / length2
        t = math.max(0, math.min(1, t))
        p.y = math.floor(a.y + t * (b.y - a.y) + 0.5)
        columns[#columns + 1] = p
    end
    sort_columns(columns)
    local length = math.sqrt(length2)
    return {columns = columns, length = length, grade = math.abs(b.y - a.y) / length}
end

-- A terminal landing ends at b, rather than retaining the brush cap beyond
-- the shoreline. Only a cardinal arrival can join the three-wide dock.
function raster.terminal_segment(a, b)
    local segment, err = raster.segment(a, b)
    if not segment then return nil, err end
    local dx,dz=b.x-a.x,b.z-a.z
    if dx~=0 and dz~=0 then
        return failure('invalid_endpoint', 'terminal landing requires a cardinal arrival', b)
    end
    local sx,sz=dx/4,dz/4
    local columns={}
    for _,p in ipairs(segment.columns) do
        if (p.x-b.x)*sx+(p.z-b.z)*sz<=0 then columns[#columns+1]=p end
    end
    segment.columns=columns
    return segment
end

function raster.join(previous, current)
    if type(previous) ~= "table" or type(previous.columns) ~= "table"
        or type(current) ~= "table" or type(current.columns) ~= "table" then
        return failure("invalid_endpoint", "join requires two segment column sets")
    end
    local by_position, columns = {}, {}
    for _, segment in ipairs({previous, current}) do
        for _, p in ipairs(segment.columns) do
            if not point(p) then
                return failure("invalid_endpoint", "join columns must be integer points")
            end
            local k = key(p.x, p.z)
            local old = by_position[k]
            if old and old.y ~= p.y then
                return failure("profile_conflict", "overlapping columns have different heights", p)
            elseif not old then
                local copy = {x = p.x, y = p.y, z = p.z}
                by_position[k] = copy
                columns[#columns + 1] = copy
            end
        end
    end
    sort_columns(columns)
    for _, p in ipairs(columns) do
        -- Checking positive X/Z covers each cardinal pair once, deterministically.
        for _, offset in ipairs({{1, 0}, {0, 1}}) do
            local neighbor = by_position[key(p.x + offset[1], p.z + offset[2])]
            if neighbor and math.abs(p.y - neighbor.y) > 1 then
                return failure("step_height", "adjacent surface rise exceeds one node", p)
            end
        end
    end
    return {columns = columns}
end

return raster
