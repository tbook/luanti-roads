-- SPDX-License-Identifier: GPL-3.0-or-later
-- Durable record of village spawn attempts (#227, `village_spawn/v1`). One attempt per
-- road end, keyed "road_id@revision". An attempt is saved as "planning" before any
-- world write and is never retried: a key that is present is never begun again.
-- States: planning -> building -> pending -> published, or failed. On restart
-- planning becomes failed (interrupted; nothing was written) and building becomes
-- pending (a half-built village still reserves its spacing). An unreadable document
-- disables the feature and is never overwritten. Pure: storage and codec injected.
local store = {}

store.KEY = "village_spawn/v1"
store.SCHEMA = 1
store.MAX_ENDS = 1024

local STATES = {planning = true, building = true, pending = true, published = true, failed = true}
local NEXT = {
    planning = {building = true, failed = true},
    building = {pending = true, failed = true},
    pending = {published = true},
}
local AXES = {NS = true, EW = true}

local function err(code, reason) return nil, {code = code, reason = reason} end
local function num(n) return type(n) == "number" and n == n and math.abs(n) <= 31000 end
local function point(p) return type(p) == "table" and num(p.x) and num(p.y) and num(p.z) end
local function copy(v)
    if type(v) ~= "table" then return v end
    local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r
end
local function count(t) local n = 0; for _ in pairs(t) do n = n + 1 end; return n end

local function valid_entry(key, e)
    return type(key) == "string" and type(e) == "table" and STATES[e.state]
        and (e.kind == "stopped" or e.kind == "terminal") and point(e.road_end)
        and type(e.heading) == "table" and num(e.heading.x) and num(e.heading.z)
        and AXES[e.axis] and (e.centre == nil or point(e.centre))
        and (e.tower_origin == nil or point(e.tower_origin))
        and (e.village_id == nil or type(e.village_id) == "string")
        and (e.code == nil or type(e.code) == "string") and (e.reason == nil or type(e.reason) == "string")
        and ((e.state ~= "building" and e.state ~= "pending" and e.state ~= "published") or point(e.tower_origin))
end
local function valid_doc(d)
    if type(d) ~= "table" or d.schema ~= store.SCHEMA or type(d.ends) ~= "table" or count(d.ends) > store.MAX_ENDS then
        return false
    end
    for key, e in pairs(d.ends) do if not valid_entry(key, e) then return false end end
    return true
end

-- ops: storage {get, set}, serialize, deserialize, now, log (optional).
function store.new(ops)
    local self = {}
    local log = ops.log or function() end
    local doc, unreadable

    local function persist()
        local ok, text = pcall(ops.serialize, doc)
        if not ok or type(text) ~= "string" then return err("storage_failed", "cannot serialize the village spawn state") end
        local set_ok, set_err = pcall(ops.storage.set, store.KEY, text)
        if not set_ok then return err("storage_failed", "mod storage write failed: " .. tostring(set_err)) end
        local get_ok, back = pcall(ops.storage.get, store.KEY)
        if not get_ok or back ~= text then return err("storage_failed", "village spawn state read-back mismatch") end
        return true
    end

    do
        local ok, text = pcall(ops.storage.get, store.KEY)
        if not ok then
            unreadable = "mod storage cannot be read"
        elseif text == nil or text == "" then
            doc = {schema = store.SCHEMA, ends = {}}
        else
            local dok, decoded = pcall(ops.deserialize, text)
            if dok and valid_doc(decoded) then
                doc = decoded
                local changed = false
                for _, e in pairs(doc.ends) do
                    if e.state == "planning" then
                        e.state, e.code, e.reason, e.updated = "failed", "interrupted", "the server stopped during planning", ops.now()
                        changed = true
                    elseif e.state == "building" then
                        e.state, e.updated = "pending", ops.now()
                        changed = true
                    end
                end
                -- The conversion is deterministic, so a failed save only repeats it next start.
                if changed then persist() end
            else
                unreadable = "stored village spawn state is unreadable or has an unsupported schema"
            end
        end
        if unreadable then log("error", "[roads] village spawn is disabled: " .. unreadable) end
    end

    function self:unreadable() return unreadable end
    function self:count() return doc and count(doc.ends) or 0 end
    function self:get(key) local e = doc and doc.ends[key]; return e and copy(e) or nil end

    -- Saves a new "planning" attempt. fields: kind, road_end, heading, axis, centre.
    function self:begin(key, fields)
        if unreadable then return err("unreadable", unreadable) end
        if type(key) ~= "string" or key == "" then return err("invalid_request", "an attempt key is required") end
        if doc.ends[key] then return err("exists", "this road end was already attempted") end
        if count(doc.ends) >= store.MAX_ENDS then return err("full", "the village spawn record is full") end
        local now = ops.now()
        local e = {state = "planning", kind = fields.kind, road_end = copy(fields.road_end), heading = copy(fields.heading),
            axis = fields.axis, centre = copy(fields.centre), created = now, updated = now}
        if not valid_entry(key, e) then return err("invalid_request", "invalid village spawn attempt") end
        doc.ends[key] = e
        local saved, why = persist()
        if not saved then doc.ends[key] = nil; return nil, why end
        return copy(e)
    end

    -- Moves an attempt on. extra may set centre, tower_origin, village_id, code, reason.
    function self:update(key, state, extra)
        if unreadable then return err("unreadable", unreadable) end
        local e = doc.ends[key]
        if not e then return err("unknown", "no such village spawn attempt") end
        if not (NEXT[e.state] and NEXT[e.state][state]) then
            return err("invalid_transition", e.state .. " cannot become " .. tostring(state))
        end
        local before = copy(e)
        e.state, e.updated = state, ops.now()
        for _, name in ipairs({"centre", "tower_origin", "village_id", "code", "reason"}) do
            if extra and extra[name] ~= nil then e[name] = copy(extra[name]) end
        end
        if not valid_entry(key, e) then doc.ends[key] = before; return err("invalid_request", "invalid village spawn update") end
        local saved, why = persist()
        if not saved then doc.ends[key] = before; return nil, why end
        return copy(e)
    end

    -- Keys of attempts in the given state, sorted.
    function self:keys(state)
        local out = {}
        for key, e in pairs(doc and doc.ends or {}) do if e.state == state then out[#out + 1] = key end end
        table.sort(out)
        return out
    end

    -- Departure axis for a published Living Villages record: the stored axis of the
    -- attempt whose belltower origin it is. Nil when no attempt matches.
    function self:axis_override(record)
        local o = type(record) == "table" and record.tower_origin
        if not doc or type(o) ~= "table" then return nil end
        for _, e in pairs(doc.ends) do
            local t = e.tower_origin
            if t and (e.state == "building" or e.state == "pending" or e.state == "published")
                and t.x == o.x and t.y == o.y and t.z == o.z then
                return e.axis
            end
        end
        return nil
    end
    return self
end

return store
