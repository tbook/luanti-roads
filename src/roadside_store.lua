-- SPDX-License-Identifier: GPL-3.0-or-later
-- Durable record of roadside building sites. Pure: mod storage and the codec
-- are injected. One bounded document holds every site; a cell index over it
-- answers spacing queries. A site is persisted as "building" before any world
-- write, becomes "placed" when finished, and becomes "uncertain" when a restart
-- (or a failure) leaves its writes unknown. Uncertain sites still count for
-- spacing and are never retried. Nothing here touches terrain.
local store = {}

local SCHEMA = 1
local PREFIX = "roadside/v1/"
local KEY = PREFIX .. "sites"
-- Placeholder numbers, kept in one place.
local LIMITS = {sites = 4096, cell_size = 256, query_radius = 1024, doc_bytes = 2097152}
local STATES = {building = true, placed = true, uncertain = true}

local function err(code, reason, extra)
    local result = extra or {}
    result.code = code; result.reason = reason
    return nil, result
end
local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for k, v in pairs(value) do result[k] = copy(v) end
    return result
end
local function integer(n) return type(n) == "number" and n == math.floor(n) and math.abs(n) <= 31000 end
local function point(p) return type(p) == "table" and integer(p.x) and integer(p.y) and integer(p.z) end

-- Cell identity for the spatial index (horizontal only).
function store.cell(x, z)
    return math.floor(x / LIMITS.cell_size) .. ":" .. math.floor(z / LIMITS.cell_size)
end

local function valid_site(s)
    return type(s) == "table" and type(s.id) == "string" and STATES[s.state] ~= nil
        and point(s.pos) and type(s.rect) == "table" and integer(s.rotation)
        and type(s.asset) == "string" and type(s.segment_id) == "string" and type(s.road_id) == "string"
        and (s.residents == nil or (integer(s.residents) and s.residents >= 0))
end

local function valid_doc(doc)
    if type(doc) ~= "table" or doc.schema ~= SCHEMA or type(doc.sites) ~= "table" then return false end
    local n = 0
    for id, s in pairs(doc.sites) do
        n = n + 1
        if not valid_site(s) or s.id ~= id then return false end
    end
    return n <= LIMITS.sites
end

