-- SPDX-License-Identifier: GPL-3.0-or-later
-- Outward roads that leave a completed Living Villages settlement (#113).
--
-- A village is a smaller stop on a longer journey: the bell is its centre and up
-- to two roads leave it in opposite directions along one axis, like one road
-- passing through. An incoming road from #43 consumes one of the two slots. Each
-- departure is an ordinary outward operation (src/outward.lua) whose "settlement"
-- is the village and whose exit is a cardinal letter; this module supplies the
-- pure planning (axis, start point, slot accounting), a natural-ground endpoint
-- resolver and the Towns-shaped adapter that outward.new expects. Nothing here
-- touches terrain except by reading it through injected functions.
local departures = {}

departures.MAX_ROADS = 2
departures.START_MARGIN = 3     -- nodes between the furthest building and the start
departures.STRIP = 3            -- lateral half-width of the corridor kept clear of buildings
departures.RETRY_STEPS = {0, 4, 8}
departures.TARGETS = {64, 48, 32}
departures.ID_PREFIX = "village:"

local DIRS = {N = {x = 0, z = 1}, E = {x = 1, z = 0}, S = {x = 0, z = -1}, W = {x = -1, z = 0}}
local OPPOSITE = {N = "S", S = "N", E = "W", W = "E"}
local AXES = {EW = {"E", "W"}, NS = {"N", "S"}}
local AXIS_OF = {E = "EW", W = "EW", N = "NS", S = "NS"}
departures.DIRS, departures.OPPOSITE, departures.AXES = DIRS, OPPOSITE, AXES

local function err(code, reason, extra)
    local r = extra or {}; r.code = code; r.reason = reason; return nil, r
end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function digest(record)
    return tostring(record.revision) .. ":" .. record.bell.x .. ":" .. record.bell.y .. ":" .. record.bell.z
end

function departures.settlement_id(record_id) return departures.ID_PREFIX .. record_id end
-- Ids the outward store and growth claims can carry safely.
function departures.usable_id(id) return type(id) == "string" and id ~= "" and not id:find("/", 1, true) end

----------------------------------------------------------------------- pure
-- Stable axis from the record id (never math.random): the same village always
-- picks the same axis, across restarts and servers.
function departures.axis_for(id)
    local h = 5381
    for i = 1, #id do h = (h * 33 + id:byte(i)) % 4294967296 end
    return h % 2 == 0 and "EW" or "NS"
end

-- Departure axis perpendicular to a heading {x, z} (a road direction; its sign is
-- irrelevant). A road running mainly east-west is crossed by a north-south axis and
-- vice versa; exact diagonals take NS. Nil for a zero or missing heading.
function departures.perpendicular_axis(heading)
    local x = type(heading) == "table" and tonumber(heading.x)
    local z = type(heading) == "table" and tonumber(heading.z)
    if not x or not z or (x == 0 and z == 0) then return nil end
    if math.abs(x) >= math.abs(z) then return "NS" end
    return "EW"
end

-- Side of the bell on which an incoming road arrives, from its destination
-- claim id ("village:<id>/arrival:x:y:z"), as the dominant cardinal.
function departures.arrival_side(record, claim_id)
    local x, z = tostring(claim_id):match("/arrival:(%-?%d+):%-?%d+:(%-?%d+)$")
    if not x then return nil end
    local dx, dz = tonumber(x) - record.bell.x, tonumber(z) - record.bell.z
    if math.abs(dx) >= math.abs(dz) then return dx >= 0 and "E" or "W" end
    return dz >= 0 and "N" or "S"
end

-- Which sides a village may still depart from, in order. doc_axis is the axis
-- already persisted for the village (nil before its first departure). An incoming
-- road makes the departure leave on the opposite side of its arrival; arrival
-- sides are never departure candidates.
function departures.plan_sides(record, doc_axis, claim_ids)
    local ids = {}
    for _, id in ipairs(claim_ids or {}) do ids[#ids + 1] = id end
    table.sort(ids)
    local taken, first = {}, nil
    for _, id in ipairs(ids) do
        local side = departures.arrival_side(record, id)
        if side then taken[side] = true; first = first or side end
    end
    local axis = doc_axis or (first and AXIS_OF[first]) or departures.axis_for(record.id)
    local sides = {}
    for _, letter in ipairs(AXES[axis]) do if not taken[letter] then sides[#sides + 1] = letter end end
    return {axis = axis, sides = sides}
end

-- Nominal start of the departure on `letter`: on the bell line, beyond every
-- building that crosses the corridor ahead of the bell, then START_MARGIN
-- further, but never past the published extent edge unless a building reaches it.
function departures.start_point(record, letter)
    local d = DIRS[letter]
    if not d then return nil end
    local bell = record.bell
    local far = 0
    for _, b in ipairs(record.buildings) do
        local q = b.bounds
        local lo, hi, reach
        if d.x ~= 0 then
            lo, hi = q.minp.z - bell.z, q.maxp.z - bell.z
            reach = d.x > 0 and q.maxp.x - bell.x or bell.x - q.minp.x
        else
            lo, hi = q.minp.x - bell.x, q.maxp.x - bell.x
            reach = d.z > 0 and q.maxp.z - bell.z or bell.z - q.minp.z
        end
        if lo <= departures.STRIP and hi >= -departures.STRIP and reach > far then far = reach end
    end
    local e = record.extent
    local edge
    if d.x > 0 then edge = e.maxp.x - bell.x elseif d.x < 0 then edge = bell.x - e.minp.x
    elseif d.z > 0 then edge = e.maxp.z - bell.z else edge = bell.z - e.minp.z end
    local distance, clamped = far + departures.START_MARGIN, false
    if distance > edge then distance = math.max(edge, far + 1); clamped = true end
    return {x = bell.x + d.x * distance, y = bell.y, z = bell.z + d.z * distance, distance = distance, far = far, clamped = clamped}
end

-- Roads a village already carries: outward operations that reserve a side (the
-- `served` map from outward:served, uncertain ones included because they may have
-- written) plus incoming destination claims that are not released.
local LIVE = {pending = true, held = true, uncertain = true}
departures.LIVE = LIVE
function departures.slots_used(served, claims)
    local used = 0
    for _ in pairs(served or {}) do used = used + 1 end
    for _, claim in ipairs(claims or {}) do if LIVE[claim.state] then used = used + 1 end end
    return used
end

-- Slot lookup shared by destination selection and automatic departures, so both
-- count the same roads. ops.served(settlement_id) is outward:served and
-- ops.claims(prefix, limit) is growth_store:claims_with_prefix; either failing
-- makes the count unknown (nil plus the error) and callers fail closed.
function departures.new_slots(ops)
    return function(record_id)
        local sid = departures.settlement_id(record_id)
        local served, why = ops.served(sid)
        if not served then return nil, why end
        local claims, total = ops.claims(sid .. "/arrival:", departures.MAX_ROADS + 1)
        if not claims then return nil, total end
        return departures.slots_used(served, claims), {served = served, claims = claims}
    end
end

----------------------------------------------------------------- endpoints
local function inside_any(rects, x, z)
    for _, r in ipairs(rects) do if x >= r.x1 and x <= r.x2 and z >= r.z1 and z <= r.z2 then return true end end
    return false
end

-- Endpoint resolver for outward.new (ops.exit_endpoints): the first of the
-- nominal start, +4 and +8 along the departure with clear natural ground, outside
-- every building; then the ordinary snapped endpoints toward the target. ops =
-- {access, surface, ground, owner}. Never emerges terrain.
function departures.new_resolver(ops)
    local function protected(p)
        if type(ops.access.is_protected) ~= "function" then return true end
        local ok, value = pcall(ops.access.is_protected, p, ops.owner)
        return not ok or value ~= false
    end
    local env = {access = ops.access, surface = ops.surface, protected = protected, load_area = ops.load_area}
    return function(terrain, descriptor, target)
        local d = descriptor.direction
        local start, notes = nil, {}
        for _, step in ipairs(departures.RETRY_STEPS) do
            local x, z = descriptor.anchor.x + d.x * step, descriptor.anchor.z + d.z * step
            if not inside_any(descriptor.rects or {}, x, z) then
                local why
                start, why = ops.ground.clear(env, terrain, x, z)
                if start then break end
                notes[#notes + 1] = "(" .. x .. "," .. z .. "): " .. tostring(why)
            else
                notes[#notes + 1] = "(" .. x .. "," .. z .. "): inside a building"
            end
        end
        if not start then
            if ops.log then pcall(ops.log, "warning", "[roads] village " .. tostring(descriptor.village_id) .. " "
                .. tostring(descriptor.exit_id) .. " start rejected " .. table.concat(notes, "; ")) end
            return err("blocked_departure", "no clear natural ground at the " .. descriptor.exit_id
                .. " edge of village " .. tostring(descriptor.village_id), {position = copy(descriptor.anchor)})
        end
        local col = type(target) == "table" and terrain.get_column(target.x, target.z)
        if type(col) ~= "table" or col.status ~= "ok" then return err("invalid_endpoint", "invalid requested goal ground", {position = target}) end
        local first = {x = start.ground.x, y = start.ground.y + 0.5, z = start.ground.z}
        local second = {x = target.x, y = col.ground_y + 0.5, z = target.z}
        return ops.surface.endpoints(terrain, first, second, true)
    end
end

------------------------------------------------------------------- adapter
-- The Towns-shaped object outward.new expects, over a village record.
-- ops = {villages = village_adapter instance, towns = optional Towns adapter,
-- towns_present = function() -> boolean}. Towns, when installed, keeps guarding
-- its own areas; without it the writer is never busy.
function departures.new_adapter(ops)
    local self = {}
    local villages = ops.villages
    local function towns_here()
        return ops.towns ~= nil and ops.towns_present ~= nil and ops.towns_present() == true
    end
    local function record_id(settlement_id)
        if type(settlement_id) ~= "string" or settlement_id:sub(1, #departures.ID_PREFIX) ~= departures.ID_PREFIX then return nil end
        return settlement_id:sub(#departures.ID_PREFIX + 1)
    end

    function self:settlement(id)
        local rid = record_id(id)
        if not rid then return err("ineligible_settlement", "not a village departure settlement", {status = "not_found"}) end
        local record, why = villages:get(rid)
        if not record then return nil, why end
        return {id = id, record = record}
    end

    function self:exit(settlement, exit_id)
        local d = type(exit_id) == "string" and DIRS[exit_id]
        if type(settlement) ~= "table" or type(settlement.record) ~= "table" or not d then
            return err("unsupported_exit", "a village and a cardinal side are required")
        end
        local record = settlement.record
        local start = departures.start_point(record, exit_id)
        local rects = {}
        for _, b in ipairs(record.buildings) do
            local q = b.bounds
            rects[#rects + 1] = {x1 = q.minp.x, z1 = q.minp.z, x2 = q.maxp.x, z2 = q.maxp.z}
        end
        return {api_version = 1, settlement_id = settlement.id, village_id = record.id, exit_id = exit_id,
            source = "village", direction = {x = d.x, z = d.z}, revision = digest(record),
            anchor = {x = start.x, y = start.y, z = start.z}, columns = {{x = start.x, z = start.z}}, length = 1,
            profile = {{y = start.y, name = "mcl_core:cobble", param2 = 0}}, center = copy(record.bell),
            town_type = "village", rects = rects}
    end

    function self:writer()
        if not towns_here() then return nil end
        return ops.towns:writer()
    end

    function self:overlay(rect, source, exit_id)
        local rects, why = villages:rects(rect.x1, rect.z1, rect.x2, rect.z2)
        if not rects then return nil, why end
        local holds
        if towns_here() then
            local more, tw = ops.towns:overlay(rect, nil, nil)
            if not more then return nil, tw end
            for _, r in ipairs(more) do rects[#rects + 1] = r end
            holds = tw
        end
        return rects, holds
    end

    function self:recheck(descriptor)
        local record, why = villages:get(descriptor.village_id)
        if not record then
            return nil, {code = "stale_exit", reason = "village is no longer eligible: " .. tostring(why.reason)}
        end
        if digest(record) ~= descriptor.revision then
            return nil, {code = "stale_exit", reason = "the published village record changed"}
        end
        return true
    end

    function self:new_guard()
        local village_guard = villages:new_guard()
        local towns_guard = towns_here() and ops.towns:new_guard() or nil
        return function(plan)
            local status, why = village_guard(plan)
            if status ~= "ok" then return status, why end
            if towns_guard then return towns_guard(plan) end
            return "ok"
        end
    end
    return self
end

return departures
