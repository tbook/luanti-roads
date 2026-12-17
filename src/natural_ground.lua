-- SPDX-License-Identifier: GPL-3.0-or-later
-- Shared check for a clear, natural, unprotected standing point on surveyed
-- terrain. Used by village arrivals and village departures.
local ground = {}

-- env = {access, surface, protected = function(pos) -> boolean}. Returns the
-- endpoint record {requested, ground, resolved} or nil.
function ground.clear(env, terrain, x, z)
    local c = terrain.get_column(x, z)
    if type(c) ~= "table" or c.status ~= "ok" or type(c.ground_y) ~= "number" then return nil end
    local y = c.ground_y
    local floor = env.access.get_node({x = x, y = y, z = z})
    local surface_kind = floor and env.surface.classify(floor, false)
    if not surface_kind or surface_kind.kind ~= "natural" or env.protected({x = x, y = y, z = z}) then return nil end
    for dy = 1, 3 do
        local p = {x = x, y = y + dy, z = z}
        local n = env.access.get_node(p)
        if not n or n.name ~= "air" or env.protected(p) then return nil end
    end
    local below = {x = x, y = y - 1, z = z}
    local n = env.access.get_node(below)
    local classified = n and env.surface.classify(n, false)
    if not classified or classified.kind ~= "natural" or env.protected(below) then return nil end
    return {requested = {x = x, y = y + 0.5, z = z}, ground = {x = x, y = y, z = z}, resolved = {x = x, y = y, z = z}}
end

return ground
