-- SPDX-License-Identifier: GPL-3.0-or-later
-- Optional, read-only adapter for Living Villages' versioned public records.
local adapter = {}

local function err(code, reason) return nil, {code = code, reason = reason} end
local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function point(p) return type(p) == "table" and integer(p.x) and integer(p.y) and integer(p.z) end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function rect(r)
    return type(r) == "table" and point(r.minp) and point(r.maxp)
        and r.minp.x <= r.maxp.x and r.minp.y <= r.maxp.y and r.minp.z <= r.maxp.z
end
local function valid(r)
    if type(r) ~= "table" or type(r.id) ~= "string" or r.id == "" or #r.id > 80
        or not integer(r.revision) or r.revision < 1 or not point(r.bell) or not rect(r.extent)
        or type(r.buildings) ~= "table" or #r.buildings < 1 or #r.buildings > 64 then return false end
    local towers = 0
    for _, b in ipairs(r.buildings) do
        if type(b) ~= "table" or type(b.name) ~= "string" or not rect(b.bounds) then return false end
        if b.name == "belltower" then towers = towers + 1 end
    end
    return towers == 1
end

function adapter.new(get_api)
    local self = {}
    local function api()
        local ok, root = pcall(get_api)
        local a = type(root) == "table" and root.villages
        if not ok or type(a) ~= "table" then return err("village_unavailable", "Living Villages destination API is not installed") end
        if a.version ~= 1 or type(a.get) ~= "function" or type(a.nearby) ~= "function" then
            return err("village_unsupported", "unsupported Living Villages destination API")
        end
        return a
    end
    function self:present()
        local a = api(); return a ~= nil
    end
    function self:get(id)
        local a, e = api(); if not a then return nil, e end
        if type(id) ~= "string" or id == "" then return err("ineligible_village", "village id is required") end
        local ok, r = pcall(a.get, id)
        if not ok then return err("village_unavailable", "Living Villages record lookup failed") end
        if not valid(r) or r.id ~= id then return err("ineligible_village", "village record is absent or incomplete") end
        return copy(r)
    end
    function self:nearby(pos, radius, limit)
        local a, e = api(); if not a then return nil, e end
        if not point({x=pos and pos.x, y=pos and (pos.y or 0), z=pos and pos.z})
            or type(radius) ~= "number" or radius < 0 or radius > 512
            or type(limit) ~= "number" or limit ~= math.floor(limit) or limit < 1 or limit > 50 then
            return err("invalid_request", "invalid Living Villages query")
        end
        local ok, result = pcall(a.nearby, {x=pos.x,y=pos.y or 0,z=pos.z}, radius, limit)
        if not ok or type(result) ~= "table" or type(result.records) ~= "table" or type(result.truncated) ~= "boolean" then
            return err("village_unavailable", "Living Villages query returned an invalid result")
        end
        local records, skipped = {}, 0
        for i, r in ipairs(result.records) do
            if i > limit then return err("village_unavailable", "Living Villages exceeded the result limit") end
            if valid(r) then records[#records + 1] = copy(r) else skipped = skipped + 1 end
        end
        return records, {truncation = result.truncated and "truncated" or "none", skipped = skipped}
    end
    local function query_for_box(x1,z1,x2,z2)
        local cx,cz=math.floor((x1+x2)/2),math.floor((z1+z2)/2)
        local records,info=self:nearby({x=cx,y=0,z=cz},512,50)
        if not records then return nil,info end
        if info.truncation~="none" then return err("village_unavailable","Living Villages query was truncated; building exclusions are incomplete") end
        if (info.skipped or 0)>0 then return err("village_unavailable","Living Villages returned malformed records; building exclusions are incomplete") end
        return records
    end
    function self:wrap_terrain(terrain)
        local b=terrain.bounds
        local records,why=query_for_box(b.min_x,b.min_z,b.max_x,b.max_z)
        if not records then return nil,why end
        local boxes={}
        for _,r in ipairs(records) do
            for _,building in ipairs(r.buildings) do boxes[#boxes+1]=building.bounds end
        end
        local wrapped={}; for k,v in pairs(terrain) do wrapped[k]=v end
        local prior=terrain.get_column
        wrapped.get_column=function(x,z)
            for _,q in ipairs(boxes) do
                if x>=q.minp.x and x<=q.maxp.x and z>=q.minp.z and z<=q.maxp.z then
                    return {status="structure",reason="Living Villages building exclusion"}
                end
            end
            return prior(x,z)
        end
        return wrapped
    end
    -- Building footprints of every published village that may intersect the
    -- rectangle, as {x1,z1,x2,z2}. Fails closed like wrap_terrain.
    function self:rects(x1,z1,x2,z2)
        local records,why=query_for_box(x1,z1,x2,z2)
        if not records then return nil,why end
        local list={}
        for _,r in ipairs(records) do
            for _,b in ipairs(r.buildings) do
                local q=b.bounds
                if q.minp.x<=x2 and q.maxp.x>=x1 and q.minp.z<=z2 and q.maxp.z>=z1 then
                    list[#list+1]={x1=q.minp.x,z1=q.minp.z,x2=q.maxp.x,z2=q.maxp.z}
                end
            end
        end
        return list
    end
    function self:new_guard()
        return function(plan)
            local x1,z1,x2,z2
            for _,p in ipairs(plan.writes or {}) do
                x1=x1 and math.min(x1,p.x) or p.x; x2=x2 and math.max(x2,p.x) or p.x
                z1=z1 and math.min(z1,p.z) or p.z; z2=z2 and math.max(z2,p.z) or p.z
            end
            if not x1 then return "ok" end
            local records,why=query_for_box(x1,z1,x2,z2)
            if not records then return "fail",why end
            for _,s in ipairs(records) do
                local fresh,e=self:get(s.id)
                if not fresh or fresh.revision~=s.revision then
                    return "fail",{code="stale_destination",reason="village records changed before construction"}
                end
                for _,p in ipairs(plan.writes or {}) do for _,building in ipairs(fresh.buildings) do
                    local q=building.bounds
                    if p.x>=q.minp.x and p.x<=q.maxp.x and p.y>=q.minp.y and p.y<=q.maxp.y
                        and p.z>=q.minp.z and p.z<=q.maxp.z then
                        return "fail",{code="village_conflict",reason="road write intersects a published building exclusion",position=copy(p)}
                    end
                end end
            end
            return "ok"
        end
    end
    return self
end

return adapter
