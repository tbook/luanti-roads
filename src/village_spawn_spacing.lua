-- SPDX-License-Identifier: GPL-3.0-or-later
-- Village spawn spacing (#228). The spawn service's gate: a road end may get a village only
-- when it is at least 150 blocks (horizontal) from the centre of every village or town near
-- it. Unknown means don't spawn: any lookup that fails or is incomplete refuses. Pure; all
-- lookups are injected.
--
-- ops:
--   villages(pos, radius, limit) -> records, info | nil, err   (village adapter nearby)
--   store                         village_spawn_store instance
--   towns_present() -> boolean    false: Towns is not installed, so it contributes nothing
--   towns                         towns adapter: scan(pos, radius) and exclusions(rect)
local spacing = {}

spacing.DISTANCE = 150

local function why(e, fallback) return type(e) == "table" and e.reason or fallback end

function spacing.new(ops)
    local D = spacing.DISTANCE
    -- gate(road_end) -> true | false, reason
    return function(road_end)
        local E = road_end.pos
        local function near(c) return c and (c.x - E.x) ^ 2 + (c.z - E.z) ^ 2 < D * D end
        local function refuse(kind, c) return false, kind .. " centre at " .. c.x .. "," .. c.z .. " is within " .. D .. " blocks" end

        local records, info = ops.villages(E, D, 50)
        if not records then return false, "Living Villages is unavailable: " .. tostring(why(info, "no result")) end
        if info and (info.truncation ~= "none" or (info.skipped or 0) > 0) then
            return false, "Living Villages result was incomplete"
        end
        for _, r in ipairs(records) do if near(r.bell) then return refuse("village", r.bell) end end

        if ops.towns_present() then
            local list, linfo = ops.towns:scan(E, D)
            if not list then return false, "Towns settlements are unavailable: " .. tostring(why(linfo, "no result")) end
            if linfo and linfo.truncation ~= "none" then return false, "Towns settlement list was incomplete" end
            local complete = {}
            for _, s in ipairs(list) do
                complete[s.id] = true
                if near(s.center) then return refuse("settlement", s.center) end
            end
            -- Under construction, interrupted or unsupported towns and live possible sites are not
            -- published; the middle of their exclusion area stands in for the centre.
            local items, eerr = ops.towns:exclusions({x1 = E.x - D, z1 = E.z - D, x2 = E.x + D, z2 = E.z + D})
            if not items then return false, "Towns exclusions are unavailable: " .. tostring(why(eerr, "no result")) end
            for _, item in ipairs(items) do
                if not (item.kind == "settlement" and complete[item.id]) then
                    local x1, z1, x2, z2
                    for _, r in ipairs(type(item.rects) == "table" and item.rects or {}) do
                        x1 = math.min(x1 or r.x1, r.x1); x2 = math.max(x2 or r.x2, r.x2)
                        z1 = math.min(z1 or r.z1, r.z1); z2 = math.max(z2 or r.z2, r.z2)
                    end
                    if not x1 then return false, "Towns returned an exclusion without a rectangle" end
                    local c = {x = (x1 + x2) / 2, z = (z1 + z2) / 2}
                    if near(c) then return refuse(tostring(item.kind), c) end
                end
            end
        end

        -- Villages already being spawned (planning is the attempt asking, so it is not counted).
        for _, state in ipairs({"building", "pending", "published"}) do
            for _, key in ipairs(ops.store:keys(state)) do
                local e = ops.store:get(key)
                local c = e and (e.tower_origin or e.centre)
                if near(c) then return refuse("spawned village", c) end
            end
        end
        return true
    end
end

return spacing
