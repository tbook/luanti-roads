-- SPDX-License-Identifier: GPL-3.0-or-later
-- Decorative working masons (#126). A mason stands on the endpoint of every growth
-- road that is still in progress (open, planning, building) while a connected
-- player is near it. This module is pure: it turns road summaries, player
-- positions and the current masons into a bounded plan. The engine glue in
-- src/mason_entity.lua applies the plan. Nothing here writes road state.
local mason = {}

local IN_PROGRESS = {open = true, planning = true, building = true}
local BUSY = {planning = true, building = true}
local HORIZONTAL = 64        -- nodes, player to endpoint
local VERTICAL = 32          -- nodes, player feet to endpoint
local CAP = 16               -- desired masons
local MAX_ROADS = 128        -- road summaries scanned (growth store cap)
local MAX_PLAYERS = 32       -- player positions considered

local function finite(n) return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge end
local function point(p) return type(p) == "table" and finite(p.x) and finite(p.y) and finite(p.z) end
local function cardinal(p)
    return type(p) == "table" and finite(p.x) and finite(p.z)
        and math.abs(p.x) + math.abs(p.z) == 1 and p.x == math.floor(p.x) and p.z == math.floor(p.z)
end
-- Adding 0 turns a negative zero into zero so comparisons are stable.
local function clean(n) return n + 0 end

local function same_point(a, b)
    return a.x == b.x and a.y == b.y and a.z == b.z
end

local function same_facing(a, b)
    return a.x == b.x and a.z == b.z
end

-- Plan the masons for one tick.
--   roads    list of {road_id, state, endpoint={x,y,z}, preferred={x,z}, revision}
--   players  list of feet positions {x,y,z}
--   current  map road_id -> {pos={x,y,z}, revision, facing={x,z}} for live masons
-- Returns {desired, spawn, move, remove}:
--   desired  ordered list of {road_id, pos, revision, facing, busy}, nearest player
--            first, ties broken by road_id, at most CAP entries
--   spawn    road_ids desired with no live mason (sorted)
--   move     road_ids desired whose live mason is elsewhere, turned or on an old revision (sorted)
--   remove   road_ids with a live mason that is no longer desired (sorted)
function mason.plan(roads, players, current)
    local seen, candidates = {}, {}
    local near = {}
    for i = 1, math.min(#roads, MAX_ROADS) do
        local road = roads[i]
        if type(road) == "table" and type(road.road_id) == "string" and not seen[road.road_id]
            and IN_PROGRESS[road.state] and point(road.endpoint) and cardinal(road.preferred)
            and finite(road.revision) then
            seen[road.road_id] = true
            local pos = {x = clean(road.endpoint.x), y = clean(road.endpoint.y) + 0.5, z = clean(road.endpoint.z)}
            local best
            for j = 1, math.min(#players, MAX_PLAYERS) do
                local p = players[j]
                if point(p) then
                    local dx, dz, dy = p.x - pos.x, p.z - pos.z, p.y - pos.y
                    local d2 = dx * dx + dz * dz
                    if d2 <= HORIZONTAL * HORIZONTAL and math.abs(dy) <= VERTICAL then
                        if not best or d2 < best then best = d2 end
                    end
                end
            end
            if best then
                candidates[#candidates + 1] = {road_id = road.road_id, pos = pos, revision = road.revision,
                    facing = {x = clean(road.preferred.x), z = clean(road.preferred.z)},
                    busy = BUSY[road.state] == true, distance = best}
            end
        end
    end
    table.sort(candidates, function(a, b)
        if a.distance ~= b.distance then return a.distance < b.distance end
        return a.road_id < b.road_id
    end)

    local desired, wanted = {}, {}
    for i = 1, math.min(#candidates, CAP) do
        local c = candidates[i]
        desired[#desired + 1] = {road_id = c.road_id, pos = c.pos, revision = c.revision,
            facing = c.facing, busy = c.busy}
        wanted[c.road_id] = desired[#desired]
    end

    local spawn, move, remove = {}, {}, {}
    for _, entry in ipairs(desired) do
        local live = current[entry.road_id]
        if not live then
            spawn[#spawn + 1] = entry.road_id
        elseif live.revision ~= entry.revision or not same_point(live.pos, entry.pos)
            or not same_facing(live.facing, entry.facing) then
            move[#move + 1] = entry.road_id
        end
    end
    for id in pairs(current) do
        if not wanted[id] then remove[#remove + 1] = id end
    end
    table.sort(spawn)
    table.sort(move)
    table.sort(remove)
    return {desired = desired, spawn = spawn, move = move, remove = remove}
end

mason.HORIZONTAL = HORIZONTAL
mason.VERTICAL = VERTICAL
mason.CAP = CAP
mason.IN_PROGRESS = IN_PROGRESS

return mason
