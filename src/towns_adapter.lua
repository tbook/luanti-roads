-- SPDX-License-Identifier: GPL-3.0-or-later
-- Optional, read-only adapter for the versioned Towns `towns_api` (version 1).
-- Every call is protected and every result is validated before use. Nothing
-- from Towns storage or internals is read, and no terrain is written here.
local adapter = {}

local SUPPORTED_VERSION = 1
local DEFER_LIMIT = 180
local MAX_HOLDS = 8 -- candidate ids reported per overlay or guard verdict
local TOWNS_LIST_MAX = 32 -- towns_api v1 returns at most this many settlements
local OUTLINE_MAX = 128 -- rects in a published settlement outline
local materials=dofile((debug.getinfo(1,'S').source:match('^@(.*)[/\\]') or '.')..'/road_materials.lua')
-- Facedirs match connectors.lua: +Z=0, +X=1, -Z=2, -X=3.
local facedirs = {["0:1"]=0, ["1:0"]=1, ["0:-1"]=2, ["-1:0"]=3}

local function err(code, reason, extra)
    local result = extra or {}
    result.code = code; result.reason = reason
    return nil, result
end
local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for k, v in pairs(value) do result[k] = copy(v) end
    return result
end
local function equal(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do if not equal(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function valid_rect(r)
    return type(r) == "table" and integer(r.x1) and integer(r.z1) and integer(r.x2) and integer(r.z2)
        and r.x1 <= r.x2 and r.z1 <= r.z2
end
local function overlaps(a, b) return a.x1 <= b.x2 and a.x2 >= b.x1 and a.z1 <= b.z2 and a.z2 >= b.z1 end

-- A bucketed rectangle index keeps per-column lookups cheap during search.
-- items: {x1,z1,x2,z2, ...}. clip (optional) limits the buckets that are built.
local CELL = 16
local function new_index(items, clip)
    local buckets, count = {}, 0
    for _, item in ipairs(items) do
        local x1, z1, x2, z2 = item.x1, item.z1, item.x2, item.z2
        if clip then
            x1, z1 = math.max(x1, clip.x1), math.max(z1, clip.z1)
            x2, z2 = math.min(x2, clip.x2), math.min(z2, clip.z2)
        end
        if x1 <= x2 and z1 <= z2 then
            for cx = math.floor(x1 / CELL), math.floor(x2 / CELL) do
                for cz = math.floor(z1 / CELL), math.floor(z2 / CELL) do
                    local key = cx .. ":" .. cz
                    local list = buckets[key]
                    if not list then list = {}; buckets[key] = list end
                    list[#list + 1] = item
                end
            end
            count = count + 1
        end
    end
    local index = {count = count}
    function index.at(x, z)
        local list = buckets[math.floor(x / CELL) .. ":" .. math.floor(z / CELL)]
        if list then
            for _, item in ipairs(list) do
                if x >= item.x1 and x <= item.x2 and z >= item.z1 and z <= item.z2 then return item end
            end
        end
    end
    return index
end

-- Report every column inside an overlay rectangle as a structure so that
-- search, connector transitions and composition share the same exclusion rule.
function adapter.wrap_terrain(terrain, rects)
    local b = terrain.bounds
    local index = new_index(rects, b and {x1 = b.min_x, z1 = b.min_z, x2 = b.max_x, z2 = b.max_z})
    local wrapped = {}
    for k, v in pairs(terrain) do wrapped[k] = v end
    wrapped.get_column = function(x, z)
        if index.at(x, z) then return {status = "structure", reason = "Towns exclusion"} end
        return terrain.get_column(x, z)
    end
    return wrapped
end

local function strip_rect(columns, d, steps)
    local r
    for _, c in ipairs(columns) do
        for _, n in ipairs({0, steps}) do
            local x, z = c.x + d.x * n, c.z + d.z * n
            if not r then r = {x1 = x, z1 = z, x2 = x, z2 = z}
            else r.x1 = math.min(r.x1, x); r.x2 = math.max(r.x2, x); r.z1 = math.min(r.z1, z); r.z2 = math.max(r.z2, z) end
        end
    end
    return r
end

local function position(p) return type(p) == "table" and integer(p.x) and integer(p.y) and integer(p.z) end

-- Shape the connector and service depend on, for a complete published record.
local function well_formed(s)
    local c, r = s.center, s.reservation
    local ok_shape = s.state == "complete" and position(c) and type(r) == "table"
        and position(r.min) and position(r.max) and type(s.core) == "table"
        and valid_rect(s.core) and type(s.structures) == "table" and type(s.exits) == "table"
    for _, rect in ipairs(ok_shape and s.structures or {}) do ok_shape = ok_shape and valid_rect(rect) end
    -- outline is optional (older records lack it); when present it must be a usable list.
    if ok_shape and s.outline ~= nil then
        ok_shape = type(s.outline) == "table" and #s.outline >= 1 and #s.outline <= OUTLINE_MAX
        for _, rect in ipairs(ok_shape and s.outline or {}) do ok_shape = ok_shape and valid_rect(rect) end
    end
    return ok_shape and true or false
end

function adapter.new(get_api, now)
    local self = {}
    local clock = type(now) == "function" and now or function() return 0 end

    local function api()
        local ok, value = pcall(get_api)
        if not ok or type(value) ~= "table" then
            return err("towns_unavailable", "the Towns mod is not installed")
        end
        if value.version ~= SUPPORTED_VERSION then
            return err("towns_unsupported", "unsupported Towns API version " .. tostring(value.version))
        end
        for _, name in ipairs({"available", "settlement", "settlements", "exclusions", "writer"}) do
            if type(value[name]) ~= "function" then return err("towns_unsupported", "Towns API lacks " .. name) end
        end
        return value
    end

    function self:available()
        local a, e = api(); if not a then return nil, e end
        local ok, good, reason = pcall(a.available)
        if not ok or good ~= true then
            return err("towns_unavailable", "Towns settlement registry is unavailable: " .. tostring(ok and reason or good))
        end
        return true
    end

    -- Additive v1 capability: older Towns cannot safely support auto discovery.
    function self:completion_head()
        local a, e = api(); if not a then return nil, e end
        local good, aerr = self:available(); if not good then return nil, aerr end
        if type(a.completion_head) ~= "function" then
            return err("towns_unsupported", "Towns lacks completion_head; update Towns")
        end
        local ok, head, why = pcall(a.completion_head)
        if not ok or type(head) ~= "number" or head ~= math.floor(head) or head < 0 or head > 9007199254740991 then
            return err("towns_unavailable", "invalid or unavailable Towns completion head: " .. tostring(ok and why or head))
        end
        return head
    end

    -- Complete published settlements only.
    function self:settlement(id)
        local a, e = api(); if not a then return nil, e end
        local good, aerr = self:available(); if not good then return nil, aerr end
        if type(id) ~= "string" or id == "" then return err("ineligible_settlement", "settlement id is required", {status = "not_found"}) end
        local called, s, status, message = pcall(a.settlement, id)
        if not called then return err("towns_unavailable", "Towns settlement query failed") end
        if type(s) ~= "table" then
            return err("ineligible_settlement", "settlement is not an eligible completed settlement: "
                .. tostring(status) .. (message and (" (" .. tostring(message) .. ")") or ""), {status = tostring(status)})
        end
        if s.id ~= id or not well_formed(s) then return err("ineligible_settlement", "published settlement record is malformed", {status = "invalid"}) end
        return copy(s)
    end

    -- Completed published settlements whose centre lies within radius (horizontal)
    -- of pos, nearest first. Malformed entries are dropped, never repaired.
    -- `limit` (1..32, default 32) bounds the result. `scan` also reports
    -- completeness: "truncated" when more entries came back than `limit` allows,
    -- "possible" when Towns returned its own maximum of 32 (the registry may hold
    -- more; v1 has no truncation flag) and "none" otherwise.
    function self:scan(pos, radius, limit)
        local a, e = api(); if not a then return nil, e end
        local good, aerr = self:available(); if not good then return nil, aerr end
        if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.z) ~= "number" then
            return err("invalid_request", "a horizontal position is required")
        end
        if limit == nil then limit = TOWNS_LIST_MAX end
        if not integer(limit) or limit < 1 or limit > TOWNS_LIST_MAX then
            return err("invalid_request", "limit must be an integer from 1 to " .. TOWNS_LIST_MAX)
        end
        local called, list, why, code = pcall(a.settlements, {x = pos.x, z = pos.z}, radius)
        if not called or type(list) ~= "table" then
            return err("towns_unavailable", "Towns settlement list is unavailable: " .. tostring(called and (code or why) or list))
        end
        local result = {}
        for i, s in ipairs(list) do
            if i > limit then break end
            if type(s) == "table" and type(s.id) == "string" and s.id ~= "" and well_formed(s) then
                result[#result + 1] = copy(s)
            end
        end
        local truncation = "none"
        if #list > limit then truncation = "truncated"
        elseif #list >= TOWNS_LIST_MAX then truncation = "possible" end
        return result, {truncation = truncation, returned = #list}
    end

    function self:nearby(pos, radius, limit)
        local result, info = self:scan(pos, radius, limit)
        if not result then return nil, info end
        return result
    end

    -- Normalize one published exit; reject anything the connector cannot honour.
    function self:exit(settlement, exit_id)
        if type(settlement) ~= "table" or type(exit_id) ~= "string" then
            return err("unsupported_exit", "settlement and exit id are required")
        end
        local found
        for _, e in ipairs(settlement.exits or {}) do
            if type(e) == "table" and e.id == exit_id then
                if found then return err("unsupported_exit", "exit id is not unique") end
                found = e
            end
        end
        if not found then return err("unsupported_exit", "exit is not published for this settlement") end
        local d = found.direction
        local facedir = type(d) == "table" and integer(d.x) and integer(d.z) and facedirs[d.x .. ":" .. d.z]
        if not facedir then return err("unsupported_exit", "exit direction is not a cardinal unit vector") end
        local length = found.length
        if not integer(length) or length < 1 or length > 16 or type(found.profile) ~= "table" or #found.profile ~= length then
            return err("unsupported_exit", "exit length does not match its profile")
        end
        local cols = found.columns
        if type(cols) ~= "table" or #cols < 1 or #cols > 4 then return err("unsupported_exit", "exit columns are invalid") end
        local lateral = {x = -d.z, z = d.x}
        local offsets, seen = {}, {}
        for _, c in ipairs(cols) do
            if type(c) ~= "table" or not integer(c.x) or not integer(c.z) then return err("unsupported_exit", "exit column is invalid") end
            local dx, dz = c.x - cols[1].x, c.z - cols[1].z
            if dx * d.x + dz * d.z ~= 0 then return err("unsupported_exit", "exit columns are not aligned across the road") end
            local off = dx * lateral.x + dz * lateral.z
            if seen[off] then return err("unsupported_exit", "exit columns repeat") end
            seen[off] = true; offsets[#offsets + 1] = off
        end
        table.sort(offsets)
        for i = 2, #offsets do
            if offsets[i] ~= offsets[i - 1] + 1 then return err("unsupported_exit", "exit columns are not contiguous") end
        end
        if #offsets ~= 2 and #offsets ~= 4 then
            return err("unsupported_exit", "exit width " .. #offsets .. " is unsupported; only 2 or 4 nodes are connectable")
        end
        local profile = {}
        for i, p in ipairs(found.profile) do
            if type(p) ~= "table" or not integer(p.y) or not integer(p.param2) then
                return err("unsupported_exit", "exit profile entry is invalid")
            end
            local good = (materials.is_default_full(p.name) and p.param2 == 0) or (materials.is_default_slab(p.name) and p.param2 == 0)
                or (materials.is_default_stair(p.name) and (p.param2 == facedir or p.param2 == (facedir + 2) % 4))
            if not good then return err("unsupported_exit", "exit node " .. tostring(p.name) .. " with param2 " .. p.param2 .. " is unsupported") end
            profile[i] = {y = p.y, name = p.name, param2 = p.param2}
        end
        local r = settlement.reservation
        -- The source settlement's footprint: the town outline (or the core
        -- bounding box when Towns publishes no outline) plus its outskirts
        -- structures. The rest of the reservation is an unbuilt belt roads may use.
        local footprint = {}
        for _, o in ipairs(settlement.outline or {settlement.core}) do footprint[#footprint + 1] = {x1 = o.x1, z1 = o.z1, x2 = o.x2, z2 = o.z2} end
        for _, s in ipairs(settlement.structures) do footprint[#footprint + 1] = {x1 = s.x1, z1 = s.z1, x2 = s.x2, z2 = s.z2} end
        return {api_version = SUPPORTED_VERSION, settlement_id = settlement.id, exit_id = found.id,
            source = found.source, direction = {x = d.x, z = d.z},
            anchor = {x = cols[1].x, y = profile[1].y, z = cols[1].z},
            offsets = {min = offsets[1], max = offsets[#offsets]}, length = length, profile = profile,
            columns = copy(cols), center = copy(settlement.center), town_type = settlement.town_type,
            reservation = {x1 = r.min.x, z1 = r.min.z, x2 = r.max.x, z2 = r.max.z}, footprint = footprint}
    end

    function self:writer()
        local a = api(); if not a then return nil end
        local ok, w = pcall(a.writer)
        if not ok then return {kind = "unknown", phase = "query_failed", since = clock()} end
        if w == nil then return nil end
        if type(w) ~= "table" then return {kind = "unknown", phase = "malformed", since = clock()} end
        return copy(w)
    end

    local function exclusion_items(a, rect)
        local ok, list, reason = pcall(a.exclusions, rect)
        if not ok or type(list) ~= "table" then
            return err("towns_unavailable", "Towns exclusions are unavailable: " .. tostring(ok and reason or list))
        end
        return list
    end

    -- Raw exclusion items overlapping rect {x1,z1,x2,z2} (village spawn spacing, #228).
    function self:exclusions(rect)
        local a, e = api(); if not a then return nil, e end
        local good, aerr = self:available(); if not good then return nil, aerr end
        local list, le = exclusion_items(a, rect); if not list then return nil, le end
        return copy(list)
    end

    -- Exclusion rectangles Roads must treat as structures inside a survey rect:
    -- every Towns exclusion of any kind or state plus the footprints of the
    -- other published exits. The selected exit's own steps are protected by
    -- the connector's preserved constraints instead.
    -- `approaches` (optional, at most 4 {settlement_id, exit_id}) names exits a
    -- road is about to attach to: only the exit's built rows (steps 0..L-1) stay
    -- masked as structures while the seam row (step L) and everything beyond is
    -- left to the Towns exclusions. Nothing is subtracted from an exclusion and
    -- no exit rectangle, core or reservation is ever removed from the mask.
    -- Second result: ids of candidate (not yet settled) sites among those
    -- exclusions, from the same Towns snapshot; they are temporary.
    function self:overlay(rect, source, selected_exit_id, approaches)
        local a, e = api(); if not a then return nil, e end
        if not valid_rect({x1 = rect.x1, z1 = rect.z1, x2 = rect.x2, z2 = rect.z2}) then
            return err("towns_unavailable", "invalid survey rectangle")
        end
        local good, aerr = self:available(); if not good then return nil, aerr end
        local list, le = exclusion_items(a, rect); if not list then return nil, le end
        local rects, holds, seen = {}, {}, {}
        for _, item in ipairs(list) do
            if type(item) ~= "table" or type(item.rects) ~= "table" then
                return err("towns_unavailable", "malformed Towns exclusion")
            end
            for _, r in ipairs(item.rects) do
                if not valid_rect(r) then return err("towns_unavailable", "malformed Towns exclusion") end
                if overlaps(r, rect) then
                    rects[#rects + 1] = {x1 = r.x1, z1 = r.z1, x2 = r.x2, z2 = r.z2}
                    -- A candidate site is temporary; it is reported from this same
                    -- snapshot so callers can tell what masked the survey area.
                    if item.kind == "candidate" and not seen[tostring(item.id)] and #holds < MAX_HOLDS then
                        seen[tostring(item.id)] = true; holds[#holds + 1] = tostring(item.id)
                    end
                end
            end
        end
        table.sort(holds)
        local named = {}
        if approaches ~= nil then
            if type(approaches) ~= "table" or #approaches > 4 then
                return err("towns_unavailable", "too many selected approaches")
            end
            for _, a2 in ipairs(approaches) do
                if type(a2) ~= "table" or type(a2.settlement_id) ~= "string" or type(a2.exit_id) ~= "string" then
                    return err("towns_unavailable", "invalid selected approach")
                end
                named[a2.settlement_id .. "/" .. a2.exit_id] = true
            end
        end
        local function add_exits(settlement, skip)
            for _, ex in ipairs(settlement.exits or {}) do
                if ex.id ~= skip and type(ex.direction) == "table" and type(ex.columns) == "table" and integer(ex.length) then
                    local steps = ex.length -- steps 0..L, including the seam
                    if named[tostring(settlement.id) .. "/" .. tostring(ex.id)] then steps = ex.length - 1 end
                    local r = strip_rect(ex.columns, ex.direction, steps)
                    if r and overlaps(r, rect) then rects[#rects + 1] = r end
                end
            end
        end
        if source then add_exits(source, selected_exit_id) end
        local cx, cz = (rect.x1 + rect.x2) / 2, (rect.z1 + rect.z2) / 2
        local half = math.sqrt((rect.x2 - rect.x1) ^ 2 + (rect.z2 - rect.z1) ^ 2) / 2
        local called, others, why = pcall(a.settlements, {x = math.floor(cx), z = math.floor(cz)},
            math.min(1024, math.ceil(half + 256)))
        if not called or type(others) ~= "table" then
            return err("towns_unavailable", "Towns settlements are unavailable: " .. tostring(called and why or others))
        end
        for _, s in ipairs(others) do
            if type(s) == "table" and (not source or s.id ~= source.id) then add_exits(s) end
        end
        return rects, holds
    end

    -- Build-time guard. A fresh guard tracks its own deferral limit. Returns
    -- 'ok', 'defer', or 'fail' plus an error.
    function self:new_guard()
        local first_defer
        return function(plan)
            local function defer(hold)
                first_defer = first_defer or clock()
                if clock() - first_defer >= DEFER_LIMIT then
                    if hold and #hold > 0 then
                        return "fail", {code = "towns_busy", hold = hold,
                            reason = "possible town site " .. table.concat(hold, ", ") .. " was still being evaluated after "
                                .. DEFER_LIMIT .. " seconds"}
                    end
                    return "fail", {code = "towns_busy", reason = "Towns kept writing terrain for " .. DEFER_LIMIT .. " seconds"}
                end
                return "defer"
            end
            if self:writer() then return defer() end
            local a, e = api(); if not a then return "fail", e end
            local x1, z1, x2, z2
            for _, p in ipairs(plan.writes) do
                x1 = x1 and math.min(x1, p.x) or p.x; x2 = x2 and math.max(x2, p.x) or p.x
                z1 = z1 and math.min(z1, p.z) or p.z; z2 = z2 and math.max(z2, p.z) or p.z
            end
            if not x1 then first_defer = nil; return "ok" end
            local list, le = exclusion_items(a, {x1 = x1, z1 = z1, x2 = x2, z2 = z2})
            if not list then return "fail", le end
            local holds, blocks = {}, {}
            for _, item in ipairs(list) do
                if type(item) ~= "table" or type(item.rects) ~= "table" then
                    return "fail", {code = "towns_unavailable", reason = "malformed Towns exclusion"}
                end
                if item.kind == "candidate" then
                    for _, r in ipairs(item.rects) do
                        if valid_rect(r) and overlaps(r, {x1 = x1, z1 = z1, x2 = x2, z2 = z2}) then
                            local id = tostring(item.id)
                            local known = false
                            for _, h in ipairs(holds) do known = known or h == id end
                            if not known and #holds < MAX_HOLDS then holds[#holds + 1] = id end
                        end
                    end
                else
                    for _, r in ipairs(item.rects) do
                        if valid_rect(r) then
                            blocks[#blocks + 1] = {x1 = r.x1, z1 = r.z1, x2 = r.x2, z2 = r.z2,
                                y_min = integer(item.y_min) and item.y_min or -31000,
                                y_max = integer(item.y_max) and item.y_max or 31000, id = item.id}
                        end
                    end
                end
            end
            local index = new_index(blocks)
            for _, p in ipairs(plan.writes) do
                local b = index.at(p.x, p.z)
                if b and p.y >= b.y_min and p.y <= b.y_max then
                    return "fail", {code = "towns_conflict", reason = "road write lies inside Towns area " .. tostring(b.id),
                        position = {x = p.x, y = p.y, z = p.z}}
                end
            end
            if #holds > 0 then table.sort(holds); return defer(holds) end
            first_defer = nil
            return "ok"
        end
    end

    -- Published records are immutable, but a wrong or downgraded Towns could
    -- differ; require the identical exit immediately before committing.
    function self:recheck(descriptor)
        local s, e = self:settlement(descriptor.settlement_id)
        if not s then return nil, {code = "stale_exit", reason = "settlement is no longer eligible: " .. tostring(e.reason)} end
        local current, ee = self:exit(s, descriptor.exit_id)
        if not current then return nil, {code = "stale_exit", reason = "exit is no longer usable: " .. tostring(ee.reason)} end
        if not equal(current, descriptor) then return nil, {code = "stale_exit", reason = "published exit changed"} end
        return true
    end

    return self
end

return adapter
