-- SPDX-License-Identifier: GPL-3.0-or-later
-- Roadside building catalog (#193). Pure: file existence, sidecar reading and
-- node registration are injected, so this runs under plain Lua 5.1.
-- load() keeps the entries that look placeable and logs each dropped entry with
-- a reason. pick() chooses one entry by weight from an integer hash, so the same
-- hash always gives the same building.
local roadside_catalog = {}

-- Placeholder limit on each schematic dimension, in nodes.
roadside_catalog.MAX_SIZE = 24
local ENTRANCE_KINDS = {door = true, opening = true, object = true}

local function valid_size(size)
    if type(size) ~= "table" then return false end
    for _, axis in ipairs({"x", "y", "z"}) do
        local n = size[axis]
        if type(n) ~= "number" or n < 1 or n > roadside_catalog.MAX_SIZE or n ~= math.floor(n) then
            return false
        end
    end
    return true
end

local function valid_entrance(entry)
    if not ENTRANCE_KINDS[entry.entrance_kind] then return false end
    if entry.entrance_kind == "object" then return true end
    local e = entry.entrance
    return type(e) == "table" and type(e.x) == "number" and type(e.y) == "number" and type(e.z) == "number"
end

-- Optional resident_beds (#214): nil, or an array of {x, y, z} bed-bottom offsets.
local function valid_beds(beds)
    if type(beds) ~= "table" then return false end
    for _, p in ipairs(beds) do
        if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" or type(p.z) ~= "number" then
            return false
        end
    end
    return true
end

-- Returns nil when the entry is usable, or a reason string when it is dropped.
local function check(entry, options)
    if type(entry) ~= "table" then return "not a table" end
    if type(entry.class) ~= "string" then return "no class" end
    -- Roads assumes the schematic sits on the ground row; other offsets are not supported.
    if (entry.ground_offset or 0) ~= 0 then return "non-zero ground_offset" end
    if type(entry.weight) ~= "number" or entry.weight < 1 or entry.weight ~= math.floor(entry.weight) then
        return "bad weight"
    end
    if not valid_size(entry.size) then return "bad size" end
    if not valid_entrance(entry) then return "bad entrance" end
    if entry.resident_beds ~= nil and not valid_beds(entry.resident_beds) then return "bad resident_beds" end
    if type(entry.path) ~= "string" or type(entry.data_path) ~= "string" then return "no schematic path" end
    if not options.exists(entry.path) or not options.exists(entry.data_path) then return "missing file" end
    if options.sidecar then
        local sidecar = options.sidecar(entry.data_path)
        if type(sidecar) ~= "table" then return "unreadable sidecar" end
        if options.registered then
            for _, name in ipairs(sidecar.required_nodes or {}) do
                if not options.registered(name) then return "unregistered node " .. tostring(name) end
            end
        end
    end
    return nil
end

-- entries: id -> entry table (the shape of schematics/roadside/catalog.lua).
-- options: exists(path) -> bool (required); sidecar(data_path) -> table or nil;
-- registered(name) -> bool; log(message). Returns an array sorted by id, each
-- element a shallow copy of its entry with `id` set.
function roadside_catalog.load(entries, options)
    options = options or {}
    assert(type(options.exists) == "function", "roadside_catalog.load needs options.exists")
    local log = options.log or function() end
    local ids = {}
    for id in pairs(entries) do ids[#ids + 1] = id end
    table.sort(ids)
    local result = {}
    for _, id in ipairs(ids) do
        local entry = entries[id]
        local reason = check(entry, options)
        if reason then
            log("[roads] roadside building " .. tostring(id) .. " dropped: " .. reason)
        else
            local copy = {}
            for k, v in pairs(entry) do copy[k] = v end
            copy.id = id
            result[#result + 1] = copy
        end
    end
    return result
end

-- Weighted deterministic pick. `entries` is the array returned by load(), and
-- `hash` is any number (its integer part is used). Returns nil when there is
-- nothing to pick.
function roadside_catalog.pick(entries, hash)
    assert(type(hash) == "number", "roadside_catalog.pick needs a numeric hash")
    local total = 0
    for _, entry in ipairs(entries) do total = total + entry.weight end
    if total <= 0 then return nil end
    local r = math.floor(hash) % total
    for _, entry in ipairs(entries) do
        if r < entry.weight then return entry end
        r = r - entry.weight
    end
    return nil
end

-- Merges two id -> entry tables into a new table. On a duplicate id the `primary`
-- entry wins and the `secondary` one is logged and dropped. Inputs are not changed.
function roadside_catalog.merge(primary, secondary, log)
    local out = {}
    for id, entry in pairs(primary) do out[id] = entry end
    for id, entry in pairs(secondary or {}) do
        if primary[id] ~= nil then
            if log then log("[roads] roadside building " .. tostring(id) .. " from the workshop ignored: duplicate id") end
        else
            out[id] = entry
        end
    end
    return out
end

return roadside_catalog
