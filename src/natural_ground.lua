-- SPDX-License-Identifier: GPL-3.0-or-later
-- Shared check for a clear, natural, unprotected standing point on surveyed
-- terrain. Used by village arrivals and village departures.
local ground = {}

-- env = {access, surface, protected = function(pos) -> boolean}. Returns the
-- endpoint record {requested, ground, resolved}, or nil plus a short reason.
function ground.clear(env, terrain, x, z)
    local c = terrain.get_column(x, z)
    if type(c) ~= "table" or c.status ~= "ok" or type(c.ground_y) ~= "number" then
        return nil, "survey column " .. tostring(type(c) == "table" and (c.status .. ": " .. tostring(c.reason)) or c)
    end
    local y = c.ground_y
    -- The survey may have run blocks ago; make sure the nodes about to be read are in memory.
    if type(env.load_area) == "function" then
        pcall(env.load_area, {x = x, y = y - 1, z = z}, {x = x, y = y + 3, z = z})
    end
    local floor = env.access.get_node({x = x, y = y, z = z})
    local surface_kind = floor and env.surface.classify(floor, false)
    if not floor then return nil, "floor node at y=" .. y .. " is not loaded" end
    if not surface_kind or surface_kind.kind ~= "natural" then return nil, "floor " .. floor.name .. " is " .. tostring(surface_kind and surface_kind.kind) end
    if env.protected({x = x, y = y, z = z}) then return nil, "floor is protected" end
    for dy = 1, 3 do
        local p = {x = x, y = y + dy, z = z}
        local n = env.access.get_node(p)
        if not n then return nil, "node at y=" .. p.y .. " is not loaded" end
        -- Plants the road would replace anyway (tall grass, flowers) do not block a start.
        local above = env.surface.classify(n, false)
        if n.name ~= "air" and not (above and above.kind == "replaceable") then
            return nil, n.name .. " at y=" .. p.y .. " above the floor"
        end
        if env.protected(p) then return nil, "air at y=" .. p.y .. " is protected" end
    end
    local below = {x = x, y = y - 1, z = z}
    local n = env.access.get_node(below)
    local classified = n and env.surface.classify(n, false)
    if not classified or classified.kind ~= "natural" or env.protected(below) then
        return nil, "node below the floor is " .. (n and n.name or "not loaded") end
    return {requested = {x = x, y = y + 0.5, z = z}, ground = {x = x, y = y, z = z}, resolved = {x = x, y = y, z = z}}
end

return ground
