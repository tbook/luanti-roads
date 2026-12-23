-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside residents (#199, part of #170). One mobs_mc:villager per free bed bottom
-- from the placer, following the vanilla mcl_villages pattern: the entity's _bed is the
-- bottom node and the bed's "villager" meta holds the entity id, which is the guard
-- against a second spawn. Optional dependency: without mobs_mc nothing spawns.
-- With a staffed list (#214), beds not on it are reserved with the placeholder GUEST so
-- that nobody else takes them; players are unaffected because mcl_beds never reads "villager".
-- Pure: engine calls come in through `engine`, so this runs under plain Lua 5.1.
--
-- engine: registered_entities (table), add_entity(pos, name) -> object or nil,
--         get_meta(pos) -> meta with get_string / set_string.
local M = {}

M.ENTITY = "mobs_mc:villager"
M.GUEST = "country_roads:guest"

local function key(p) return p.x .. "," .. p.y .. "," .. p.z end

-- staffed: nil (every free bed gets a villager) or an array of bed positions that do.
-- Returns the number of villagers spawned. A missing bed meta or a failed spawn skips
-- that bed; an error from the engine propagates to the caller, which runs this under pcall.
function M.spawn(beds, engine, staffed)
    local can_spawn = engine.registered_entities and engine.registered_entities[M.ENTITY]
    local want
    if staffed then
        want = {}
        for _, p in ipairs(staffed) do want[key(p)] = true end
    end
    local count = 0
    for _, bed in ipairs(beds or {}) do
        local meta = engine.get_meta(bed)
        if meta:get_string("villager") == "" then
            if want and not want[key(bed)] then
                meta:set_string("villager", M.GUEST)
            elseif can_spawn then
                local obj = engine.add_entity({x = bed.x, y = bed.y, z = bed.z}, M.ENTITY)
                if obj then
                    local ent = obj:get_luaentity()
                    ent._bed = {x = bed.x, y = bed.y, z = bed.z}
                    meta:set_string("villager", ent._id)
                    count = count + 1
                end
            end
        end
    end
    return count
end

return M
