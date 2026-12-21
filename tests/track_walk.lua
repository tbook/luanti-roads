-- SPDX-License-Identifier: GPL-3.0-or-later
-- Walkability oracle for road cells (x, y, z, name, param2), shared by the track tests. Surface heights are in
-- half nodes as src/road_shapes.lua defines them; a stair's param2 points at its high half (1: +x, 0: +z, 3: -x, 2: -z).
local materials = dofile('src/road_materials.lua')
local FACING = {[1] = {1, 0}, [0] = {0, 1}, [3] = {-1, 0}, [2] = {0, -1}}
local walk = {}

local function height(cell, x, z)
    local kind = materials.kind_of(cell.name)
    if kind == 'full' then return 2 * cell.y + 1 end
    if kind == 'slab' then return 2 * cell.y end
    local f = FACING[cell.param2]
    return 2 * cell.y + ((x * f[1] + z * f[2]) > 0 and 1 or 0)
end

-- Can a player step from a to b (adjacent cells) without jumping: at most half a node at both ends of the shared edge?
function walk.step(a, b)
    local dx, dz = b.x - a.x, b.z - a.z
    assert(math.abs(dx) + math.abs(dz) == 1, 'cells are not adjacent')
    for _, s in ipairs({-1, 1}) do
        local ax, az, bx, bz
        if dx ~= 0 then ax, az, bx, bz = dx, s, -dx, s else ax, az, bx, bz = s, dz, s, -dz end
        if math.abs(height(a, ax, az) - height(b, bx, bz)) > 1 then return false end
    end
    return true
end

-- Every pair of adjacent cells in the map {"x:z" = cell} can be walked in both directions.
function walk.all(cells)
    for _, c in pairs(cells) do
        for _, d in ipairs({{1, 0}, {0, 1}}) do
            local n = cells[(c.x + d[1])..':'..(c.z + d[2])]
            if n and (not walk.step(c, n) or not walk.step(n, c)) then
                return false, c.x..','..c.z..' (y '..c.y..') to '..n.x..','..n.z..' (y '..n.y..')'
            end
        end
    end
    return true
end

return walk