-- options: storage={get,set}, serialize, deserialize
function store.new(options)
    local storage, serialize, deserialize = options.storage, options.serialize, options.deserialize
    local self = {}
    local sites, index, blocked

    local function index_add(site)
        local c = store.cell(site.pos.x, site.pos.z)
        if not index[c] then index[c] = {} end
        index[c][site.id] = true
    end
    local function index_drop(site)
        local list = index[store.cell(site.pos.x, site.pos.z)]
        if list then list[site.id] = nil end
    end

    local function persist()
        local ok, text = pcall(serialize, {schema = SCHEMA, sites = sites})
        if not ok or type(text) ~= "string" then return err("storage_failed", "cannot serialize the roadside sites") end
        if #text > LIMITS.doc_bytes then
            return err("storage_budget", "roadside sites exceed " .. LIMITS.doc_bytes .. " bytes",
                {limit = LIMITS.doc_bytes, observed = #text})
        end
        local set_ok, set_err = pcall(storage.set, KEY, text)
        if not set_ok then return err("storage_failed", "mod storage write failed: " .. tostring(set_err)) end
        local get_ok, back = pcall(storage.get, KEY)
        if not get_ok or back ~= text then return err("storage_failed", "roadside read-back mismatch") end
        return true
    end

    local function load()
        if sites then return end
        sites, index = {}, {}
        local ok, text = pcall(storage.get, KEY)
        if not ok then blocked = "mod storage read failed"; return end
        if text == nil or text == "" then return end
        if #text > LIMITS.doc_bytes then blocked = "roadside sites exceed " .. LIMITS.doc_bytes .. " bytes"; return end
        local decoded_ok, doc = pcall(deserialize, text)
        if not decoded_ok or not valid_doc(doc) then
            blocked = "roadside sites are unreadable or malformed"
            return
        end
        sites = doc.sites
        local converted = false
        -- A building site may have been partly written before the restart.
        for _, s in pairs(sites) do
            if s.state == "building" then s.state = "uncertain"; converted = true end
        end
        for _, s in pairs(sites) do index_add(s) end
        -- If this save fails the conversion repeats on the next restart; until
        -- then the in-memory state is already uncertain, and the next write persists it.
        if converted then persist() end
    end

    local function count()
        local n = 0
        for _ in pairs(sites) do n = n + 1 end
        return n
    end

    -- Persist a new site as "building". Refused when unreadable, duplicate, invalid or at the cap.
    function self:begin(site)
        load()
        if blocked then return err("unreadable", blocked) end
        local rec = copy(site)
        if type(rec) ~= "table" then return err("invalid", "a site table is required") end
        rec.state = "building"
        if not valid_site(rec) then
            return err("invalid", "a site needs an id, an integer pos, rect, rotation, asset, segment_id and road_id")
        end
        if sites[rec.id] then return err("duplicate", "site " .. rec.id .. " already exists") end
        if count() >= LIMITS.sites then
            return err("cap", "roadside is limited to " .. LIMITS.sites .. " sites",
                {limit = LIMITS.sites, observed = count()})
        end
        sites[rec.id] = rec
        index_add(rec)
        local saved, why = persist()
        if not saved then
            index_drop(rec)
            sites[rec.id] = nil
            return nil, why
        end
        return copy(rec)
    end

    local function transition(id, state, extra)
        load()
        if blocked then return err("unreadable", blocked) end
        local old = sites[id]
        if not old then return err("missing", "site " .. tostring(id) .. " does not exist") end
        if old.state ~= "building" then
            return err("invalid_state", "site " .. id .. " is " .. old.state .. ", not building")
        end
        local rec = copy(old)
        rec.state = state
        for k, v in pairs(extra or {}) do
            if k ~= "id" and k ~= "state" and k ~= "pos" then rec[k] = copy(v) end
        end
        if not valid_site(rec) then return err("invalid", "site " .. id .. " would be invalid") end
        -- The index depends only on pos, which never changes here.
        sites[id] = rec
        local saved, why = persist()
        if not saved then sites[id] = old; return nil, why end
        return copy(rec)
    end

    -- Finish a building site. extra may set fields such as residents.
    function self:mark_placed(id, extra)
        return transition(id, "placed", extra)
    end

    -- A building site whose writes failed part way: its space stays reserved.
    function self:mark_uncertain(id)
        return transition(id, "uncertain", nil)
    end

    function self:site(id)
        load()
        if blocked or not sites[id] then return nil end
        return copy(sites[id])
    end

    function self:count()
        load()
        if blocked then return err("unreadable", blocked) end
        return count()
    end

    -- Nearest site whose pos is within radius (horizontal straight-line distance,
    -- inclusive), or nil when none is. Returns site, distance. An unreadable
    -- store returns nil plus an error, so callers can skip rather than place.
    function self:nearest_within(pos, radius)
        load()
        if blocked then return err("unreadable", blocked) end
        if type(pos) ~= "table" or not integer(pos.x) or not integer(pos.z) or type(radius) ~= "number"
            or radius ~= radius or radius < 0 or radius > LIMITS.query_radius then
            return err("invalid_request", "a position and a radius of at most " .. LIMITS.query_radius .. " are required")
        end
        local size = LIMITS.cell_size
        local cx1, cx2 = math.floor((pos.x - radius) / size), math.floor((pos.x + radius) / size)
        local cz1, cz2 = math.floor((pos.z - radius) / size), math.floor((pos.z + radius) / size)
        local best, best_d2
        for cx = cx1, cx2 do
            for cz = cz1, cz2 do
                for id in pairs(index[cx .. ":" .. cz] or {}) do
                    local s = sites[id]
                    local dx, dz = s.pos.x - pos.x, s.pos.z - pos.z
                    local d2 = dx * dx + dz * dz
                    if d2 <= radius * radius and (not best or d2 < best_d2 or (d2 == best_d2 and id < best.id)) then
                        best, best_d2 = s, d2
                    end
                end
            end
        end
        if not best then return nil end
        return copy(best), math.sqrt(best_d2)
    end

    self.LIMITS = LIMITS
    return self
end

store.SCHEMA = SCHEMA
store.PREFIX = PREFIX
store.KEY = KEY
store.LIMITS = LIMITS
return store
